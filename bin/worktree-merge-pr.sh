#!/usr/bin/env bash
# worktree-merge-pr.sh — single-shot implementation of /worktree-merge-pr.
#
# Collapses the 12-step "land a PR + clean up" cadence into one invocation
# under Pattern A′ (HPC-driven PR CI via hpc/ci_pr.sh + post_pr_status.py).
#
# Usage:
#   worktree-merge-pr.sh <N>                # by PR number (most common)
#   worktree-merge-pr.sh <basename>         # by worktree basename
#   worktree-merge-pr.sh --dry-run <ref>    # print plan; mutate nothing
#   worktree-merge-pr.sh --help
#   worktree-merge-pr.sh --timeout-min N    # CI poll timeout (default 20)
#
# Emits KEY=VALUE lines on stdout. Errors / handoff diagnostics go to
# stdout (matching sibling scripts' convention). git/gh chatter goes to
# stderr.
#
# Exit codes (mirror /worktree-pop's pattern):
#   0   success
#   10  REFUSE=not_primary
#   11  REFUSE=not_pattern_a
#   12  REFUSE=no_match              (no PR / no worktree resolves)
#   13  REFUSE=worktree_missing      (worktree popped before PR merged)
#   14  REFUSE=dirty_or_in_use       (secondary not clean)
#   15  REFUSE=gh_unavailable
#   16  REFUSE=requires_unsatisfiable_context  (branch needs a status only
#                                              another tool can post)
#   20  HANDOFF=rebase_conflict_unsupported
#   21  HANDOFF=ci_red_after_rebase
#   22  HANDOFF=ci_needs_real_rerun  (real-code rebase awaiting full CI)
#   30  HANDOFF=pr_not_mergeable
#   40  HANDOFF=merge_failed_retry_exhausted
#   50  HANDOFF=post_merge_pop_failed
#
# State for idempotent re-invocation lives under
#   ~/.claude/state/worktree-merge-pr/<PR>.json
# so a second invocation after a backgrounded CI poll can resume.

set -euo pipefail

# Mac-to-cluster code-push deprecation (operator ruling 2026-12-18; removal 2027-01-08):
# warn on stderr before running a deprecated hpc/ script. Wording: hpc-toolkit/bin/lib_deprecation.sh.
# shellcheck source=../hpc-toolkit/bin/lib_deprecation.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../hpc-toolkit/bin/lib_deprecation.sh" 2>/dev/null \
  || hpc_code_push_deprecation_warn() { echo "⚠️  DEPRECATED: hpc/$1 pushes code from the Mac to a cluster; ${2:-it} is about to run it (lib_deprecation.sh not found)." >&2; }

# --- arg parsing --------------------------------------------------------
DRY_RUN=0
TIMEOUT_MIN=20
TARGET_ARG=""
SHOW_HELP=0
ALLOW_EDITOR=0   # bypass the SOFT lsof gate when holders are editor-only + tree clean
NO_POP=0         # --no-pop / --keep-worktree: squash-merge but leave the secondary in place
FORCE_FANOUT=0   # --force-fanout: fan out even if hpc/fanout_guard.sh reports a live SLURM campaign

usage() {
    cat <<'EOF'
worktree-merge-pr.sh — land a PR and clean up its secondary worktree.

Usage:
  worktree-merge-pr.sh <N>                 # by PR number
  worktree-merge-pr.sh <basename>          # by secondary-worktree basename
  worktree-merge-pr.sh --dry-run <ref>     # plan only; no mutations
  worktree-merge-pr.sh --timeout-min N     # CI-poll timeout in minutes (default 20)
  worktree-merge-pr.sh --no-pop <ref>      # squash-merge but KEEP the secondary
                                           #   (alias: --keep-worktree)
  worktree-merge-pr.sh --force-fanout <ref> # fan out even if hpc/fanout_guard.sh
                                           #   reports a live SLURM campaign
  worktree-merge-pr.sh --help              # this text

Flow (Pattern A′ only):
  1. assert primary cwd + Pattern A′ doctrine
  2. resolve target → PR_NUMBER, BRANCH, WORKTREE
  3. early-out if PR is already MERGED on origin (skip to pull+fanout+pop)
  4. assert worktree clean + IN_USE=0
  5. git fetch origin; classify mergeStateStatus
  6. rebase secondary onto origin/main
     - CHANGELOG-only conflicts → auto-resolve via the Python helper
     - any other conflict shape → HANDOFF
  7. CHANGELOG-only rebase → SKIP_HPC_CI=1 push + post fresh hpc-ci SUCCESS
     non-CHANGELOG rebase → push + poll hpc-ci until SUCCESS/FAILURE/timeout
  8. gh pr ready + gh pr merge --squash --delete-branch (one retry)
  9. git pull origin main (primary)
  10. consult hpc/fanout_guard.sh; if a SLURM campaign is live, DEFER the fanout
      (FANOUT_RESULT=deferred_arrays_live) — the merge already landed, only the HPC
      push waits. Else bash hpc/fanout_main.sh --now (non-fatal warn on failure).
  11. /worktree-pop <basename>

Emits structured KEY=VALUE lines plus HANDOFF=<reason> on non-zero exit.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --help|-h)
            SHOW_HELP=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --allow-editor)
            ALLOW_EDITOR=1
            shift
            ;;
        --no-pop|--keep-worktree)
            NO_POP=1
            shift
            ;;
        --force-fanout)
            FORCE_FANOUT=1
            shift
            ;;
        --timeout-min)
            TIMEOUT_MIN="${2:?--timeout-min requires N}"
            shift 2
            ;;
        --timeout-min=*)
            TIMEOUT_MIN="${1#--timeout-min=}"
            shift
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do
                if [ -z "$TARGET_ARG" ]; then TARGET_ARG="$1"; else
                    echo "ERROR: multiple positional args" >&2; exit 2
                fi
                shift
            done
            ;;
        --*)
            echo "ERROR: unknown flag: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            if [ -n "$TARGET_ARG" ]; then
                echo "ERROR: multiple positional args" >&2
                exit 2
            fi
            TARGET_ARG="$1"
            shift
            ;;
    esac
done

if [ "$SHOW_HELP" = "1" ]; then
    usage
    exit 0
fi

if [ -z "$TARGET_ARG" ]; then
    echo "ERROR: positional <N>|<basename> is required (or --help)" >&2
    usage >&2
    exit 2
fi

# --- context: primary + Pattern A′ doctrine -----------------------------
CWD_TOP=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "ERROR: not inside a git repository" >&2
    exit 1
}

PATHS=()
BRANCHES=()
while IFS= read -r line; do
    case "$line" in
        "worktree "*)            PATHS+=("${line#worktree }") ;;
        "branch refs/heads/"*)   BRANCHES+=("${line#branch refs/heads/}") ;;
        "branch "*)              BRANCHES+=("${line#branch }") ;;
        "detached")              BRANCHES+=("(detached)") ;;
    esac
done < <(git worktree list --porcelain)

PRIMARY="${PATHS[0]}"

if [ "$CWD_TOP" != "$PRIMARY" ]; then
    cat <<EOF
REFUSE=not_primary
CURRENT_CWD=$CWD_TOP
PRIMARY=$PRIMARY
RECIPE: cd $PRIMARY && /worktree-merge-pr $TARGET_ARG
EOF
    exit 10
fi

PATTERN_A=0
if [ -f "$PRIMARY/.github/PULL_REQUEST_TEMPLATE.md" ] \
   && [ -f "$PRIMARY/specs/infrastructure/SPEC_development_workflow.md" ]; then
    PATTERN_A=1
