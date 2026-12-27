#!/bin/bash
################################################################################
# hpc/fanout_main.sh — Mirror origin/main to chpc, ris, and sandbox remotes.
#
# Idempotent. Safe to invoke from cron, launchd, manual shell, or a wrapper
# script. Designed as the post-merge "fan-out" automation under Pattern A′
# (specs/infrastructure/SPEC_development_workflow.md §9), replacing the manual
# four-command sequence the operator previously ran by hand after every
# squash-merge.
#
# Usage:
#   bash hpc/fanout_main.sh                 # quiet poll mode (good for cron)
#   bash hpc/fanout_main.sh --now           # human-eyes mode: more verbose
#   bash hpc/fanout_main.sh --from-launchd  # tagged for launchd's log files
#   bash hpc/fanout_main.sh --dry-run       # show plan, no pushes
#
# Behaviour:
#   1. git fetch origin (quiet).
#   2. If local `main` == origin/main AND every HPC remote's `main` ==
#      origin/main: log "nothing to fan out" and exit 0.
#   3. Otherwise, fast-forward local `main` from origin/main. Abort with a
#      loud error if it would NOT be fast-forward (means local diverged;
#      operator must intervene). The advance is BRANCH-AWARE:
#        - When `main` is the branch checked out in THIS worktree (the
#          primary clone's normal state) we use `git merge --ff-only` so
#          HEAD, index, and working tree advance together. A bare
#          `git update-ref` here would move the branch pointer but leave
#          the index + working tree pinned at the pre-merge tree, and
#          `git status` would then show the just-merged diff reverse-staged
#          — a footgun that reverts the PR if a `git commit -am` lands over
#          it. If the tree is dirty / not ff-only clean, the local advance
#          is skipped (the operator's uncommitted work is never disturbed);
#          the remote fan-out below still proceeds from origin.
#        - When `main` is NOT checked out in this worktree, `git update-ref`
#          advances the ref directly so no checkout is perturbed. If `main`
#          is checked out in a DIFFERENT worktree, the local advance is
#          skipped (update-ref would desync that worktree); it picks the
#          change up via its own `git pull`.
#   4. For each remote whose `main` lags origin/main: push with
#      `--no-verify --force-with-lease`. --no-verify is appropriate because
#      the SHA on `main` already passed pre-merge gating; --force-with-lease
#      is defensive (refuses if the HPC bare's tip drifted from what we
#      last fetched, never blind-overwrites).
#   5. Log each push outcome to ~/.analytic_signal_sst/logs/fanout.log.
#   6. Exit 0 on no-op or all-succeed; non-zero if any push failed. The
#      launchd job will retry on the next 10-minute tick.
#
# Remotes targeted (configurable via FANOUT_REMOTES env var; default list
# below): chpc, ris, sandbox. Any remote not present locally is silently
# skipped — the script is fail-safe across machines that don't have all
# three configured.
#
# Concurrency: per-process flock on a sentinel file at
# ~/.analytic_signal_sst/locks/fanout.lock so two concurrent invocations
# (e.g., launchd tick + operator manual run + scripts/merge_pr.sh wrapper
# all firing within seconds) don't race.
#
# Spec: SPEC_development_workflow.md §9 (post-merge fan-out); Pattern A′.
################################################################################

# ── DEPRECATED (operator ruling 2026-12-18): Mac-to-cluster code push. Removal 2027-01-08.
# First action: warn on stderr, then continue as before. Wording: hpc/lib_deprecation.sh.
# shellcheck source=lib_deprecation.sh
if . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_deprecation.sh" 2>/dev/null; then
  hpc_code_push_deprecation_warn fanout_main.sh
else
  echo "⚠️  DEPRECATED: hpc/fanout_main.sh pushes code from the Mac to a cluster (hpc/lib_deprecation.sh missing; see docs/hpc-toolkit-reference.md)." >&2
fi

set -uo pipefail

# ── Argument parsing ──────────────────────────────────────────────────────────

