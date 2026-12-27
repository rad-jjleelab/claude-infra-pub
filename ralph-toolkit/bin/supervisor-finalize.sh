#!/usr/bin/env bash
# supervisor-finalize.sh — host-side driver for Ralph supervisor output.
#
# Runs ON THE HOST PRIMARY CLONE.  Refuses to run inside the devcontainer
# sandbox (the container has no `origin` / `hpc` credentials and no
# privilege to publish to GitHub or CHPC).
#
# Per specs/ralph_wiggum/supervisor.md §2.2 + §14.2.  Operates against
# `ralph/<slug>` as seen from the host-side `sandbox` remote (the bare
# repo).  Under Path B (current topology, pre-P2), `sandbox` is not yet
# wired; this tool falls back to operating on `origin` / `hpc` / the
# local repo's refs/quarantine/* and refs/supervisor-logs/*.
#
# Actions:
#   --status     (default)  Branch presence on sandbox/origin, commits
#                           ahead/behind main, recent ralph/<slug>
#                           subjects, container flock holder, quarantine
#                           and log-ref summary.  Read-only; exit 0.
#   --validate              Sanity-check the host environment for the
#                           destructive actions (sandbox remote URL,
#                           ralph/<slug> presence, .supervisor/ state).
#   --flip-spec <new-slug>  Move .supervisor/<old>/ → .supervisor/<new>/.
#                           Used when an operator renames a spec.
#   --merge                 Fetch sandbox/ralph/<slug>; fast-forward
#                           local main to origin/main (unless
#                           --no-fetch-origin); merge ralph into main
#                           with --no-ff; push main to origin and hpc;
#                           delete the ref from sandbox.
#   --push                  Fetch sandbox/ralph/<slug>; push to origin
#                           and hpc; retain on sandbox.
#   --discard               Delete the ref from sandbox; remove
#                           .supervisor/<slug>/.  Primary checkout
#                           untouched.
#   --fetch-logs            Fetch refs/supervisor-logs/<slug>/* from
#                           sandbox; extract the most recent tar.gz to
#                           .supervisor/<slug>/recovered-logs/.
#   --clean-drain           Remove the drain-marker file(s).  With
#                           --spec X, clears .supervisor/X/drain-on-complete
#                           plus the legacy .supervisor/drain-on-complete.
#                           Without --spec, sweeps every per-slug marker
#                           AND the legacy path.  Slug-agnostic; safe to
#                           run before launching a fresh loop.
#   --sync-sandbox          Push local main (and, when --spec is given,
#                           ralph/<slug>) to the sandbox bare.  Idempotent
#                           cousin of the post-commit auto-push, useful
#                           when commits arrived via a route that did not
#                           fire the hook (rebase tools, fresh clone,
#                           transient post-commit failure).
#   --no-fetch-origin       (--merge only) Skip the origin/main fetch +
#                           fast-forward step.  Use for offline merges
#                           where reaching origin is impossible.  The
#                           subsequent `git push origin main` may then
#                           fail if main is stale; recovery is the
#                           operator's responsibility.
#   --allow-deletions       (--merge only) Bypass the
#                           scripts/check_drain_deletions.sh pre-flight.
#                           Use only after manually auditing the
#                           conflict list — the check exists to catch
#                           the case where a ralph iteration silently
#                           deletes a host-only file post-(merge-base).
#   --help                  Print this banner.
#
# All destructive actions (--merge, --push, --discard, --flip-spec) are
# refused while the container holds the supervisor flock — detected via
# refs/sandbox-lock/<slug> on the bare (P2) or .supervisor/<slug>/owner.txt
# (P1 fallback).
#
# Exit codes (per supervisor.md §14.2):
#   0  Success
#   1  Inside container, OR not in host primary clone
#   2  Flag parse error
#   3  Live sandbox-lock ref found (destructive action refused)
#   4  --validate found a fatal divergence (e.g., sandbox/main behind
#      local main and not fast-forwardable; stale drain marker present)
#   5  `sandbox` remote missing or misconfigured (when destructive op needs it)
#   6  `ralph/<slug>` not on sandbox (when destructive op needs it)
#   7  `--merge` aborted because local main could not be brought into
#      fast-forward sync with origin/main (fetch failure or divergence)
#   8  `--sync-sandbox` push to sandbox failed (network / hook rejection)
#   9  `--merge` aborted by scripts/check_drain_deletions.sh — ralph
#      branch would delete a file host modified post-(merge-base).
#      Audit the conflict list and re-run with --allow-deletions, or
#      first cherry-pick a restoration commit onto ralph/<slug>.
#
# Concurrency (MULTI_LOOP_PLAN.md B3 mitigation, landed 2026-05-16):
#   --merge and --sync-sandbox acquire an exclusive advisory flock on
#   .supervisor/finalize.lock for the duration of the action. Concurrent
#   invocations against different slugs would otherwise race on the
#   shared `main` ref — both fetch origin/main, both merge their
#   sandbox/ralph/<slug> on top, both push, and the second push fails
#   non-fast-forward, leaving the operator mid-merge with no clean
#   recovery point. The lock serializes finalizes on a single host
#   primary clone. Read-only actions (--status, --validate, --fetch-logs,
#   --flip-spec, --discard, --push, --clean-drain) do NOT acquire the
#   lock because they do not touch the shared main ref.