fi
if [ "$PATTERN_A" != "1" ]; then
    cat <<EOF
REFUSE=not_pattern_a
PRIMARY=$PRIMARY
DETAIL=this tool requires both .github/PULL_REQUEST_TEMPLATE.md and specs/infrastructure/SPEC_development_workflow.md
EOF
    exit 11
fi

if ! command -v gh >/dev/null 2>&1; then
    cat <<EOF
REFUSE=gh_unavailable
PRIMARY=$PRIMARY
DETAIL=gh CLI is required for Pattern A′ PR landing
EOF
    exit 15
fi

# Default branch resolution (mirrors worktree-status.sh).
DEFAULT_BRANCH=""
if DB=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null); then
    DEFAULT_BRANCH="${DB##*/}"
elif git rev-parse --verify --quiet refs/heads/main >/dev/null 2>&1; then
    DEFAULT_BRANCH="main"
elif git rev-parse --verify --quiet refs/heads/master >/dev/null 2>&1; then
    DEFAULT_BRANCH="master"
fi

REMOTE_SLUG=$(git -C "$PRIMARY" remote get-url origin 2>/dev/null \
              | sed -E 's#.*github\.com[:/](.+)\.git#\1#')

# Bounded-time wrapper (defense-in-depth for the CI polls): a hung `gh api`
# (network / GitHub stall / auth refresh) must not freeze a poll past its
# wall-clock deadline — the deadline is only re-checked at the loop TOP, so a
# call with no timeout hangs forever. Prefer timeout/gtimeout; if neither exists
# run bare (best-effort, prior behaviour). On timeout the wrapped call exits
# non-zero, which the poll's `|| true` turns into an empty state → retry.
_bounded() {
    local _secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then timeout "$_secs" "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$_secs" "$@"
    else "$@"; fi
}

