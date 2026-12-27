#!/bin/bash
# hpc/verify_code_version.sh — Verify HPC code version before interpreting outputs (R6)
#
# git-conventions R6: compare local HEAD with the HPC-installed HEAD and report
# the installed package path, so a stale cluster checkout never silently
# misattributes outputs. Produces structured JSON on stdout. Reads the conda
# env, importable package name, and remote project path from hpc/config.sh
# (which sources hpc/project.conf) — nothing project-specific is hardcoded.
#
# Usage:
#   bash hpc/verify_code_version.sh                 # live SSH check (JSON)
#   bash hpc/verify_code_version.sh --human          # live SSH check (human-readable)
#   bash hpc/verify_code_version.sh --local-only     # skip SSH, report local HEAD only
#   bash hpc/verify_code_version.sh --help            # show usage

set -euo pipefail

HPC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_FORMAT="json"
LOCAL_ONLY=false

# ── Argument parsing ────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --json)       OUTPUT_FORMAT="json"; shift ;;
    --human)      OUTPUT_FORMAT="human"; shift ;;
    --local-only) LOCAL_ONLY=true; shift ;;
    --help|-h)
      cat <<'USAGE'
Usage: bash hpc/verify_code_version.sh [OPTIONS]

Verify HPC-installed code version matches local HEAD (specs/ralph_wiggum/git-conventions.md R6).

Options:
  --json        Structured JSON output (default)
  --human       Human-readable output
  --local-only  Skip SSH, report local HEAD only (for testing)
  --help, -h    Show this usage text

Exit codes:
  0  match (or --local-only)
  1  drift detected (local != remote HEAD)
  2  error (SSH failure, etc.)
USAGE
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

# ── Helpers ─────────────────────────────────────────────────────────────────
timestamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

emit_json() {
  local ts="$1" status="$2" local_head="$3" remote_head="$4" remote_install="$5" rhost="$6"
  # JSON-escape user-controlled fields: backslashes first, then double quotes
  local_head="${local_head//\\/\\\\}"; local_head="${local_head//\"/\\\"}"
  remote_head="${remote_head//\\/\\\\}"; remote_head="${remote_head//\"/\\\"}"
  remote_install="${remote_install//\\/\\\\}"; remote_install="${remote_install//\"/\\\"}"
  echo "{\"timestamp\":\"${ts}\",\"status\":\"${status}\",\"local_head\":\"${local_head}\",\"remote_head\":\"${remote_head}\",\"remote_install_path\":\"${remote_install}\",\"remote_host\":\"${rhost}\"}"
}

emit_human() {
  local ts="$1" status="$2" local_head="$3" remote_head="$4" remote_install="$5" rhost="$6"
  echo "Code version check  [${status}]  ${ts}"
  echo "  Local HEAD:          ${local_head}"
  if [ -n "$remote_head" ]; then
    echo "  Remote HEAD (${rhost}): ${remote_head}"
    echo "  Remote install path: ${remote_install}"
  fi
}

# ── Get local HEAD ──────────────────────────────────────────────────────────
LOCAL_HEAD="$(git -C "${HPC_DIR}/.." log --oneline -1)"

# ── Local-only mode ────────────────────────────────────────────────────────
if $LOCAL_ONLY; then
  ts="$(timestamp)"
  # Source config.sh in a subshell to get REMOTE_HOST without risking exit
  rhost="$(source "${HPC_DIR}/config.sh" 2>/dev/null && echo "$REMOTE_HOST")" || rhost="unknown"
  rhost="${rhost:-unknown}"
  if [ "$OUTPUT_FORMAT" = "json" ]; then
    emit_json "$ts" "local_only" "$LOCAL_HEAD" "" "" "$rhost"
  else
    emit_human "$ts" "local_only" "$LOCAL_HEAD" "" "" "$rhost"
  fi
  exit 0
fi

# ── Live mode — SSH to HPC ─────────────────────────────────────────────────
source "${HPC_DIR}/config.sh"
require_ssh