MODE="quiet"
DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    --now)           MODE="now" ;;
    --from-launchd)  MODE="launchd" ;;
    --dry-run)       DRY_RUN=true ;;
    -h|--help)
      sed -n '3,38p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "ERROR: unknown arg '$arg'" >&2
      exit 1
      ;;
  esac
done

# ── Setup ─────────────────────────────────────────────────────────────────────

# Repo root is the parent of this script's directory.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Source config.sh (which sources project.conf) for DOTFOLDER,
# DEFAULT_BRANCH, FANOUT_REMOTES. Required under `set -u`.
# shellcheck source=config.sh
. "${REPO_ROOT}/hpc/config.sh"

LOG_DIR="${DOTFOLDER}/logs"
LOG_FILE="${LOG_DIR}/fanout.log"
LOCK_DIR="${DOTFOLDER}/locks"
LOCK_FILE="${LOCK_DIR}/fanout.lock"
mkdir -p "$LOG_DIR" "$LOCK_DIR"

# Default remote set comes from hpc/project.conf ($FANOUT_REMOTES); the
# operator can still override at runtime via an explicit FANOUT_REMOTES
# env var, which takes precedence over the conf value via the source order.
read -ra REMOTES <<< "${FANOUT_REMOTES}"

# ── Logging ───────────────────────────────────────────────────────────────────

_log() {
  local level="$1"; shift
  local ts; ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local line="${ts} ${MODE} ${level} $*"
  echo "$line" >> "$LOG_FILE"
  if [[ "$MODE" != "quiet" ]] || [[ "$level" != "INFO" ]]; then
    echo "$line"
  fi
}

# ── Mutual exclusion (fcntl flock via Python — macOS has no /usr/bin/flock) ───

exec 9>"$LOCK_FILE"
if ! python3 -c "import fcntl,sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)" 9 2>/dev/null; then
  _log INFO "another fanout already running (lock held); skipping this tick"
  exit 0
fi

# ── Sanity: SSH agent must have keys loaded for HPC pushes ────────────────────

_have_ssh_agent_keys() {
  # 1 = keys available; 0 = no agent or no keys.
  ssh-add -l >/dev/null 2>&1
}

# ── Fetch origin ──────────────────────────────────────────────────────────────

if ! git fetch --quiet origin "${DEFAULT_BRANCH}" 2>>"$LOG_FILE"; then
  _log ERROR "git fetch origin ${DEFAULT_BRANCH} failed; check network / origin access"
  exit 2
fi

# ── Capture SHAs ──────────────────────────────────────────────────────────────
# Variable names retain the historical _MAIN suffix for readability across
# the log corpus; the value is the SHA of ${DEFAULT_BRANCH} on the named
# remote.

ORIGIN_MAIN="$(git rev-parse "origin/${DEFAULT_BRANCH}")"
LOCAL_MAIN="$(git rev-parse "${DEFAULT_BRANCH}" 2>/dev/null || echo unknown)"

# ── Fast-forward local default branch from origin (without touching HEAD) ─────