# Docs-only classifier for the §3.8 fast-path lane. Returns 0 iff the diff
# <ref>…<sha> is NON-EMPTY and every changed path is documentation. Mirrors the
# project hook's THREE-DOT (merge-base) semantics + allowlist so the verdict is
# identical everywhere (DRY). Opportunistically DELEGATES to the project's
# hpc/docs_only.sh when present+executable (its allowlist is authoritative for
# that project); otherwise applies a built-in allowlist kept in lock-step with
# it. The substrate stays project-agnostic — it MUST NOT hard-depend on
# hpc/docs_only.sh. Risk direction is "skip CI", so any git error or any
# unexpected path yields "not docs-only" → the caller runs full CI.
_docs_only_vs_ref() {
    local ref="$1" sha="$2" files f
    if [ -x "$PRIMARY/hpc/docs_only.sh" ]; then
        # Project hook owns the allowlist; exit 0 = docs-only, anything else not.
        # Run it in the worktree so its CWD-relative `git diff` resolves the
        # same refs the built-in branch does (shared object store).
        ( cd "$WT_PATH" && bash "$PRIMARY/hpc/docs_only.sh" "$ref" "$sha" ) \
            >/dev/null 2>&1
        return $?
    fi
    files=$(git -C "$WT_PATH" diff --name-only "${ref}...${sha}" 2>/dev/null) || return 1
    [ -n "$files" ] || return 1   # empty delta is not a docs-only candidate
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        case "$f" in
            *.md|*.rst|docs/*|specs/*|LICENSE*|AUTHORS*|CITATION*) : ;;  # documentation
            *) return 1 ;;                                               # any non-doc path
        esac
    done <<EOF
$files
EOF
    return 0
}

# --- target resolution: PR number ↔ basename ↔ branch -------------------
PR_NUMBER=""
BRANCH=""
WT_PATH=""
WT_BASENAME=""

if printf '%s' "$TARGET_ARG" | grep -qE '^[0-9]+$'; then
    PR_NUMBER="$TARGET_ARG"
    PR_JSON=$(gh -R "$REMOTE_SLUG" pr view "$PR_NUMBER" \
              --json number,state,headRefName,mergeStateStatus,url 2>/dev/null || true)
    if [ -z "$PR_JSON" ]; then
        cat <<EOF
REFUSE=no_match
TARGET=$TARGET_ARG
DETAIL=gh pr view #$PR_NUMBER returned nothing (auth? repo? PR exists?)
EOF
        exit 12
    fi
    BRANCH=$(printf '%s' "$PR_JSON" | grep -oE '"headRefName":"[^"]+"' \
             | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
else
    # Treat as basename: locate the worktree, derive its branch, then look up PR.
    for ((i=1; i<${#PATHS[@]}; i++)); do
        bn=$(basename "${PATHS[$i]}")
        if [ "$bn" = "$TARGET_ARG" ] || [ "${BRANCHES[$i]:-}" = "$TARGET_ARG" ]; then
            WT_PATH="${PATHS[$i]}"
            WT_BASENAME="$bn"
            BRANCH="${BRANCHES[$i]:-}"
            break
        fi
    done
    if [ -z "$WT_PATH" ]; then
        cat <<EOF
REFUSE=no_match
TARGET=$TARGET_ARG
DETAIL=no secondary worktree or branch matches '$TARGET_ARG'
EOF
        exit 12
    fi
    PR_JSON=$(gh -R "$REMOTE_SLUG" pr list --head "$BRANCH" --state all \
              --json number,state,headRefName,mergeStateStatus,url --limit 1 2>/dev/null || true)
    if [ -z "$PR_JSON" ] || [ "$PR_JSON" = "[]" ]; then
        cat <<EOF
REFUSE=no_match
TARGET=$TARGET_ARG
BRANCH=$BRANCH
DETAIL=no PR open for branch '$BRANCH'; create one via gh pr create
EOF
        exit 12
    fi
    PR_NUMBER=$(printf '%s' "$PR_JSON" | grep -oE '"number":[0-9]+' \
                | head -1 | sed 's/^"number"://')
fi

# Locate worktree if we found target by PR number.
if [ -z "$WT_PATH" ]; then
    for ((i=1; i<${#PATHS[@]}; i++)); do
        if [ "${BRANCHES[$i]:-}" = "$BRANCH" ]; then
            WT_PATH="${PATHS[$i]}"
            WT_BASENAME=$(basename "$WT_PATH")
            break
        fi
    done
fi

PR_STATE=$(printf '%s' "$PR_JSON" | grep -oE '"state":"[A-Z]+"' \
           | head -1 | sed -E 's/.*"([A-Z]+)"$/\1/')
PR_URL=$(printf '%s' "$PR_JSON" | grep -oE '"url":"[^"]+"' \
         | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
MERGE_STATE=$(printf '%s' "$PR_JSON" | grep -oE '"mergeStateStatus":"[A-Z_]+"' \
              | head -1 | sed -E 's/.*"([A-Z_]+)"$/\1/')

# --- preflight: can this tool satisfy every REQUIRED context? ------------------
# This script posts no commit statuses of its own. If the protected branch requires
# a context that only ANOTHER tool emits, no amount of re-invocation can land the
# PR — and the failure is invisible, because the missing context shows up merely as
# mergeStateStatus=BLOCKED, which this script reads as "hpc-ci has not run" and
# answers by firing CI again. That is an unbounded loop against a shared cluster.
#
# Measured 2026-08-17 (analytic_signal_sst #785): `main` requires
# ["hpc-ci","land-ready"]; `land-ready` is posted ONLY by worktree-land.sh. Two
# invocations from the primary each re-fired hpc-ci on an unchanged SHA (~25 min of
# HPC) before the branch-protection API was consulted by hand. The API answers this
# in one call, so ask it instead of guessing from BLOCKED.
#
# Non-fatal when unanswerable: no protection, no permission, or no `gh` scope must
# not block a repo that would otherwise land fine.
REQUIRED_CONTEXTS=$(_bounded 30 gh api \
    "repos/${REMOTE_SLUG}/branches/${DEFAULT_BRANCH}/protection" \
    --jq '.required_status_checks.contexts[]?' 2>/dev/null || true)
if [ -n "$REQUIRED_CONTEXTS" ]; then
    UNSATISFIABLE=""
    while IFS= read -r _ctx; do
        [ -z "$_ctx" ] && continue
        # A context this script can never produce. Keep the list explicit rather than
        # inferring: the point is to name the OWNING tool in the refusal.
        case "$_ctx" in
            land-ready) UNSATISFIABLE="${UNSATISFIABLE}${_ctx} (posted only by worktree-land.sh)\n" ;;
        esac
    done <<EOF
$REQUIRED_CONTEXTS
EOF
    if [ -n "$UNSATISFIABLE" ]; then
        cat <<EOF
REFUSE=requires_unsatisfiable_context
PR=$PR_NUMBER
BRANCH=$BRANCH
DEFAULT_BRANCH=$DEFAULT_BRANCH
MERGE_STATE=$MERGE_STATE
DETAIL=$DEFAULT_BRANCH requires a status context this tool cannot post, so it can NEVER land this PR. Re-invoking will only re-fire CI.
UNSATISFIABLE_CONTEXTS_BEGIN
$(printf '%b' "$UNSATISFIABLE")
UNSATISFIABLE_CONTEXTS_END
RECIPE: cd <the PR's secondary worktree> && /worktree-land
EOF
        exit 16
    fi
fi

# --- state file (idempotent re-invocation) -----------------------------
STATE_DIR="$HOME/.claude/state/worktree-merge-pr"
mkdir -p "$STATE_DIR"
STATE_FILE="$STATE_DIR/${PR_NUMBER}.json"

write_state() {
    # write_state phase extras…
    local phase="$1"; shift
    local extras="${1:-}"
    local ts
    ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    cat >"$STATE_FILE" <<EOF
{"pr": "$PR_NUMBER", "branch": "$BRANCH", "phase": "$phase", "ts": "$ts"$extras}
EOF
}

# Final-step phrasing shared by the dry-run plans and honest under --no-pop.
if [ "$NO_POP" = "1" ]; then
    POP_STEP="(--no-pop) keep secondary worktree ${WT_BASENAME:-} in place"
else
    POP_STEP="/worktree-pop ${WT_BASENAME:-}"
fi

# --- early-out: PR already MERGED on origin -----------------------------
if [ "$PR_STATE" = "MERGED" ]; then
    if [ "$DRY_RUN" = "1" ]; then
        cat <<EOF
PLAN=resume_after_merge
PR=$PR_NUMBER
BRANCH=$BRANCH
PR_STATE=$PR_STATE
PR_URL=$PR_URL
WT_PATH=${WT_PATH:-<none>}
DRY_RUN=1
NEXT_STEPS_BEGIN
git -C $PRIMARY pull origin $DEFAULT_BRANCH
[ -x $PRIMARY/hpc/fanout_main.sh ] && bash $PRIMARY/hpc/fanout_main.sh --now
${WT_PATH:+$POP_STEP}
NEXT_STEPS_END
EOF
        exit 0
    fi
    echo "INFO: PR #$PR_NUMBER already MERGED; resuming at pull+fanout+pop" >&2
    write_state "resume_after_merge" ", \"pr_state\": \"MERGED\""
    PHASE="resume_after_merge"
else
    PHASE="pre_flight"
fi

# --- dry-run: emit plan and stop (skipped if early-out fired) -----------
if [ "$DRY_RUN" = "1" ] && [ "$PHASE" != "resume_after_merge" ]; then
    if [ -z "$WT_PATH" ]; then
        cat <<EOF
PLAN=refuse
PR=$PR_NUMBER
BRANCH=$BRANCH
PR_STATE=$PR_STATE
DRY_RUN=1
REASON=worktree_missing
RECIPE: /worktree-push $BRANCH    # recreate the worktree, then retry
EOF
        exit 13
    fi
    cat <<EOF
PLAN=full_flow
PR=$PR_NUMBER
PR_STATE=$PR_STATE
PR_URL=$PR_URL
MERGE_STATE=$MERGE_STATE
BRANCH=$BRANCH
WT_PATH=$WT_PATH
WT_BASENAME=$WT_BASENAME
PRIMARY=$PRIMARY
DEFAULT_BRANCH=$DEFAULT_BRANCH
TIMEOUT_MIN=$TIMEOUT_MIN
DRY_RUN=1
PLAN_STEPS_BEGIN
1. git -C $PRIMARY fetch origin $DEFAULT_BRANCH
2. classify MERGE_STATE (currently $MERGE_STATE): CLEAN=skip-rebase, BEHIND=rebase, DIRTY=exit-30, BLOCKED=exit-22
3. git -C $WT_PATH rebase origin/$DEFAULT_BRANCH (auto-resolve CHANGELOG-only via worktree-merge-pr-changelog.py)
4. detect CHANGELOG-only-rebase vs real-code-rebase
   - CHANGELOG-only: SKIP_HPC_CI=1 git push --force-with-lease + post fresh hpc-ci SUCCESS
   - real-code: push --force-with-lease + poll hpc-ci for up to ${TIMEOUT_MIN}m
5. gh pr ready $PR_NUMBER && gh pr merge $PR_NUMBER --squash --delete-branch (retry once on BEHIND-race)
6. git -C $PRIMARY pull origin $DEFAULT_BRANCH
7. [ -x $PRIMARY/hpc/fanout_main.sh ] && bash $PRIMARY/hpc/fanout_main.sh --now (non-fatal)
8. $POP_STEP
PLAN_STEPS_END
EOF
    exit 0
fi

# --- worktree-presence check (skipped when resuming after merge) --------
if [ "$PHASE" != "resume_after_merge" ]; then
    if [ -z "$WT_PATH" ] || [ ! -d "$WT_PATH" ]; then
        cat <<EOF
REFUSE=worktree_missing
PR=$PR_NUMBER
BRANCH=$BRANCH
WT_PATH=${WT_PATH:-<unknown>}
DETAIL=secondary worktree for branch is gone; recreate before merging
RECIPE: /worktree-push $BRANCH    # then re-run /worktree-merge-pr $PR_NUMBER
EOF
        exit 13
    fi

    DIRTY_COUNT=$(git -C "$WT_PATH" status --porcelain 2>/dev/null | wc -l | tr -d ' ')

    # --- HARD gate: another LIVE Claude session owns the worktree ----------
    # The deterministic session-lock is the *precise* collision signal (lsof
    # below is the blunt one). Mirrors worktree-pop.sh. merge-pr previously did
    # NOT consult this — only lsof — which both missed real session collisions
    # and over-blocked on a passive editor handle (forcing a ⌘Q). Now the lock
    # is the hard gate and lsof is soft for editor-only holders.
    SESSION_LOCKED=0
    SESSION_LOCK_INFO=""
    _mp_lock="$(cd "$(dirname "$0")" && pwd)/worktree-session-lock.sh"
    if [ -x "$_mp_lock" ] && [ -e "$WT_PATH/.git" ]; then
        _mp_gd="$(git -C "$WT_PATH" rev-parse --absolute-git-dir 2>/dev/null || true)"
        if [ -n "$_mp_gd" ] \
           && ! bash "$_mp_lock" check --gitdir "$_mp_gd" --quiet >/dev/null 2>&1; then
            SESSION_LOCKED=1
            SESSION_LOCK_INFO="$(bash "$_mp_lock" status --gitdir "$_mp_gd" --quiet 2>/dev/null \
                | sed -n 's/^SESSION_ID=/session=/p; s/^PID=/pid=/p' | tr '\n' ' ')"
        fi
    fi

    # --- BLUNT signal: lsof holders, classified editor vs non-editor -------
    IN_USE=0
    IN_USE_PROCS=""
    NONEDITOR_HOLDERS=0
    if command -v lsof >/dev/null 2>&1; then
        LSOF_OUT=$(lsof +D "$WT_PATH" -F pc 2>/dev/null || true)
        if [ -n "$LSOF_OUT" ]; then
            IN_USE_PROCS=$(printf '%s\n' "$LSOF_OUT" | awk '
                /^p/ { pid = substr($0, 2) }
                /^c/ { cmd = substr($0, 2)
                       if (pid != "" && !(pid in seen)) { print pid "|" cmd; seen[pid] = 1 } }
            ')
            [ -n "$IN_USE_PROCS" ] && IN_USE=$(printf '%s\n' "$IN_USE_PROCS" | wc -l | tr -d ' ')
            # A holder is "editor-owned" if its command OR any ancestor command
            # matches an editor (VS Code/JetBrains/Jedi/Pylance). Walking the
            # ancestry catches a Jedi LSP that shows as 'Python' via its Code
            # Helper parent, WITHOUT misclassifying a standalone python/shell job
            # parked in the worktree (that has no editor ancestor → non-editor →
            # still hard-blocks; --allow-editor will NOT bypass it).
            _editor_re='Code|Electron|Cursor|pycharm|jetbrains|jedi|pylance'
            while IFS='|' read -r _hpid _hcmd; do
                [ -n "$_hpid" ] || continue
                _owned=0
                _q="$_hpid"
                for _ in 1 2 3 4 5 6 7 8; do
                    _qc="$(ps -o comm= -p "$_q" 2>/dev/null || true)"
                    if printf '%s' "$_qc" | grep -qiE "$_editor_re"; then _owned=1; break; fi
                    _q="$(ps -o ppid= -p "$_q" 2>/dev/null | tr -d ' ' || true)"
                    { [ -z "$_q" ] || [ "$_q" = "0" ] || [ "$_q" = "1" ]; } && break
                done
                [ "$_owned" -eq 0 ] && NONEDITOR_HOLDERS=$((NONEDITOR_HOLDERS + 1))
            done <<EOF2
$IN_USE_PROCS
EOF2
        fi
    fi

    # --- decision ----------------------------------------------------------
    # HARD (never bypassable here): uncommitted git work, a live session-lock
    # holder, or any non-editor lsof holder (a shell/job — reap or finish it).
    # SOFT (bypassable with --allow-editor on a clean tree): editor-only holders
    # — extends to VS Code the same trust Claude Desktop gets implicitly, but
    # explicitly and gated, so no ⌘Q is needed to rebase.
    REFUSE_REASON=""
    [ "$DIRTY_COUNT" -gt 0 ]       && REFUSE_REASON="dirty"
    [ "$SESSION_LOCKED" -eq 1 ]    && REFUSE_REASON="${REFUSE_REASON:+$REFUSE_REASON+}session_lock"
    [ "$NONEDITOR_HOLDERS" -gt 0 ] && REFUSE_REASON="${REFUSE_REASON:+$REFUSE_REASON+}non_editor_holder"
    if [ -z "$REFUSE_REASON" ] && [ "$IN_USE" -gt 0 ]; then
        # editor-only holders, clean tree, no live session → the loosenable case
        if [ "$ALLOW_EDITOR" -eq 1 ]; then
            echo "WARN: proceeding past editor-only holder(s) on a clean tree (--allow-editor). The rebase WILL rewrite these files — make sure that editor has no unsaved buffers." >&2
        else
            REFUSE_REASON="editor_only"
        fi
    fi

    # --no-pop contract: "hands off the worktree." Under --no-pop the wrapper
    # neither pops nor rebases in-tree (see the REBASE_NEEDED override after
    # classify) — it merges as-is like `gh pr merge --squash`. The dirty /
    # session-lock / in-use gate exists ONLY to protect the in-tree rebase and
    # the pop; with both gone it is a pure false positive. Clearing it here is
    # what lets a LIVE working session land its own checkpoint without closing.
    # This is strictly safer than --allow-editor (which bypasses the gate while
    # STILL rebasing, hence rightly refuses a live session_lock): here there is
    # nothing left to clobber.
    if [ -n "$REFUSE_REASON" ] && [ "$NO_POP" = "1" ]; then
        echo "INFO: --no-pop: not enforcing worktree gate ($REFUSE_REASON) — the merge leaves the worktree untouched (no rebase, no pop)" >&2
        REFUSE_REASON=""
    fi

    if [ -n "$REFUSE_REASON" ]; then
        cat <<EOF
REFUSE=dirty_or_in_use
PR=$PR_NUMBER
BRANCH=$BRANCH
WT_PATH=$WT_PATH
DIRTY_COUNT=$DIRTY_COUNT
IN_USE=$IN_USE
SESSION_LOCKED=$SESSION_LOCKED
NONEDITOR_HOLDERS=$NONEDITOR_HOLDERS
REFUSE_REASON=$REFUSE_REASON
EOF
        [ -n "$SESSION_LOCK_INFO" ] && echo "SESSION_LOCK_INFO=$SESSION_LOCK_INFO"
        if [ -n "$IN_USE_PROCS" ]; then
            echo "IN_USE_PROCS_BEGIN"
            printf '%s\n' "$IN_USE_PROCS" | while IFS='|' read -r _pid _cmd; do
                echo "  PID ${_pid}: ${_cmd}"
            done
            echo "IN_USE_PROCS_END"
        fi
        case "$REFUSE_REASON" in *session_lock*)
            echo "HINT: a LIVE Claude session owns this worktree ($SESSION_LOCK_INFO). Close THAT session first — do NOT bypass (it's an active writer).";; esac
        case "$REFUSE_REASON" in *non_editor_holder*)
            echo "HINT: a non-editor process (shell/job) holds the worktree; --allow-editor will NOT bypass it. Stop it (e.g. /worktree-close --reap-shells from the secondary) or let it finish.";; esac
        case "$REFUSE_REASON" in *editor_only*)
            echo "HINT: the only holders are editors on a clean tree. No need to ⌘Q — re-run with --allow-editor to rebase in place (asserts that editor has no unsaved buffers).";; esac
        echo "RECIPE: /worktree-status $WT_BASENAME    # full diagnostic"
        exit 14
    fi

    # --- sync + classify mergeStateStatus ------------------------------
    echo "INFO: fetching origin $DEFAULT_BRANCH" >&2
    git -C "$PRIMARY" fetch origin "$DEFAULT_BRANCH" >&2 || {
        echo "ERROR: git fetch failed" >&2
        exit 1
    }

    # Refresh merge state after fetch.
    PR_JSON_FRESH=$(gh -R "$REMOTE_SLUG" pr view "$PR_NUMBER" \
                    --json number,state,headRefName,mergeStateStatus,url 2>/dev/null || true)
    MERGE_STATE=$(printf '%s' "$PR_JSON_FRESH" | grep -oE '"mergeStateStatus":"[A-Z_]+"' \
                  | head -1 | sed -E 's/.*"([A-Z_]+)"$/\1/')

    case "$MERGE_STATE" in
        CLEAN|HAS_HOOKS)
            echo "INFO: MERGE_STATE=$MERGE_STATE; skipping rebase" >&2
            REBASE_NEEDED=0
            ;;
        BEHIND|UNSTABLE)
            REBASE_NEEDED=1
            ;;
        DIRTY)
            cat <<EOF
HANDOFF=pr_not_mergeable
PR=$PR_NUMBER
BRANCH=$BRANCH
MERGE_STATE=$MERGE_STATE
PR_URL=$PR_URL
DETAIL=GitHub reports unresolvable merge conflicts beyond what auto-resolve can handle
RECIPE:
  cd $WT_PATH
  git fetch origin $DEFAULT_BRANCH
  git rebase origin/$DEFAULT_BRANCH    # resolve manually
  git push --force-with-lease origin $BRANCH
  /worktree-merge-pr $PR_NUMBER        # retry from sync step
EOF
            exit 30
            ;;
        BLOCKED)
            # BLOCKED has two distinct causes that warrant different handling:
            #   (a) the required hpc-ci check is MISSING (never posted — e.g. the
            #       branch was pushed without the auto-fire firing). The fix is to
            #       run it; so DO that here rather than just printing the recipe
            #       (the 2026-06-24 #176 friction: operator had to fire it by hand).
            #   (b) hpc-ci is present but PENDING or FAILING → genuine wait/handoff.
            _bl_ci=$(_bounded 30 gh -R "$REMOTE_SLUG" api \
                "repos/$REMOTE_SLUG/commits/$(git -C "$WT_PATH" rev-parse HEAD)/status" \
                --jq '([.statuses[] | select(.context=="hpc-ci")][0].state) // ""' \
                2>/dev/null || true)
            if [ -z "$_bl_ci" ] && [ -x "$PRIMARY/hpc/ci_pr.sh" ]; then
                echo "INFO: BLOCKED with NO hpc-ci status (check missing); firing hpc/ci_pr.sh $BRANCH (detached)" >&2
                # DETACH (nohup + logfile + disown) — see the grace-check note in
                # the real-code poll path: an attached ci_pr.sh leaves a persistent
                # SSH ControlMaster holding this process's pipes (#175/#178 hang).
                _mp_cipr_log="${PRIMARY}/logs/ci_pr_submit_$(date -u +%Y%m%dT%H%M%SZ)_$(printf '%s' "$BRANCH" | tr '/' '_').log"
                mkdir -p "${PRIMARY}/logs" 2>/dev/null || true
                hpc_code_push_deprecation_warn ci_pr.sh worktree-merge-pr.sh
                nohup bash "$PRIMARY/hpc/ci_pr.sh" "$BRANCH" > "$_mp_cipr_log" 2>&1 &
                disown 2>/dev/null || true
                cat <<EOF
HANDOFF=ci_needs_real_rerun
PR=$PR_NUMBER
BRANCH=$BRANCH
MERGE_STATE=$MERGE_STATE
PR_URL=$PR_URL
DETAIL=hpc-ci was MISSING on the PR head; fired hpc/ci_pr.sh just now. Re-invoke once it goes green.
RECIPE:
  /worktree-merge-pr $PR_NUMBER         # re-invoke when hpc-ci is green (idempotent)
EOF
                exit 22
            fi
            cat <<EOF
HANDOFF=ci_needs_real_rerun
PR=$PR_NUMBER
BRANCH=$BRANCH
MERGE_STATE=$MERGE_STATE
PR_URL=$PR_URL
HPC_CI_STATE=${_bl_ci:-missing}
DETAIL=mergeStateStatus=BLOCKED — hpc-ci is '${_bl_ci:-missing}' (pending → wait; failure → inspect)
RECIPE:
  open $PR_URL/checks                   # inspect the hpc-ci run
  /worktree-merge-pr $PR_NUMBER         # retry once green (idempotent)
EOF
            exit 22
            ;;
        ""|UNKNOWN)
            echo "WARN: MERGE_STATE=$MERGE_STATE — attempting rebase anyway" >&2
            REBASE_NEEDED=1
            ;;
        *)
            echo "WARN: unrecognized MERGE_STATE=$MERGE_STATE — attempting rebase" >&2
            REBASE_NEEDED=1
            ;;
    esac

    # --no-pop never touches the worktree: skip the in-tree rebase entirely and
    # merge as-is. GitHub performs the squash-merge (3-way) server-side and the
    # required hpc-ci already gates the PR head, so this matches
    # `gh pr merge --squash` semantics while keeping the live worktree (plus the
    # primary pull + fanout the wrapper still does). A branch that GitHub reports
    # un-mergeable (DIRTY / BLOCKED) has already been handed off above.
    if [ "$NO_POP" = "1" ] && [ "${REBASE_NEEDED:-0}" = "1" ]; then
        echo "INFO: --no-pop: skipping in-tree rebase (MERGE_STATE=$MERGE_STATE); merging as-is (gh-pr-merge equivalent)" >&2
        REBASE_NEEDED=0
    fi

    # --- rebase (with CHANGELOG auto-resolve) --------------------------
    CHANGELOG_ONLY=0

    if [ "$REBASE_NEEDED" = "1" ]; then
        write_state "rebasing"
        echo "INFO: rebasing $BRANCH onto origin/$DEFAULT_BRANCH" >&2
        if git -C "$WT_PATH" rebase "origin/$DEFAULT_BRANCH" >&2; then
            echo "INFO: rebase completed without conflict" >&2
        else
            # Conflict path. Identify conflicting files.
            CONFLICTING=$(git -C "$WT_PATH" diff --name-only --diff-filter=U 2>/dev/null || true)
            if [ -z "$CONFLICTING" ]; then
                # Rebase failed for a reason other than file conflicts.
                git -C "$WT_PATH" rebase --abort >&2 2>/dev/null || true
                cat <<EOF
HANDOFF=rebase_conflict_unsupported
PR=$PR_NUMBER
BRANCH=$BRANCH
WT_PATH=$WT_PATH
DETAIL=git rebase failed but reported no conflicting files; rebase aborted
RECIPE:
  cd $WT_PATH
  git rebase origin/$DEFAULT_BRANCH    # investigate manually
  /worktree-merge-pr $PR_NUMBER
EOF
                exit 20
            fi

            # Only auto-resolve when CHANGELOG.md is the SOLE conflicting file.
            CONFLICT_COUNT=$(printf '%s\n' "$CONFLICTING" | wc -l | tr -d ' ')
            if [ "$CONFLICT_COUNT" -eq 1 ] && [ "$CONFLICTING" = "CHANGELOG.md" ]; then
                echo "INFO: CHANGELOG-only conflict; invoking auto-resolver" >&2
                if python3 "$HOME/.claude/bin/worktree-merge-pr-changelog.py" \
                   "$WT_PATH/CHANGELOG.md" --verbose; then
                    git -C "$WT_PATH" add CHANGELOG.md >&2
                    if git -C "$WT_PATH" -c core.editor=true rebase --continue >&2; then
                        echo "INFO: CHANGELOG auto-resolve succeeded; rebase --continue OK" >&2
                        # NOTE: do NOT classify CHANGELOG_ONLY here. A CHANGELOG-only
                        # *conflict* does not imply a CHANGELOG-only *rebase*: the
                        # rebase still replays main's commits, so the integrated tree
                        # may carry main's code changes that were never CI'd. The
                        # unified gate below (diff vs the CI-green remote tip) is the
                        # sole authority on whether the fast-path is valid.
                    else
                        git -C "$WT_PATH" rebase --abort >&2 2>/dev/null || true
                        cat <<EOF
HANDOFF=rebase_conflict_unsupported
PR=$PR_NUMBER
BRANCH=$BRANCH
WT_PATH=$WT_PATH
DETAIL=CHANGELOG auto-resolve succeeded but git rebase --continue failed (further conflicts after auto-resolve?); rebase aborted
RECIPE:
  cd $WT_PATH
  git rebase origin/$DEFAULT_BRANCH
  # resolve, then:
  git rebase --continue
  /worktree-merge-pr $PR_NUMBER
EOF
                        exit 20
                    fi
                else
                    git -C "$WT_PATH" rebase --abort >&2 2>/dev/null || true
                    cat <<EOF
HANDOFF=rebase_conflict_unsupported
PR=$PR_NUMBER
BRANCH=$BRANCH
WT_PATH=$WT_PATH
CONFLICTING_FILES_BEGIN
CHANGELOG.md
CONFLICTING_FILES_END
DETAIL=CHANGELOG.md conflict shape not recognized by auto-resolver (see helper stderr for parse error); rebase aborted
RECIPE:
  cd $WT_PATH
  git rebase origin/$DEFAULT_BRANCH    # resolve CHANGELOG manually, then:
  git rebase --continue
  /worktree-merge-pr $PR_NUMBER
EOF
                    exit 20
                fi
            else
                git -C "$WT_PATH" rebase --abort >&2 2>/dev/null || true
                cat <<EOF
HANDOFF=rebase_conflict_unsupported
PR=$PR_NUMBER
BRANCH=$BRANCH
WT_PATH=$WT_PATH
CONFLICTING_FILES_BEGIN
$CONFLICTING
CONFLICTING_FILES_END
DETAIL=non-CHANGELOG file conflicts ($CONFLICT_COUNT file(s)); auto-resolve not attempted; rebase aborted
RECIPE:
  cd $WT_PATH
  git rebase origin/$DEFAULT_BRANCH    # resolve conflicts manually, then:
  git rebase --continue
  /worktree-merge-pr $PR_NUMBER
EOF
                exit 20
            fi
        fi
    fi

    # --- decide CHANGELOG-only vs real-code rebase --------------------
    POST_REBASE_SHA=$(git -C "$WT_PATH" rev-parse HEAD)

    # The fast-path (SKIP_HPC_CI push + fresh SUCCESS) is valid ONLY when the
    # new tree is byte-identical, modulo CHANGELOG.md, to a SHA that ALREADY
    # passed hpc-ci. The authoritative reference is the PRE-PUSH REMOTE tip
    # (origin/$BRANCH) — the last SHA we pushed, which carries the real CI.
    #
    # The previous heuristic compared the LOCAL pre-rebase SHA vs post-rebase
    # SHA. That is wrong two ways and caused the 2026-06-22 PR #172 Stage-3
    # evasion: (1) a no-op rebase (branch already on main, e.g. after a manual
    # pre-rebase) leaves PRE==POST → empty diff → false "CHANGELOG-only";
    # (2) even a real rebase replays main's commits, so "pre vs post" omits
    # main's newly-integrated code, which was never CI'd as this tree.
    #
    # Gate instead on: diff(CI-green remote tip, new SHA) excluding CHANGELOG.md
    # is empty AND that remote tip's hpc-ci is success. Anything else (no remote
    # branch yet, remote not green, or any non-CHANGELOG delta) falls through to
    # the real-code path which pushes + polls a fresh hpc-ci. Fail safe = run CI.
    if [ "$REBASE_NEEDED" = "1" ]; then
        REMOTE_TIP=$(git -C "$WT_PATH" ls-remote origin "$BRANCH" 2>/dev/null \
                     | awk '{print $1}')
        if [ -n "$REMOTE_TIP" ] \
           && git -C "$WT_PATH" cat-file -e "${REMOTE_TIP}^{commit}" 2>/dev/null; then
            NON_CHANGELOG_DIFF=$(git -C "$WT_PATH" diff --name-only \
                "$REMOTE_TIP" "$POST_REBASE_SHA" -- . ':!CHANGELOG.md' 2>/dev/null || true)
            if [ -z "$NON_CHANGELOG_DIFF" ]; then
                REMOTE_TIP_CI=$(_bounded 30 gh -R "$REMOTE_SLUG" api \
                    "repos/$REMOTE_SLUG/commits/$REMOTE_TIP/status" \
                    --jq .state 2>/dev/null || echo unknown)
                if [ "$REMOTE_TIP_CI" = "success" ]; then
                    CHANGELOG_ONLY=1
                    echo "INFO: net delta vs CI-green origin/$BRANCH (${REMOTE_TIP:0:8}) is CHANGELOG-only → fast-path" >&2
                else
                    echo "INFO: delta is CHANGELOG-only but origin/$BRANCH hpc-ci=$REMOTE_TIP_CI (not success) → real CI poll" >&2
                fi
            else
                echo "INFO: net delta vs origin/$BRANCH includes non-CHANGELOG files → real CI poll" >&2
            fi
        else
            echo "INFO: no CI-green remote tip for $BRANCH to compare against → real CI poll" >&2
        fi
    fi

    # --- §3.8 second fast-path lane: docs-only vs the MERGE TARGET ---------
    # The remote-tip lane above misses a docs-only PR that REBASED: diffing the
    # rebased SHA against the (pre-rebase) origin/$BRANCH tip pulls in main's
    # newly-integrated code, so a pure-docs PR is misclassified as real-code and
    # pays a full Stage-3 it does not need (the 2026-06-24 PR #175 cost). When
    # the net delta vs the merge target origin/$DEFAULT_BRANCH is docs-only, the
    # PR contributes no code to CI: origin/$DEFAULT_BRANCH is green by branch
    # protection (every commit reached it through a green hpc-ci PR) and the
    # strict doc allowlist cannot misclassify code as docs, so skipping CI is
    # safe (the risky direction is gated tight). Only consulted when the remote-
    # tip lane did NOT already fast-path.
    if [ "$REBASE_NEEDED" = "1" ] && [ "${CHANGELOG_ONLY:-0}" != "1" ]; then
        if git -C "$WT_PATH" rev-parse --verify --quiet \
               "origin/$DEFAULT_BRANCH^{commit}" >/dev/null 2>&1 \
           && _docs_only_vs_ref "origin/$DEFAULT_BRANCH" "$POST_REBASE_SHA"; then
            CHANGELOG_ONLY=1
            echo "INFO: net delta vs merge target origin/$DEFAULT_BRANCH is docs-only → fast-path (§3.8)" >&2
        else
            echo "INFO: net delta vs merge target origin/$DEFAULT_BRANCH is not docs-only → real CI poll" >&2
        fi
    fi

    # --- push + CI decision -------------------------------------------
    if [ "$REBASE_NEEDED" = "1" ]; then
        if [ "$CHANGELOG_ONLY" = "1" ]; then
            write_state "pushing_changelog_only"
            echo "INFO: CHANGELOG-only rebase; SKIP_HPC_CI=1 push + fresh SUCCESS" >&2
            SKIP_HPC_CI=1 git -C "$WT_PATH" push --force-with-lease origin "$BRANCH" >&2 || {
                cat <<EOF
HANDOFF=merge_failed_retry_exhausted
PR=$PR_NUMBER
BRANCH=$BRANCH
DETAIL=git push --force-with-lease failed (remote tip moved? hook rejected?)
RECIPE:
  cd $WT_PATH
  git fetch origin $BRANCH
  git push --force-with-lease origin $BRANCH    # diagnose
  /worktree-merge-pr $PR_NUMBER
EOF
                exit 40
            }
            NEW_SHA=$(git -C "$WT_PATH" rev-parse HEAD)
            if [ -x "$PRIMARY/hpc/post_pr_status.py" ] \
               || [ -f "$PRIMARY/hpc/post_pr_status.py" ]; then
                # Prefer the project's analytic_signal_sst conda env when present.
                POST_CMD=(python3 "$PRIMARY/hpc/post_pr_status.py")
                if command -v conda >/dev/null 2>&1 \
                   && conda env list 2>/dev/null \
                      | awk '{print $1}' | grep -qx "analytic_signal_sst"; then
                    POST_CMD=(conda run -n analytic_signal_sst python "$PRIMARY/hpc/post_pr_status.py")
                fi
                # --repo is REQUIRED by the hardened post_pr_status.py (it refuses
                # to guess the repo after the 2026-06-08 wrong-repo incident).
                # REMOTE_SLUG is resolved from origin's URL above.
                "${POST_CMD[@]}" \
                    --sha "$NEW_SHA" \
                    --repo "$REMOTE_SLUG" \
                    --state success \
                    --context hpc-ci \
                    --description "CHANGELOG-only rebase auto-resolved via /worktree-merge-pr" >&2 \
                    || echo "WARN: post_pr_status.py failed; continuing" >&2
            else
                echo "WARN: hpc/post_pr_status.py not found; skipping fresh-SUCCESS post" >&2
            fi
        else
            write_state "pushing_real_code"
            echo "INFO: real-code rebase; push (auto-fires hpc-ci) + poll" >&2
            git -C "$WT_PATH" push --force-with-lease origin "$BRANCH" >&2 || {
                cat <<EOF
HANDOFF=merge_failed_retry_exhausted
PR=$PR_NUMBER
BRANCH=$BRANCH
DETAIL=git push --force-with-lease failed
RECIPE:
  cd $WT_PATH
  git push --force-with-lease origin $BRANCH    # diagnose
  /worktree-merge-pr $PR_NUMBER
EOF
                exit 40
            }
            NEW_SHA=$(git -C "$WT_PATH" rev-parse HEAD)

            # --- guarantee hpc-ci actually fired -------------------------------
            # The pre-push hook's auto-fire can silently SKIP (SHA-dedup, or the
            # "worktree branch pushed from the primary" trap): the push succeeds
            # but NO hpc-ci status is ever posted, leaving the SHA with zero
            # statuses. The poll below treats "" (no status) like "pending" and
            # would then burn the entire ${TIMEOUT_MIN}m on a status that never
            # arrives. Close that gap: give the auto-fire a short grace window to
            # post a pending status; if none appears, fire hpc/ci_pr.sh ourselves
            # so CI is guaranteed to run. (Fixes the 2026-06-24 #176 hang where a
            # never-CI'd SHA polled to timeout.)
            _ci_grace_deadline=$(( $(date +%s) + 120 ))
            _ci_posted=0
            while [ "$(date +%s)" -lt "$_ci_grace_deadline" ]; do
                _gs=$(_bounded 30 gh -R "$REMOTE_SLUG" api \
                    "repos/$REMOTE_SLUG/commits/$NEW_SHA/status" \
                    --jq '([.statuses[] | select(.context=="hpc-ci")][0].state) // ""' \
                    2>/dev/null || true)
                [ -n "$_gs" ] && { _ci_posted=1; break; }
                sleep 15
            done
            if [ "$_ci_posted" -eq 0 ]; then
                echo "WARN: no hpc-ci status on $NEW_SHA 120s after push (auto-fire skipped?); firing hpc/ci_pr.sh explicitly" >&2
                if [ -x "$PRIMARY/hpc/ci_pr.sh" ]; then
                    # DETACH (nohup + logfile + disown), exactly like
                    # hooks/pre-push fires ci_pr.sh. ci_pr.sh spawns a persistent
                    # SSH ControlMaster (ControlPersist=yes in ~/.ssh/config) that
                    # OUTLIVES the call; running it ATTACHED (the prior
                    # `( … ) >&2 2>&1`) leaves that master holding THIS process's
                    # stderr pipe, so the subsequent `$(gh api …)` poll hangs and
                    # the (background) task never signals completion — the
                    # 2026-06-24 #175/#178 stuck-poll regression. Fire-and-forget;
                    # the poll below waits for the pending status it posts.
                    _mp_cipr_log="${PRIMARY}/logs/ci_pr_submit_$(date -u +%Y%m%dT%H%M%SZ)_$(printf '%s' "$BRANCH" | tr '/' '_').log"
                    mkdir -p "${PRIMARY}/logs" 2>/dev/null || true
                    hpc_code_push_deprecation_warn ci_pr.sh worktree-merge-pr.sh
                    nohup bash "$PRIMARY/hpc/ci_pr.sh" "$BRANCH" > "$_mp_cipr_log" 2>&1 &
                    disown 2>/dev/null || true
                    echo "INFO: fired hpc/ci_pr.sh (detached) → ${_mp_cipr_log##*/}" >&2
                else
                    echo "WARN: hpc/ci_pr.sh not found; cannot guarantee CI — poll may time out" >&2
                fi
            fi

            # Poll hpc-ci. Block in foreground; the design recommendation
            # was background, but operator can ^C and re-invoke (idempotent
            # via state file). Foreground keeps the operator's terminal
            # honest about progress.
            echo "INFO: polling hpc-ci for SHA $NEW_SHA (timeout ${TIMEOUT_MIN}m)" >&2
            POLL_DEADLINE=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
            CI_VERDICT=""
            while [ "$(date +%s)" -lt "$POLL_DEADLINE" ]; do
                # Pluck the hpc-ci context's state robustly via gh's bundled jq.
                # BUGFIX: the previous `tr|grep -A1|grep|sed` parse exited
                # non-zero on a no-match (key order / -A1 window), and under
                # `set -euo pipefail` that non-zero command substitution tripped
                # `set -e` and killed the whole poll on the FIRST pending
                # iteration — before the `pending|""` case could keep polling.
                # jq is order-independent; `// ""` yields empty when hpc-ci is
                # not yet posted; `|| true` keeps a transient gh/network error
                # from tripping set -e (the loop just retries next tick).
                CI_STATE=$(_bounded 30 gh -R "$REMOTE_SLUG" api \
                    "repos/$REMOTE_SLUG/commits/$NEW_SHA/status" \
                    --jq '([.statuses[] | select(.context=="hpc-ci")][0].state) // ""' \
                    2>/dev/null || true)
                case "$CI_STATE" in
                    success)
                        CI_VERDICT="success"; break ;;
                    failure|error)
                        CI_VERDICT="failure"; break ;;
                    pending|"")
                        sleep 60 ;;
                    *)
                        echo "WARN: unknown hpc-ci state '$CI_STATE'" >&2
                        sleep 60 ;;
                esac
            done
            if [ "$CI_VERDICT" = "failure" ]; then
                cat <<EOF
