#!/bin/bash
################################################################################
# hpc/chpc_health.sh — Resource-thin CHPC login-node health probe.
#
# WHY: While CHPC's ceph filesystem is degraded (vendor upgrade window), ssh/git
# processes can block in unkillable D-state and pile up, overloading the login
# node. This probe is the LIGHTWEIGHT monitoring the operator promised admins —
# a SINGLE batched, read-only ssh that reports whether OUR footprint on the
# login node is healthy: load average, our own D-state processes, our total RSS,
# our SLURM job count, and free memory.
#
# It routes through chpc_ssh with CHPC_SSH_HEALTHCHECK=1, so it:
#   * is ALLOWED even in degraded mode (health checks are the exception), but
#   * still HONOURS the circuit breaker (refused while OPEN), and
#   * uses the fail-fast ConnectTimeout so a wedged connection dies fast.
#
# Usage:
#   bash hpc/chpc_health.sh              # probe CHPC, pretty-print + WARN line
#   bash hpc/chpc_health.sh --help
#
# Exit codes:
#   0  probe succeeded (healthy or WARN both exit 0 — WARN is advisory)
#   2  ssh failed / refused by the breaker (nothing printed from the remote)
#
# Env knobs:
#   CHPC_HEALTH_LOAD_WARN     load-avg-1min threshold for the WARN line (def 40)
#   CHPC_SSH_CONNECT_TIMEOUT  ssh connect timeout in seconds (def 10)
################################################################################

set -uo pipefail

HPC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=config.sh
. "${HPC_DIR}/config.sh"

case "${1:-}" in
  -h|--help)
    sed -n '3,30p' "${BASH_SOURCE[0]}"
    exit 0
    ;;
esac

# Force the CHPC target so $REMOTE resolves to a CHPC login node regardless of
# this machine's detected default. (Uses config.sh in a subshell to avoid
# perturbing this process's HPC_TARGET.)
REMOTE="$(
  HPC_TARGET="chpc" bash -c "source '${HPC_DIR}/config.sh' >/dev/null 2>&1 && echo \"\$REMOTE\""
)"
if [[ -z "$REMOTE" ]]; then
  echo "ERROR: failed to resolve CHPC REMOTE via hpc/config.sh" >&2
  exit 2
fi

LOAD_WARN="${CHPC_HEALTH_LOAD_WARN:-40}"
CT="${CHPC_SSH_CONNECT_TIMEOUT:-10}"
DELIM="@@HEALTH_SPLIT@@"

# ── One batched, read-only remote probe ──────────────────────────────────────
# Sections, delimiter-separated: uptime | own D-state ps table (header + any
# D-state rows) | own total RSS in KiB | own SLURM job count | free -h (head -2).
# HPC_TARGET=chpc + CHPC_SSH_HEALTHCHECK=1 → allowed in degraded mode, still
# breaker-gated. `$USER` expands on the REMOTE (single-quoted here).
# shellcheck disable=SC2029
RAW="$(
  HPC_TARGET="chpc" CHPC_SSH_HEALTHCHECK=1 \
  chpc_ssh -o ConnectTimeout="${CT}" -o BatchMode=yes "$REMOTE" '
    uptime;
    echo "'"${DELIM}"'";
    ps -u "$USER" -o pid,stat,rss,etime,cmd | awk "NR==1 || \$2 ~ /D/";
    echo "'"${DELIM}"'";
    ps -u "$USER" -o rss= | awk "{s+=\$1} END {print s+0}";
    echo "'"${DELIM}"'";
    squeue -u "$USER" -h 2>/dev/null | wc -l;
    echo "'"${DELIM}"'";
    free -h | head -2
  '
)" || {
  echo "ERROR: CHPC health probe failed (ssh refused by breaker, timed out, or unreachable)." >&2
  exit 2
}

# ── Split the batched output on the delimiter ────────────────────────────────
# Walk the lines, advancing a section counter at each delimiter marker.
UPTIME="" ; DSTATE="" ; TOTAL_RSS_KIB="" ; JOB_COUNT="" ; FREEMEM=""
section=0
while IFS= read -r line; do
  if [[ "$line" == "$DELIM" ]]; then
    section=$((section + 1))
    continue
  fi
  case "$section" in
    0) UPTIME+="${line}"$'\n' ;;
    1) DSTATE+="${line}"$'\n' ;;
    2) TOTAL_RSS_KIB+="${line}"$'\n' ;;
    3) JOB_COUNT+="${line}"$'\n' ;;
    4) FREEMEM+="${line}"$'\n' ;;
  esac
done <<< "$RAW"

# Trim helper (leading/trailing whitespace incl. newlines).
_trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

UPTIME="$(_trim "$UPTIME")"
TOTAL_RSS_KIB="$(_trim "$TOTAL_RSS_KIB")"
JOB_COUNT="$(_trim "$JOB_COUNT")"

# ── Derive summary metrics ───────────────────────────────────────────────────
# load-avg-1min: last "load average: A, B, C" field-set → first number.
LOAD1="$(printf '%s' "$UPTIME" | sed -n 's/.*load average[s]*: *\([0-9.]*\).*/\1/p')"
LOAD1="${LOAD1:-0}"

# Total own RSS in KiB → human MiB (integer).
TOTAL_RSS_KIB="${TOTAL_RSS_KIB:-0}"
[[ "$TOTAL_RSS_KIB" =~ ^[0-9]+$ ]] || TOTAL_RSS_KIB=0
TOTAL_RSS_MIB=$(( TOTAL_RSS_KIB / 1024 ))

# D-state rows: everything in the DSTATE section past the ps header line.
DSTATE_ROWS="$(printf '%s\n' "$DSTATE" | awk 'NR>1 && NF' )"
DSTATE_COUNT="$(printf '%s' "$DSTATE_ROWS" | grep -c . || true)"
DSTATE_COUNT="${DSTATE_COUNT:-0}"

JOB_COUNT="${JOB_COUNT:-0}"

# ── Pretty-print ─────────────────────────────────────────────────────────────
echo "CHPC health  [${REMOTE}]  $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "  uptime / load:   ${UPTIME}"
echo "  own SLURM jobs:  ${JOB_COUNT}"
echo "  own total RSS:   ${TOTAL_RSS_MIB} MiB"
echo "  own D-state:     ${DSTATE_COUNT} process(es)"
if [[ "$DSTATE_COUNT" -gt 0 ]]; then
  printf '%s\n' "$DSTATE" | sed 's/^/    /'
fi
echo "  free -h:"
printf '%s\n' "$FREEMEM" | sed 's/^/    /'

# ── WARN line ────────────────────────────────────────────────────────────────
# Float compare load1 > threshold via awk (bash lacks float arithmetic).
LOAD_HOT="$(awk -v l="$LOAD1" -v t="$LOAD_WARN" 'BEGIN{print (l+0 > t+0) ? 1 : 0}')"
if [[ "$DSTATE_COUNT" -gt 0 || "$LOAD_HOT" == "1" ]]; then
  echo "WARN: CHPC login node stress — D-state=${DSTATE_COUNT}, load1=${LOAD1} (warn>${LOAD_WARN})." \
       "ceph may be degraded; consider 'chpc_degraded on' to route work to RIS." >&2
fi

exit 0