if [[ "$LOCAL_MAIN" != "$ORIGIN_MAIN" ]]; then
  if [[ "$LOCAL_MAIN" == "unknown" ]]; then
    _log ERROR "local '${DEFAULT_BRANCH}' ref missing; cannot proceed"
    exit 3
  fi
  # Use merge-base to check fast-forward eligibility. If the merge-base
  # equals local tip, then origin is ahead of local — safe FF.
  MB="$(git merge-base "$LOCAL_MAIN" "$ORIGIN_MAIN")"
  if [[ "$MB" != "$LOCAL_MAIN" ]]; then
    _log ERROR "local '${DEFAULT_BRANCH}' (${LOCAL_MAIN:0:8}) has diverged from origin/${DEFAULT_BRANCH} (${ORIGIN_MAIN:0:8}); manual reconciliation needed"
    exit 4
  fi
  # Branch-aware advance. `git update-ref refs/heads/<main>` moves the
  # branch pointer ONLY — it never touches a working tree or index. That is
  # correct when `main` is not checked out, but when `main` IS checked out
  # (the primary clone sits on `main`) it desyncs that checkout: HEAD
  # advances while index + working tree stay at the pre-merge tree, so
  # `git status` shows the just-merged diff reverse-staged. Determine
  # where — if anywhere — `main` is checked out.
  CURRENT_BRANCH="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo "")"
  MAIN_WT="$(git worktree list --porcelain 2>/dev/null \
    | awk -v ref="refs/heads/${DEFAULT_BRANCH}" '
        $1 == "worktree" { wt = $2 }
        $1 == "branch" && $2 == ref { print wt; exit }')"

  if [[ "$DRY_RUN" == "true" ]]; then
    _log INFO "[dry-run] would fast-forward ${DEFAULT_BRANCH}: ${LOCAL_MAIN:0:8} → ${ORIGIN_MAIN:0:8}"
  elif [[ "$CURRENT_BRANCH" == "$DEFAULT_BRANCH" ]]; then
    # `main` is checked out HERE: advance HEAD + index + working tree
    # together via a real fast-forward. Hooks suppressed (the SHA already
    # passed pre-merge gating; update-ref fired no hooks either). --ff-only
    # can only fast-forward or fail — it never creates a merge commit.
    if git -c core.hooksPath=/dev/null merge --ff-only "$ORIGIN_MAIN" >>"$LOG_FILE" 2>&1; then
      _log INFO "fast-forwarded ${DEFAULT_BRANCH} (checked out here): ${LOCAL_MAIN:0:8} → ${ORIGIN_MAIN:0:8}"
    else
      # Working tree not ff-only clean (uncommitted changes that would be
      # overwritten). Never disturb the operator's checkout — the remote
      # fan-out below still proceeds from origin, so the cluster mirrors
      # stay current even though local main lags until the operator pulls.
      _log INFO "skipped local ${DEFAULT_BRANCH} fast-forward: working tree not ff-only clean; remote fan-out still proceeds from origin (${ORIGIN_MAIN:0:8})"
    fi
  elif [[ -n "$MAIN_WT" ]]; then
    # `main` is checked out in a DIFFERENT worktree. update-ref would
    # desync THAT worktree (the same artifact, relocated), so skip the
    # local advance and let that worktree pick it up via its own pull.
    _log INFO "skipped local ${DEFAULT_BRANCH} fast-forward: checked out in ${MAIN_WT}, not here; remote fan-out proceeds from origin (${ORIGIN_MAIN:0:8})"
  else
    # `main` is not checked out anywhere: advancing the ref directly is
    # safe and leaves every worktree's index + working tree untouched.
    git update-ref "refs/heads/${DEFAULT_BRANCH}" "$ORIGIN_MAIN" "$LOCAL_MAIN" 2>>"$LOG_FILE" || {
      _log ERROR "git update-ref refs/heads/${DEFAULT_BRANCH} failed"
      exit 5
    }
    _log INFO "fast-forwarded ${DEFAULT_BRANCH}: ${LOCAL_MAIN:0:8} → ${ORIGIN_MAIN:0:8}"
  fi
else
  _log INFO "local ${DEFAULT_BRANCH} already at origin/${DEFAULT_BRANCH} (${ORIGIN_MAIN:0:8})"
fi

# ── Per-remote fan-out ────────────────────────────────────────────────────────