HANDOFF=ci_red_after_rebase
PR=$PR_NUMBER
BRANCH=$BRANCH
SHA=$NEW_SHA
PR_URL=$PR_URL
DETAIL=hpc-ci returned $CI_STATE on rebased SHA
RECIPE:
  open $PR_URL/checks       # inspect failing run
  # fix, push, then:
  /worktree-merge-pr $PR_NUMBER
EOF
                exit 21
            elif [ "$CI_VERDICT" != "success" ]; then
                cat <<EOF
HANDOFF=ci_needs_real_rerun
PR=$PR_NUMBER
BRANCH=$BRANCH
SHA=$NEW_SHA
PR_URL=$PR_URL
TIMEOUT_MIN=$TIMEOUT_MIN
DETAIL=hpc-ci still PENDING after ${TIMEOUT_MIN}m; state preserved at $STATE_FILE
RECIPE:
  # wait for CI then re-invoke (this command is idempotent):
  /worktree-merge-pr $PR_NUMBER
EOF
                exit 22
            fi
        fi
    fi

    # --- merge (with one BEHIND-race retry) ----------------------------
    write_state "merging"
    echo "INFO: marking PR ready (idempotent) + squash-merging" >&2
    gh -R "$REMOTE_SLUG" pr ready "$PR_NUMBER" >&2 2>/dev/null || true
    MERGE_OK=0
    for attempt in 1 2; do
        if gh -R "$REMOTE_SLUG" pr merge "$PR_NUMBER" --squash --delete-branch >&2; then
            MERGE_OK=1
            break
        fi
        if [ "$attempt" -eq 1 ]; then
            echo "WARN: gh pr merge failed (attempt 1); checking for BEHIND race" >&2
            git -C "$PRIMARY" fetch origin "$DEFAULT_BRANCH" >&2 || true
            if git -C "$WT_PATH" rebase "origin/$DEFAULT_BRANCH" >&2; then
                git -C "$WT_PATH" push --force-with-lease origin "$BRANCH" >&2 || true
            else
                git -C "$WT_PATH" rebase --abort >&2 2>/dev/null || true
                break
            fi
        fi
    done
    if [ "$MERGE_OK" != "1" ]; then
        cat <<EOF
