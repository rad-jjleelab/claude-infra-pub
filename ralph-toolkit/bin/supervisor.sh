#!/usr/bin/env bash
# supervisor.sh — Ralph Wiggum autonomous Claude loop (Path A': sandbox-clone topology).
#
# Runs ONLY inside the devcontainer. The container has its own full clone of
# the repo at /workspace and its only remote (`origin`) resolves to the bind-
# mounted host-local bare repo at /sandbox-remote/. The host operates on its
# primary clone independently; the two coordinate through refs in the bare,
# never through shared HEAD / index / working tree.
#
# Per-iteration lifecycle (§5.2):
#     iteration_begin → claude -p … → iteration_verify (B1) → iteration_end
#
# Exit (§5.5): final push of ralph/<slug>, clear refs/sandbox-lock/<slug>,
# remove per-run post-checkout audit sentinel, release flock. HEAD is left
# on ralph/<slug>; nothing outside the container cares.
#
# DRY_RUN=1 short-circuits before invoking `claude`, but still performs flag
# parsing, slug derivation, §5.1 startup integrity checks, template
# rendering, remote verification, and flock acquisition (spec §14.1).
#
# See: specs/ralph_wiggum/supervisor.md §1, §5, §6, §14.1.

set -euo pipefail

# ─── §5.1 step 2: GIT_* sanitization (BEFORE any git call) ───────────────────
# The 2026-04-15 Path A failure originated in GIT_DIR/GIT_WORK_TREE leakage
# from a pre-commit-invoked pytest subprocess that then invoked `git init` in
# a tmpdir. Unset explicit known-hazard vars, then sweep the rest via a
# generic loop.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX GIT_COMMON_DIR \
      GIT_OBJECT_DIRECTORY GIT_NAMESPACE
while IFS='=' read -r _k _v; do
    case "$_k" in
        GIT_*) unset "$_k" ;;
    esac
done < <(env)
unset _k _v

# ─── defaults ────────────────────────────────────────────────────────────────
SPEC=""
MAX_TURNS="${MAX_TURNS:-100}"
SLEEP_BETWEEN="${SLEEP_BETWEEN:-2}"
VERBOSITY="${VERBOSITY:-full}"
SKIP_PERMISSIONS=false
PROMPT_TEMPLATE="${PROMPT_TEMPLATE:-PROMPT.md}"
DRY_RUN="${DRY_RUN:-0}"
# Model selection — autonomous Ralph iterations default to Opus. Operator
# decision (2026-06-01): Ralph converges better on Opus than the historical
# Sonnet default, which is retired. Override per-run via --model <name> or the
# CLAUDE_MODEL env var (devcontainers pin the explicit id, e.g. claude-opus-5,
# for run-to-run provenance — verify against the current roster before pinning;
# a retired id fails silently by running the wrong model). Accepts the short
# aliases `opus`, `sonnet`, `haiku`, or a full model ID.
MODEL="${CLAUDE_MODEL:-opus}"

# Completion-drain quorum (per specs/ralph_wiggum/completion-drain.md §3):
# the supervisor exits cleanly once the per-slug drain marker
# `.supervisor/<slug>/drain-on-complete` is observed for N consecutive
# iterations. Default N=2 mitigates stale-marker false positives — the
# agent has a full second iteration to revise its completeness judgement
# before drain fires. Restores 32c16c9's quorum-2 logic deleted by 3bd8d97
# during the Path A′ rewrite.
SUPERVISOR_DRAIN_QUORUM="${SUPERVISOR_DRAIN_QUORUM:-2}"

# Pre-iteration zombie-pytest reaper (docs/known_issues.md Issue #1B).
# 2026-05-18 iter-3 left 4 pytest processes at ~99 % CPU after a
# `pytest <args> | tail -N` debug spiral (see iteration-hangs.md §3.5).
# reap_stale_pytests() runs at iteration_begin() and SIGTERMs any
# pytest process that is (a) not in the supervisor's own pgid (i.e.,
# not a legitimate descendant) and (b) older than 60 s (so an
# in-flight prior-iteration cleanup is not racially terminated).
# Set to 0 to disable (e.g., when the operator is running their own
# host-side pytest sweep alongside the supervisor).
SUPERVISOR_PYTEST_REAP="${SUPERVISOR_PYTEST_REAP:-1}"

# macOS permission-denied notifier sentinel (unchanged from Path B).
export CLAUDE_SUPERVISOR_MACOS=1

# ─── parse flags ─────────────────────────────────────────────────────────────
PREFLIGHT_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --spec)                         SPEC="${2:-}"; shift 2 ;;
        --spec=*)                       SPEC="${1#*=}"; shift ;;
        --max-turns)                    MAX_TURNS="$2"; shift 2 ;;
        --sleep)                        SLEEP_BETWEEN="$2"; shift 2 ;;
        --quiet)                        VERBOSITY="quiet"; shift ;;
        --model)                        shift; MODEL="${1:?--model requires a value}"; shift ;;
        --model=*)                      MODEL="${1#--model=}"; shift ;;
        --dangerously-skip-permissions) SKIP_PERMISSIONS=true; shift ;;
        --preflight)                    PREFLIGHT_ONLY=1; shift ;;
        -h|--help)
            sed -n '1,25p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
    esac
done

# ─── --preflight short-circuit ───────────────────────────────────────────────
# Runs the container-readiness battery and exits, BEFORE the devcontainer
# guard / spec validation / flock acquisition. Bypasses --spec requirement
# so operators can diagnose container state without a target spec, and
# bypasses the BRAINSMASH_HOST_PROFILE guard so the same script doubles as a
# diagnostic tool on the host (the preflight check itself fails on
# BRAINSMASH_HOST_PROFILE if run outside the container).
if [ "$PREFLIGHT_ONLY" = 1 ]; then
    REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
    PREFLIGHT_SCRIPT="$REPO_ROOT/scripts/preflight_container.sh"
    if [ ! -x "$PREFLIGHT_SCRIPT" ]; then
        echo "ERROR: $PREFLIGHT_SCRIPT not found or not executable" >&2
        exit 2
    fi
    exec bash "$PREFLIGHT_SCRIPT"
fi

# ─── validate --spec ─────────────────────────────────────────────────────────
if [ -z "$SPEC" ]; then
    echo "ERROR: --spec <path-to-spec.md-or-dir> is required" >&2
    exit 2
fi
if [ ! -e "$SPEC" ]; then
    echo "ERROR: spec path not found: $SPEC" >&2
    exit 2