set -euo pipefail

# --- Container guard (specs/ralph_wiggum/supervisor.md §14.2 SB6) ---
if [ "${BRAINSMASH_HOST_PROFILE:-}" = "devcontainer" ]; then
    echo "ERROR: supervisor-finalize.sh MUST run on the host, not inside the devcontainer." >&2
    echo "  BRAINSMASH_HOST_PROFILE=devcontainer detected." >&2
    exit 1
fi

# --- Parse flags ---
ACTION=""
SPEC=""
NEW_SLUG=""
FORCE=false
NO_FETCH_ORIGIN=false
ALLOW_DELETIONS=false

_usage() {
    sed -n '2,/^set -euo pipefail/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --status)        ACTION="status"; shift ;;
        --validate)      ACTION="validate"; shift ;;
        --flip-spec)     ACTION="flip-spec"; shift; NEW_SLUG="${1:-}"; [ -z "$NEW_SLUG" ] && { echo "ERROR: --flip-spec requires <new-slug>" >&2; exit 2; }; shift ;;
        --merge)         ACTION="merge"; shift ;;
        --push)          ACTION="push"; shift ;;
        --discard)       ACTION="discard"; shift ;;
        --fetch-logs)    ACTION="fetch-logs"; shift ;;
        --clean-drain)   ACTION="clean-drain"; shift ;;
        --sync-sandbox)  ACTION="sync-sandbox"; shift ;;
        --spec)          shift; SPEC="${1:?--spec requires <path-or-slug>}"; shift ;;
        --spec=*)        SPEC="${1#--spec=}"; shift ;;
        --force)         FORCE=true; shift ;;
        --no-fetch-origin) NO_FETCH_ORIGIN=true; shift ;;
        --allow-deletions) ALLOW_DELETIONS=true; shift ;;
        --help|-h)       _usage; exit 0 ;;
        *)               echo "ERROR: unknown flag '$1'" >&2; exit 2 ;;
    esac
done

# Default action.
[ -z "$ACTION" ] && ACTION="status"

# --- Slug derivation (mirrors supervisor.sh::_supervisor_slug) ---
_derive_slug() {
    local raw="$1"
    [ -z "$raw" ] && raw="default"
    raw="$(basename "$raw")"
    raw="${raw%.md}"
    raw="${raw#SPEC_}"
    [ -z "$raw" ] && raw="default"
    printf '%s' "$raw"
}

# Resolve slug: --spec wins; else infer from PROMPT.md's IMPLEMENTATION_PLAN line.
_resolve_slug() {
    if [ -n "$SPEC" ]; then
        _derive_slug "$SPEC"
        return
    fi
    if [ -f "PROMPT.md" ]; then
        local plan
        plan="$(grep -oE '`IMPLEMENTATION_PLAN`[[:space:]]*=[[:space:]]*`[^`]+`' PROMPT.md \
            | head -1 \
            | sed -E 's/^.*=[[:space:]]*`([^`]+)`.*$/\1/')"
        if [ -n "$plan" ]; then
            _derive_slug "$plan"
            return
        fi
    fi
    _derive_slug "default"
}

SLUG="$(_resolve_slug)"

# --- Repo / remote sanity ---
_in_git_repo() {
    git rev-parse --git-dir >/dev/null 2>&1
}

if ! _in_git_repo; then
    echo "ERROR: supervisor-finalize.sh must run inside a git clone." >&2
    exit 1
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

# --- Finalize lock (MULTI_LOOP_PLAN.md B3 mitigation) -----------------------
# Acquired by --merge and --sync-sandbox; not by read-only actions or by
# actions that don't touch the shared main ref. Pattern mirrors
# hpc/push.sh's per-target lock: exec opens fd 9 in this shell, a Python
# subprocess flocks the inherited fd, and the lock is released when the
# parent shell exits (any cause, including SIGKILL) via kernel fd
# closure. Python is used because macOS lacks /usr/bin/flock by default.
FINALIZE_LOCK_FILE="${REPO_ROOT}/.supervisor/finalize.lock"

_acquire_finalize_lock() {
    local lockdir
    lockdir="$(dirname "$FINALIZE_LOCK_FILE")"
    mkdir -p "$lockdir"
    # Open fd 9 in this shell pointing at the lockfile. The shell holds
    # the open file description from this point forward; the Python
    # subprocess inherits the fd and calls flock on it.
    exec 9>"$FINALIZE_LOCK_FILE"
    if ! python3 -c "import fcntl,sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)" 9 2>/dev/null; then
        echo "[finalize] another supervisor-finalize.sh holds ${FINALIZE_LOCK_FILE}; waiting..." >&2
        python3 -c "import fcntl,sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX)" 9
    fi
    echo "[finalize] acquired finalize lock (held until exit)" >&2
}

_remote_exists() {
    git config --get "remote.${1}.url" >/dev/null 2>&1
}

_sandbox_url() {
    git config --get remote.sandbox.url 2>/dev/null || true
}