HANDOFF=merge_failed_retry_exhausted
PR=$PR_NUMBER
BRANCH=$BRANCH
PR_URL=$PR_URL
DETAIL=gh pr merge failed twice; second attempt followed a fresh rebase
RECIPE:
  open $PR_URL                          # diagnose (mergeability? required checks?)
  # fix, then:
  /worktree-merge-pr $PR_NUMBER
EOF
        exit 40
    fi
fi  # end PHASE != resume_after_merge

# --- post-merge: pull + fanout + pop -----------------------------------
write_state "post_merge_pull"
echo "INFO: git pull origin $DEFAULT_BRANCH" >&2
git -C "$PRIMARY" pull origin "$DEFAULT_BRANCH" >&2 || {
    cat <<EOF
HANDOFF=post_merge_pop_failed
PR=$PR_NUMBER
BRANCH=$BRANCH
DETAIL=git pull on primary failed (merge already landed on origin); inspect manually
RECIPE:
  cd $PRIMARY
  git pull origin $DEFAULT_BRANCH
  bash hpc/fanout_main.sh --now
  /worktree-pop $WT_BASENAME
EOF
    exit 50
}

# Fanout guard (WS2 of the HPC hardening sweep) — this is the THIRD fanout trigger, and it was
# UN-GATED. `fanout_main.sh --now` pushes to the HPC bares, whose post-receive `git reset --hard`s
# the shared checkout an in-flight, non-snapshot-pinned SLURM array reads LIVE (analytic_signal_sst
# array 7134277). worktree-land.sh already consults hpc/fanout_guard.sh; mirror it here so all
# three triggers gate uniformly. Contract: guard exit 0 = safe, non-zero = a campaign is live →
# DEFER the fanout (the GitHub merge already landed and is UNAFFECTED; only the HPC push waits).
FANOUT_GUARD_STATE=not_applicable
FANOUT_GATE=open
if [ "$FORCE_FANOUT" = "1" ]; then
    FANOUT_GUARD_STATE=forced
