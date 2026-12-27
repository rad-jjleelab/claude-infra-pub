#!/usr/bin/env bash
# worktree-push.sh — single-shot implementation of /worktree-push.
# Usage: worktree-push.sh [--env <name>] [branch] [base]
# Default base: origin/<default> after a fetch; offline, the local default branch (never HEAD).
#
# Emits KEY=VALUE lines on stdout so the caller can parse and format the
# user-facing report without issuing additional git commands. Errors go
# to stderr; exit codes signal failure class.
#
# Flags:
#   --env <name>     Explicit conda env name to seed the env-isolation
#                    block. Highest priority in the detection chain.
#                    Equivalent: --env=<name>.
#
# Exit codes:
#   0  success
#   1  not inside a git work tree
#   2  computed worktree path already exists
#   3  branch already exists
#   4  base ref does not resolve to a commit
#   5  git worktree add failed
#   6  target worktree exists AND a live Claude session holds it
#   7  invoked from inside a secondary (linked) worktree
#   8  the primary clone is off its default branch (Pattern A′); override with
#      --allow-primary-off-default

set -euo pipefail

LOCK_SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-session-lock.sh"
PB_GUARD="$(cd "$(dirname "$0")" && pwd)/../hpc-toolkit/bin/primary_branch_guard.sh"

# Arg parsing: allow --env <name> / --env=<name> anywhere among positionals.
ENV_OVERRIDE=""
ALLOW_OFF_DEFAULT=0
POSITIONAL=()
while [ $# -gt 0 ]; do
    case "$1" in
        --allow-primary-off-default)
            ALLOW_OFF_DEFAULT=1
            shift
            ;;
        --env)
            ENV_OVERRIDE="${2:?--env requires a name}"
            shift 2
            ;;
        --env=*)
            ENV_OVERRIDE="${1#--env=}"
            shift
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do POSITIONAL+=("$1"); shift; done
            ;;
        --*)
            echo "ERROR: unknown flag: $1" >&2
            exit 2
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done
set -- "${POSITIONAL[@]:-}"

BRANCH_OVERRIDE="${1:-}"
BASE="${2:-}"

# Step 1: verify git state
PRIMARY=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "ERROR: not inside a git repository" >&2
    exit 1
}
[ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] || {
    echo "ERROR: not inside a work tree" >&2
    exit 1
}

