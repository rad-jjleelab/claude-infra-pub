#!/bin/bash
# hpc/verify_drift.sh — Detect infrastructure drift (SPEC-HPC §12 P1-7)
#
# Runs `hpc/setup_remotes.sh --verify` and parses its output for [MISS] and
# [WARN] markers. Produces a single-line JSON object on stdout summarising
# the result.
#
# Usage:
#   bash hpc/verify_drift.sh                    # run setup_remotes.sh --verify
#   bash hpc/verify_drift.sh --target ris       # override HPC_TARGET
#   echo "<verify output>" | bash hpc/verify_drift.sh --parse          # parse from stdin
#   echo "<verify output>" | bash hpc/verify_drift.sh --parse --target chpc

set -euo pipefail

HPC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARSE_MODE=false
TARGET_OVERRIDE=""

# ── Argument parsing ────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --parse)  PARSE_MODE=true; shift ;;
    --target) TARGET_OVERRIDE="$2"; shift 2 ;;
    *)        echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

# ── Parse function ──────────────────────────────────────────────────────────
# Reads verify output from stdin, counts markers, emits JSON to stdout.
parse_verify_output() {
  local target="${1:-unknown}"
  local ok_count=0 miss_count=0 warn_count=0
  local issues=()

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == *"[OK]"* ]]; then
      (( ok_count++ )) || true
    elif [[ "$line" == *"[MISS]"* ]]; then
      (( miss_count++ )) || true
      # Trim leading whitespace
      local trimmed="${line#"${line%%[![:space:]]*}"}"
      issues+=("$trimmed")
    elif [[ "$line" == *"[WARN]"* ]]; then
      (( warn_count++ )) || true
      local trimmed="${line#"${line%%[![:space:]]*}"}"
      issues+=("$trimmed")
    fi
  done

  local status="ok"
  if (( miss_count > 0 || warn_count > 0 )); then
    status="drift_detected"
  fi

  local timestamp
  timestamp="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

  # Build issues JSON array
  local issues_json="[]"
  if (( ${#issues[@]} > 0 )); then
    issues_json="["
    local first=true
    for issue in "${issues[@]}"; do
      # Escape backslashes and double quotes for JSON
      issue="${issue//\\/\\\\}"
      issue="${issue//\"/\\\"}"
      if $first; then
        issues_json+="\"${issue}\""
        first=false
      else
        issues_json+=",\"${issue}\""
      fi
    done
    issues_json+="]"
  fi

  echo "{\"timestamp\":\"${timestamp}\",\"target\":\"${target}\",\"status\":\"${status}\",\"ok_count\":${ok_count},\"miss_count\":${miss_count},\"warn_count\":${warn_count},\"issues\":${issues_json}}"

  if [ "$status" = "ok" ]; then
    return 0
  else
    return 1
  fi
}

# ── Main ────────────────────────────────────────────────────────────────────

if $PARSE_MODE; then
  # Standalone parse mode — no config.sh needed
  target="${TARGET_OVERRIDE:-unknown}"
  parse_verify_output "$target"
else
  # Live mode — source config and run setup_remotes.sh --verify
  if [ -n "$TARGET_OVERRIDE" ]; then
    export HPC_TARGET="$TARGET_OVERRIDE"
  fi
  source "${HPC_DIR}/config.sh"
  target="${HPC_TARGET}"

  verify_output=""
  verify_rc=0
  verify_output=$(bash "${HPC_DIR}/setup_remotes.sh" --verify 2>&1) || verify_rc=$?

  # Echo full verify output to stderr for visibility
  if [ -n "$verify_output" ]; then
    echo "$verify_output" >&2
  fi

  if [ $verify_rc -ne 0 ] && ! echo "$verify_output" | grep -qE '\[(OK|MISS|WARN)\]'; then
    # setup_remotes.sh failed without producing marker output (e.g. SSH failure)
    local_timestamp="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    echo "{\"timestamp\":\"${local_timestamp}\",\"target\":\"${target}\",\"status\":\"error\",\"ok_count\":0,\"miss_count\":0,\"warn_count\":0,\"issues\":[\"setup_remotes.sh --verify failed (exit ${verify_rc}): ${verify_output}\"]}"
    exit 1
  fi

  echo "$verify_output" | parse_verify_output "$target"
fi
