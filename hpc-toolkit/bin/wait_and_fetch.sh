#!/bin/bash
################################################################################
# hpc/wait_and_fetch.sh — Poll a SLURM job until it finishes, then fetch results
#
# Usage:
#   bash hpc/wait_and_fetch.sh <job_id> <results_subdir> [poll_interval_seconds]
#
#   job_id           numeric SLURM job ID returned by submit.sh
#   results_subdir   relative path under the HPC project root, e.g. results/12345
#   poll_interval    seconds between status checks (default: 30)
#
# Behaviour:
#   - Polls status.sh every <poll_interval> seconds, logging state to stderr.
#   - On COMPLETED: calls fetch.sh, exits 0.
#   - On any failure state (FAILED, CANCELLED, TIMEOUT, OUT_OF_MEMORY, NODE_FAIL):
#       calls fetch.sh anyway (to retrieve logs), then exits 1.
#   - On UNKNOWN: warns and continues polling (sacct propagation delay).
#   - Progress lines go to stderr so stdout is clean for summary.json parsing.
#
# Terminal states recognised:
#   Success:  COMPLETED
#   Failure:  FAILED  CANCELLED  TIMEOUT  OUT_OF_MEMORY  NODE_FAIL
#   Active:   RUNNING  PENDING  COMPLETING  SUSPENDED  STOPPED  PREEMPTED
#
# Example (Claude Code integration test workflow):
#   SUBMIT_JSON=$(bash hpc/submit.sh slurm/integration_test.sh)
#   JOB_ID=$(echo "$SUBMIT_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin)['job_id'])")
#   bash hpc/wait_and_fetch.sh "$JOB_ID" "results/${JOB_ID}" 30
################################################################################

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/config.sh"

JOB_ID="${1:?Usage: wait_and_fetch.sh <job_id> <results_subdir> [poll_interval]}"
RESULTS_DIR="${2:?Usage: wait_and_fetch.sh <job_id> <results_subdir> [poll_interval]}"
POLL="${3:-30}"

# Validate inputs
if ! [[ "$JOB_ID" =~ ^[0-9]+$ ]]; then
  echo "ERROR: job_id must be numeric, got: ${JOB_ID}" >&2
  exit 1
fi
if ! [[ "$POLL" =~ ^[0-9]+$ ]] || [[ "$POLL" -lt 1 ]]; then
  echo "ERROR: poll_interval must be a positive integer, got: ${POLL}" >&2
  exit 1
fi

echo "==> Monitoring job ${JOB_ID}  (poll interval: ${POLL}s)" >&2
echo "    Results will be fetched to: ./${RESULTS_DIR}/" >&2
echo "" >&2

# ── Poll loop ─────────────────────────────────────────────────────────────────

UNKNOWN_COUNT=0
UNKNOWN_LIMIT=5   # give sacct up to UNKNOWN_LIMIT * POLL seconds to catch up