fi
if [ -d "$SPEC" ]; then
    # Folder spec (PROMPT.md §1: agent reads all .md files in the folder
    # as one entity). Refuse empty folders so a nonsensical run cannot
    # silently start. Glob expansion under bash; nullglob keeps the test
    # honest when no .md files match.
    shopt -s nullglob 2>/dev/null || true
    _spec_md_files=( "$SPEC"/*.md )
    if [ "${#_spec_md_files[@]}" -eq 0 ]; then
        echo "ERROR: --spec directory contains no .md files: $SPEC" >&2
        exit 2
    fi
    unset _spec_md_files
elif [ ! -f "$SPEC" ]; then
    echo "ERROR: --spec must be a regular file or directory: $SPEC" >&2
    exit 2
fi
if [ ! -f "$PROMPT_TEMPLATE" ]; then
    echo "ERROR: prompt template not found: $PROMPT_TEMPLATE" >&2
    exit 2
fi

# ─── slug ────────────────────────────────────────────────────────────────────
# basename works for both files (specs/foo.md → foo.md) and directories
# (specs/pvc → pvc; specs/pvc/ → pvc). The .md and SPEC_ strips are
# no-ops for directory basenames, leaving the directory name as the slug.
SPEC_BASE="$(basename "$SPEC")"
SPEC_SLUG="${SPEC_BASE%.md}"
SPEC_SLUG="${SPEC_SLUG#SPEC_}"
echo "slug=$SPEC_SLUG"

# ─── §5.1 step 6.5: lock-busy fast-path ──────────────────────────────────────
# Pure optimization: when a prior supervisor for this slug is alive
# (.supervisor/<slug>/pid exists AND its PID is still running), exit 3
# immediately, BEFORE the §5.1 step 1/3/4/5/6 integrity checks.  Eliminates
# the integrity-gate startup cost (7 git calls + 2 readlinks + status check)
# in the steady-state busy case.
#
# Why this matters: under heavy parallel load (e.g., the pre-push test
# suite with -n auto across 16 xdist workers), the integrity gates can
# stretch from ~110ms idle to several hundred ms or more under contention,
# and on extreme outliers approach the test's subprocess timeout.  This
# fast-path returns in <100ms regardless of system load — bash + one
# git rev-parse + one kill -0.
#
# Authoritative semantics are unchanged: the §5.1 step 7 flock acquisition
# remains the race-resolver.  This fast-path can ONLY shortcut a case where
# the flock check would also fire (PID alive ⇒ flock held by that PID).
# False-positive risk is bounded to the rare PID-recycling case where a
# crashed prior supervisor's PID was reassigned to an unrelated process —
# in that case the operator gets a confusing "supervisor already running"
# but can `rm .supervisor/<slug>/pid` to recover.
_RR_EARLY="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
_PID_FAST="$_RR_EARLY/.supervisor/$SPEC_SLUG/pid"
if [ -f "$_PID_FAST" ]; then
    _PID_VALUE="$(head -n1 "$_PID_FAST" 2>/dev/null)"
    if [ -n "$_PID_VALUE" ] && kill -0 "$_PID_VALUE" 2>/dev/null; then
        echo "ERROR: supervisor already running for spec '$SPEC_SLUG'" >&2
        echo "  pid=$_PID_VALUE (lock-busy fast-path)" >&2
        exit 3
    fi
fi
unset _RR_EARLY _PID_FAST _PID_VALUE

# ─── §5.1 step 1: devcontainer guard (UNCONDITIONAL, per [SB1][SB6]) ─────────
if [ "${BRAINSMASH_HOST_PROFILE:-}" != "devcontainer" ]; then
    echo "ERROR: supervisor.sh MUST run inside the devcontainer under Path A'." >&2
    echo "  BRAINSMASH_HOST_PROFILE='${BRAINSMASH_HOST_PROFILE:-<unset>}' (expected 'devcontainer')" >&2
    echo "  Host operators: open the repo in VS Code Dev Containers and run from there." >&2
    exit 1
fi

# ─── §5.1 step 3: R4 .git/config integrity ───────────────────────────────────
if [ "$(git config --get core.bare 2>/dev/null)" = "true" ]; then
    echo "ERROR: repository has core.bare=true — refusing to start supervisor." >&2
    echo "  Remediate with: git config --unset core.bare" >&2
    exit 5
fi
if [ -n "$(git config --local --get core.worktree 2>/dev/null)" ]; then
    echo "ERROR: repository has core.worktree set in local config — refusing to start supervisor." >&2
    echo "  current value: $(git config --local --get core.worktree)" >&2
    echo "  Remediate with: git config --unset core.worktree" >&2
    exit 5
fi

# ─── resolve paths ───────────────────────────────────────────────────────────
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
BRANCH="ralph/$SPEC_SLUG"

STATE_DIR="$REPO_ROOT/.supervisor/$SPEC_SLUG"
RUNLOCK="$STATE_DIR/runlock"
OWNER_FILE="$STATE_DIR/owner.txt"
PID_FILE="$STATE_DIR/pid"
AUDIT_LOG="$STATE_DIR/checkout-audit.log"
AUDIT_SENTINEL="$STATE_DIR/post-checkout-enabled"
RENDERED_PROMPT="$STATE_DIR/PROMPT.rendered.md"
LOG_DIR="$STATE_DIR/logs"
QUARANTINE_DIR="$STATE_DIR/quarantine"

mkdir -p "$STATE_DIR" "$LOG_DIR" "$QUARANTINE_DIR"

# Per-slug drain marker is canonical (per 19691cd / completion-drain.md §2);
# legacy slug-agnostic path retained as fallback for older PROMPT.md tooling
# that still writes it. supervisor-finalize.sh's _drain_marker_present()
# uses the same two-path lookup.
_drain_marker_present() {
    [ -f "$STATE_DIR/drain-on-complete" ] || [ -f "$REPO_ROOT/.supervisor/drain-on-complete" ]
}

# ─── §5.1 step 5: origin integrity ───────────────────────────────────────────
# The container's only remote MUST resolve to the bind-mounted bare at
# /sandbox-remote/. Enforce both the URL string and the inode.
#
# SUPERVISOR_SANDBOX_REMOTE (test-only escape hatch): lets pytest fixtures
# substitute a tmp_path bare repo for /sandbox-remote per spec §14.9 while
# keeping the production invariant unchanged (default = /sandbox-remote).
ORIGIN_URL="$(git config --get remote.origin.url 2>/dev/null || echo)"
EXPECTED_ORIGIN="${SUPERVISOR_SANDBOX_REMOTE:-/sandbox-remote}"
if [ -z "$ORIGIN_URL" ]; then
    echo "ERROR: remote.origin.url is not set; cannot verify sandbox boundary." >&2
    echo "  Remediate: git remote set-url origin /sandbox-remote" >&2
    exit 11
fi
resolved_origin="$(readlink -f "$ORIGIN_URL" 2>/dev/null || echo "$ORIGIN_URL")"
resolved_expected="$(readlink -f "$EXPECTED_ORIGIN" 2>/dev/null || echo "$EXPECTED_ORIGIN")"
_inode_of() {
    # Portable inode lookup: GNU stat on Linux, BSD stat on macOS, python fallback.
    stat -c %i "$1" 2>/dev/null || stat -f %i "$1" 2>/dev/null \
        || python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$1" 2>/dev/null
}
if [ "$resolved_origin" != "$resolved_expected" ]; then
    # inode equality fallback (handles bind-mount peculiarities where
    # readlink -f resolves differently on each side of the mount).
    if [ ! -e "$ORIGIN_URL" ] || [ ! -e "$EXPECTED_ORIGIN" ] \
            || [ "$(_inode_of "$ORIGIN_URL")" != "$(_inode_of "$EXPECTED_ORIGIN")" ]; then
        echo "ERROR: remote.origin.url does not resolve to $EXPECTED_ORIGIN." >&2
        echo "  current:  $ORIGIN_URL" >&2
        echo "  resolved: $resolved_origin" >&2
        echo "  expected: $resolved_expected" >&2
        echo "  Remediate: git remote set-url origin /sandbox-remote" >&2
        exit 11
    fi
fi
echo "origin=$ORIGIN_URL"

# ─── §5.1 step 6: initial-branch capture (forensic only) ─────────────────────
INITIAL_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
if [ -z "$INITIAL_BRANCH" ] || [ "$INITIAL_BRANCH" = "HEAD" ]; then
    echo "ERROR: cannot determine current branch (detached HEAD?). Check out a branch first." >&2
    exit 6
fi
echo "initial_branch=$INITIAL_BRANCH"

# ─── §5.1 step 4: working-tree cleanliness ───────────────────────────────────
# Under Path A' a prior-run WIP commit is the only acceptable "dirty" state,
# and that already lives on ralph/<slug> as a commit. Any uncommitted dirt in
# the container's clone means a previous supervisor crashed mid-iteration;
# quarantine-on-startup (§5.4) preserves evidence and refuses to start.
DIRTY_AT_STARTUP=0
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    DIRTY_AT_STARTUP=1
fi

# ─── §5.1 step 7: flock acquisition ──────────────────────────────────────────
# Open FD 9 for write on $RUNLOCK; request exclusive non-blocking lock.
exec 9>"$RUNLOCK"
if ! flock -n -x 9; then
    echo "ERROR: supervisor already running for spec '$SPEC_SLUG'" >&2
    if [ -f "$PID_FILE" ]; then
        echo "  pid=$(cat "$PID_FILE" 2>/dev/null || echo '?')" >&2
    fi
    if [ -f "$OWNER_FILE" ]; then
        echo "  owner:" >&2
        sed 's/^/    /' "$OWNER_FILE" >&2
    fi
    echo "  runlock=$RUNLOCK" >&2
    exit 3
fi

# ─── §5.1 step 8: owner record ───────────────────────────────────────────────
CONTAINER_HOSTNAME="$(hostname 2>/dev/null || echo '<unknown>')"
CONTAINER_ID="$(cat /etc/hostname 2>/dev/null || echo '<unknown>')"
INVOKING_USER="$(id -un 2>/dev/null || echo '<unknown>')"
START_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
START_UNIX="$(date +%s)"
cat >"$OWNER_FILE" <<EOF
hostname=$CONTAINER_HOSTNAME
container_id=$CONTAINER_ID
user=$INVOKING_USER
pid=$$
start_utc=$START_TIME
start_unix=$START_UNIX
spec=$SPEC
branch=$BRANCH
initial_branch=$INITIAL_BRANCH
EOF
echo "$$" > "$PID_FILE"

# ─── §5.1 step 12: stale-branch normalization ────────────────────────────────
# When the supervisor is invoked with --spec X but HEAD is on a leftover
# ralph/<other-slug> from a prior run, the container's working tree may be a
# stale snapshot. Without normalization, iterations would run against an
# outdated tree.
#
# Default-on; opt out with SUPERVISOR_NORMALIZE_STALE_BRANCH=0.
maybe_normalize_stale_branch() {
    [ "${SUPERVISOR_NORMALIZE_STALE_BRANCH:-1}" = "1" ] || return 0
    [ "$DIRTY_AT_STARTUP" = "0" ] || return 0
    case "$INITIAL_BRANCH" in
        ralph/*) ;;
        *)       return 0 ;;
    esac
    local initial_slug
    initial_slug="${INITIAL_BRANCH#ralph/}"
    [ "$initial_slug" != "$SPEC_SLUG" ] || return 0

    git fetch --quiet origin --prune 2>/dev/null || true

    local local_tip remote_tip
    local_tip="$(git rev-parse --verify --quiet "refs/heads/$INITIAL_BRANCH" 2>/dev/null || echo)"
    remote_tip="$(git rev-parse --verify --quiet "refs/remotes/origin/$INITIAL_BRANCH" 2>/dev/null || echo)"
    if [ -n "$local_tip" ] && [ -n "$remote_tip" ] \
            && [ "$local_tip" != "$remote_tip" ] \
            && ! git merge-base --is-ancestor "$local_tip" "$remote_tip" 2>/dev/null; then
        echo "ERROR: HEAD is on stale '$INITIAL_BRANCH' with unpushed commits." >&2
        echo "  local tip:  $local_tip" >&2
        echo "  origin tip: $remote_tip" >&2
        echo "  Refusing to auto-normalize so unpushed work is not abandoned silently." >&2
        echo "  Remediate (in the container):" >&2
        echo "    git push origin $INITIAL_BRANCH        # preserve, then re-run, OR" >&2
        echo "    SUPERVISOR_NORMALIZE_STALE_BRANCH=0 $0 --spec $SPEC   # bypass" >&2
        exit 7
    fi

    if ! git show-ref --verify --quiet refs/heads/main; then
        echo "ERROR: stale-branch normalization needs local 'main' but it is absent." >&2
        echo "  The clone likely failed to receive 'main' from /sandbox-remote." >&2
        exit 5
    fi
    git checkout --quiet main
    if git show-ref --verify --quiet refs/remotes/origin/main; then
        git merge --quiet --ff-only origin/main 2>/dev/null || true
    fi
    echo "[supervisor] normalized stale HEAD: $INITIAL_BRANCH → main (orphan branch retained)"
}
maybe_normalize_stale_branch

# ─── §5.1 step 12b: post-finalize auto-refresh + drop merged branch ──────────
# Handles the same-slug post-finalize case that maybe_normalize_stale_branch
# (step 12) deliberately ignores: when `supervisor-finalize.sh --merge` or
# `--discard` ran on the host, the bare's `ralph/<slug>` was deleted, the
# bare's `main` advanced, but the container's clone never re-fetched. Without
# this, the operator must remember `git fetch && git checkout main &&
# git merge --ff-only origin/main` before every relaunch — easy to forget.
#
# Behavior (default-on; opt out with SUPERVISOR_AUTO_REFRESH=0):
#   1. git fetch origin --prune (so origin/main reflects bare, and a deleted
#      upstream ralph/<slug> disappears from refs/remotes/origin/).
#   2. If local main is strictly behind origin/main and FF is possible,
#      advance it via update-ref (safe regardless of current HEAD).
#   3. If refs/heads/ralph/<slug> exists locally AND refs/remotes/origin/
#      ralph/<slug> is absent (post-finalize signature) AND local tip is
#      an ancestor of main (work was preserved via the merge commit),
#      delete the local branch. ensure_branch_and_ff (§5.1 step 13) will
#      then create a fresh ralph/<slug> from current main HEAD.
#   4. If the bare deleted the upstream but the local tip is NOT reachable
#      from main, refuse: this means unpushed iteration work would be lost.
#      Exit 7 with a remediation message (parallels step 12's defensive
#      posture at lines 317-324).
maybe_refresh_main_and_drop_merged_branch() {
    [ "${SUPERVISOR_AUTO_REFRESH:-1}" = "1" ] || return 0
    [ "$DIRTY_AT_STARTUP" = "0" ] || return 0

    git fetch --quiet origin --prune 2>/dev/null || true

    # Step (2): fast-forward local main from origin/main when safely possible.
    if git show-ref --verify --quiet refs/heads/main \
            && git show-ref --verify --quiet refs/remotes/origin/main; then
        local local_main remote_main
        local_main="$(git rev-parse main)"
        remote_main="$(git rev-parse origin/main)"
        if [ "$local_main" != "$remote_main" ]; then
            if git merge-base --is-ancestor "$local_main" "$remote_main" 2>/dev/null; then
                local cur_branch
                cur_branch="$(git symbolic-ref --short HEAD 2>/dev/null || echo "")"
                if [ "$cur_branch" = "main" ]; then
                    git merge --quiet --ff-only origin/main 2>/dev/null || true
                else
                    git update-ref refs/heads/main "$remote_main"
                fi
                echo "[supervisor] fast-forwarded local main → ${remote_main:0:7}"
            else
                echo "[supervisor] WARNING: local main diverged from origin/main — not auto-FFing" >&2
                echo "  local main:  $local_main" >&2
                echo "  origin/main: $remote_main" >&2
                echo "  Reconcile manually; auto-drop will be skipped this run." >&2
                return 0
            fi
        fi
    fi

    # Steps (3)/(4): drop local ralph/<slug> only when post-finalize signature
    # is present AND no unpushed work would be lost.
    if git show-ref --verify --quiet "refs/heads/$BRANCH" \
            && ! git show-ref --verify --quiet "refs/remotes/origin/$BRANCH"; then
        local branch_tip
        branch_tip="$(git rev-parse "$BRANCH")"
        if git merge-base --is-ancestor "$branch_tip" main 2>/dev/null; then
            local cur_branch
            cur_branch="$(git symbolic-ref --short HEAD 2>/dev/null || echo "")"
            if [ "$cur_branch" = "$BRANCH" ]; then
                git checkout --quiet main
            fi
            if git branch -d "$BRANCH" >/dev/null 2>&1; then
                echo "[supervisor] dropped local $BRANCH (merged into main; upstream gone)"
            fi
        else
            echo "ERROR: local '$BRANCH' tip ($branch_tip) is NOT reachable from main." >&2
            echo "  Upstream 'origin/$BRANCH' is gone (finalize ran) but local has commits" >&2
            echo "  that were not preserved in main. Refusing to auto-drop." >&2
            echo "  Remediate (in the container):" >&2
            echo "    git push origin $BRANCH        # preserve, then re-run, OR" >&2
            echo "    git branch -D $BRANCH         # discard if intentional, OR" >&2
            echo "    SUPERVISOR_AUTO_REFRESH=0 $0 --spec $SPEC   # bypass" >&2
            exit 7
        fi
    fi
}
maybe_refresh_main_and_drop_merged_branch

# ─── §5.1 step 4 (continued): quarantine-on-startup ──────────────────────────
quarantine_on_startup() {
    local ts
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    git diff HEAD > "$QUARANTINE_DIR/${ts}-startup.patch" 2>/dev/null || true
    git diff --cached HEAD > "$QUARANTINE_DIR/${ts}-startup-staged.patch" 2>/dev/null || true
    {
        echo "quarantine-on-startup: prior supervisor crashed mid-iteration"
        echo "--- git status ---"
        git status 2>/dev/null || true
        echo "--- reflog tail ---"
        git reflog -n 30 2>/dev/null || true
        echo "--- .git/config (local) ---"
        git config -l --local 2>/dev/null || true
    } > "$QUARANTINE_DIR/${ts}-startup-reason.txt"
    echo "[supervisor] QUARANTINE-ON-STARTUP: dirty working tree in container clone" >&2
    echo "  evidence: $QUARANTINE_DIR/${ts}-startup*" >&2
    echo "  host can inspect via: git fetch sandbox && git log sandbox/refs/quarantine/$SPEC_SLUG/*" >&2
    exit 5
}

# ─── resolve main-file count for sparse guards (§5.1 step 10) ────────────────
MAIN_FILE_COUNT=$({ git ls-tree -r --name-only main 2>/dev/null || true; } | wc -l | tr -d ' ')
MAIN_FILE_COUNT="${MAIN_FILE_COUNT:-0}"

# ─── render prompt (§14.1: runs even under DRY_RUN) ──────────────────────────
# Substitutes both {{SPEC}} (the operator-supplied path) and {{SLUG}} (the
# basename-stripped slug used for branch / state-dir naming). The slug
# substitution lets PROMPT.md reference per-slug paths like
# .supervisor/{{SLUG}}/drain-on-complete without forcing the agent to
# recompute the slug from $SPEC at runtime.
ESCAPED_SPEC="$(printf '%s\n' "$SPEC" | sed -e 's/[\/&]/\\&/g')"
ESCAPED_SLUG="$(printf '%s\n' "$SPEC_SLUG" | sed -e 's/[\/&]/\\&/g')"
sed -e "s/{{SPEC}}/$ESCAPED_SPEC/g" \
    -e "s/{{SLUG}}/$ESCAPED_SLUG/g" \
    "$PROMPT_TEMPLATE" >"$RENDERED_PROMPT"

# ─── ensure ralph/<slug> (§5.1 step 13 part 1) ───────────────────────────────
ensure_branch_and_ff() {
    if ! git show-ref --verify --quiet "refs/heads/$BRANCH"; then
        if ! git show-ref --verify --quiet "refs/heads/main"; then
            echo "ERROR: neither 'main' nor '$BRANCH' exists in the container clone." >&2
            echo "  The clone likely failed to receive 'main' from /sandbox-remote." >&2
            exit 5
        fi
        # Carry-forward (SPEC-SUP §10 Step 1): a ralph/<slug> branch pushed
        # to the bare by a prior supervisor run surfaces in a fresh
        # container clone as refs/remotes/origin/ralph/<slug>. Honor it.
        if git show-ref --verify --quiet "refs/remotes/origin/$BRANCH"; then
            git branch "$BRANCH" "refs/remotes/origin/$BRANCH"
            echo "  (carried forward $BRANCH from origin/$BRANCH)"
        else
            git branch "$BRANCH" main
        fi
        return 0
    fi
    if [ "$(git rev-parse "$BRANCH")" != "$(git rev-parse main)" ] \
            && git merge-base --is-ancestor "$BRANCH" main 2>/dev/null; then
        git update-ref "refs/heads/$BRANCH" "$(git rev-parse main)"
        echo "  (fast-forwarded $BRANCH to main)"
    fi
}
ensure_branch_and_ff
echo "branch=$BRANCH"
echo "prompt=$RENDERED_PROMPT"

# ─── §5.1 step 10: sparse-branch guard ───────────────────────────────────────
if [ "${SUPERVISOR_ALLOW_SPARSE_BRANCH:-0}" != "1" ]; then
    branch_files=$({ git ls-tree -r --name-only "$BRANCH" 2>/dev/null || true; } | wc -l | tr -d ' ')
    if [ "$MAIN_FILE_COUNT" -gt 0 ] && [ "$branch_files" -gt 0 ]; then
        half=$((MAIN_FILE_COUNT / 2))
        if [ "$branch_files" -lt "$half" ]; then
            echo "ERROR: branch '$BRANCH' tree has $branch_files tracked files; main has $MAIN_FILE_COUNT." >&2
            echo "  The branch is less than half of main — its history was likely reset" >&2
            echo "  or bulk-deleted. Iterations would see $((MAIN_FILE_COUNT - branch_files)) files as" >&2
            echo "  false-positive 'untracked drift' on every /commit." >&2
            echo "" >&2
            echo "  To discard and restart fresh (from the host):" >&2
            echo "    ./supervisor-finalize.sh --spec $SPEC --discard" >&2
            echo "" >&2
            echo "  To proceed anyway (not recommended):" >&2
            echo "    SUPERVISOR_ALLOW_SPARSE_BRANCH=1 $0 --spec $SPEC" >&2
            exit 4
        fi
    fi
fi

# ─── §5.1 step 11: post-checkout audit hook sentinel ─────────────────────────
: > "$AUDIT_LOG"
touch "$AUDIT_SENTINEL"

# ─── §5.1 step 9: bare-repo lock ref ─────────────────────────────────────────
# Surface push failures to stderr rather than swallowing silently.
# A failed lock-set means finalize-side liveness checks return false-negative
# (operator might run --merge against a live supervisor); a failed lock-clear
# means the bare retains a stale lock and finalize refuses destructive ops
# until manually cleared. Either failure mode confuses the operator. The
# supervisor itself should still continue/exit on its own schedule, so we
# warn and proceed rather than abort.
set_sandbox_lock() {
    local sha
    sha="$(git rev-parse HEAD 2>/dev/null || echo)"
    [ -n "$sha" ] || return 0
    if ! git push --quiet origin "${sha}:refs/sandbox-lock/${SPEC_SLUG}" >/dev/null 2>&1; then
        echo "[supervisor] WARNING: set_sandbox_lock push failed for refs/sandbox-lock/${SPEC_SLUG}" >&2
        echo "  finalize-side liveness check may return false-negative;" >&2
        echo "  remediate by ensuring refs/sandbox-lock/* is allowlisted in hooks/pre-push" >&2
    fi
}

clear_sandbox_lock() {
    if ! git push --quiet origin ":refs/sandbox-lock/${SPEC_SLUG}" >/dev/null 2>&1; then
        echo "[supervisor] WARNING: clear_sandbox_lock push failed for refs/sandbox-lock/${SPEC_SLUG}" >&2
        echo "  bare may retain a stale lock; finalize will refuse --merge/--push/--discard" >&2
        echo "  remediate from host: git push sandbox :refs/sandbox-lock/${SPEC_SLUG}" >&2
    fi
}

if [ "$DIRTY_AT_STARTUP" = 1 ]; then
    quarantine_on_startup
fi

# ─── §5.1 step 13 part 2: checkout ralph/<slug> ──────────────────────────────
current="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
if [ "$current" != "$BRANCH" ]; then
    git checkout --quiet "$BRANCH"
fi

: > "$AUDIT_LOG"
set_sandbox_lock

# ─── traps: two-stage Ctrl-C, exit cleanup ───────────────────────────────────
DRAIN=0
DRAIN_VOTES=0
ITER_START_SHA=""
ITER_START_AUDIT_LINES=0
PUSH_FAILURES=0

# Post-result wedge mitigation (docs/known_issues.md Issue #2). The
# 2026-05-18 iter-3 forensic showed claude staying in epoll_wait for 31+
# min after a well-formed terminal `result/success` event when a prior
# `error_max_turns` had auto-continued the session in-process. The
# watcher tails the iteration JSONL for the terminator and SIGTERMs
# claude after a brief grace period (to let any buffered output flush);
# if claude ignores the SIGTERM, escalate to SIGKILL after a hard
# deadline. Globals declared up-front so the on_sigint trap can
# reference CLAUDE_PID even before the first iteration starts.
CLAUDE_PID=""
WATCHDOG_PID=""
POST_RESULT_KILL_GRACE_S="${POST_RESULT_KILL_GRACE_S:-5}"
POST_RESULT_KILL_ESCALATE_S="${POST_RESULT_KILL_ESCALATE_S:-10}"

archive_logs_to_sandbox() {
    [ -d "$LOG_DIR" ] || return 0
    if ! ls -A "$LOG_DIR" 2>/dev/null | grep -q .; then
        return 0
    fi

    local ts archive blob tree commit ref
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    archive="$(mktemp -t "sup-logs-${SPEC_SLUG}.XXXXXX.tar.gz")"
    if ! tar czf "$archive" -C "$STATE_DIR" logs 2>/dev/null; then
        rm -f "$archive"
        echo "[supervisor] archive-logs: tar failed; skipping" >&2
        return 0
    fi

    blob="$(git hash-object -w "$archive" 2>/dev/null || true)"
    rm -f "$archive"
    if [ -z "$blob" ]; then
        echo "[supervisor] archive-logs: hash-object failed; skipping" >&2
        return 0
    fi

    tree="$(printf '100644 blob %s\tlogs.tar.gz\n' "$blob" | git mktree 2>/dev/null || true)"
    [ -n "$tree" ] || return 0
    commit="$(
        printf 'archive: supervisor logs for %s @ %s\n\nslug=%s\ntip=%s\n' \
            "$SPEC_SLUG" "$ts" "$SPEC_SLUG" \
            "$(git rev-parse --short HEAD 2>/dev/null || echo unknown)" \
            | git -c user.email='16329959+jjleewustledu@users.noreply.github.com' \
                  -c user.name='Supervisor (sandbox)' \
                  commit-tree "$tree" 2>/dev/null
    )"
    [ -n "$commit" ] || return 0

    ref="refs/supervisor-logs/${SPEC_SLUG}/${ts}"
    git update-ref "$ref" "$commit" 2>/dev/null || return 0

    # Forensic ref — bypasses pre-push per
    # specs/ralph_wiggum/forensic-ref-pushes.md §4.1.
    if git push --quiet --no-verify origin "$ref" 2>/dev/null; then
        echo "[supervisor] archive-logs: pushed $ref" >&2
    else
        echo "[supervisor] archive-logs: push of $ref failed (ref retained locally)" >&2
    fi
}

cleanup_and_exit() {
    local rc="${1:-0}"
    cd "$REPO_ROOT" 2>/dev/null || true
    # §5.5 step 1: final push of ralph/<slug> to /sandbox-remote. Surface
    # failures explicitly — a swallowed failure here means the operator
    # thinks the drain succeeded but their work is still local-only in
    # the container's clone (lost on the next rebuild without cache).
    # The exit path itself MUST still complete (no early return) so the
    # rest of cleanup (log archival, lock clear, sentinel removal,
    # flock release) runs regardless.
    if ! git push --quiet origin "$BRANCH" >/dev/null 2>&1; then
        echo "" >&2
        echo "[supervisor] WARNING: cleanup_and_exit push of $BRANCH to origin FAILED" >&2
        echo "  branch SHA: $(git rev-parse --short HEAD 2>/dev/null || echo unknown)" >&2
        echo "  the agent's iteration commits are NOT on /sandbox-remote yet." >&2
        echo "  recover by retrying inside the container:" >&2
        echo "    cd /workspace && git push origin $BRANCH" >&2
        echo "  if pre-push gates the push, address the gate failure (often" >&2
        echo "  the §10.1 security-test-count parity test) before retrying." >&2
        echo "" >&2
    fi
    # archive_logs_to_sandbox emits its own stderr warnings on internal
    # failure (tar, hash-object, push); the outer || true is just a
    # defensive belt against unexpected non-zero from the function body.
    archive_logs_to_sandbox || true
    clear_sandbox_lock
    rm -f "$AUDIT_SENTINEL"
    rm -f "$PID_FILE"
    flock -u 9 2>/dev/null || true
    if [ "$DRAIN" = 1 ]; then
        cat >&2 <<EOF

Supervisor drained. Branch $BRANCH retained on /sandbox-remote.
From the HOST (primary clone), finalize with:

  Required (terminal action — pick exactly one):
    ./supervisor-finalize.sh --spec $SPEC --merge      # merge ralph into main; push to origin+hpc
    ./supervisor-finalize.sh --spec $SPEC --push       # push ralph to origin+hpc; retain on sandbox
    ./supervisor-finalize.sh --spec $SPEC --discard    # delete from sandbox; do not publish

  Optional diagnostics (read-only, run as needed):
    ./supervisor-finalize.sh --spec $SPEC --status     # branch presence, ahead/behind main, live lock
    ./supervisor-finalize.sh --spec $SPEC --fetch-logs # extract archived loop logs locally
    ./supervisor-finalize.sh --spec $SPEC --validate   # sanity-check remote config (does NOT run tests)

Each action self-fetches the refs it needs — no manual \`git fetch sandbox\` required.
\`--merge\` auto fast-forwards local main from origin/main before merging ralph;
pass \`--no-fetch-origin\` to skip that step for offline merges.
EOF
    fi
    trap - INT TERM EXIT
    exit "$rc"
}

# Bounded operator-abort deadline (docs/known_issues.md Issue #2 aux).
# The 2026-05-18 wedge showed the old on_sigint left the operator
# stuck behind `wait $claude_pid` when claude was hung in epoll_wait —
# the trap fired DRAIN=1 but the supervisor never reached cleanup. The
# redesigned handler SIGTERMs the captured CLAUDE_PID (pgid via the
# §Issue #2 setsid wrapping), then escalates to SIGKILL if the pid is
# still alive after HARD_ABORT_DEADLINE_S seconds. The escalation
# uses the portable `( sleep N; kill -0 && kill -KILL ) &` pattern
# rather than bash 5.1+'s `wait --timeout`, because the host runs
# bash 3.2 (Apple system bash).
HARD_ABORT_DEADLINE_S="${HARD_ABORT_DEADLINE_S:-5}"

on_sigint() {
    if [ "$DRAIN" = 0 ]; then
        DRAIN=1
        echo "" >&2
        echo "[supervisor] draining: 1st signal received; releasing within ${HARD_ABORT_DEADLINE_S}s" >&2
        echo "[supervisor] press Ctrl-C again to hard-abort." >&2
        if [ -n "${CLAUDE_PID:-}" ] && kill -0 "$CLAUDE_PID" 2>/dev/null; then
            kill -TERM "-$CLAUDE_PID" 2>/dev/null \
                || kill -TERM "$CLAUDE_PID" 2>/dev/null || true
            (
                sleep "$HARD_ABORT_DEADLINE_S"
                if kill -0 "$CLAUDE_PID" 2>/dev/null; then
                    echo "[supervisor] claude pid=$CLAUDE_PID ignored SIGTERM; SIGKILL pgid" >&2
                    kill -KILL "-$CLAUDE_PID" 2>/dev/null \
                        || kill -KILL "$CLAUDE_PID" 2>/dev/null || true
                fi
            ) &
        fi
        stop_post_result_watcher
    else
        echo "[supervisor] hard abort." >&2
        trap - INT TERM
        kill -TERM 0 2>/dev/null || true
        exit 130
    fi
}
trap on_sigint INT TERM
trap 'cleanup_and_exit $?' EXIT

# ─── ralph-toolkit: per-project knobs (CONDA_ENV_NAME, PACKAGE_NAME, …) ───────
# Sourced from hpc/ralph.conf so this script stays verbatim across projects
# (see ~/.claude/docs/ralph-toolkit-reference.md). Defensive: a repo without
# ralph.conf falls through to the env-var / ultimate-fallback chain below.
_RALPH_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
[ -f "${_RALPH_ROOT}/hpc/ralph.conf" ] && . "${_RALPH_ROOT}/hpc/ralph.conf"
PACKAGE_NAME="${PACKAGE_NAME:-${PYTHON_PKG:-}}"

# ─── conda env bin on PATH ───────────────────────────────────────────────────
CONDA_ENV_NAME="${RALPH_CONDA_ENV:-${CONDA_ENV_NAME:-${CONDA_ENV:-base}}}"
_conda_env_bin=""
for _candidate in \
        "$HOME/miniforge3/envs/$CONDA_ENV_NAME/bin" \
        "$HOME/miniconda3/envs/$CONDA_ENV_NAME/bin" \
        "$HOME/anaconda3/envs/$CONDA_ENV_NAME/bin" \
        "/opt/homebrew/Caskroom/miniforge/base/envs/$CONDA_ENV_NAME/bin" \
        "/opt/miniforge3/envs/$CONDA_ENV_NAME/bin" \
        "/opt/miniconda3/envs/$CONDA_ENV_NAME/bin" \
        "/opt/conda/envs/$CONDA_ENV_NAME/bin"; do
    if [ -x "$_candidate/python" ]; then
        _conda_env_bin="$_candidate"
        break
    fi
done
if [ -n "$_conda_env_bin" ]; then
    export PATH="$_conda_env_bin:$PATH"
    echo "conda_env_bin=$_conda_env_bin"
else
    echo "[supervisor] warning: conda env '$CONDA_ENV_NAME' not found in standard locations;" >&2
    echo "  agent will inherit PATH as-is. Set RALPH_CONDA_ENV or prepend bin/ manually." >&2
fi
unset _candidate _conda_env_bin

# ─── post-result watcher (docs/known_issues.md Issue #2 mitigation 1) ───────
# Tails the iteration JSONL for a terminal `result/success` event and
# SIGTERMs the claude pgid after POST_RESULT_KILL_GRACE_S seconds. If
# claude ignores SIGTERM, escalate to SIGKILL after
# POST_RESULT_KILL_ESCALATE_S more seconds. The grace period lets any
# buffered final output flush; the `kill -0` re-check before SIGTERM
# means the common non-wedged path (claude self-terminated on result)
# is a silent no-op.
#
# The watcher does NOT kill `tee` directly — that would truncate the
# final log line. EOF cascades through the pipeline once claude exits.
start_post_result_watcher() {   # $1=iter_log $2=claude_pid
    local log="$1" pid="$2"
    (
        # 1 Hz poll on the file content. The natural `tail -F | grep -m1`
        # approach wedges because `tail -F` never exits on its own, and
        # bash waits for ALL pipeline members before the subshell can
        # progress; since the wedged claude writes nothing further,
        # `tail` never receives SIGPIPE. A polling loop sidesteps that
        # entirely: it terminates deterministically when claude dies OR
        # when the success event is observed.
        while kill -0 "$pid" 2>/dev/null; do
            if grep -F -q '"type":"result","subtype":"success"' "$log" 2>/dev/null; then
                echo "[supervisor] post-result watcher: success event observed; waiting ${POST_RESULT_KILL_GRACE_S}s for buffered output flush" >&2
                sleep "$POST_RESULT_KILL_GRACE_S"
                if kill -0 "$pid" 2>/dev/null; then
                    echo "[supervisor] post-result watcher: claude pid=$pid still alive after grace; SIGTERM pgid" >&2
                    kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
                    sleep "$POST_RESULT_KILL_ESCALATE_S"
                    if kill -0 "$pid" 2>/dev/null; then
                        echo "[supervisor] post-result watcher: claude pid=$pid ignored SIGTERM; SIGKILL pgid" >&2
                        kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
                    fi
                fi
                return 0
            fi
            sleep 1
        done
    ) &
    WATCHDOG_PID=$!
}

stop_post_result_watcher() {
    [ -n "${WATCHDOG_PID:-}" ] || return 0
    kill "$WATCHDOG_PID" 2>/dev/null || true
    WATCHDOG_PID=""
}

# ─── iteration lifecycle (§5.2) ──────────────────────────────────────────────

# reap_stale_pytests (docs/known_issues.md Issue #1B; iteration-hangs.md §3.5).
# Defense in depth against the zombie-pytest accumulation that the
# §5.5 PROMPT.md `| tail -N` prohibition is meant to prevent at the
# source. Only pytests outside the supervisor's pgid AND older than
# 60 s are SIGTERMed — both filters are load-bearing:
#   - the pgid filter spares pytests that are legitimately part of
#     the supervisor's own process tree (e.g., a pre-commit hook
#     invoked synchronously by the supervisor's own /commit chain
#     in some future workflow);
#   - the 60 s age filter avoids racing a prior iteration's
#     in-flight cleanup that has just SIGKILL'd claude but whose
#     pytest descendants are still in shutdown.
# Survivors of the SIGTERM grace receive SIGKILL.
reap_stale_pytests() {
    [ "${SUPERVISOR_PYTEST_REAP:-1}" = "1" ] || return 0
    local my_pgid
    my_pgid="$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')"
    local candidates
    candidates="$(pgrep -f 'python.*pytest' 2>/dev/null || true)"
    [ -z "$candidates" ] && return 0
    local any_reaped=0 pid pgid etime etime_secs
    for pid in $candidates; do
        kill -0 "$pid" 2>/dev/null || continue
        pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
        [ -n "$pgid" ] && [ "$pgid" = "$my_pgid" ] && continue
        etime="$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')"
        etime_secs="$(printf '%s' "$etime" | awk -F'[-:]' '
            NF==2 { print $1*60 + $2; next }
            NF==3 { print $1*3600 + $2*60 + $3; next }
            NF==4 { print $1*86400 + $2*3600 + $3*60 + $4; next }
            { print 0 }
        ')"
        [ "${etime_secs:-0}" -lt 60 ] && continue
        echo "[supervisor] reaping stale pytest pid=$pid pgid=$pgid etime=$etime" >&2
        kill -TERM "$pid" 2>/dev/null || true
        any_reaped=1
    done
    [ "$any_reaped" = 0 ] && return 0
    sleep 2
    for pid in $candidates; do
        kill -0 "$pid" 2>/dev/null && {
            echo "[supervisor] SIGKILL stale pytest pid=$pid (ignored SIGTERM)" >&2
            kill -KILL "$pid" 2>/dev/null || true
        }
    done
    return 0
}

iteration_begin() {
    reap_stale_pytests
    local current
    current="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
    if [ "$current" != "$BRANCH" ]; then
        quarantine_iteration "$ITER_N" "iteration_begin: HEAD is $current, expected $BRANCH"
        return 1
    fi
    ITER_START_SHA="$(git rev-parse HEAD 2>/dev/null || echo "")"
    ITER_START_AUDIT_LINES="$(wc -l < "$AUDIT_LOG" 2>/dev/null | tr -d ' ')"
    ITER_START_AUDIT_LINES="${ITER_START_AUDIT_LINES:-0}"
    echo "branch=$BRANCH tip=$ITER_START_SHA"
}

# ─── §6.6 B1 branch-invariant verification ───────────────────────────────────
iteration_verify() {
    local iter_n="$1"
    local cur_branch cur_sha audit_now
    cur_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
    cur_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
    if [ "$cur_branch" != "$BRANCH" ]; then
        quarantine_iteration "$iter_n" \
            "branch drifted from $BRANCH to $cur_branch"
        return 1
    fi
    if [ -n "$ITER_START_SHA" ] && [ -n "$cur_sha" ] \
            && ! git merge-base --is-ancestor "$ITER_START_SHA" "$cur_sha" 2>/dev/null; then
        quarantine_iteration "$iter_n" \
            "branch tip rewound below ITER_START_SHA=$ITER_START_SHA"
        return 1
    fi
    audit_now="$(wc -l < "$AUDIT_LOG" 2>/dev/null | tr -d ' ')"
    audit_now="${audit_now:-0}"
    if [ "$audit_now" -gt "$ITER_START_AUDIT_LINES" ]; then
        quarantine_iteration "$iter_n" \
            "post-checkout audit log grew mid-iteration ($ITER_START_AUDIT_LINES → $audit_now); see $AUDIT_LOG"
        return 1
    fi
    return 0
}

# ─── §5.3 quarantine ─────────────────────────────────────────────────────────
quarantine_iteration() {
    local iter_n="$1"
    local reason="$2"
    local ts
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    local current_sha
    current_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
    git diff HEAD > "$QUARANTINE_DIR/${ts}-iter${iter_n}.patch" 2>/dev/null || true
    git diff --cached HEAD > "$QUARANTINE_DIR/${ts}-iter${iter_n}-staged.patch" 2>/dev/null || true
    {
        echo "reason: $reason"
        echo "--- HEAD ---"
        git rev-parse HEAD 2>/dev/null || true
        echo "--- git status ---"
        git status 2>/dev/null || true
        echo "--- reflog tail ---"
        git reflog -n 30 2>/dev/null || true
        echo "--- .git/config (local) ---"
        git config -l --local 2>/dev/null || true
        echo "--- checkout-audit tail ---"
        tail -n 30 "$AUDIT_LOG" 2>/dev/null || true
    } > "$QUARANTINE_DIR/${ts}-iter${iter_n}-reason.txt"
    if [ -n "$current_sha" ] && [ "$current_sha" != "$ITER_START_SHA" ]; then
        local qref="refs/quarantine/${SPEC_SLUG}/${ts}-iter${iter_n}-tip"
        git update-ref "$qref" "$current_sha" 2>/dev/null || true
        # Forensic ref — bypasses pre-push per
        # specs/ralph_wiggum/forensic-ref-pushes.md §4.1.
        git push --quiet --no-verify origin "${qref}:${qref}" 2>/dev/null || true
    fi
    git reset --hard --quiet "$ITER_START_SHA" 2>/dev/null || true
    git push --quiet --force-with-lease origin "$BRANCH" 2>/dev/null || true
    echo "[supervisor] iter=$iter_n QUARANTINED: $reason" >&2
    echo "  branch reset to $ITER_START_SHA" >&2
    echo "  evidence: $QUARANTINE_DIR/${ts}-iter${iter_n}*" >&2
    DRAIN=1
}

# ─── iteration_end (§5.3): R2, R3, WIP or accepted commit, push ──────────────
iteration_end() {
    local iter_n="${1:-?}"

    # R2 commit-count guard.
    local advanced
    advanced="$(git rev-list --count "${ITER_START_SHA}..HEAD" 2>/dev/null || echo 0)"
    if [ "$advanced" -gt "${SUPERVISOR_MAX_AGENT_COMMITS:-1}" ]; then
        quarantine_iteration "$iter_n" \
            "agent advanced branch by $advanced commits (limit=${SUPERVISOR_MAX_AGENT_COMMITS:-1})"
        return 0
    fi

    local dirty
    dirty="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    if [ "${dirty:-0}" -gt 0 ]; then
        local ts
        ts="$(date -u +%Y%m%dT%H%M%SZ)"
        git add -A 2>/dev/null || true

        local idx_files threshold
        idx_files="$(git ls-files 2>/dev/null | wc -l | tr -d ' ')"
        threshold=$(( MAIN_FILE_COUNT / 2 ))
        if [ "$MAIN_FILE_COUNT" -gt 0 ] && [ "$idx_files" -lt "$threshold" ]; then
            quarantine_iteration "$iter_n" \
                "tracked-file count shrank to $idx_files (main=$MAIN_FILE_COUNT threshold=$threshold)"
            return 0
        fi

        # R3 secret scan. The entropy_scanner module is PROJECT-domain (§5
        # security split): if the project ships ${PACKAGE_NAME}.entropy_scanner
        # it runs; otherwise rc=2 (unavailable) degrades to gitleaks-only below.
        local scan_failed=0 scan_rc=0
        conda run -n "$CONDA_ENV_NAME" python -c "
import sys
try:
    from ${PACKAGE_NAME}.entropy_scanner import scan_staged_files
except Exception as e:
    print(f'entropy_scanner unavailable: {e}', file=sys.stderr)
    sys.exit(2)
try:
    findings = scan_staged_files()
except Exception as e:
    print(f'entropy_scanner crashed: {e}', file=sys.stderr)
    sys.exit(2)
if findings:
    for f in findings:
        print(f'  {f.file_path}:{f.line_number}: [{f.finding_type}] {f.matched_text}', file=sys.stderr)
    sys.exit(1)
" >/dev/null 2>&1 || scan_rc=$?
        case "$scan_rc" in
            0) ;;
            1) scan_failed=1
               echo "[supervisor] iter=$iter_n entropy scanner flagged findings on WIP state" >&2 ;;
            *) echo "[supervisor] iter=$iter_n entropy scanner unavailable (rc=$scan_rc); proceeding" >&2 ;;
        esac
        if [ "$scan_failed" = 0 ] && command -v gitleaks >/dev/null 2>&1 \
                && [ -f "$REPO_ROOT/.gitleaks.toml" ]; then
            local gitleaks_rc=0
            gitleaks protect --staged --config "$REPO_ROOT/.gitleaks.toml" --no-banner >/dev/null 2>&1 || gitleaks_rc=$?
            case "$gitleaks_rc" in
                0) ;;
                1) scan_failed=1
                   echo "[supervisor] iter=$iter_n gitleaks flagged findings on WIP state" >&2 ;;
            esac
        fi
        if [ "$scan_failed" = 1 ]; then
            quarantine_iteration "$iter_n" "secret-scan finding on WIP state"
            return 0
        fi

        if git -c commit.gpgsign=false commit --no-verify -q \
                -m "WIP: iter $iter_n $ts" 2>/dev/null; then
            echo "[supervisor] iter=$iter_n wip-commit: $dirty file(s) preserved on $BRANCH"
        else
            echo "[supervisor] iter=$iter_n wip-commit failed; $dirty file(s) will be discarded" >&2
        fi
    fi

    # §5.2 iteration-end push to /sandbox-remote.
    if git push --quiet origin "$BRANCH" 2>/dev/null; then
        PUSH_FAILURES=0
    else
        PUSH_FAILURES=$((PUSH_FAILURES + 1))
        echo "[supervisor] iter=$iter_n sandbox push failed (consecutive=${PUSH_FAILURES})" >&2
        if [ "$PUSH_FAILURES" -ge 3 ]; then
            echo "[supervisor] sandbox push failed 3 consecutive iterations; draining" >&2
            DRAIN=1
        fi
    fi
}

# ─── dry-run short-circuit ───────────────────────────────────────────────────
if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would invoke: claude -p \"\$(cat $RENDERED_PROMPT)\" --max-turns $MAX_TURNS --model $MODEL"
    if [ "$SKIP_PERMISSIONS" = true ]; then
        echo "[dry-run] --dangerously-skip-permissions (sandbox)"
    else
        echo "[dry-run] --permission-mode acceptEdits"
    fi
    DRAIN=0
    exit 0
fi

# ─── build claude flags ──────────────────────────────────────────────────────
CLAUDE_FLAGS=(-p "$(cat "$RENDERED_PROMPT")" --max-turns "$MAX_TURNS" --model "$MODEL" --output-format stream-json)
[ "$VERBOSITY" = "full" ] && CLAUDE_FLAGS+=(--verbose)
if [ "$SKIP_PERMISSIONS" = true ]; then
    CLAUDE_FLAGS+=(--dangerously-skip-permissions)
else
    CLAUDE_FLAGS+=(--permission-mode acceptEdits)
fi

# ─── supervisor loop ─────────────────────────────────────────────────────────
ITER_N=0
MAX_ITERATIONS="${SUPERVISOR_MAX_ITERATIONS:-0}"
cd "$REPO_ROOT"
while :; do
    ITER_N=$((ITER_N + 1))
    iteration_begin || break

    ITER_LOG="$LOG_DIR/iteration_$(date +%s).jsonl"
    echo "=== iteration $ITER_N at $(date)  spec=$SPEC_SLUG  branch=$BRANCH ==="
    echo "=== log=$ITER_LOG ==="

    # Wrap claude in setsid so it becomes its own session/pgid leader;
    # this lets the post-result watcher (§Issue #2 mitigation 1) sweep
    # claude + any orphan BashTool subshells via `kill -SIG -PGID`. The
    # inner wrapper writes its own PID to CLAUDE_PIDFILE BEFORE exec'ing
    # claude — since exec preserves the PID, the published value is the
    # eventual claude PID (== pgid).
    CLAUDE_PID=""
    CLAUDE_PIDFILE="$(mktemp -t supervisor-claude-pid.XXXXXX)"
    if [ -n "${MOCK_CLAUDE_CMD:-}" ]; then
        (
            setsid bash -c 'echo $$ > "$1"; shift; exec bash -c "$@" _' \
                _ "$CLAUDE_PIDFILE" "$MOCK_CLAUDE_CMD" \
                2>&1 | tee "$ITER_LOG"
        ) &
    else
        (
            setsid bash -c 'echo $$ > "$1"; shift; exec claude "$@"' \
                _ "$CLAUDE_PIDFILE" "${CLAUDE_FLAGS[@]}" \
                2>&1 | tee "$ITER_LOG" | jq -r '
              if .type == "assistant" then
                .message.content[]? | select(.type == "text") | .text
              else empty end'
        ) &
    fi
    PIPE_PID=$!
    # Wait briefly (≤ 2 s) for the wrapper to publish its PID before exec.
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -s "$CLAUDE_PIDFILE" ] && break
        sleep 0.2
    done
    CLAUDE_PID="$(cat "$CLAUDE_PIDFILE" 2>/dev/null | tr -d ' \n')"
    rm -f "$CLAUDE_PIDFILE"
    if [ -n "$CLAUDE_PID" ]; then
        start_post_result_watcher "$ITER_LOG" "$CLAUDE_PID"
    else
        echo "[supervisor] warning: failed to capture claude PID within 2s; post-result watcher not started" >&2
    fi
    wait "$PIPE_PID" 2>/dev/null || true
    stop_post_result_watcher
    CLAUDE_PID=""

    iteration_verify "$ITER_N" || { break; }
    iteration_end "$ITER_N"

    # Completion-drain quorum (specs/ralph_wiggum/completion-drain.md §3):
    # count consecutive iterations where the per-slug drain marker is
    # present; fire DRAIN=1 on quorum. The agent's opening-clause delete
    # (§3.1a) ensures a stale marker from a prior loop is removed before
    # the first vote can be counted.
    if _drain_marker_present; then
        DRAIN_VOTES=$((DRAIN_VOTES + 1))
        echo "[supervisor] iter=$ITER_N drain-marker observed (vote ${DRAIN_VOTES}/${SUPERVISOR_DRAIN_QUORUM})"
        if [ "$DRAIN_VOTES" -ge "$SUPERVISOR_DRAIN_QUORUM" ]; then
            echo "[supervisor] quorum-${SUPERVISOR_DRAIN_QUORUM} drain fire — exiting cleanly"
            DRAIN=1
        fi
    else
        DRAIN_VOTES=0
    fi

    if [ "$DRAIN" = 1 ]; then
        break
    fi
    if [ "$MAX_ITERATIONS" -gt 0 ] && [ "$ITER_N" -ge "$MAX_ITERATIONS" ]; then
        break
    fi
    sleep "$SLEEP_BETWEEN"
done

# ─── Pattern A′ post-loop reminder (SPEC_development_workflow.md §6.3) ───────
# When a Ralph loop drains, the operator extracts the sandbox branch into a
# feature/ralph-<slug> PR per SPEC §7.1. Under Pattern A′ (HPC-driven CI,
# 2026-05-25+), that PR needs an explicit hpc/ci_pr.sh submission for the
# `hpc-ci` status check to turn over — Actions no longer fire.
#
# This banner is informational only; the supervisor exits with its normal
# status. Suppress with SUPERVISOR_QUIET_PR_REMINDER=1.

if [ "${SUPERVISOR_QUIET_PR_REMINDER:-0}" != "1" ]; then
    echo ""
    echo "═══════════════════════════════════════════════════════════════════════"
    echo "  Pattern A′ reminder — HPC CI is now the PR gate"
    echo "═══════════════════════════════════════════════════════════════════════"
    if [ "$DRAIN" = 1 ]; then
        echo "  Drain quorum reached. After extracting ralph/${SPEC} into a"
        echo "  feature/ralph-${SPEC} PR (per SPEC_development_workflow.md §7.1),"
    else
        echo "  Loop exited without drain. After preparing the PR branch,"
    fi
    echo "  the PR's hpc-ci status will NOT be set automatically — Actions are"
    echo "  disabled under Pattern A′. From the macOS host primary clone:"
    echo ""
    echo "      bash hpc/ci_pr.sh feature/ralph-${SPEC}"
    echo ""
    echo "  This load-balances between CHPC tier1_cpu and RIS general-cpu, submits"
    echo "  a SLURM job, and posts pending → success|failure to GitHub via the"
    echo "  free Statuses API. Add --gpu for GPU-touching specs."
    echo ""
    echo "  Suppress this banner: SUPERVISOR_QUIET_PR_REMINDER=1"
    echo "═══════════════════════════════════════════════════════════════════════"
fi
