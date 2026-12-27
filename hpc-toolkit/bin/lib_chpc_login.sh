# shellcheck shell=bash
# hpc/lib_chpc_login.sh — health-aware CHPC login-node resolution.
#
# Sourced by hpc/config.sh's `chpc)` branch (and usable standalone in tests).
# Provides `resolve_chpc_login_host`, which selects a CHPC login node from a
# candidate list, censoring excluded or unhealthy nodes, and caches the result
# in the exported REMOTE_HOST so the CHPC wrappers (submit.sh, ci_pr.sh,
# queue_depth.sh, push.sh) do not each re-probe.
#
# CHPC normally fronts its login nodes with the load-balancer alias
# the load-balanced CHPC login alias. When a native node is down, the LB itself can become
# unreachable (2026-06: node 01 down → the login round-robin is blocked,
# leaving only node 02 directly). This resolver bypasses the LB by probing the
# native nodes (node 02, node 01) directly and selecting the first healthy
# one (analytic_signal_sst's hpc/lib_ris_login.sh does the same for RIS).
#
# /scratch (2026-10-26, toolkit): CHPC often fails to mount /scratch on one login
# node while ssh to it still works, so an ssh-only probe can select a node whose
# /scratch is the empty local disk (vat2026 hpc-ci pushes failed with "does not
# appear to be a git repository"). When CHPC_SCRATCH_PROBE_PATH is set (config.sh
# sets it to ${HPC_SCRATCH}/PycharmProjects), the same ssh call also requires that
# directory, at no extra round trip.
#
# Design (SRP): this file owns ONLY CHPC login-host selection. The RIS path is
# untouched. The probe is injectable (CHPC_LOGIN_PROBE_CMD test seam) so unit
# tests need no real SSH.

# ---------------------------------------------------------------------------
# Tunables (env-overridable; defaults are the only place a login node is named)
# ---------------------------------------------------------------------------

# Ordered candidate list of native CHPC login nodes as FULL FQDNs (the CHPC
# REMOTE_HOST has always been an FQDN, unlike RIS's ssh-config aliases). The
# first healthy, non-excluded node wins. node 01 is listed first: it is back
# up (2026-07, superseding the 2026-06 "01 down" outage) AND is the node that
# mounts the group ceph share cleanly, whereas node 02 intermittently presents
# ceph as an unmounted root:root autofs stub (analytic_signal_sst docs/known_issues.md). The health
# probe still guards both, so if 01 is ever down resolution fails over to 02.
# No default candidate list on purpose: hpc/config.sh is the ONLY file allowed to carry
# internal hostnames (tests/test_source_hostnames.py, .gitleaks.toml), so it exports
# CHPC_LOGIN_CANDIDATES before sourcing this library. Empty here means "unconfigured".
: "${CHPC_LOGIN_CANDIDATES:=}"

# Space-separated nodes to skip unconditionally (operator per-node DISABLE knob).
# Default is EMPTY now that node 01 is back up (the 2026-06 default-exclusion
# is retired). The `-` (not `:=`) default honors an explicitly-set EMPTY value
# as "no exclusions"; set CHPC_LOGIN_EXCLUDE=<fqdn> to censor a node again.
CHPC_LOGIN_EXCLUDE="${CHPC_LOGIN_EXCLUDE-}"

# Per-node health-probe connect timeout (seconds).
: "${CHPC_LOGIN_PROBE_TIMEOUT:=8}"

# Ceph-aware selection (node 02 intermittently shows the
# group ceph share as an unmounted root:root stub — ssh answers, but every
# project path reads Permission denied). When CHPC_LOGIN_REQUIRE_CEPH is
# non-empty, a candidate must ALSO pass a ceph-mount probe (the share at
# CHPC_CEPH_PROBE_PATH is a real, non-root-owned mount) to be selected — so
# ceph-touching ops (globus, ceph reads/writes) land on the node where ceph is
# actually mounted. Default OFF: general ops keep the ssh-only probe.
# CHPC_CEPH_PROBE_PATH is intentionally EMPTY by default — the group ceph path
# is a protected token (SPEC-SEC §12.7 / the SLURM-account lint), so it is NOT
# hardcoded here; ceph-touching callers pass it from config.yaml (the single
# source of truth for data paths). When it is empty the probe fail-OPENs (cannot
# verify → does not skip). CHPC_CEPH_PROBE_CMD is the injectable test seam.
: "${CHPC_LOGIN_REQUIRE_CEPH:=}"
: "${CHPC_CEPH_PROBE_PATH:=}"
: "${CHPC_CEPH_PROBE_CMD:=}"