while true; do

  STATUS_JSON=$(bash "${HPC_DIR}/status.sh" "$JOB_ID")

  # Parse state and elapsed from JSON using python3 (already required by project)
  STATE=$(echo "$STATUS_JSON"  | python3 -c "import sys,json; print(json.load(sys.stdin)['state'])")
  ELAPSED=$(echo "$STATUS_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('elapsed',''))")
  REASON=$(echo "$STATUS_JSON"  | python3 -c "import sys,json; print(json.load(sys.stdin).get('reason',''))")
  IS_ARRAY=$(echo "$STATUS_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('is_array',False))")

  TIMESTAMP=$(date -u +"%H:%M:%SZ")

  # Build progress string for array jobs
  if [[ "$IS_ARRAY" == "True" ]]; then
    TASKS_COMPLETED=$(echo "$STATUS_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('tasks_completed',0))")
    TASKS_RUNNING=$(echo "$STATUS_JSON"   | python3 -c "import sys,json; print(json.load(sys.stdin).get('tasks_running',0))")
    TASKS_PENDING=$(echo "$STATUS_JSON"   | python3 -c "import sys,json; print(json.load(sys.stdin).get('tasks_pending',0))")
    TASKS_TOTAL=$(echo "$STATUS_JSON"     | python3 -c "import sys,json; print(json.load(sys.stdin).get('tasks_total',0))")
    TASKS_FAILED=$(echo "$STATUS_JSON"    | python3 -c "import sys,json; print(json.load(sys.stdin).get('tasks_failed',0))")
    ARRAY_PROGRESS="(${TASKS_COMPLETED}/${TASKS_TOTAL} done, ${TASKS_RUNNING} running, ${TASKS_PENDING} pending)"
  else
    ARRAY_PROGRESS=""
  fi

  case "$STATE" in

    RUNNING|COMPLETING)
      if [[ -n "$ARRAY_PROGRESS" ]]; then
        echo "  [${TIMESTAMP}]  ${STATE}  ${ARRAY_PROGRESS}  elapsed=${ELAPSED}" >&2
      else
        echo "  [${TIMESTAMP}]  ${STATE}  elapsed=${ELAPSED}  reason=${REASON}" >&2
      fi
      UNKNOWN_COUNT=0
      sleep "$POLL"
      ;;

    PENDING|SUSPENDED|STOPPED|PREEMPTED)
      if [[ -n "$ARRAY_PROGRESS" ]]; then
        echo "  [${TIMESTAMP}]  ${STATE}  ${ARRAY_PROGRESS}" >&2
      else
        echo "  [${TIMESTAMP}]  ${STATE}  reason=${REASON}" >&2
      fi
      UNKNOWN_COUNT=0
      sleep "$POLL"
      ;;

    COMPLETED)
      echo "  [${TIMESTAMP}]  ${STATE}  elapsed=${ELAPSED}" >&2
      echo "" >&2
      echo "==> Job ${JOB_ID} completed successfully. Fetching results..." >&2
      bash "${HPC_DIR}/fetch.sh" "$RESULTS_DIR" "$JOB_ID"
      # Aggregate array results if the project ships an aggregator. Optional:
      # absent slurm/aggregate_results.py ⇒ skip (fetched per-task results
      # stand on their own). Override the path via AGGREGATE_RESULTS_PY.
      _AGG="${AGGREGATE_RESULTS_PY:-slurm/aggregate_results.py}"
      if [[ "$IS_ARRAY" == "True" ]] && [ "${DRY_RUN:-0}" != "1" ] && [ -f "$_AGG" ]; then
        echo "==> Aggregating array task results ($_AGG)..." >&2
        python3 "$_AGG" "$RESULTS_DIR"
      fi
      exit 0
      ;;

    FAILED|CANCELLED|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL)
      if [[ -n "$ARRAY_PROGRESS" ]]; then
        echo "  [${TIMESTAMP}]  ${STATE}  ${ARRAY_PROGRESS}  (${TASKS_FAILED} failed)" >&2
      else
        echo "  [${TIMESTAMP}]  ${STATE}  elapsed=${ELAPSED}  reason=${REASON}" >&2
      fi
      echo "" >&2
      echo "==> Job ${JOB_ID} ended with state ${STATE}. Fetching logs anyway..." >&2
      # Emit error JSON to stderr for Claude Code to capture
      echo "{\"error\":\"job ended with state ${STATE}\",\"job_id\":\"${JOB_ID}\",\"state\":\"${STATE}\",\"elapsed\":\"${ELAPSED}\"}" >&2
      bash "${HPC_DIR}/fetch.sh" "$RESULTS_DIR" "$JOB_ID" || true
      # Aggregate array results even on failure (partial results are useful).
      # Optional; see the COMPLETED branch for AGGREGATE_RESULTS_PY semantics.
      _AGG="${AGGREGATE_RESULTS_PY:-slurm/aggregate_results.py}"
      if [[ "$IS_ARRAY" == "True" ]] && [ "${DRY_RUN:-0}" != "1" ] && [ -f "$_AGG" ]; then
        echo "==> Aggregating array task results ($_AGG)..." >&2
        python3 "$_AGG" "$RESULTS_DIR" || true
      fi
      exit 1
      ;;

    UNKNOWN)
      (( UNKNOWN_COUNT++ )) || true
      echo "  [${TIMESTAMP}]  UNKNOWN (sacct not yet available, attempt ${UNKNOWN_COUNT}/${UNKNOWN_LIMIT})" >&2
      if [[ "$UNKNOWN_COUNT" -ge "$UNKNOWN_LIMIT" ]]; then
        echo "==> Job ${JOB_ID} state remains UNKNOWN after ${UNKNOWN_LIMIT} attempts. Giving up." >&2
        echo "{\"error\":\"job state UNKNOWN after ${UNKNOWN_LIMIT} polls\",\"job_id\":\"${JOB_ID}\",\"state\":\"UNKNOWN\"}" >&2
        bash "${HPC_DIR}/fetch.sh" "$RESULTS_DIR" "$JOB_ID" || true
        exit 1
      fi
      sleep "$POLL"
      ;;

    *)
      # Unrecognised state — warn but keep polling rather than aborting
      echo "  [${TIMESTAMP}]  Unrecognised state '${STATE}' — continuing to poll." >&2
      sleep "$POLL"
      ;;

  esac

done
