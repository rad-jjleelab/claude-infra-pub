#!/bin/bash
################################################################################
# hpc/ci_nightly_trigger.sh — Throttled launcher for the nightly suite.
#
# Idempotent. Safe to invoke from launchd, cron, manual shell, or a wrapper.
# Reads the default branch's current tip on origin, compares to the recorded
# ${DOTFOLDER}/last_nightly_sha, and submits hpc/ci_nightly.sbatch only when
# origin has advanced since the last successful submission.
#
# Project identity (DOTFOLDER, DEFAULT_BRANCH, NIGHTLY_HPC_TARGET) is read from
# hpc/project.conf — nothing project-specific is hardcoded here.
#
# Usage:
#   bash hpc/ci_nightly_trigger.sh                  # quiet poll (good for launchd)
#   bash hpc/ci_nightly_trigger.sh --now            # human-eyes mode: more verbose
#   bash hpc/ci_nightly_trigger.sh --from-launchd   # tagged for launchd's logs
#   bash hpc/ci_nightly_trigger.sh --dry-run        # show plan, no submit
#   bash hpc/ci_nightly_trigger.sh --force          # submit even if SHA unchanged
#
# Behaviour:
#   1. flock the trigger sentinel (${DOTFOLDER}/locks/ci_nightly_trigger.lock)
#      so two concurrent fires (launchd tick + operator --now) don't race.
#   2. git fetch --quiet origin <default-branch>.
#   3. If the tip == contents of last_nightly_sha (and --force absent):
#      log "no commits since last nightly; skipping" and exit 0.
#   4. Otherwise, submit hpc/ci_nightly.sbatch via hpc/submit.sh on
#      ${NIGHTLY_HPC_TARGET:-ris}. Capture job_id from submit.sh's JSON envelope.
#   5. On successful submit (sbatch returned a numeric job_id): write the new
#      SHA to last_nightly_sha so the next tick no-ops until the next merge.
#   6. Log to ${DOTFOLDER}/logs/ci_nightly_trigger.log.
#
# Cluster choice: RIS general-cpu by default (RIS GPUs/queues are typically
# freer). Override with environment variable NIGHTLY_HPC_TARGET=chpc (or set
# it in hpc/project.conf) to route to CHPC instead.
#
# Status post-back: the sbatch itself does NOT currently post a
# `hpc-ci-nightly` GitHub status (its docstring describes the intent; the
# epilog is not yet wired). That is a separate follow-up; this trigger does
# not depend on it. If hpc/post_pr_status.py is later wired into the sbatch
# epilog, no change is required here.
#
# Spec: SPEC_continuous_integration.md (nightly cadence).
################################################################################

set -uo pipefail

# ── Argument parsing ──────────────────────────────────────────────────────────

MODE="quiet"
DRY_RUN=false
FORCE=false
for arg in "$@"; do
  case "$arg" in
    --now)           MODE="now" ;;
    --from-launchd)  MODE="launchd" ;;
    --dry-run)       DRY_RUN=true ;;
    --force)         FORCE=true ;;
    -h|--help)
      sed -n '3,46p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "ERROR: unknown arg '$arg'" >&2
      exit 1
      ;;
  esac
done

