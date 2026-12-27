#!/usr/bin/env bash
# worktree-pop.sh — single-shot implementation of /worktree-pop.
# Usage: worktree-pop.sh [name] [--abandon] [--keep-branch] [--force]
#
# Emits KEY=VALUE lines on stdout (for success / structured-refusal), with
# a TABLE payload when a list is needed. Errors go to stderr.
#
# Exit codes:
#   0   success (removed, or "nothing to pop")
#   10  refusal: not primary
#   11  refusal: multiple secondaries, no name given (annotated list in stdout)
#   12  refusal: no secondary matches the given name
#   13  refusal: blockers (dirty / unmerged / un-pushed)
#   14  git worktree remove failed

set -euo pipefail

# Arg parsing ------------------------------------------------------------
NAME=""
ABANDON=0
KEEP_BRANCH=0
FORCE=0
for arg in "$@"; do
    case "$arg" in
        --abandon)     ABANDON=1 ;;
        --keep-branch) KEEP_BRANCH=1 ;;
        --force)       FORCE=1 ;;
        --*)           echo "ERROR: unknown flag: $arg" >&2; exit 2 ;;
        *)             if [ -n "$NAME" ]; then
                           echo "ERROR: multiple positional args" >&2; exit 2
                       fi
                       NAME="$arg" ;;
    esac
done

# Context ----------------------------------------------------------------
CWD=$(git rev-parse --show-toplevel)

# Parse worktree list into parallel arrays: paths[i], branches[i].
# First entry is the primary by git's guarantee.
PATHS=()
BRANCHES=()
while IFS= read -r line; do
    case "$line" in
        "worktree "*)    PATHS+=("${line#worktree }") ;;
        "branch refs/heads/"*)   BRANCHES+=("${line#branch refs/heads/}") ;;
        "branch "*)              BRANCHES+=("${line#branch }") ;;
        "detached")              BRANCHES+=("(detached)") ;;
    esac
done < <(git worktree list --porcelain)

PRIMARY="${PATHS[0]}"

# Step 1: primary-only enforcement ---------------------------------------
if [ "$CWD" != "$PRIMARY" ]; then
    cat <<EOF
REFUSE=not_primary
CURRENT_CWD=$CWD
PRIMARY=$PRIMARY
EOF
    exit 10
fi

