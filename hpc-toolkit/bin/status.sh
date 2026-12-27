#!/bin/bash
################################################################################
# hpc/status.sh — Query SLURM job status, return JSON
#
# Usage:
#   bash hpc/status.sh <job_id>
#
# Output (stdout): one JSON object, always present, e.g.:
#   {"job_id":"12345","state":"RUNNING","reason":"None","elapsed":"00:03:12"}
#   {"job_id":"12345","state":"COMPLETED","reason":"","elapsed":""}
#   {"job_id":"12345","state":"FAILED","reason":"","elapsed":""}
#   {"job_id":"12345","state":"UNKNOWN","reason":"","elapsed":""}
#
# State values:
#   From squeue (job still active):
#     PENDING, RUNNING, COMPLETING, SUSPENDED, STOPPED, PREEMPTED
#   From sacct (job finished):
#     COMPLETED, FAILED, CANCELLED, TIMEOUT, OUT_OF_MEMORY, NODE_FAIL
#   Fallback (sacct returned nothing):
#     UNKNOWN
#
# Used by wait_and_fetch.sh to poll until a terminal state is reached.
################################################################################

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

JOB_ID="${1:?Usage: status.sh <job_id>}"

# Validate job ID is numeric
if ! [[ "$JOB_ID" =~ ^[0-9]+$ ]]; then
  echo "{\"error\":\"job_id must be numeric\",\"job_id\":\"${JOB_ID}\"}" >&2
  exit 1
fi

# DRY_RUN mode: return canned JSON without SSH (SPEC-HPC §9.1)
if [ "${DRY_RUN:-0}" = "1" ]; then
  _STATE="${DRY_RUN_STATE:-COMPLETED}"
  if [ "${DRY_RUN_IS_ARRAY:-0}" = "1" ]; then
    echo "{\"job_id\":\"${JOB_ID}\",\"state\":\"${_STATE}\",\"reason\":\"\",\"elapsed\":\"00:05:00\",\"is_array\":true,\"tasks_total\":10,\"tasks_completed\":8,\"tasks_running\":1,\"tasks_pending\":1,\"tasks_failed\":0}"
  else
    echo "{\"job_id\":\"${JOB_ID}\",\"state\":\"${_STATE}\",\"reason\":\"\",\"elapsed\":\"00:05:00\",\"is_array\":false}"
  fi
  exit 0
fi

# Fail-fast ssh options for status polling. status.sh deliberately does NOT route
# through the CHPC circuit breaker (chpc_ssh): the breaker state is SHARED across
# all CHPC ops, so a breaker tripped OPEN by an unrelated fanout/ci_pr push storm
# would make every poll return UNKNOWN for the full cooldown — and wait_and_fetch
# abandons a job after only UNKNOWN_LIMIT polls (~150 s), far short of the 600 s
# cooldown, ABANDONING A HEALTHY RUNNING JOB (and skipping array aggregation). A
# read-only squeue/sacct poll is not what the breaker exists to throttle. So use
# plain ssh (immune to breaker state, like the pre-port code) but WITH fail-fast
# options so a wedged login node still dies at ConnectTimeout instead of D-state.
_STATUS_SSH_OPTS=(-o ConnectTimeout="${CHPC_SSH_CONNECT_TIMEOUT:-10}" -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o BatchMode=yes)

# ── Single batched probe (array detection + scalar squeue + scalar sacct) ────
# One ssh round-trip carries THREE read-only queries, split on a delimiter
# marker, so a SCALAR job (the common CI case) costs a single connection
# per poll instead of two or three. Fewer connections is the whole point while
# CHPC's login nodes are under ceph-maintenance load. The array-job path below
# is rare and data-dependent (its follow-up queries hinge on the squeue result),
# so it keeps its own separate calls — noted, not merged.
_SS_DELIM="@@STATUS_SPLIT@@"

# The batched probe is an injectable function so it can be overridden in tests
# (a fresh `bash status.sh` process re-sources config.sh, which nothing lets
# redefine this name, so a pre-exported override wins). `|| true` keeps an ssh
# timeout / error from aborting under `set -euo pipefail` — the empty result is
# handled below by emitting UNKNOWN.
if ! declare -F _status_batched_probe >/dev/null 2>&1; then
  _status_batched_probe() {
    # shellcheck disable=SC2029
    ssh "${_STATUS_SSH_OPTS[@]}" "$REMOTE" "
      sacct -j ${JOB_ID} -n -X -o JobID 2>/dev/null | grep -c '_';
      echo '${_SS_DELIM}';
      squeue -j ${JOB_ID} -h -o '%T|%r|%M' 2>/dev/null;
      echo '${_SS_DELIM}';
      sacct -j ${JOB_ID} -n -X -o State 2>/dev/null | head -1 | tr -d ' '
    " 2>/dev/null || true
  }