elif [ -x "$PRIMARY/hpc/fanout_guard.sh" ]; then
    hpc_code_push_deprecation_warn fanout_guard.sh worktree-merge-pr.sh
    if _bounded 60 bash "$PRIMARY/hpc/fanout_guard.sh" >&2; then
        FANOUT_GUARD_STATE=ran_clear
    else
        FANOUT_GATE=blocked
        FANOUT_GUARD_STATE=ran_blocked
    fi
fi

FANOUT_RESULT="skipped"
if [ "$FANOUT_GATE" = "blocked" ]; then
    FANOUT_RESULT="deferred_arrays_live"
    write_state "post_merge_fanout_deferred"
    echo "INFO: fanout DEFERRED — hpc/fanout_guard.sh reports a live SLURM campaign." >&2
    echo "  The GitHub merge LANDED; only the HPC push is held (a fanout would 'git reset --hard'" >&2
    echo "  the shared checkout under an in-flight array). Re-run once it drains:" >&2
    echo "    cd $PRIMARY && bash hpc/fanout_main.sh --now      # or --force-fanout to override" >&2
elif [ -x "$PRIMARY/hpc/fanout_main.sh" ]; then
    write_state "post_merge_fanout"
    echo "INFO: bash hpc/fanout_main.sh --now (fanout_guard: $FANOUT_GUARD_STATE)" >&2
    hpc_code_push_deprecation_warn fanout_main.sh worktree-merge-pr.sh
    if bash "$PRIMARY/hpc/fanout_main.sh" --now >&2; then
        FANOUT_RESULT="success"
    else
        FANOUT_RESULT="warned"
        echo "WARN: fanout_main.sh --now failed; launchd retry will catch up; continuing" >&2
    fi