_remote_needs_push() {
  # Returns 0 if the remote's default branch lags origin's; 1 otherwise.
  local remote="$1"
  # Pull the remote's current default-branch tip (post-fetch) into the
  # comparison. `git ls-remote` is the source of truth —
  # refs/remotes/<remote>/<branch> may be stale if we haven't fetched
  # that remote in this run.
  local remote_main
  # The CHPC ref-check MUST be fail-fast: this bare `git ls-remote` has no
  # ConnectTimeout, so against a wedged CHPC login node it would hang in D-state
  # and every ~10-min launchd tick would pile up another — the exact hazard the
  # breaker was ported to prevent, on the ref-check leg that PRECEDES the guarded
  # push. Impose the fail-fast GIT_SSH_COMMAND for the chpc remote only (ris/other
  # unchanged; sandbox is a local path with no ssh).
  if [[ "$remote" == "chpc" ]]; then
    remote_main="$(GIT_SSH_COMMAND="$(chpc_git_ssh_command)" with_resolved_remote "$remote" git ls-remote --heads "$remote" "${DEFAULT_BRANCH}" 2>/dev/null | awk '{print $1}' | head -1)"
  else
    remote_main="$(git ls-remote --heads "$remote" "${DEFAULT_BRANCH}" 2>/dev/null | awk '{print $1}' | head -1)"
  fi
  if [[ -z "$remote_main" ]]; then
    echo "missing"
    return 0
  fi
  if [[ "$remote_main" == "$ORIGIN_MAIN" ]]; then
    echo "current"
    return 1
  fi
  echo "$remote_main"
  return 0
}

_push_to_remote() {
  local remote="$1"
  local expected_tip="$2"   # SHA we last saw on the remote, for --force-with-lease
  # --no-verify: the SHA already passed pre-merge gating; no point re-running
  #              local pre-push tests on the post-merge fan-out.
  # --force-with-lease: refuses if the remote's tip drifted from what we
  #                     just observed. Never blind-overwrites.
  local lease_arg=""
  if [[ -n "$expected_tip" ]] && [[ "$expected_tip" != "missing" ]]; then
    lease_arg="--force-with-lease=refs/heads/${DEFAULT_BRANCH}:${expected_tip}"
  fi

  # The chpc fan-out push MUST participate in the CHPC circuit breaker (a
  # `git push` is not an ssh call, so it can't route through chpc_ssh): guard
  # first, push with fail-fast ssh options, then record the outcome. HPC_TARGET
  # is forced to chpc so classification is correct regardless of this machine's
  # detected default target. Other remotes (ris, sandbox) push exactly as before.
  if [[ "$remote" == "chpc" ]]; then
    local _grc=0
    HPC_TARGET=chpc chpc_ssh_guard "$remote" || _grc=$?
    if [[ $_grc -ne 0 ]]; then
      # A guard refusal (rc 3 breaker-OPEN, rc 4 rate-limited) is a LEGITIMATE
      # protective skip — CHPC lagging on main during protection is expected and
      # self-heals on the next tick. Propagate the refusal code so the caller
      # treats it as a skip, NOT a failure (no ANY_FAIL / exit 6).
      case $_grc in
        3) _log INFO "chpc push SKIPPED (protective): ssh circuit breaker OPEN or CHPC degraded — will catch up next tick" ;;
        4) _log INFO "chpc push SKIPPED (protective): CHPC ssh rate limit hit — backing off, will catch up next tick" ;;
        *) _log ERROR "chpc push guard failed unexpectedly (rc $_grc)" ;;
      esac
      return "$_grc"
    fi
    local _rc=0
    GIT_SSH_COMMAND="$(chpc_git_ssh_command)" \
      with_resolved_remote "$remote" git push --no-verify $lease_arg "$remote" "${ORIGIN_MAIN}:refs/heads/${DEFAULT_BRANCH}" 2>>"$LOG_FILE" || _rc=$?
    # rc 0 = pushed; rc 1 = REACHABLE git-policy rejection (non-ff / stale-lease)
    # — host answered, NOT a networking failure, so record success (do not trip the
    # breaker on a git-policy issue). rc >=2 (128/255) = transport/ssh failure.
    if [[ $_rc -eq 0 || $_rc -eq 1 ]]; then
      HPC_TARGET=chpc chpc_ssh_record_success "$remote"
    else
      HPC_TARGET=chpc chpc_ssh_record_failure "$remote"
    fi
    return $_rc
  fi

  git push --no-verify $lease_arg "$remote" "${ORIGIN_MAIN}:refs/heads/${DEFAULT_BRANCH}" 2>>"$LOG_FILE"
}