# Refuse to run from inside a secondary (linked) worktree. /worktree-push must
# run from the primary clone; nesting worktrees is how the 2026-06-04
# two-sessions-in-one-tree race began (the "primary" session was itself
# operating inside a worktree). A linked worktree's absolute git dir lives
# under `…/.git/worktrees/<name>`; the primary clone's does not.
case "$(git rev-parse --absolute-git-dir 2>/dev/null)" in
    */worktrees/*)
        echo "ERROR: refusing to run from a secondary worktree: $(git rev-parse --show-toplevel 2>/dev/null)" >&2
        echo "       Run /worktree-push from the primary clone, not from inside another worktree." >&2
        exit 7
        ;;
esac

# Refuse while the primary is off its default branch (Pattern A′). A new seat's
# default base is HEAD, so it would silently inherit the stray branch, and every
# seat would run that branch's hooks and hpc/ helpers. vat2026, 2026-10-26.
if [ -f "$PB_GUARD" ] && [ "$ALLOW_OFF_DEFAULT" = 0 ]; then
    PB_STATUS=$(bash "$PB_GUARD" --status -C "$PRIMARY")
    if printf '%s\n' "$PB_STATUS" | grep -qx 'PRIMARY_ON_DEFAULT=0'; then
        PB_BRANCH=$(printf '%s\n' "$PB_STATUS" | sed -n 's/^PRIMARY_BRANCH=//p')
        PB_DEFAULT=$(printf '%s\n' "$PB_STATUS" | sed -n 's/^DEFAULT_BRANCH=//p')
        echo "ERROR: the primary clone is on '$PB_BRANCH', not '$PB_DEFAULT' (Pattern A′: the primary stays on the default branch)." >&2
        echo "       Move it first: git switch $PB_DEFAULT && git pull --ff-only origin $PB_DEFAULT" >&2
        echo "       then give '$PB_BRANCH' its own worktree: git worktree add ../$(basename "$PRIMARY")-$(printf '%s' "$PB_BRANCH" | tr '/' '-') $PB_BRANCH" >&2
        echo "       To proceed anyway (operator decision): --allow-primary-off-default" >&2
        exit 8
    fi
fi

# Step 2: compute names.
# - If the user supplied a branch name, derive a human-readable directory
#   suffix from it (e.g. `feature/A` → `idif2026-feature-A`). Any `/` in
#   the branch becomes `-` since `/` is illegal in a directory basename.
# - If no branch was supplied, fall back to the timestamped convention.
REPONAME=$(basename "$PRIMARY")
TS=$(date -u +%Y%m%dT%H%M%SZ)
PARENT=$(dirname "$PRIMARY")

if [ -n "$BRANCH_OVERRIDE" ]; then
    BRANCH="$BRANCH_OVERRIDE"
    SUFFIX=$(printf '%s' "$BRANCH_OVERRIDE" | tr '/' '-')
else
    BRANCH="wip/session-$TS"
    SUFFIX="session-$TS"
fi
WT_BASENAME="$REPONAME-$SUFFIX"
WT_PATH="$PARENT/$WT_BASENAME"

# Step 3: preflight
if [ -e "$WT_PATH" ]; then
    # Distinguish a LIVE-session-held worktree (the high-value signal) from a
    # merely-existing (stale/abandoned) one. `check` exits non-zero (3) when a
    # different live session owns the tree; this primary session is necessarily
    # a different session than whoever is working inside WT_PATH.
    existing_gd=""
    if [ -e "$WT_PATH/.git" ]; then
        existing_gd="$(git -C "$WT_PATH" rev-parse --absolute-git-dir 2>/dev/null || true)"
    fi
    if [ -n "$existing_gd" ] && [ -x "$LOCK_SCRIPT" ] \
       && ! bash "$LOCK_SCRIPT" check --gitdir "$existing_gd" --quiet >/dev/null 2>&1; then
        echo "ERROR: wt_path exists AND a live Claude session holds it: $WT_PATH" >&2
        echo "       A second session in that tree would race its git index." >&2
        echo "       Close that session (or finish + /worktree-pop) before reusing the branch." >&2
        exit 6
    fi
    echo "ERROR: wt_path already exists: $WT_PATH" >&2
    exit 2
fi
if git rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null 2>&1; then
    echo "ERROR: branch already exists: $BRANCH" >&2
    exit 3
fi
# Step 3b: resolve the base (SPEC_pattern_a_onboarding §4). Default: origin/<default> after
# a fetch, so a seat never inherits whatever the primary has checked out (vat2026,
# 2026-10-26). Offline or without origin: the local default branch, never HEAD. An explicit
# base other than the default is a STACKED seat.
DEFAULT_BR=""
if [ -f "$PB_GUARD" ]; then
    DEFAULT_BR=$(bash "$PB_GUARD" --status -C "$PRIMARY" | sed -n 's/^DEFAULT_BRANCH=//p')
fi
if [ -z "$DEFAULT_BR" ]; then
    for b in main master; do
        git rev-parse --verify --quiet "refs/heads/$b" >/dev/null 2>&1 && { DEFAULT_BR=$b; break; }
    done
fi
BASE_NOTE=""
STACKED=0
if [ -n "$BASE" ]; then
    BASE_SOURCE=explicit
    case "$BASE" in
        "$DEFAULT_BR"|"origin/$DEFAULT_BR"|"refs/heads/$DEFAULT_BR") ;;
        *) STACKED=1; BASE_NOTE="stacked on '$BASE', not on '$DEFAULT_BR'" ;;
    esac
elif [ -z "$DEFAULT_BR" ]; then
    BASE=HEAD; BASE_SOURCE=head_no_default
    BASE_NOTE="no default branch found; based on HEAD"
elif git remote get-url origin >/dev/null 2>&1; then
    if GIT_TERMINAL_PROMPT=0 git fetch --quiet origin "$DEFAULT_BR" >/dev/null 2>&1 \
       && git rev-parse --verify --quiet "refs/remotes/origin/$DEFAULT_BR" >/dev/null 2>&1; then
        BASE="origin/$DEFAULT_BR"; BASE_SOURCE=origin_default
    else
        BASE="$DEFAULT_BR"; BASE_SOURCE=local_default
        BASE_NOTE="fetch of origin/$DEFAULT_BR failed (offline?); based on local '$DEFAULT_BR'"
    fi
else
    BASE="$DEFAULT_BR"; BASE_SOURCE=local_default; BASE_NOTE="no origin remote; based on local '$DEFAULT_BR'"
fi

BASE_SHA=$(git rev-parse --verify --quiet "$BASE^{commit}" 2>/dev/null) || {
    echo "ERROR: base does not resolve to a commit: $BASE" >&2
    exit 4
}

# Step 4: create worktree (noise to stderr so stdout stays structured)
# --no-track: a seat based on origin/<default> must not get <default> as its upstream.
git worktree add --no-track -b "$BRANCH" "$WT_PATH" "$BASE" >&2 || {
    echo "ERROR: git worktree add failed" >&2
    exit 5
}

# Step 5: detect editable-install pattern.
EDITABLE_INSTALL=0
if [ -f "$PRIMARY/pyproject.toml" ] || [ -f "$PRIMARY/setup.py" ]; then
    EDITABLE_INSTALL=1
fi

# Step 5a: detect a project-provided worktree env-setup hook. When present, the
# env-isolation block should run THIS script instead of a bare
# `pip install -e ".[dev]"` — it owns project-specific install ordering (e.g.
# refreshing private editable siblings whose setuptools-scm version is frozen
# stale by `conda create --clone`). Emitted as a repo-relative path.
WT_ENV_SETUP_SCRIPT=""
if [ -f "$PRIMARY/scripts/setup_worktree_env.sh" ]; then
    WT_ENV_SETUP_SCRIPT="scripts/setup_worktree_env.sh"
fi

# Step 5b: detect environment-isolation context for the env-clone reminder.
# Priority chain (first match wins):
#   1. --env <name>                     (explicit operator override)
#   2. CONDA_DEFAULT_ENV                (active conda env, not 'base')
#   3. environment.yml `name:` field    (conda-standard pinning)
#   4. specs/spec_config.yaml `conda_env:` field (project convention)
ENV_MANAGER=""
ENV_NAME=""
ENV_DETECTION_SOURCE=""
if [ -n "$ENV_OVERRIDE" ]; then
    ENV_MANAGER="conda"
    ENV_NAME="$ENV_OVERRIDE"
    ENV_DETECTION_SOURCE="flag"
elif [ -n "${CONDA_DEFAULT_ENV:-}" ] && [ "${CONDA_DEFAULT_ENV}" != "base" ]; then
    ENV_MANAGER="conda"
    ENV_NAME="$CONDA_DEFAULT_ENV"
    ENV_DETECTION_SOURCE="conda_default_env"
elif [ -f "$PRIMARY/environment.yml" ]; then
    detected_name=$(grep -E '^name:[[:space:]]*' "$PRIMARY/environment.yml" \
        | head -1 \
        | sed -E 's/^name:[[:space:]]*//; s/[[:space:]]*$//; s/^["'\'']//; s/["'\'']$//')
    if [ -n "$detected_name" ]; then
        ENV_MANAGER="conda"
        ENV_NAME="$detected_name"
        ENV_DETECTION_SOURCE="environment_yml"
    fi