fi
BATCH_RAW="$(_status_batched_probe)"

# ── ALWAYS emit exactly one JSON object ──────────────────────────────────────
# A well-formed batched response ALWAYS carries the two @@STATUS_SPLIT@@ delimiter
# lines (they are echo'd unconditionally). So:
#   * empty BATCH_RAW  → the probe was refused (breaker OPEN rc3 / rate rc4) or
#     the ssh timed out → emit UNKNOWN (never abort with no JSON).
#   * < 2 delimiters   → a truncated/malformed response → emit UNKNOWN rather
#     than parse it into a bogus state (e.g. state="0", which polls forever).
# UNKNOWN is the shape wait_and_fetch's UNKNOWN branch expects; it gives up after
# UNKNOWN_LIMIT, so this can never wedge a poll loop.
_SS_DELIM_COUNT="$(printf '%s' "$BATCH_RAW" | grep -c "$_SS_DELIM" || true)"
if [ -z "$BATCH_RAW" ] || [ "${_SS_DELIM_COUNT:-0}" -lt 2 ]; then
  echo "{\"job_id\":\"${JOB_ID}\",\"state\":\"UNKNOWN\",\"reason\":\"\",\"elapsed\":\"\",\"is_array\":false}"
  exit 0
fi

# Strip leading/trailing whitespace (incl. newlines) from a string.
_ss_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Split the batched output into its three delimited sections.
ARRAY_CHECK_RAW="${BATCH_RAW%%${_SS_DELIM}*}"
_SS_REST="${BATCH_RAW#*${_SS_DELIM}}"
SCALAR_SQUEUE_RAW="$(_ss_trim "${_SS_REST%%${_SS_DELIM}*}")"
SCALAR_SACCT_RAW="$(_ss_trim "${_SS_REST##*${_SS_DELIM}}")"

# The inner grep always exits 0 with a count; remote motd and the outer
# || fallback can smuggle extra lines into the output, so extract the
# first integer run before the numeric comparison.
ARRAY_CHECK=$(printf '%s' "$ARRAY_CHECK_RAW" | grep -oE '[0-9]+' | head -1 || true)
ARRAY_CHECK="${ARRAY_CHECK:-0}"

if [[ "$ARRAY_CHECK" -gt 0 ]]; then
  # ── Array job path ───────────────────────────────────────────────────────

  # Try squeue first for active tasks
  # shellcheck disable=SC2029
  SQUEUE_RAW=$(ssh "${_STATUS_SSH_OPTS[@]}" "$REMOTE" \
    "squeue -j ${JOB_ID} -h -o '%T|%i|%M' 2>/dev/null" || true)

  if [[ -n "$SQUEUE_RAW" ]]; then
    # Count tasks by state from squeue
    # shellcheck disable=SC2029
    TASKS_RUNNING=$(echo "$SQUEUE_RAW" | grep -c '^RUNNING' || true)
    TASKS_PENDING=$(echo "$SQUEUE_RAW" | grep -c '^PENDING' || true)
    TASKS_COMPLETING=$(echo "$SQUEUE_RAW" | grep -c '^COMPLETING' || true)
    TASKS_ACTIVE=$(echo "$SQUEUE_RAW" | wc -l | tr -d ' ')

    # Get elapsed from any running task
    ELAPSED=$(echo "$SQUEUE_RAW" | grep '^RUNNING' | head -1 | cut -d'|' -f3)
    ELAPSED="${ELAPSED:-}"

    # Also check sacct for already-completed tasks
    # shellcheck disable=SC2029
    SACCT_RAW=$(ssh "${_STATUS_SSH_OPTS[@]}" "$REMOTE" \
      "sacct -j ${JOB_ID} -n -X -o JobID,State 2>/dev/null | grep '_'" || true)

    TASKS_COMPLETED=0
    TASKS_FAILED=0
    TASKS_TOTAL=0
    if [[ -n "$SACCT_RAW" ]]; then
      TASKS_TOTAL=$(echo "$SACCT_RAW" | wc -l | tr -d ' ')
      TASKS_COMPLETED=$(echo "$SACCT_RAW" | grep -c 'COMPLETED' || true)
      TASKS_FAILED=$(echo "$SACCT_RAW" | grep -cE 'FAILED|CANCELLED|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL' || true)
    fi

    # Overall state: if any active, job is still running
    if [[ "$TASKS_RUNNING" -gt 0 ]] || [[ "$TASKS_COMPLETING" -gt 0 ]]; then
      STATE="RUNNING"
    elif [[ "$TASKS_PENDING" -gt 0 ]]; then
      STATE="PENDING"
    else
      STATE="RUNNING"
    fi

    python3 -c "
import json, sys
d = {
    'job_id': '${JOB_ID}',
    'state': '${STATE}',
    'reason': '',
    'elapsed': '${ELAPSED}',
    'is_array': True,
    'tasks_total': ${TASKS_TOTAL},
    'tasks_completed': ${TASKS_COMPLETED},
    'tasks_running': ${TASKS_RUNNING},
    'tasks_pending': ${TASKS_PENDING},
    'tasks_failed': ${TASKS_FAILED},
}
print(json.dumps(d))
"
    exit 0
  fi

  # ── All tasks finished — use sacct only ──────────────────────────────────
  # shellcheck disable=SC2029
  SACCT_RAW=$(ssh "${_STATUS_SSH_OPTS[@]}" "$REMOTE" \
    "sacct -j ${JOB_ID} -n -X -o JobID,State 2>/dev/null | grep '_'" || true)

  if [[ -n "$SACCT_RAW" ]]; then
    TASKS_TOTAL=$(echo "$SACCT_RAW" | wc -l | tr -d ' ')
    TASKS_COMPLETED=$(echo "$SACCT_RAW" | grep -c 'COMPLETED' || true)
    TASKS_FAILED=$(echo "$SACCT_RAW" | grep -cE 'FAILED|CANCELLED|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL' || true)

    if [[ "$TASKS_FAILED" -gt 0 ]]; then
      STATE="FAILED"
    elif [[ "$TASKS_COMPLETED" -eq "$TASKS_TOTAL" ]]; then
      STATE="COMPLETED"
    else
      STATE="UNKNOWN"
    fi

    python3 -c "
import json
d = {
    'job_id': '${JOB_ID}',
    'state': '${STATE}',
    'reason': '',
    'elapsed': '',
    'is_array': True,
    'tasks_total': ${TASKS_TOTAL},
    'tasks_completed': ${TASKS_COMPLETED},
    'tasks_running': 0,
    'tasks_pending': 0,
    'tasks_failed': ${TASKS_FAILED},
}
print(json.dumps(d))
"
    exit 0
  fi

  # sacct returned nothing for array tasks
  echo "{\"job_id\":\"${JOB_ID}\",\"state\":\"UNKNOWN\",\"reason\":\"\",\"elapsed\":\"\",\"is_array\":true,\"tasks_total\":0,\"tasks_completed\":0,\"tasks_running\":0,\"tasks_pending\":0,\"tasks_failed\":0}"
  exit 0
fi

# ── Scalar job path ──────────────────────────────────────────────────────────
# Both queries were already fetched in the single batched probe above; no more
# CHPC round-trips are issued on this path.

# ── squeue first (job is active or very recently finished) ────────────────────
# %T|%r|%M → STATE|REASON|ELAPSED
RAW="$SCALAR_SQUEUE_RAW"

if [[ -n "$RAW" ]]; then
  IFS='|' read -r STATE REASON ELAPSED <<< "$RAW"
  # Escape any double-quotes in REASON (e.g. "AssocMaxJobsLimit") for valid JSON
  REASON="${REASON//\"/\\\"}"
  echo "{\"job_id\":\"${JOB_ID}\",\"state\":\"${STATE}\",\"reason\":\"${REASON}\",\"elapsed\":\"${ELAPSED}\",\"is_array\":false}"
  exit 0
fi

# ── Job not in squeue — use the batched sacct terminal state ──────────────────
STATE="${SCALAR_SACCT_RAW:-UNKNOWN}"

echo "{\"job_id\":\"${JOB_ID}\",\"state\":\"${STATE}\",\"reason\":\"\",\"elapsed\":\"\",\"is_array\":false}"