elif [ -f "$PRIMARY/hpc/fanout_main.sh" ]; then
    FANOUT_RESULT="skipped_not_executable"
    echo "WARN: hpc/fanout_main.sh exists but is not executable; skipping" >&2
fi

POP_RESULT="skipped"
if [ "$NO_POP" = "1" ]; then
    # --no-pop / --keep-worktree: the PR is squash-landed and main is fanned
    # out, but the operator wants the secondary worktree to persist (e.g. to
    # keep iterating on follow-up work from the same checkout). Skip the pop
    # delegation entirely and report the kept verdict.
    POP_RESULT="skipped_keep_requested"
    echo "INFO: --no-pop requested; leaving secondary worktree '$WT_BASENAME' in place" >&2
elif [ -n "$WT_BASENAME" ] && [ -d "${WT_PATH:-/nonexistent}" ]; then
    write_state "post_merge_pop"
    echo "INFO: /worktree-pop $WT_BASENAME (via worktree-pop.sh)" >&2
    if bash "$HOME/.claude/bin/worktree-pop.sh" "$WT_BASENAME" >&2; then
        POP_RESULT="success"
    else
        POP_RESULT="failed"
        cat <<EOF
HANDOFF=post_merge_pop_failed
PR=$PR_NUMBER
BRANCH=$BRANCH
WT_BASENAME=$WT_BASENAME
DETAIL=worktree-pop.sh returned non-zero; PR is merged + fanout=$FANOUT_RESULT, but the secondary remains
RECIPE:
  /worktree-status $WT_BASENAME        # diagnose
  /worktree-pop $WT_BASENAME           # retry
EOF
        exit 50
    fi
elif [ -z "$WT_BASENAME" ]; then
    POP_RESULT="skipped_no_worktree"
elif [ ! -d "${WT_PATH:-/nonexistent}" ]; then
    POP_RESULT="skipped_worktree_gone"
fi

write_state "done"
rm -f "$STATE_FILE"

cat <<EOF
RESULT=success
PR=$PR_NUMBER
BRANCH=$BRANCH
PR_URL=$PR_URL
PHASE_AT_ENTRY=$PHASE
WT_BASENAME=${WT_BASENAME:-}
WT_PATH=${WT_PATH:-}
PRIMARY=$PRIMARY
DEFAULT_BRANCH=$DEFAULT_BRANCH
FANOUT_RESULT=$FANOUT_RESULT
POP_RESULT=$POP_RESULT
EOF
exit 0
