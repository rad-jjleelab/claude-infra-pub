#!/bin/bash
################################################################################
# hpc/ci_monthly_trigger.sh — Launcher for the monthly suite.
#
# Project identity (DOTFOLDER, DEFAULT_BRANCH, MONTHLY_HPC_TARGET) is read from
# hpc/project.conf — nothing project-specific is hardcoded here.
#
# Mirrors `hpc/ci_nightly_trigger.sh` with two differences appropriate to
# monthly cadence:
#
#   1. Default cluster is CHPC, not RIS (the nightly/monthly split spreads
#      load across the two clusters). Override with
#      `MONTHLY_HPC_TARGET=ris bash ...` or the project.conf key.
#
#   2. Default behaviour is ALWAYS-FIRE. The monthly cadence is intended
#      for cohort regenerations whose validity may have changed even
#      without code commits (new subjects, data corrections, package
#      version drift under conda's auto-update). The SHA-throttle that
#      nightly uses to avoid duplicate work on the same tip is OFF by
#      default for monthly; opt in with `--throttle`.
#
# Usage:
#   bash hpc/ci_monthly_trigger.sh                  # quiet poll (good for launchd)
#   bash hpc/ci_monthly_trigger.sh --now            # human-eyes mode: more verbose
#   bash hpc/ci_monthly_trigger.sh --from-launchd   # tagged for launchd's logs
#   bash hpc/ci_monthly_trigger.sh --dry-run        # show plan, no submit
#   bash hpc/ci_monthly_trigger.sh --throttle       # skip if the tip has not advanced
#                                                   # since last successful submit
#
# Behaviour:
#   1. flock the trigger sentinel (${DOTFOLDER}/locks/ci_monthly_trigger.lock)
#      so two concurrent fires (launchd tick + operator --now) don't race.
#   2. git fetch --quiet origin <default-branch>.
#   3. If --throttle AND tip == last_monthly_sha: log "skipping" and exit 0.
#   4. Otherwise, submit hpc/ci_monthly.sbatch via hpc/submit.sh on
#      ${MONTHLY_HPC_TARGET:-chpc}. Capture job_id from submit.sh's JSON envelope.
#   5. On successful submit, write the new SHA to last_monthly_sha
#      (purely informational when --throttle is off; required when on).
#   6. Log to ${DOTFOLDER}/logs/ci_monthly_trigger.log.
#
# Status post-back: the sbatch itself does NOT currently post a
# `hpc-ci-monthly` GitHub status (its docstring describes the intent; the
# epilog is not yet wired). Separate follow-up; the trigger does not
# depend on it.
#
# Spec: SPEC_continuous_integration.md (monthly cadence).
################################################################################

set -uo pipefail

# ── Argument parsing ──────────────────────────────────────────────────────────

MODE="quiet"
DRY_RUN=false
THROTTLE=false
for arg in "$@"; do
  case "$arg" in
    --now)           MODE="now" ;;
    --from-launchd)  MODE="launchd" ;;
    --dry-run)       DRY_RUN=true ;;
    --throttle)      THROTTLE=true ;;
    -h|--help)
      sed -n '3,52p' "${BASH_SOURCE[0]}"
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
# SSH probe, which is unnecessary because the cluster is chosen explicitly
# below and passed to submit.sh as HPC_TARGET. Portable fallbacks apply when
# the conf is absent.
if [ -f "${REPO_ROOT}/hpc/project.conf" ]; then
  # shellcheck source=project.conf
  . "${REPO_ROOT}/hpc/project.conf"
fi
DOTFOLDER="${DOTFOLDER:-${HOME}/.$(basename "$REPO_ROOT")}"
DEFAULT_BRANCH="${DEFAULT_BRANCH:-main}"

STATE_DIR="${DOTFOLDER}"
LOG_DIR="${STATE_DIR}/logs"
LOCK_DIR="${STATE_DIR}/locks"
LOG_FILE="${LOG_DIR}/ci_monthly_trigger.log"
LOCK_FILE="${LOCK_DIR}/ci_monthly_trigger.lock"
STATE_FILE="${STATE_DIR}/last_monthly_sha"
mkdir -p "$LOG_DIR" "$LOCK_DIR"

CLUSTER="${MONTHLY_HPC_TARGET:-chpc}"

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
  _log INFO "another ci_monthly_trigger already running (lock held); skipping this tick"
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

# ── Throttle (opt-in) ─────────────────────────────────────────────────────────

PRIOR_SHA=""
if [[ -f "$STATE_FILE" ]]; then
  PRIOR_SHA="$(tr -d '[:space:]' < "$STATE_FILE")"
fi

if [[ "$THROTTLE" == "true" ]] && [[ "$ORIGIN_MAIN" == "$PRIOR_SHA" ]]; then
  _log INFO "[--throttle] no commits since last monthly (origin/main still at ${ORIGIN_MAIN:0:8}); skipping"
  exit 0
fi

if [[ -z "$PRIOR_SHA" ]]; then
  _log INFO "first monthly run (no prior state); origin/main=${ORIGIN_MAIN:0:8} → cluster=${CLUSTER}"
elif [[ "$ORIGIN_MAIN" == "$PRIOR_SHA" ]]; then
  _log INFO "origin/main unchanged at ${ORIGIN_MAIN:0:8}; firing anyway (always-fire default for monthly)"
else
  _log INFO "origin/main advanced ${PRIOR_SHA:0:8} → ${ORIGIN_MAIN:0:8}; submitting monthly on ${CLUSTER}"
fi

# ── Submit hpc/ci_monthly.sbatch ──────────────────────────────────────────────

if [[ "$DRY_RUN" == "true" ]]; then
  _log INFO "[dry-run] would submit: HPC_TARGET=${CLUSTER} bash hpc/submit.sh hpc/ci_monthly.sbatch --job-name=ci_monthly_${ORIGIN_MAIN:0:8}"
  _log INFO "[dry-run] would update state file: ${STATE_FILE} ← ${ORIGIN_MAIN}"
  exit 0
fi

SUBMIT_OUT=$(HPC_TARGET="$CLUSTER" bash "${REPO_ROOT}/hpc/submit.sh" hpc/ci_monthly.sbatch \
  --job-name="ci_monthly_${ORIGIN_MAIN:0:8}" \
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

_log INFO "✓ submitted ci_monthly job_id=${JOB_ID} on ${CLUSTER} for origin/main=${ORIGIN_MAIN:0:8}"

# ── Update state file (atomic via tmp+rename) ─────────────────────────────────

TMP_STATE="${STATE_FILE}.tmp"
echo "$ORIGIN_MAIN" > "$TMP_STATE"
mv -f "$TMP_STATE" "$STATE_FILE"

_log INFO "state file updated: ${STATE_FILE} ← ${ORIGIN_MAIN}"

exit 0