ANY_FAIL=0
PUSHED_COUNT=0
for remote in "${REMOTES[@]}"; do
  # Degraded mode: route away from CHPC entirely (operator promised admins to
  # minimize CHPC git ops during the ceph maintenance window). ris + sandbox
  # still fan out normally, so nothing else is degraded.
  if [[ "$remote" == "chpc" ]] && chpc_is_degraded; then
    _log INFO "remote 'chpc' SKIPPED: CHPC degraded mode active; fanning out to ris + sandbox only"
    continue
  fi

  if ! git remote get-url "$remote" >/dev/null 2>&1; then
    _log INFO "remote '$remote' not configured locally; skipping"
    continue
  fi

  # SSH-based remotes need an agent with loaded keys; sandbox is local file path.
  if [[ "$remote" != "sandbox" ]] && ! _have_ssh_agent_keys; then
    _log ERROR "remote '$remote' needs SSH but no keys in ssh-agent (run: ssh-add ~/.ssh/id_rsa)"
    ANY_FAIL=1
    continue
  fi

  remote_state="$(_remote_needs_push "$remote")"
  rc=$?
  if [[ $rc -ne 0 ]]; then
    _log INFO "remote '$remote' already at ${ORIGIN_MAIN:0:8}"
    continue
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    _log INFO "[dry-run] would push to '$remote' (current tip: ${remote_state:0:8} → ${ORIGIN_MAIN:0:8})"
    continue
  fi

  _log INFO "pushing to '$remote' (${remote_state:0:8} → ${ORIGIN_MAIN:0:8})"
  _push_rc=0
  _push_to_remote "$remote" "$remote_state" || _push_rc=$?
  if [[ $_push_rc -eq 0 ]]; then
    _log INFO "✓ '$remote' updated to ${ORIGIN_MAIN:0:8}"
    PUSHED_COUNT=$((PUSHED_COUNT + 1))
  elif [[ "$remote" == "chpc" ]]; then
    # A non-zero rc from the CHPC remote is NEVER fatal to the fan-out: ris +
    # sandbox (the CI-critical mirrors) already fanned out, and a lagging CHPC
    # main is expected while CHPC is down / the breaker is protecting it — it
    # self-heals on the next tick. Two sub-cases, both non-fatal (no ANY_FAIL):
    #   rc 3/4 — synthetic guard refusal (breaker OPEN / degraded / rate-limited).
    #   else   — a real push failure (rc 128 transport, incl. the post-cooldown
    #            half-open probe failing against a still-down CHPC). Recorded by
    #            the breaker; do NOT exit 6 on it.
    # The refusal-rc test is scoped to the chpc remote here so a git rc 3/4 from
    # ris/sandbox can never be mistaken for a protective skip.
    if chpc_ssh_is_refusal_rc "$_push_rc"; then
      _log INFO "↷ 'chpc' SKIPPED (protective refusal rc=${_push_rc}); ris + sandbox unaffected. Self-heals next tick."
    else
      _log INFO "↷ 'chpc' did not land (rc=${_push_rc}); CHPC likely down or breaker-protected. ris + sandbox unaffected. Self-heals next tick."
    fi
  else
    _log ERROR "✗ push to '$remote' FAILED (rc=${_push_rc}). Will retry on next fanout tick."
    ANY_FAIL=1
  fi
done

# ── Summary + exit ────────────────────────────────────────────────────────────

if [[ "$DRY_RUN" == "true" ]]; then
  _log INFO "dry-run complete (no changes made)"
  exit 0
fi

if [[ $ANY_FAIL -ne 0 ]]; then
  _log ERROR "fanout finished with ${PUSHED_COUNT} successful push(es) and at least one failure"
  exit 6
fi

if [[ $PUSHED_COUNT -eq 0 ]]; then
  _log INFO "nothing to fan out (all remotes current at ${ORIGIN_MAIN:0:8})"
else
  _log INFO "fanout complete: pushed to ${PUSHED_COUNT} remote(s) at ${ORIGIN_MAIN:0:8}"
fi
exit 0