elif [ -f "$PRIMARY/specs/spec_config.yaml" ]; then
    detected_name=$(grep -E '^conda_env:[[:space:]]*' "$PRIMARY/specs/spec_config.yaml" \
        | head -1 \
        | sed -E 's/^conda_env:[[:space:]]*//; s/[[:space:]]*$//; s/^["'\'']//; s/["'\'']$//')
    if [ -n "$detected_name" ]; then
        ENV_MANAGER="conda"
        ENV_NAME="$detected_name"
        ENV_DETECTION_SOURCE="spec_config_yaml"
    fi
fi

# Step 5b-bis: suggested per-worktree clone env name. Built from the
# branch-derived SUFFIX rather than WT_BASENAME so the repo name is not
# doubled when the conda env and the repo directory share a name — e.g.
# env `analytic_signal_sst` + repo dir `analytic_signal_sst` would
# otherwise emit `analytic_signal_sst-analytic_signal_sst-<branch>`.
# Empty when no env was detected.
CLONE_ENV=""
if [ -n "$ENV_NAME" ]; then
    CLONE_ENV="$ENV_NAME-$SUFFIX"
fi

# Step 5c: detect primary's dirty state at push time. The new worktree
# checks out clean HEAD, so any untracked or modified files in the
# primary are *invisible* to the secondary — purely informational, the
# operator must decide per file whether to commit, gitignore, or
# knowingly leave behind. `git status --porcelain` already filters
# gitignored entries, so anything listed is something the operator
# should see. Capped at 50 lines to keep the report bounded.
PRIMARY_DIRTY=0
PRIMARY_DIRTY_FILES=""
PRIMARY_DIRTY_TRUNCATED=0
DIRTY_RAW=$(git -C "$PRIMARY" status --porcelain 2>/dev/null || true)
if [ -n "$DIRTY_RAW" ]; then
    PRIMARY_DIRTY=1
    PRIMARY_DIRTY_FILES=$(printf '%s\n' "$DIRTY_RAW" | head -50)
    raw_count=$(printf '%s\n' "$DIRTY_RAW" | wc -l | tr -d ' ')
    if [ "$raw_count" -gt 50 ]; then
        PRIMARY_DIRTY_TRUNCATED=1
    fi
fi