# Remote project root: ${HPC_PROJECTS}/<canonical-project-name>. The canonical
# name comes from the *primary* worktree (resolve_project_name), so a secondary
# worktree still targets the synced primary clone on the cluster.
PROJECT_NAME="$(resolve_project_name "${HPC_DIR}/..")"
HPC_PROJECT="${HPC_PROJECTS}/${PROJECT_RELPATH:-${PROJECT_NAME}}"  # PROJECT_RELPATH: nested layouts, e.g. dynesty/vat2026

# Probes route through chpc_ssh so they honour the circuit breaker / degraded
# mode and use a fail-fast ConnectTimeout.
#
# NOTE (revert 2026-08): the C-extension import probe below runs INSIDE the
# activated conda env (`source …/conda.sh && conda activate …`) rather than
# invoking the env's python interpreter DIRECTLY. Direct invocation skips
# activate.d hooks that set LD_LIBRARY_PATH etc., which some compiled
# C-extensions need to import — a direct call can spuriously report
# "(unavailable)". This is a rare verify probe, not a hot path, so correctness
# beats saving two subshells. hpc_python() remains in config.sh for genuinely
# simple (pure-Python) probes elsewhere.
CHPC_CT="${CHPC_SSH_CONNECT_TIMEOUT:-10}"

# Get remote HEAD
REMOTE_HEAD="$(chpc_ssh -o ConnectTimeout="${CHPC_CT}" "${REMOTE}" "cd ${HPC_PROJECT} && git log --oneline -1" 2>/dev/null)" || {
  ts="$(timestamp)"
  if [ "$OUTPUT_FORMAT" = "json" ]; then
    emit_json "$ts" "error" "$LOCAL_HEAD" "" "" "$REMOTE_HOST"
  else
    emit_human "$ts" "error" "$LOCAL_HEAD" "" "" "$REMOTE_HOST"
  fi
  echo "ERROR: Failed to get remote HEAD from ${REMOTE}" >&2
  exit 2
}

# Get remote install path. PYTHON_PKG is the importable top-level package
# (from hpc/project.conf); skip the probe gracefully if it is unset.
if [ -n "${PYTHON_PKG:-}" ]; then
  # Run inside the activated env so activate.d's LD_LIBRARY_PATH (etc.) is set —
  # required for compiled C-extensions to import (see NOTE above).
  REMOTE_INSTALL="$(chpc_ssh -o ConnectTimeout="${CHPC_CT}" "${REMOTE}" "source ${CONDA_PREFIX_HPC}/etc/profile.d/conda.sh && conda activate ${CONDA_ENV} && python -c \"import ${PYTHON_PKG}, inspect; print(inspect.getfile(${PYTHON_PKG}))\"" 2>/dev/null)" || {
    REMOTE_INSTALL="(unavailable)"
  }
else
  REMOTE_INSTALL="(PYTHON_PKG unset)"
fi

# ── Compare ─────────────────────────────────────────────────────────────────
LOCAL_SHA="${LOCAL_HEAD%% *}"
REMOTE_SHA="${REMOTE_HEAD%% *}"

ts="$(timestamp)"
if [ "$LOCAL_SHA" = "$REMOTE_SHA" ]; then
  status="match"
  rc=0
else
  status="drift"
  rc=1
  echo "WARNING: Local and remote HEAD differ" >&2
  echo "  Local:  ${LOCAL_HEAD}" >&2
  echo "  Remote: ${REMOTE_HEAD}" >&2
fi

if [ "$OUTPUT_FORMAT" = "json" ]; then
  emit_json "$ts" "$status" "$LOCAL_HEAD" "$REMOTE_HEAD" "$REMOTE_INSTALL" "$REMOTE_HOST"
else
  emit_human "$ts" "$status" "$LOCAL_HEAD" "$REMOTE_HEAD" "$REMOTE_INSTALL" "$REMOTE_HOST"
fi
exit $rc