# CHPC_SCRATCH_PROBE_PATH: directory that must exist on a healthy node (the shared
# /scratch tree). Unset or empty skips the check. Deliberately NOT initialized here:
# config.sh sources this file first and then applies its default only when the
# variable is unset, which an initialization to "" would defeat.

# SSH user used by the default probe: REMOTE_USER if config.sh already set it, else the
# site file's HPC_USER (no built-in default; an empty user means ssh's own default).
: "${CHPC_LOGIN_USER:=${REMOTE_USER:-${HPC_USER:-}}}"

# Quiet flag: non-empty suppresses the one-line stderr note of the chosen node.
: "${CHPC_LOGIN_QUIET:=}"

# Test seam: a command TEMPLATE that probes one node. The literal substring
# `{node}` (if present) is replaced with the node FQDN; otherwise the node is
# appended as a final argument. Exit 0 == healthy. When unset, the default real
# SSH probe (`_chpc_probe_node`) is used.
: "${CHPC_LOGIN_PROBE_CMD:=}"

# ---------------------------------------------------------------------------
# Default health probe
# ---------------------------------------------------------------------------

# _chpc_probe_node <node-fqdn>
#   Return 0 if the node answers a fast, non-interactive SSH within the timeout
#   and, when CHPC_SCRATCH_PROBE_PATH is set, that directory exists there.
#   Bound the TOTAL probe with `timeout` (a node that accepts TCP but stalls in
#   the SSH handshake is not capped by ConnectTimeout alone).
_chpc_probe_node() {
  local node="$1" remote_cmd="true"
  local _to=""
  [ -n "${CHPC_SCRATCH_PROBE_PATH:-}" ] && remote_cmd="test -d '${CHPC_SCRATCH_PROBE_PATH}'"
  command -v timeout >/dev/null 2>&1 && _to="timeout $(( CHPC_LOGIN_PROBE_TIMEOUT + 2 ))"
  ${_to} ssh -o BatchMode=yes \
      -o StrictHostKeyChecking=accept-new \
      -o "ConnectTimeout=${CHPC_LOGIN_PROBE_TIMEOUT}" \
      "${CHPC_LOGIN_USER:+${CHPC_LOGIN_USER}@}${node}" "${remote_cmd}" >/dev/null 2>&1
}

# _chpc_probe_dispatch <node> — route through the injectable seam when set.
_chpc_probe_dispatch() {
  local node="$1"
  if [ -n "${CHPC_LOGIN_PROBE_CMD}" ]; then
    local cmd="${CHPC_LOGIN_PROBE_CMD}"
    if [ "${cmd}" != "${cmd/\{node\}/}" ]; then
      cmd="${cmd//\{node\}/${node}}"
    else
      cmd="${cmd} ${node}"
    fi
    ( eval "${cmd}" )
  else
    _chpc_probe_node "${node}"
  fi
}

# _chpc_probe_ceph <node-fqdn>
#   Return 0 if the group ceph share is a REAL mount on the node (owned by a
#   non-root user), 1 if it is an unmounted root:root autofs stub, absent, or
#   the ssh times out. A real mount is owned by the user; the stub is
#   `drwxr-x--- root root 0`.
_chpc_probe_ceph() {
  local node="$1"
  # Fail-OPEN when no probe path is configured: an unconfigured REQUIRE_CEPH
  # must not skip every node (the group ceph path is supplied by ceph callers
  # from config, not hardcoded here — see the CHPC_CEPH_PROBE_PATH note above).
  [ -n "${CHPC_CEPH_PROBE_PATH}" ] || return 0
  local _to=""
  command -v timeout >/dev/null 2>&1 && _to="timeout $(( CHPC_LOGIN_PROBE_TIMEOUT + 2 ))"
  ${_to} ssh -o BatchMode=yes \
      -o StrictHostKeyChecking=accept-new \
      -o "ConnectTimeout=${CHPC_LOGIN_PROBE_TIMEOUT}" \
      "${CHPC_LOGIN_USER:+${CHPC_LOGIN_USER}@}${node}" \
      "test -d '${CHPC_CEPH_PROBE_PATH}' && [ \"\$(stat -c '%U' '${CHPC_CEPH_PROBE_PATH}' 2>/dev/null)\" != root ]" \
      >/dev/null 2>&1
}