# Step 5d: hook liveness in the NEW worktree.
#
# When `core.hooksPath` is RELATIVE (e.g. `hooks/`), git resolves it against the
# top of the working tree — so every worktree runs ITS OWN copy, not the
# primary's. A worktree whose `hooks/` checkout is stale or absent therefore
# commits through outdated hooks, or through none, while `git config` still
# reports a perfectly correct hooksPath. Nothing in the normal push output would
# show it, and the first symptom is a commit that skipped a gate.
#
# Cheap and generic: does the configured directory exist, does it hold at least
# one executable hook, and does its on-disk content match HEAD?
HOOKS_STATE=default
HOOKS_DETAIL="core.hooksPath unset — git default (.git/hooks)"
_hp=$(git -C "$WT_PATH" config --get core.hooksPath 2>/dev/null || true)
if [ -n "$_hp" ]; then
    case "$_hp" in
        /*) _hpdir="$_hp" ;;
        *)  _hpdir="$WT_PATH/$_hp" ;;
    esac
    if [ ! -d "$_hpdir" ]; then
        HOOKS_STATE=missing
        HOOKS_DETAIL="core.hooksPath=$_hp but $_hpdir does not exist"
    else
        _nexec=$(find "$_hpdir" -maxdepth 1 -type f -perm -u+x 2>/dev/null | wc -l | tr -d ' ')
        if [ "${_nexec:-0}" -eq 0 ]; then
            HOOKS_STATE=empty
            HOOKS_DETAIL="core.hooksPath=$_hp exists but holds no executable hook"
        else
            # ⚠️ Only claim "matches HEAD" for a directory INSIDE the worktree.
            # core.hooksPath may be set globally to an absolute path outside the
            # repo (a ~/.config/git/hooks dispatcher). `git status -- <that>`
            # returns empty because the path is not in the repo at all, and
            # reading that emptiness as "clean" would report a HEAD match that
            # was never tested — an absent observation dressed as a pass.
            case "$_hpdir" in
                "$WT_PATH"/*) _inside=1 ;;
                *)            _inside=0 ;;
            esac
            if [ "$_inside" = 0 ]; then
                _hnames=$(find "$_hpdir" -maxdepth 1 -type f -perm -u+x -exec basename {} \; 2>/dev/null \
                            | sort | tr '\n' ' ' | sed 's/ $//')
                HOOKS_STATE=external
                HOOKS_DETAIL="core.hooksPath=$_hp resolves OUTSIDE the worktree ($_hpdir); $_nexec hook(s): $_hnames — not versioned with this branch"
                _hdirty=""
            else
            _hdirty=$(git -C "$WT_PATH" status --porcelain -- "$_hp" 2>/dev/null | head -5)
            if [ -n "$_hdirty" ]; then
                HOOKS_STATE=dirty
                HOOKS_DETAIL="core.hooksPath=$_hp differs from HEAD — hooks may be stale"
            else
                _hnames=$(find "$_hpdir" -maxdepth 1 -type f -perm -u+x -exec basename {} \; 2>/dev/null \
                            | sort | tr '\n' ' ' | sed 's/ $//')
                HOOKS_STATE=ok
                HOOKS_DETAIL="$_nexec executable hook(s) at $_hp, matching HEAD: $_hnames"
            fi
            fi
        fi
    fi
fi

# Step 6: emit structured output
cat <<EOF
PRIMARY=$PRIMARY
WT_PATH=$WT_PATH
WT_BASENAME=$WT_BASENAME
BRANCH=$BRANCH
BASE_SHA=$BASE_SHA
BASE_REF=$BASE
BASE_SOURCE=$BASE_SOURCE
STACKED=$STACKED
BASE_NOTE=$BASE_NOTE
ENV_MANAGER=$ENV_MANAGER
ENV_NAME=$ENV_NAME
ENV_DETECTION_SOURCE=$ENV_DETECTION_SOURCE
CLONE_ENV=$CLONE_ENV
EDITABLE_INSTALL=$EDITABLE_INSTALL
WT_ENV_SETUP_SCRIPT=$WT_ENV_SETUP_SCRIPT
PRIMARY_DIRTY=$PRIMARY_DIRTY
PRIMARY_DIRTY_TRUNCATED=$PRIMARY_DIRTY_TRUNCATED
HOOKS_STATE=$HOOKS_STATE
HOOKS_DETAIL=$HOOKS_DETAIL
EOF
if [ "$PRIMARY_DIRTY" = "1" ]; then
    echo "PRIMARY_DIRTY_FILES_BEGIN"
    printf '%s\n' "$PRIMARY_DIRTY_FILES"
    echo "PRIMARY_DIRTY_FILES_END"
fi