# ── Setup ─────────────────────────────────────────────────────────────────────

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Per-project identity from hpc/project.conf. Sourcing the conf directly (not
# config.sh) keeps the trigger lightweight: it avoids config.sh's HPC-target
# SSH probe, which is unnecessary here because the cluster is chosen explicitly
# below and passed to submit.sh as HPC_TARGET. Portable fallbacks apply when
# the conf is absent (e.g. a bare-bones test fixture).
if [ -f "${REPO_ROOT}/hpc/project.conf" ]; then
  # shellcheck source=project.conf
  . "${REPO_ROOT}/hpc/project.conf"
fi
DOTFOLDER="${DOTFOLDER:-${HOME}/.$(basename "$REPO_ROOT")}"
DEFAULT_BRANCH="${DEFAULT_BRANCH:-main}"

STATE_DIR="${DOTFOLDER}"
LOG_DIR="${STATE_DIR}/logs"
LOCK_DIR="${STATE_DIR}/locks"
LOG_FILE="${LOG_DIR}/ci_nightly_trigger.log"
LOCK_FILE="${LOCK_DIR}/ci_nightly_trigger.lock"
STATE_FILE="${STATE_DIR}/last_nightly_sha"
mkdir -p "$LOG_DIR" "$LOCK_DIR"

CLUSTER="${NIGHTLY_HPC_TARGET:-ris}"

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

# ── Mutual exclusion (Python fcntl flock; macOS has no /usr/bin/flock) ────────

exec 9>"$LOCK_FILE"
if ! python3 -c "import fcntl,sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)" 9 2>/dev/null; then
  _log INFO "another ci_nightly_trigger already running (lock held); skipping this tick"
  exit 0
fi

# ── Fetch origin/main ─────────────────────────────────────────────────────────

if ! git fetch --quiet origin "${DEFAULT_BRANCH}" 2>>"$LOG_FILE"; then
  _log ERROR "git fetch origin ${DEFAULT_BRANCH} failed; check network / origin access"
  exit 2
fi

# ORIGIN_MAIN retains its historical name for log-corpus continuity; the value
# is the tip of ${DEFAULT_BRANCH} on origin.
ORIGIN_MAIN="$(git rev-parse "origin/${DEFAULT_BRANCH}")"

# ── Throttle: skip if origin/main SHA hasn't advanced ─────────────────────────

PRIOR_SHA=""
if [[ -f "$STATE_FILE" ]]; then
  PRIOR_SHA="$(tr -d '[:space:]' < "$STATE_FILE")"
fi

if [[ "$FORCE" != "true" ]] && [[ "$ORIGIN_MAIN" == "$PRIOR_SHA" ]]; then
  _log INFO "no commits since last nightly (origin/main still at ${ORIGIN_MAIN:0:8}); skipping"
  exit 0
fi

if [[ -z "$PRIOR_SHA" ]]; then
  _log INFO "first nightly run (no prior state); origin/main=${ORIGIN_MAIN:0:8} → cluster=${CLUSTER}"
else
  _log INFO "origin/main advanced ${PRIOR_SHA:0:8} → ${ORIGIN_MAIN:0:8}; submitting nightly on ${CLUSTER}"
fi

# ── Submit hpc/ci_nightly.sbatch ──────────────────────────────────────────────

if [[ "$DRY_RUN" == "true" ]]; then
  _log INFO "[dry-run] would submit: HPC_TARGET=${CLUSTER} bash hpc/submit.sh hpc/ci_nightly.sbatch --job-name=ci_nightly_${ORIGIN_MAIN:0:8}"
  _log INFO "[dry-run] would update state file: ${STATE_FILE} ← ${ORIGIN_MAIN}"
  exit 0
fi

SUBMIT_OUT=$(HPC_TARGET="$CLUSTER" bash "${REPO_ROOT}/hpc/submit.sh" hpc/ci_nightly.sbatch \
  --job-name="ci_nightly_${ORIGIN_MAIN:0:8}" \
  2>&1) || {
    _log ERROR "hpc/submit.sh failed; output follows"
    echo "$SUBMIT_OUT" | sed 's/^/    /' >> "$LOG_FILE"
    if [[ "$MODE" != "quiet" ]]; then
      echo "$SUBMIT_OUT" | sed 's/^/    /' >&2
    fi
    exit 3
  }

JOB_ID=$(echo "$SUBMIT_OUT" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['job_id'])" 2>/dev/null || true)

if [[ -z "$JOB_ID" ]]; then
  _log ERROR "submit.sh did not return a job_id in JSON envelope; output follows"
  echo "$SUBMIT_OUT" | sed 's/^/    /' >> "$LOG_FILE"
  exit 4
fi

_log INFO "✓ submitted ci_nightly job_id=${JOB_ID} on ${CLUSTER} for origin/main=${ORIGIN_MAIN:0:8}"

# ── Update state file (atomic via tmp+rename) ─────────────────────────────────

TMP_STATE="${STATE_FILE}.tmp"
echo "$ORIGIN_MAIN" > "$TMP_STATE"
mv -f "$TMP_STATE" "$STATE_FILE"

_log INFO "state file updated: ${STATE_FILE} ← ${ORIGIN_MAIN}"

exit 0