# _chpc_probe_ceph_dispatch <node> — route through the injectable seam when set.
_chpc_probe_ceph_dispatch() {
  local node="$1"
  if [ -n "${CHPC_CEPH_PROBE_CMD}" ]; then
    local cmd="${CHPC_CEPH_PROBE_CMD}"
    if [ "${cmd}" != "${cmd/\{node\}/}" ]; then
      cmd="${cmd//\{node\}/${node}}"
    else
      cmd="${cmd} ${node}"
    fi
    ( eval "${cmd}" )
  else
    _chpc_probe_ceph "${node}"
  fi
}

# _chpc_is_excluded <node>
_chpc_is_excluded() {
  local node="$1" ex
  for ex in ${CHPC_LOGIN_EXCLUDE}; do
    [ "${ex}" = "${node}" ] && return 0
  done
  return 1
}

# resolve_chpc_login_host
#   Echo the selected CHPC login host (FQDN, one of CHPC_LOGIN_CANDIDATES).
#   Precedence:
#     1. CHPC_LOGIN_HOST set -> echo verbatim, NO probing (backward compat).
#     2. Else walk CHPC_LOGIN_CANDIDATES, skipping excluded / unhealthy nodes;
#        return the first survivor.
#     3. If none survive -> WARN, fall back to the first non-excluded candidate,
#        return 0 (sourcing config.sh is non-fatal by design; the hard failure,
#        if any, belongs at actual CHPC use).
resolve_chpc_login_host() {
  if [ -n "${CHPC_LOGIN_HOST:-}" ]; then
    [ -z "${CHPC_LOGIN_QUIET}" ] && \
      echo "[hpc] CHPC login host pinned to '${CHPC_LOGIN_HOST}' via CHPC_LOGIN_HOST (probe skipped)." >&2
    printf '%s\n' "${CHPC_LOGIN_HOST}"
    return 0
  fi

  if [ -z "${CHPC_LOGIN_CANDIDATES// /}" ]; then
    echo "ERROR: resolve_chpc_login_host: CHPC_LOGIN_CANDIDATES is empty; hpc/config.sh must" >&2
    echo "       export it before sourcing lib_chpc_login.sh (hostnames live only there)." >&2
    return 1
  fi
  local node skipped_excluded="" failed_probe="" failed_ceph=""
  for node in ${CHPC_LOGIN_CANDIDATES}; do
    if _chpc_is_excluded "${node}"; then
      skipped_excluded="${skipped_excluded} ${node}"
      continue
    fi
    if _chpc_probe_dispatch "${node}"; then
      # ssh-healthy; when ceph is required, also demand a real ceph mount so a
      # stubbed node (node 02 intermittently) is passed over for ceph ops.
      if [ -n "${CHPC_LOGIN_REQUIRE_CEPH}" ] && ! _chpc_probe_ceph_dispatch "${node}"; then
        failed_ceph="${failed_ceph} ${node}"
        continue
      fi
      [ -z "${CHPC_LOGIN_QUIET}" ] && \
        echo "[hpc] CHPC login host resolved to '${node}' (first healthy of: ${CHPC_LOGIN_CANDIDATES})." >&2
      printf '%s\n' "${node}"
      return 0
    fi
    failed_probe="${failed_probe} ${node}"
  done

  local fallback=""
  for node in ${CHPC_LOGIN_CANDIDATES}; do
    if ! _chpc_is_excluded "${node}"; then
      fallback="${node}"
      break
    fi
  done
  [ -z "${fallback}" ] && fallback="${CHPC_LOGIN_CANDIDATES%% *}"
  {
    echo "WARNING: no healthy CHPC login node among candidates: ${CHPC_LOGIN_CANDIDATES}"
    [ -n "${skipped_excluded}" ] && echo "  censored via CHPC_LOGIN_EXCLUDE:${skipped_excluded}"
    [ -n "${failed_probe}" ]     && echo "  failed health probe (ssh, timeout ${CHPC_LOGIN_PROBE_TIMEOUT}s${CHPC_SCRATCH_PROBE_PATH:+, or ${CHPC_SCRATCH_PROBE_PATH} missing}):${failed_probe}"
    [ -n "${failed_ceph}" ]      && echo "  ssh-healthy but ceph share is a stub (CHPC_LOGIN_REQUIRE_CEPH):${failed_ceph}"
    echo "  Defaulting REMOTE_HOST to '${fallback}'. If a real CHPC operation then"
    echo "  fails, suspect the institutional VPN/LAN or a CHPC outage, NOT this resolver;"
    echo "  override with CHPC_LOGIN_HOST=<fqdn>. (config.sh sourcing is non-fatal.)"
  } >&2
  printf '%s\n' "${fallback}"
  return 0
}