# Build secondary list (skip index 0, which is the primary).
SEC_PATHS=()
SEC_BRANCHES=()
for ((i=1; i<${#PATHS[@]}; i++)); do
    SEC_PATHS+=("${PATHS[$i]}")
    SEC_BRANCHES+=("${BRANCHES[$i]:-(detached)}")
done
NUM_SEC=${#SEC_PATHS[@]}

# Resolve default branch once.
DEFAULT_BRANCH=""
if DB=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null); then
    DEFAULT_BRANCH="${DB##*/}"
elif git rev-parse --verify --quiet refs/heads/main >/dev/null 2>&1; then
    DEFAULT_BRANCH="main"
elif git rev-parse --verify --quiet refs/heads/master >/dev/null 2>&1; then
    DEFAULT_BRANCH="master"
fi

# Helper: compute status fields for a given (path, branch).
status_row() {
    local wt_path="$1" branch="$2"
    local on_disk dirty_count unmerged_count upstream
    if [ -d "$wt_path" ]; then on_disk=1; else on_disk=0; fi
    if [ $on_disk -eq 1 ]; then
        dirty_count=$(git -C "$wt_path" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
    else
        dirty_count=0
    fi
    if [ -n "$DEFAULT_BRANCH" ] && [ "$branch" != "(detached)" ]; then
        unmerged_count=$(git log --oneline "$DEFAULT_BRANCH".."$branch" 2>/dev/null | wc -l | tr -d ' ')
    else
        unmerged_count=0
    fi
    upstream=$(git rev-parse --abbrev-ref "$branch"@{u} 2>/dev/null || echo "none")
    echo "$on_disk|$dirty_count|$unmerged_count|$upstream"
}

# Step 2: resolve target -------------------------------------------------
if [ -z "$NAME" ]; then
    if [ "$NUM_SEC" -eq 0 ]; then
        echo "RESULT=nothing_to_pop"
        exit 0
    elif [ "$NUM_SEC" -eq 1 ]; then
        TARGET_PATH="${SEC_PATHS[0]}"
        TARGET_BRANCH="${SEC_BRANCHES[0]}"
    else
        echo "REFUSE=ambiguous"
        echo "DEFAULT_BRANCH=$DEFAULT_BRANCH"
        echo "TABLE_BEGIN"
        for ((i=0; i<NUM_SEC; i++)); do
            row=$(status_row "${SEC_PATHS[$i]}" "${SEC_BRANCHES[$i]}")
            echo "$(basename "${SEC_PATHS[$i]}")|${SEC_BRANCHES[$i]}|$row"
        done
        echo "TABLE_END"
        exit 11
    fi
else
    TARGET_PATH=""
    TARGET_BRANCH=""
    for ((i=0; i<NUM_SEC; i++)); do
        bn=$(basename "${SEC_PATHS[$i]}")
        br="${SEC_BRANCHES[$i]}"
        if [ "$bn" = "$NAME" ] || [ "$br" = "$NAME" ]; then
            TARGET_PATH="${SEC_PATHS[$i]}"
            TARGET_BRANCH="$br"
            break
        fi
    done
    if [ -z "$TARGET_PATH" ]; then
        echo "REFUSE=no_match"
        echo "REQUESTED=$NAME"
        echo "TABLE_BEGIN"
        for ((i=0; i<NUM_SEC; i++)); do
            echo "$(basename "${SEC_PATHS[$i]}")|${SEC_BRANCHES[$i]}"
        done
        echo "TABLE_END"
        exit 12
    fi
fi

# Step 3: safety checks --------------------------------------------------
PATH_MISSING=0
[ ! -d "$TARGET_PATH" ] && PATH_MISSING=1

DIRTY=0
UNMERGED=0
UNPUSHED=0
DIRTY_FILES=""
UPSTREAM="none"

if [ $PATH_MISSING -eq 0 ]; then
    DIRTY_FILES=$(git -C "$TARGET_PATH" status --porcelain 2>/dev/null || true)
    [ -n "$DIRTY_FILES" ] && DIRTY=1
fi

if [ "$TARGET_BRANCH" != "(detached)" ]; then
    if [ -n "$DEFAULT_BRANCH" ]; then
        UC=$(git log --oneline "$DEFAULT_BRANCH".."$TARGET_BRANCH" 2>/dev/null | wc -l | tr -d ' ')
        [ "$UC" -gt 0 ] && UNMERGED=$UC
    fi
    if UP=$(git rev-parse --abbrev-ref "$TARGET_BRANCH"@{u} 2>/dev/null); then
        UPSTREAM="$UP"
        UPC=$(git log --oneline "$TARGET_BRANCH"@{u}.."$TARGET_BRANCH" 2>/dev/null | wc -l | tr -d ' ')
        [ "$UPC" -gt 0 ] && UNPUSHED=$UPC
    fi
fi

# Process-attachment check. `lsof +D` catches IDE / shell / Claude-session
# attachments to the worktree that git cannot see. This is the guard
# against "clean working tree ≠ user done with it." Skipped only when:
#   - --force is passed
#   - the path is already missing (nothing to check)
#   - lsof is not installed (graceful degradation)
IN_USE=0
IN_USE_PROCS=""
if [ $FORCE -eq 0 ] && [ $PATH_MISSING -eq 0 ] && command -v lsof >/dev/null 2>&1; then
    # -F pc emits one attribute per line, prefixed by field code (p=pid, c=command).
    # 2>/dev/null swallows "permission denied" noise for unreadable subdirs.
    LSOF_OUT=$(lsof +D "$TARGET_PATH" -F pc 2>/dev/null || true)
    if [ -n "$LSOF_OUT" ]; then
        # Group by PID, emit one "PID|COMMAND" line per unique process.
        IN_USE_PROCS=$(printf '%s\n' "$LSOF_OUT" | awk '
            /^p/ { pid = substr($0, 2) }
            /^c/ {
                cmd = substr($0, 2)
                if (pid != "" && !(pid in seen)) {
                    print pid "|" cmd
                    seen[pid] = 1
                }
            }
        ')
        if [ -n "$IN_USE_PROCS" ]; then
            IN_USE=$(printf '%s\n' "$IN_USE_PROCS" | wc -l | tr -d ' ')
        fi
    fi
fi

# Session-lock check — a deterministic complement to the lsof probe. If a LIVE
# Claude session still owns the target worktree (per worktree-session-lock.sh),
# popping would yank the tree out from under it. `check` exits non-zero when a
# different live session holds the lock; this primary session is necessarily
# different from the secondary's owner.
SESSION_LOCKED=0
SESSION_LOCK_INFO=""
_pop_lock_script="$(cd "$(dirname "$0")" && pwd)/worktree-session-lock.sh"
if [ $FORCE -eq 0 ] && [ $PATH_MISSING -eq 0 ] && [ -x "$_pop_lock_script" ] \
   && [ -e "$TARGET_PATH/.git" ]; then
    _pop_gd="$(git -C "$TARGET_PATH" rev-parse --absolute-git-dir 2>/dev/null || true)"
    if [ -n "$_pop_gd" ] \
       && ! bash "$_pop_lock_script" check --gitdir "$_pop_gd" --quiet >/dev/null 2>&1; then
        SESSION_LOCKED=1
        SESSION_LOCK_INFO="$(bash "$_pop_lock_script" status --gitdir "$_pop_gd" --quiet 2>/dev/null \
            | sed -n 's/^SESSION_ID=/session=/p; s/^PID=/pid=/p' | tr '\n' ' ')"
    fi
fi

# Zero-commit fast path: no unmerged, no upstream ⇒ silently --abandon.
# (Process-attachment still blocks the fast path — see blocker logic below.)
ZERO_COMMIT_FAST_PATH=0
if [ "$UNMERGED" -eq 0 ] && [ "$UPSTREAM" = "none" ]; then
    ZERO_COMMIT_FAST_PATH=1
fi

# Pattern A / A′ PR-merged probe: when GitHub authoritatively says the PR
# for $TARGET_BRANCH is MERGED, the branch's commits live on $DEFAULT_BRANCH
# as a different SHA (squash-merge) — UNMERGED>0 in git terms is a benign
# SHA-divergence artifact, not data-loss risk. Suppress the unmerged blocker
# in that case so the operator's cadence is `/worktree-pop <name>` without
# `--force`. UNPUSHED>0 still blocks independently (commits that never
# reached the PR would be lost); DIRTY and IN_USE checks are unaffected.
PR_STATE_REMOTE="n/a"
PR_NUMBER_REMOTE=""
PATTERN_A=0
if [ -f "$PRIMARY/.github/PULL_REQUEST_TEMPLATE.md" ] \
   && [ -f "$PRIMARY/specs/infrastructure/SPEC_development_workflow.md" ]; then
    PATTERN_A=1
fi
if [ "$PATTERN_A" = 1 ] && [ "$TARGET_BRANCH" != "(detached)" ] \
   && command -v gh >/dev/null 2>&1; then
    PR_JSON=$(gh -R "$(git -C "$PRIMARY" remote get-url origin 2>/dev/null \
                      | sed -E 's#.*github\.com[:/](.+)\.git#\1#')" \
                pr list --head "$TARGET_BRANCH" --state all \
                --json number,state --limit 1 2>/dev/null || true)
    if [ -n "$PR_JSON" ] && [ "$PR_JSON" != "[]" ]; then
        PR_NUMBER_REMOTE=$(printf '%s' "$PR_JSON" | grep -oE '"number":[0-9]+' \
                              | head -1 | sed 's/^"number"://')
        PR_STATE_REMOTE=$(printf '%s' "$PR_JSON" | grep -oE '"state":"[A-Z]+"' \
                              | head -1 | sed -E 's/.*"([A-Z]+)"$/\1/')
    fi
fi

# Determine blockers under the active flag set.
BLOCKERS=()
if [ $FORCE -eq 0 ]; then
    if [ $PATH_MISSING -eq 0 ] && [ $DIRTY -eq 1 ]; then
        BLOCKERS+=("dirty")
    fi
    # in_use blocks regardless of --abandon / --keep-branch / fast path,
    # because it signals a live user/session, not git-tracked state.
    [ "$IN_USE" -gt 0 ] && BLOCKERS+=("in_use:$IN_USE")
    # session_lock blocks for the same reason: a live Claude session owns it.
    [ "$SESSION_LOCKED" -eq 1 ] && BLOCKERS+=("session_lock")
    if [ $ABANDON -eq 0 ] && [ $ZERO_COMMIT_FAST_PATH -eq 0 ] && [ $KEEP_BRANCH -eq 0 ]; then
        # Suppress unmerged blocker when PR is MERGED on GitHub (squash
        # divergence is benign; original commits remain in reflog).
        if [ "$UNMERGED" -gt 0 ] && [ "$PR_STATE_REMOTE" != "MERGED" ]; then
            BLOCKERS+=("unmerged:$UNMERGED")
        fi
        [ "$UNPUSHED" -gt 0 ] && BLOCKERS+=("unpushed:$UNPUSHED")
    fi
fi

if [ ${#BLOCKERS[@]} -gt 0 ]; then
    echo "REFUSE=blockers"
    echo "TARGET_PATH=$TARGET_PATH"
    echo "TARGET_BRANCH=$TARGET_BRANCH"
    echo "BLOCKERS=${BLOCKERS[*]}"
    [ "$SESSION_LOCKED" -eq 1 ] && echo "SESSION_LOCK=$SESSION_LOCK_INFO"
    [ -n "$DIRTY_FILES" ] && {
        echo "DIRTY_FILES_BEGIN"
        echo "$DIRTY_FILES"
        echo "DIRTY_FILES_END"
    }
    [ -n "$IN_USE_PROCS" ] && {
        echo "IN_USE_PROCS_BEGIN"
        echo "$IN_USE_PROCS"
        echo "IN_USE_PROCS_END"
    }
    exit 13
fi

# Step 4: remove ---------------------------------------------------------
REMOVE_MODE="removed"
if [ $PATH_MISSING -eq 1 ]; then
    REMOVE_MODE="path_missing_pruned"
else
    if [ $FORCE -eq 1 ]; then
        git worktree remove --force "$TARGET_PATH" >&2 || { echo "ERROR: git worktree remove failed" >&2; exit 14; }
    else
        git worktree remove "$TARGET_PATH" >&2 || { echo "ERROR: git worktree remove failed" >&2; exit 14; }
    fi
fi
git worktree prune >&2

# Rescue ref: before deleting the branch, copy its tip to a durable
# namespace under refs/worktree-trash/<basename>. Recovery command:
#   git branch recovered-<basename> <RESCUE_REF>
# Refs under a custom namespace are not subject to reflog expiry, so
# the rescue survives `git gc` until explicitly deleted.
RESCUE_REF=""
RESCUE_SHA=""
TARGET_BASENAME=$(basename "$TARGET_PATH")
if [ $KEEP_BRANCH -eq 0 ] && [ "$TARGET_BRANCH" != "(detached)" ]; then
    if RESCUE_SHA=$(git rev-parse --verify --quiet "refs/heads/$TARGET_BRANCH" 2>/dev/null); then
        RESCUE_REF="refs/worktree-trash/$TARGET_BASENAME"
        # git check-ref-format accepts our current basenames; guard anyway.
        if git check-ref-format "$RESCUE_REF" 2>/dev/null; then
            # Force-update: repeated pops of same basename silently overwrite.
            git update-ref "$RESCUE_REF" "$RESCUE_SHA" >&2 || {
                # Non-fatal: rescue ref is a safety net, not critical.
                RESCUE_REF=""
                RESCUE_SHA=""
            }
        else
            RESCUE_REF=""
            RESCUE_SHA=""
        fi
    fi
fi

BRANCH_STATUS="retained"
if [ $KEEP_BRANCH -eq 0 ] && [ "$TARGET_BRANCH" != "(detached)" ]; then
    if git branch -D "$TARGET_BRANCH" >&2; then
        BRANCH_STATUS="deleted"
    else
        BRANCH_STATUS="retained_due_to_error"
    fi
fi

# Step 4b: detect cloned conda env(s) for the cleanup hint.
# /worktree-push has emitted two CLONE_ENV shapes over time:
#   (clean, post-2026-05-22)   "${ENV_NAME}-${SUFFIX}"
#                              — equals TARGET_BASENAME when ENV_NAME
#                                shares the repo name (typical case).
#   (doubled, pre-2026-05-22)  "${ENV_NAME}-${WT_BASENAME}"
#                              = "${PREFIX}-${TARGET_BASENAME}"
#                              — a handful of these may still linger.
# A single regex covers both: an env name whose tail matches
# `(^|-)${TARGET_BASENAME}` and which terminates there. The `^` branch
# matches the clean form (env name == TARGET_BASENAME); the `-` branch
# matches the doubled form (some non-empty prefix, then `-`, then the
# basename). The canonical env (e.g. `analytic_signal_sst` alone) does
# not have the basename's branch-suffix tail and so will not match.
#   - 0 matches: emit empty CLONED_ENV; template skips the cleanup line.
#   - 1 match:   emit CLONED_ENV=<name>; template renders one-shot remove.
#   - 2+ matches: emit CLONED_ENVS=<list>; template asks operator to pick.
CLONED_ENV=""
CLONED_ENVS=""
if command -v conda >/dev/null 2>&1; then
    # `conda env list` outputs lines like "name    /path/to/env"; skip
    # comment lines and the active marker. Extract first column.
    MATCHES=$(conda env list 2>/dev/null \
        | awk '/^#/ {next} NF >= 1 {print $1}' \
        | grep -E -- "(^|-)${TARGET_BASENAME}\$" \
        || true)
    if [ -n "$MATCHES" ]; then
        match_count=$(printf '%s\n' "$MATCHES" | wc -l | tr -d ' ')
        if [ "$match_count" = "1" ]; then
            CLONED_ENV="$MATCHES"
        else
            # Comma-separated list for compact transport.
            CLONED_ENVS=$(printf '%s' "$MATCHES" | tr '\n' ',' | sed 's/,$//')
        fi
    fi
fi

# Step 5: report ---------------------------------------------------------
cat <<EOF
RESULT=success
REMOVE_MODE=$REMOVE_MODE
TARGET_PATH=$TARGET_PATH
TARGET_BRANCH=$TARGET_BRANCH
BRANCH_STATUS=$BRANCH_STATUS
PRIMARY=$PRIMARY
FAST_PATH=$ZERO_COMMIT_FAST_PATH
RESCUE_REF=$RESCUE_REF
RESCUE_SHA=$RESCUE_SHA
CLONED_ENV=$CLONED_ENV
CLONED_ENVS=$CLONED_ENVS
EOF