# --- HPC remote fan-out ---
# Push the given refspec to every configured HPC-class remote, with failure
# isolation: a network outage or auth issue on one cluster (e.g. RIS) must
# NOT abort the push to the other (e.g. CHPC). Non-existent remotes are
# silently skipped. Returns 0 if at least one push succeeded, 1 if every
# attempted push failed (no remotes configured → 0, treated as no-op).
#
# Iterates over chpc, ris, hpc — the legacy 'hpc' name remains in the list
# so pre-migration repos keep working. Once setup_remotes.sh has run for
# each target and the legacy 'hpc' remote has been removed (or migrated),
# this loop converges to the {chpc, ris} pair.
_push_all_hpc_remotes() {
    local refspec="$1"
    local label="${2:-$refspec}"
    local pushed=0
    local attempted=0
    local failures=()

    local remote
    for remote in chpc ris hpc; do
        _remote_exists "$remote" || continue
        attempted=$((attempted + 1))
        if git push "$remote" "$refspec"; then
            echo "  ✓ pushed ${label} → ${remote}"
            pushed=$((pushed + 1))
        else
            echo "  ✗ FAILED push ${label} → ${remote} (continuing to next remote)"
            failures+=("$remote")
        fi
    done

    if [[ $attempted -eq 0 ]]; then
        echo "  (no HPC-class remotes configured — nothing to fan out)"
        return 0
    fi
    if [[ ${#failures[@]} -gt 0 ]]; then
        echo "  WARNING: ${#failures[@]}/${attempted} HPC remote push(es) failed: ${failures[*]}"
        echo "           Re-run finalize after resolving, or push manually:"
        echo "             git push <remote> ${refspec}"
    fi
    [[ $pushed -gt 0 ]] && return 0 || return 1
}

# --- Liveness detection (supervisor.md §14.2) ---
# Primary signal: refs/sandbox-lock/<slug> on the sandbox bare (P2).
# Fallback: .supervisor/<slug>/owner.txt or .supervisor/<slug>/pid (P1).
_lock_holder() {
    local slug="$1"
    local lock_ref="refs/sandbox-lock/${slug}"
    if _remote_exists sandbox; then
        local lock_sha
        lock_sha="$(git ls-remote sandbox "$lock_ref" 2>/dev/null | awk '{print $1}')"
        if [ -n "$lock_sha" ]; then
            printf 'sandbox/%s @ %s' "$lock_ref" "$lock_sha"
            return 0
        fi
    fi
    if [ -f ".supervisor/${slug}/pid" ]; then
        local pid
        pid="$(cat ".supervisor/${slug}/pid" 2>/dev/null || echo)"
        if [ -n "$pid" ]; then
            printf 'host pid %s (.supervisor/%s/pid)' "$pid" "$slug"
            return 0
        fi
    fi
    return 1
}

_refuse_if_locked() {
    local slug="$1"
    local holder
    if holder="$(_lock_holder "$slug")"; then
        echo "ERROR: container holds the supervisor lock for slug '${slug}': ${holder}" >&2
        echo "  Wait for the supervisor to exit, or use --force after confirming the lock is stale." >&2
        if [ "$FORCE" != true ]; then
            exit 3
        fi
        echo "  --force given; proceeding despite live lock." >&2
    fi
}

# --- Drain marker helpers (per-slug + legacy slug-agnostic) -----------------
# The canonical marker path is .supervisor/<slug>/drain-on-complete (per-slug);
# .supervisor/drain-on-complete is the legacy slug-agnostic path retained as
# a fallback. Helpers here always handle BOTH so cleanup, status reporting,
# and validation cannot accidentally leave one path stale while sweeping the
# other.

_drain_marker_per_slug_path() {
    printf '.supervisor/%s/drain-on-complete' "$1"
}

_drain_marker_legacy_path() {
    printf '.supervisor/drain-on-complete'
}

# Print "absent" or "<path> (mtime <iso-ts>)" for a given file.
_describe_marker() {
    local p="$1"
    if [ -f "$p" ]; then
        local mt
        mt="$(date -u -r "$p" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
              || stat -c '%y' "$p" 2>/dev/null \
              || echo '<unknown>')"
        printf '%s (mtime %s)' "$p" "$mt"
    else
        printf 'absent'
    fi
}

# Returns 0 if any drain marker (per-slug or legacy) exists for this slug.
_drain_marker_present() {
    local slug="$1"
    [ -f "$(_drain_marker_per_slug_path "$slug")" ] || [ -f "$(_drain_marker_legacy_path)" ]
}

# Sweeps both marker paths for a given slug. Quiet on absence.
_clean_drain_markers_for_slug() {
    local slug="$1"
    rm -f "$(_drain_marker_per_slug_path "$slug")" "$(_drain_marker_legacy_path)" 2>/dev/null || true
}

# --- Sandbox/main delta helpers ---------------------------------------------
# `git push sandbox main` is automatic via hooks/post-commit on the host.
# When the hook didn't fire (rebase tools, fresh clone, transient failure),
# sandbox/main lags local main and the next supervisor iteration sees stale
# infrastructure. These helpers let --status report the gap and --validate
# refuse to proceed when divergence is fatal.

_sandbox_main_sha() {
    if ! _remote_exists sandbox; then
        echo ""
        return
    fi
    git ls-remote sandbox refs/heads/main 2>/dev/null | awk '{print $1}'
}

# Prints one of: "synced", "ahead N", "behind N", "diverged",
# "no-sandbox", "no-local-main", "no-sandbox-main".
_sandbox_main_delta() {
    local local_sha sandbox_sha
    if ! _remote_exists sandbox; then
        echo "no-sandbox"
        return
    fi
    local_sha="$(git rev-parse --verify --quiet main 2>/dev/null)"
    [ -n "$local_sha" ] || { echo "no-local-main"; return; }
    sandbox_sha="$(_sandbox_main_sha)"
    [ -n "$sandbox_sha" ] || { echo "no-sandbox-main"; return; }
    if [ "$local_sha" = "$sandbox_sha" ]; then
        echo "synced"
        return
    fi
    # Need both objects locally to compute ahead/behind.
    if ! git cat-file -e "$sandbox_sha" 2>/dev/null; then
        git fetch --quiet sandbox main 2>/dev/null || true
    fi
    if ! git cat-file -e "$sandbox_sha" 2>/dev/null; then
        echo "diverged"
        return
    fi
    local ahead behind
    ahead="$(git rev-list --count "${sandbox_sha}..${local_sha}" 2>/dev/null || echo 0)"
    behind="$(git rev-list --count "${local_sha}..${sandbox_sha}" 2>/dev/null || echo 0)"
    if [ "$ahead" -gt 0 ] && [ "$behind" -gt 0 ]; then
        echo "diverged"
    elif [ "$ahead" -gt 0 ]; then
        echo "ahead $ahead"
    elif [ "$behind" -gt 0 ]; then
        echo "behind $behind"
    else
        echo "synced"
    fi
}

# ---------------------------------------------------------------------------
# Action: --status
# ---------------------------------------------------------------------------
_action_status() {
    local slug="$1"
    local sandbox_url ralph_branch ahead_main behind_main holder
    sandbox_url="$(_sandbox_url)"
    ralph_branch="ralph/${slug}"

    echo "── supervisor-finalize.sh --status ──"
    echo "  spec slug             : ${slug}"
    echo "  repo root             : ${REPO_ROOT}"
    echo "  sandbox remote        : ${sandbox_url:-<not configured>}"
    if _remote_exists origin; then
        echo "  origin remote         : $(git config --get remote.origin.url)"
    else
        echo "  origin remote         : <not configured>"
    fi
    local _hpc_remote_listed=0
    local _rname
    for _rname in chpc ris hpc; do
        if _remote_exists "$_rname"; then
            printf "  %-22s: %s\n" "${_rname} remote" "$(git config --get remote.${_rname}.url)"
            _hpc_remote_listed=1
        fi
    done
    if [[ $_hpc_remote_listed -eq 0 ]]; then
        echo "  hpc remote(s)         : <none configured>"
    fi

    echo
    echo "── ralph branch presence ──"
    if _remote_exists sandbox; then
        if git ls-remote sandbox "refs/heads/${ralph_branch}" 2>/dev/null | grep -q .; then
            echo "  sandbox/${ralph_branch} : present"
        else
            echo "  sandbox/${ralph_branch} : ABSENT"
        fi
    fi
    if _remote_exists origin; then
        if git ls-remote origin "refs/heads/${ralph_branch}" 2>/dev/null | grep -q .; then
            echo "  origin/${ralph_branch}  : present"
        else
            echo "  origin/${ralph_branch}  : ABSENT"
        fi
    fi

    echo
    echo "── commits ahead/behind main ──"
    git fetch --quiet sandbox "${ralph_branch}" 2>/dev/null || true
    git fetch --quiet origin main 2>/dev/null || true
    local main_ref="origin/main"
    if ! git rev-parse --verify "$main_ref" >/dev/null 2>&1; then
        main_ref="main"
    fi
    local ralph_ref=""
    if _remote_exists sandbox && git rev-parse --verify "sandbox/${ralph_branch}" >/dev/null 2>&1; then
        ralph_ref="sandbox/${ralph_branch}"
    elif git rev-parse --verify "$ralph_branch" >/dev/null 2>&1; then
        ralph_ref="$ralph_branch"
    fi
    if [ -n "$ralph_ref" ] && git rev-parse --verify "$main_ref" >/dev/null 2>&1; then
        ahead_main="$(git rev-list --count "${main_ref}..${ralph_ref}" 2>/dev/null || echo ?)"
        behind_main="$(git rev-list --count "${ralph_ref}..${main_ref}" 2>/dev/null || echo ?)"
        echo "  ${ralph_ref}  ahead ${ahead_main}, behind ${behind_main} of ${main_ref}"
    else
        echo "  (ralph/<slug> or main not found locally; cannot compute ahead/behind)"
    fi

    echo
    echo "── recent commits on ralph/${slug} not on main ──"
    if [ -n "$ralph_ref" ]; then
        git log --oneline --max-count=10 "${main_ref}..${ralph_ref}" 2>/dev/null \
            | sed 's/^/  /' \
            || echo "  (no commits ahead of main)"
    fi

    echo
    echo "── liveness ──"
    if holder="$(_lock_holder "$slug")"; then
        echo "  LIVE LOCK: ${holder}"
    else
        echo "  no live lock detected"
    fi

    echo
    echo "── forensic refs (local) ──"
    local q_count log_count latest_log
    q_count="$(git for-each-ref --format='%(refname)' "refs/quarantine/${slug}/*" 2>/dev/null | wc -l | tr -d ' ')"
    log_count="$(git for-each-ref --format='%(refname)' "refs/supervisor-logs/${slug}/*" 2>/dev/null | wc -l | tr -d ' ')"
    latest_log="$(git for-each-ref --sort=-creatordate --format='%(refname)' "refs/supervisor-logs/${slug}/*" 2>/dev/null | head -1)"
    echo "  refs/quarantine/${slug}/*       : ${q_count}"
    echo "  refs/supervisor-logs/${slug}/*  : ${log_count}"
    [ -n "$latest_log" ] && echo "  most recent log ref           : ${latest_log}"

    echo
    echo "── .supervisor state ──"
    if [ -d ".supervisor/${slug}" ]; then
        echo "  .supervisor/${slug}/  exists ($(find ".supervisor/${slug}" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ') entries)"
        if [ -d ".supervisor/${slug}/quarantine" ]; then
            local qfiles
            qfiles="$(find ".supervisor/${slug}/quarantine" -name '*-reason.txt' 2>/dev/null | wc -l | tr -d ' ')"
            echo "    quarantine snapshots         : ${qfiles}"
        fi
    else
        echo "  .supervisor/${slug}/  absent"
    fi

    echo
    echo "── drain marker ──"
    echo "  per-slug ($(_drain_marker_per_slug_path "$slug")) : $(_describe_marker "$(_drain_marker_per_slug_path "$slug")")"
    echo "  legacy   ($(_drain_marker_legacy_path))           : $(_describe_marker "$(_drain_marker_legacy_path)")"
    if _drain_marker_present "$slug" && ! _lock_holder "$slug" >/dev/null; then
        echo "  WARN: marker present without a live lock — a fresh supervisor"
        echo "        for this slug will count a drain vote on iteration 1."
        echo "        Clear with: ./supervisor-finalize.sh --clean-drain --spec ${slug}"
    fi

    echo
    echo "── sandbox sync (main) ──"
    local s_main local_main delta
    local_main="$(git rev-parse --verify --quiet main 2>/dev/null || echo)"
    s_main="$(_sandbox_main_sha)"
    delta="$(_sandbox_main_delta)"
    if [ -n "$local_main" ]; then
        echo "  local main         : ${local_main:0:12}"
    else
        echo "  local main         : <absent>"
    fi
    if [ -n "$s_main" ]; then
        echo "  sandbox/main       : ${s_main:0:12}"
    else
        echo "  sandbox/main       : <absent>"
    fi
    case "$delta" in
        synced)            echo "  delta              : ✓ in sync" ;;
        ahead\ *)          echo "  delta              : LOCAL ahead by ${delta#ahead } commit(s) — run --sync-sandbox" ;;
        behind\ *)         echo "  delta              : LOCAL behind by ${delta#behind } commit(s) — investigate before --sync-sandbox" ;;
        diverged)          echo "  delta              : DIVERGED — reconcile by hand before --sync-sandbox" ;;
        no-sandbox)        echo "  delta              : sandbox remote not configured" ;;
        no-local-main)     echo "  delta              : local main not present" ;;
        no-sandbox-main)   echo "  delta              : sandbox has no main ref yet" ;;
        *)                 echo "  delta              : $delta" ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# Action: --validate
# ---------------------------------------------------------------------------
_action_validate() {
    local slug="$1"
    local rc=0
    echo "── supervisor-finalize.sh --validate ──"
    if _remote_exists sandbox; then
        echo "  sandbox remote configured: $(git config --get remote.sandbox.url)"
    else
        echo "  WARN: sandbox remote not configured (P2 not yet landed)"
    fi
    if _remote_exists origin; then
        echo "  origin remote configured: $(git config --get remote.origin.url)"
    else
        echo "  ERROR: origin remote missing"
        rc=1
    fi
    local _hpc_remote_listed=0
    local _rname
    for _rname in chpc ris hpc; do
        if _remote_exists "$_rname"; then
            echo "  ${_rname} remote configured: $(git config --get remote.${_rname}.url)"
            _hpc_remote_listed=1
        fi
    done
    if [[ $_hpc_remote_listed -eq 0 ]]; then
        echo "  WARN: no HPC-class remote (chpc/ris/hpc) configured — --merge cannot fan out to HPC"
    fi
    if _lock_holder "$slug" >/dev/null; then
        echo "  WARN: supervisor lock currently held — destructive ops will refuse"
    else
        echo "  no live lock"
    fi

    # Stale drain marker check — fatal IFF marker present AND no live lock
    # (lock-holding supervisor may legitimately have written the marker
    # mid-loop). Without a live lock, any marker is a leftover that will
    # mis-vote the next supervisor run for this slug.
    if _drain_marker_present "$slug"; then
        if _lock_holder "$slug" >/dev/null; then
            echo "  drain marker present (lock is live; marker likely written by current loop)"
        else
            echo "  ERROR: stale drain marker present without a live lock" >&2
            echo "    per-slug : $(_describe_marker "$(_drain_marker_per_slug_path "$slug")")" >&2
            echo "    legacy   : $(_describe_marker "$(_drain_marker_legacy_path)")" >&2
            echo "    A fresh supervisor for slug '$slug' will count a drain vote on iteration 1." >&2
            echo "    Clear with: ./supervisor-finalize.sh --clean-drain --spec ${slug}" >&2
            rc=4
        fi
    else
        echo "  no drain marker"
    fi

    # Sandbox/main delta — fail if local is behind or diverged (operator
    # needs to reconcile by hand). LOCAL ahead is recoverable via
    # --sync-sandbox; surface as a warning, not a failure, so --validate
    # can be used as a pre-launch gate that auto-suggests the fix.
    local delta
    delta="$(_sandbox_main_delta)"
    case "$delta" in
        synced)
            echo "  sandbox/main in sync with local main" ;;
        ahead\ *)
            echo "  WARN: local main is ahead of sandbox/main by ${delta#ahead }; run --sync-sandbox" ;;
        behind\ *)
            echo "  ERROR: local main is BEHIND sandbox/main by ${delta#behind }; investigate before sync" >&2
            rc=4 ;;
        diverged)
            echo "  ERROR: local main and sandbox/main have DIVERGED; reconcile by hand" >&2
            rc=4 ;;
        no-sandbox)
            echo "  WARN: sandbox remote not configured; cannot compute main delta" ;;
        no-local-main)
            echo "  ERROR: local main not present" >&2
            rc=4 ;;
        no-sandbox-main)
            echo "  WARN: sandbox has no main ref yet — run --sync-sandbox to seed it" ;;
    esac

    return "$rc"
}

# ---------------------------------------------------------------------------
# Action: --flip-spec
# ---------------------------------------------------------------------------
_action_flip_spec() {
    local old_slug="$1"
    local new_slug="$2"
    _refuse_if_locked "$old_slug"
    _refuse_if_locked "$new_slug"
    if [ ! -d ".supervisor/${old_slug}" ]; then
        echo "ERROR: .supervisor/${old_slug}/ does not exist" >&2
        exit 5
    fi
    if [ -d ".supervisor/${new_slug}" ]; then
        echo "ERROR: .supervisor/${new_slug}/ already exists; refusing to overwrite" >&2
        exit 5
    fi
    mv ".supervisor/${old_slug}" ".supervisor/${new_slug}"
    # Sweep both drain marker paths (the per-slug move just above
    # already moved .supervisor/<old>/drain-on-complete to <new>/, so
    # the per-slug clean here is a no-op for the current marker; it
    # nonetheless guards against an old marker file that was leftover
    # under the new slug name from an earlier loop, plus the legacy
    # slug-agnostic path).
    _clean_drain_markers_for_slug "$new_slug"
    echo "✓ moved .supervisor/${old_slug}/ → .supervisor/${new_slug}/"
    echo "  Note: refs/quarantine/${old_slug}/* and refs/supervisor-logs/${old_slug}/*"
    echo "        are NOT moved.  Use \`git update-ref\` if you need to relocate them."
    return 0
}

# ---------------------------------------------------------------------------
# Action: --merge
# ---------------------------------------------------------------------------
_action_merge() {
    local slug="$1"
    local ralph_branch="ralph/${slug}"
    local main_before main_after advance_count
    _refuse_if_locked "$slug"
    # MULTI_LOOP_PLAN B3: serialize finalizes against the shared main ref.
    _acquire_finalize_lock
    if ! _remote_exists sandbox; then
        echo "ERROR: sandbox remote missing — --merge requires the Path A′ bridge (P2)." >&2
        exit 5
    fi
    git fetch sandbox "$ralph_branch" 2>&1 || { echo "ERROR: fetch sandbox/$ralph_branch failed" >&2; exit 6; }
    if ! git rev-parse --verify "sandbox/$ralph_branch" >/dev/null 2>&1; then
        echo "ERROR: sandbox/$ralph_branch not present after fetch" >&2
        exit 6
    fi

    # Pre-flight: refuse to merge when ralph would delete a host-modified
    # file post-(merge-base).  Operator override: --allow-deletions.
    # The check uses local refs only; no further network round-trip.
    local check_script="$(dirname "$0")/scripts/check_drain_deletions.sh"
    if [ -x "$check_script" ]; then
        if [ "$ALLOW_DELETIONS" = true ]; then
            echo "  --allow-deletions: skipping pre-drain deletion check"
        else
            echo "── pre-drain deletion check ──"
            if ! "$check_script" main "sandbox/$ralph_branch"; then
                echo "  to override after audit: re-run with --allow-deletions" >&2
                exit 9
            fi
        fi
    else
        echo "  WARN: $check_script not found or not executable; skipping deletion check"
    fi

    git checkout main

    # Sync local main with origin/main via fast-forward before merging
    # ralph onto it.  Without this, a stale local main produces a merge
    # commit on top of an outdated base, and the subsequent
    # `git push origin main` is rejected as non-fast-forward — leaving
    # the operator mid-merge with no clean recovery point.  Always
    # --ff-only: a divergence on main is an anomaly that must be
    # resolved by hand, not absorbed silently.
    if [ "$NO_FETCH_ORIGIN" = true ]; then
        echo "  --no-fetch-origin: skipping origin/main fast-forward sync"
    elif _remote_exists origin; then
        main_before="$(git rev-parse main)"
        if ! git fetch origin main; then
            echo "ERROR: git fetch origin main failed — origin unreachable?" >&2
            echo "  Re-run with --no-fetch-origin to skip the sync (offline mode)." >&2
            exit 7
        fi
        if ! git merge --ff-only origin/main; then
            echo "ERROR: local main has diverged from origin/main (not fast-forwardable)." >&2
            echo "  Reconcile manually before re-running --merge." >&2
            exit 7
        fi
        main_after="$(git rev-parse main)"
        if [ "$main_before" = "$main_after" ]; then
            echo "  main already current with origin/main"
        else
            advance_count="$(git rev-list --count "${main_before}..${main_after}")"
            echo "  advanced main: ${main_before:0:7} → ${main_after:0:7} (${advance_count} commits)"
        fi
    else
        echo "  origin remote not configured; skipping origin/main sync"
    fi

    git merge --no-ff "sandbox/$ralph_branch" -m "Merge ralph/${slug} autonomous loop"
    if _remote_exists origin; then
        git push origin main
    fi
    _push_all_hpc_remotes main "main"
    git push sandbox ":${ralph_branch}" 2>&1 || true
    rm -rf ".supervisor/${slug}"
    # rm -rf above already removed .supervisor/<slug>/drain-on-complete,
    # but the legacy slug-agnostic path is global; sweep it here so a
    # successful merge leaves no drain residue for the next loop.
    _clean_drain_markers_for_slug "$slug"
    echo "✓ merged sandbox/${ralph_branch} → main; ralph branch deleted from sandbox; .supervisor/${slug}/ removed"
    return 0
}

# ---------------------------------------------------------------------------
# Action: --push
# ---------------------------------------------------------------------------
_action_push() {
    local slug="$1"
    local ralph_branch="ralph/${slug}"
    _refuse_if_locked "$slug"
    if ! _remote_exists sandbox; then
        echo "ERROR: sandbox remote missing — --push expects the Path A′ bridge (P2)." >&2
        exit 5
    fi
    git fetch sandbox "$ralph_branch" 2>&1 || { echo "ERROR: fetch sandbox/$ralph_branch failed" >&2; exit 6; }
    if _remote_exists origin; then
        git push origin "refs/remotes/sandbox/${ralph_branch}:refs/heads/${ralph_branch}"
    fi
    _push_all_hpc_remotes \
        "refs/remotes/sandbox/${ralph_branch}:refs/heads/${ralph_branch}" \
        "${ralph_branch}"
    echo "✓ pushed ralph/${slug} to origin + all HPC remotes; sandbox copy retained"
    return 0
}

# ---------------------------------------------------------------------------
# Action: --discard
# ---------------------------------------------------------------------------
_action_discard() {
    local slug="$1"
    local ralph_branch="ralph/${slug}"
    _refuse_if_locked "$slug"
    if _remote_exists sandbox; then
        git push sandbox ":${ralph_branch}" 2>&1 || true
        echo "  deleted sandbox/${ralph_branch} (if it existed)"
    fi
    rm -rf ".supervisor/${slug}"
    # rm -rf above already removed .supervisor/<slug>/drain-on-complete;
    # also sweep the legacy slug-agnostic marker so a discarded loop
    # leaves no drain residue.
    _clean_drain_markers_for_slug "$slug"
    echo "✓ .supervisor/${slug}/ removed (primary checkout untouched)"
    return 0
}

# ---------------------------------------------------------------------------
# Action: --fetch-logs
# ---------------------------------------------------------------------------
_action_fetch_logs() {
    local slug="$1"
    if _remote_exists sandbox; then
        git fetch sandbox "refs/supervisor-logs/${slug}/*:refs/supervisor-logs/${slug}/*" 2>&1 || true
    fi
    local latest_ref blob_sha out_dir
    latest_ref="$(git for-each-ref --sort=-creatordate --format='%(refname)' "refs/supervisor-logs/${slug}/*" 2>/dev/null | head -1)"
    if [ -z "$latest_ref" ]; then
        echo "ERROR: no refs/supervisor-logs/${slug}/* found locally or on sandbox" >&2
        exit 6
    fi
    # archive_logs_to_sandbox in supervisor.sh creates a COMMIT whose tree
    # holds a single blob at path 'logs.tar.gz'. The earlier code did
    # `git rev-parse <ref>` (which returns the commit SHA) and piped
    # `git cat-file -p <commit-sha>` (which prints commit metadata, not
    # the tarball) into tar — guaranteed to fail with "tar extract
    # failed" on every fetch. Fix: address the blob directly via the
    # `<ref>:<path>` syntax.
    if ! git rev-parse --quiet --verify "${latest_ref}:logs.tar.gz" >/dev/null 2>&1; then
        echo "ERROR: ${latest_ref} does not contain a logs.tar.gz blob" >&2
        echo "  (older archive shape? inspect with: git ls-tree ${latest_ref})" >&2
        exit 6
    fi
    out_dir=".supervisor/${slug}/recovered-logs/$(basename "$latest_ref")"
    mkdir -p "$out_dir"
    # Stream the blob through tar; do NOT swallow tar's stderr so the
    # operator sees the actual gzip/tar error if extraction fails.
    if git cat-file -p "${latest_ref}:logs.tar.gz" | tar xz -C "$out_dir"; then
        echo "✓ extracted ${latest_ref} → ${out_dir}"
        echo "  contents:"
        find "$out_dir" -type f | sed 's/^/    /'
    else
        echo "ERROR: tar extract from ${latest_ref} failed" >&2
        echo "  inspect blob: git cat-file -p ${latest_ref}:logs.tar.gz | head -c 200" >&2
        exit 6
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Action: --clean-drain
# ---------------------------------------------------------------------------
# With --spec X: clears .supervisor/X/drain-on-complete + the legacy path.
# Without --spec: sweeps every per-slug marker AND the legacy path. The
# slug-agnostic form is the right tool for "I'm about to launch a fresh
# loop; clear any residue from prior loops"; the slug-scoped form is
# the right tool for "I want to reset just this one loop's drain state."
_action_clean_drain() {
    local slug="$1"
    local cleared=0
    if [ -n "$SPEC" ]; then
        # Slug-scoped sweep.
        local per_slug legacy
        per_slug="$(_drain_marker_per_slug_path "$slug")"
        legacy="$(_drain_marker_legacy_path)"
        if [ -f "$per_slug" ]; then
            rm -f "$per_slug"
            echo "  cleared $per_slug"
            cleared=$((cleared + 1))
        fi
        if [ -f "$legacy" ]; then
            rm -f "$legacy"
            echo "  cleared $legacy (legacy slug-agnostic path)"
            cleared=$((cleared + 1))
        fi
    else
        # Repo-wide sweep.
        local f
        for f in .supervisor/*/drain-on-complete .supervisor/drain-on-complete; do
            if [ -f "$f" ]; then
                rm -f "$f"
                echo "  cleared $f"
                cleared=$((cleared + 1))
            fi
        done
    fi
    if [ "$cleared" = 0 ]; then
        echo "✓ no drain markers found"
    else
        echo "✓ cleared ${cleared} drain marker(s)"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Action: --sync-sandbox
# ---------------------------------------------------------------------------
# Pushes local main (and ralph/<slug> when --spec is given) to the sandbox
# bare. Idempotent. Does NOT touch origin or hpc — those are operator-
# explicit per the same convention enforced by hooks/post-commit.
_action_sync_sandbox() {
    local slug="$1"
    if ! _remote_exists sandbox; then
        echo "ERROR: sandbox remote not configured — run scripts/setup_sandbox_bridge.sh first" >&2
        exit 5
    fi
    if ! git rev-parse --verify --quiet main >/dev/null 2>&1; then
        echo "ERROR: local main not present; nothing to sync" >&2
        exit 5
    fi
    # MULTI_LOOP_PLAN B3: serialize finalizes against the shared sandbox/main ref.
    _acquire_finalize_lock
    echo "── supervisor-finalize.sh --sync-sandbox ──"
    local push_rc=0
    if git push sandbox main; then
        echo "  ✓ pushed main → sandbox"
    else
        echo "  ✗ push of main → sandbox FAILED" >&2
        push_rc=8
    fi
    # Slug-scoped: also sync ralph/<slug> if --spec was given.
    if [ -n "$SPEC" ]; then
        local ralph_branch="ralph/${slug}"
        if git show-ref --verify --quiet "refs/heads/${ralph_branch}"; then
            if git push sandbox "${ralph_branch}"; then
                echo "  ✓ pushed ${ralph_branch} → sandbox"
            else
                echo "  ✗ push of ${ralph_branch} → sandbox FAILED" >&2
                push_rc=8
            fi
        else
            echo "  (no local ${ralph_branch} branch — nothing to push)"
        fi
    fi
    [ "$push_rc" = 0 ] || exit "$push_rc"
    return 0
}

# --- Dispatch ---
case "$ACTION" in
    status)        _action_status "$SLUG" ;;
    validate)      _action_validate "$SLUG" ;;
    flip-spec)     _action_flip_spec "$SLUG" "$NEW_SLUG" ;;
    merge)         _action_merge "$SLUG" ;;
    push)          _action_push "$SLUG" ;;
    discard)       _action_discard "$SLUG" ;;
    fetch-logs)    _action_fetch_logs "$SLUG" ;;
    clean-drain)   _action_clean_drain "$SLUG" ;;
    sync-sandbox)  _action_sync_sandbox "$SLUG" ;;
    *)             echo "ERROR: unknown action '$ACTION'" >&2; exit 2 ;;
esac
