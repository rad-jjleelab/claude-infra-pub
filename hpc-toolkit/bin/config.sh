# shellcheck shell=bash
# Sourced by all hpc/ scripts — variables are used by the sourcing script.
# shellcheck disable=SC2034

HPC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="${HPC_DIR}/sync_manifest.conf"

# ---------------------------------------------------------------------------
# Site values: cluster user, hosts, filesystem roots, SLURM accounts and partitions, Globus
# collections. They are the operator's, not the toolkit's, so they live OUTSIDE this
# repository in a site file with NO defaults here (plan for claude-infra-pub, 2026-12-20:
# placeholders in public code, real values in the private overlay). The file is a sourced
# KEY=VALUE shell fragment; the template, with example values, is
# templates/site.conf.example in the toolkit. It must exist on every host that sources this
# file: the Mac AND each cluster, where sbatch jobs source config.sh too (each cluster pulls the
# private overlay from GitHub and links the file into place).
# ---------------------------------------------------------------------------
CLAUDE_INFRA_SITE_CONF="${CLAUDE_INFRA_SITE_CONF:-${HOME}/.config/claude-infra/site.conf}"
if [ -f "$CLAUDE_INFRA_SITE_CONF" ]; then
  # shellcheck source=/dev/null
  . "$CLAUDE_INFRA_SITE_CONF"
fi

# site_value <NAME> — print site value NAME, or fail naming the file that should define it.
# There is no fallback: a missing value is a configuration error, not a guess.
site_value() {
  local n="$1"
  if [ -z "${!n:-}" ]; then
    echo "ERROR: ${n} is not set. Define it in ${CLAUDE_INFRA_SITE_CONF} (template: hpc-toolkit/templates/site.conf.example), or point CLAUDE_INFRA_SITE_CONF at your site file." >&2
    return 1
  fi
  printf '%s\n' "${!n}"
}

REMOTE_USER="${HPC_USER:-}"

# Per-project values (PROJECT_NAME, CONDA_ENV, DEFAULT_BRANCH, DOTFOLDER,
# SINGLE_CLUSTER, BRANCH_PROTECTION_CONTEXT, TEST_CMD, TEST_CMD_GPU). The
# toolkit reads these from hpc/project.conf rather than hardcoding the
# analytic_signal_sst names so the same scripts can be reused across
# sibling projects (brainsmash*). See hpc/project.conf for the schema.
#
# The source is guarded so config.sh remains usable in test fixtures
# (tests/test_fetch_sh.py, tests/test_submit_sh.py) that build minimal
# fake projects with only the scripts they exercise. Consumers' code
# uses ${VAR:-default} so missing values fall back to the prior
# hardcoded defaults — i.e. config.sh without project.conf behaves
# identically to pre-Phase-0 config.sh.
if [ -f "${HPC_DIR}/project.conf" ]; then
    # shellcheck source=project.conf
    . "${HPC_DIR}/project.conf"
fi

# CHPC ssh circuit breaker (chpc_ssh wrapper + helpers). Lives alongside this
# file in both the toolkit (bin/) and installed (hpc/) layouts, so resolve it
# relative to config.sh. It reads $REMOTE/$HPC_TARGET lazily at call time, so
# sourcing it here (before those are set) is safe. See ssh_breaker.sh for the
# breaker contract and its CHPC_SSH_* env knobs.
#
# Sourced CONDITIONALLY (like project.conf above): a minimal test fixture that
# builds a fake project with only the scripts it exercises may omit
# ssh_breaker.sh, and an unconditional `.` of a missing file aborts the sourcing
# script under `set -e`. Real hpc/ always ships ssh_breaker.sh alongside this
# file. When absent, callers that need chpc_ssh will fail loudly at call time.
if [ -f "${HPC_DIR}/ssh_breaker.sh" ]; then
  # shellcheck source=ssh_breaker.sh
  . "${HPC_DIR}/ssh_breaker.sh"
fi

# Health-aware CHPC login-node resolver (resolve_chpc_login_host) and remote-URL
# rewriting (resolve_remote_push_url, with_resolved_remote). CHPC is never reached
# through a round-robin login alias: a cluster can fail to mount /scratch on one login
# node while ssh still answers, and the alias picks by coin flip. Conditional for the same
# minimal-fixture reason as ssh_breaker.sh above. (SRP: each lib owns one concern.)
if [ -f "${HPC_DIR}/lib_chpc_login.sh" ]; then
  # The candidate login nodes come from the site file (CHPC_LOGIN_CANDIDATES, preferred node
  # first); neither this file nor the library names a host.
  export CHPC_LOGIN_CANDIDATES="${CHPC_LOGIN_CANDIDATES:-}"
  # shellcheck source=lib_chpc_login.sh
  . "${HPC_DIR}/lib_chpc_login.sh"
fi
if [ -f "${HPC_DIR}/lib_remote_url.sh" ]; then
  # shellcheck source=lib_remote_url.sh
  . "${HPC_DIR}/lib_remote_url.sh"
fi
# Without lib_remote_url.sh, callers' `with_resolved_remote <remote> cmd...` runs cmd as is.
declare -f with_resolved_remote >/dev/null 2>&1 || with_resolved_remote() { shift; "$@"; }

# ---------------------------------------------------------------------------
# Multi-cluster dispatch
#
# HPC_TARGET selects the active cluster.  Set explicitly or let auto-detect
# choose.  Valid values: "chpc", "ris".
# ---------------------------------------------------------------------------

_detect_hpc_target() {
  # Priority chain mirrors Python Config._detect_host_profile().
  # On-cluster: resolved instantly via filesystem/hostname (steps 2–3).
  # MacBook: the sticky preference file (step 4) is consulted BEFORE the
  # SSH probe (step 5) so detection is deterministic — the probe order is
  # otherwise a race (whichever cluster's login node answers first wins).
  # Pin a per-machine default with:
  #   echo ris > "${DOTFOLDER}/.hpc_target"
  # Neither cluster is "the" default: CHPC and RIS are both first-class;
  # RIS GPUs give a ~3-4x SST speedup, so RIS is often preferred for GPU
  # precompute. The fix for ambiguous detection is to make the resolved
  # target visible, not to hard-code a winner.

  # 1. Explicit env var (highest priority)
  if [ -n "${HPC_TARGET:-}" ]; then echo "$HPC_TARGET"; return; fi

  # 2. Filesystem signature (robust on login + compute nodes): a directory that exists
  #    only on that cluster (site file: CHPC_FS_SIGNATURE, RIS_FS_SIGNATURE).
  if [ -n "${CHPC_FS_SIGNATURE:-}" ] && [ -d "$CHPC_FS_SIGNATURE" ]; then echo "chpc"; return; fi
  if [ -n "${RIS_FS_SIGNATURE:-}" ] && [ -d "$RIS_FS_SIGNATURE" ]; then echo "ris"; return; fi

  # 3. Hostname, against the site file's space-separated glob lists.
  local fqdn glob
  fqdn="$(hostname -f 2>/dev/null || hostname)"
  for glob in ${CHPC_FQDN_GLOBS:-}; do
    # shellcheck disable=SC2254  # the glob is the point
    case "$fqdn" in $glob) echo "chpc"; return ;; esac
  done
  for glob in ${RIS_FQDN_GLOBS:-}; do
    # shellcheck disable=SC2254
    case "$fqdn" in $glob) echo "ris"; return ;; esac
  done

  # 4. Sticky preference file — the operator's per-machine default.
  #    Consulted BEFORE the SSH probe so the MacBook resolves
  #    deterministically instead of racing the two login nodes.
  local pref_file="${DOTFOLDER}/.hpc_target"
  if [ -f "$pref_file" ]; then
    local pref
    pref="$(tr -d '[:space:]' < "$pref_file")"
    if [ -n "$pref" ]; then
      echo "[hpc] HPC_TARGET not set — using '${pref}' from ${pref_file}." >&2
      echo "$pref"; return
    fi
  fi

  # 4.5. SINGLE_CLUSTER from hpc/project.conf — a project.conf-pinned
  #      cluster wins over the SSH probe race but yields to explicit env
  #      var, on-cluster detection, hostname, and operator sticky-pref file.
  #      $SINGLE_CLUSTER is sourced from project.conf at the top of
  #      config.sh, so it's defined here if and only if the project pinned
  #      a single cluster.
  if [ -n "${SINGLE_CLUSTER:-}" ]; then
    case "$SINGLE_CLUSTER" in
      chpc|ris)
        echo "[hpc] HPC_TARGET not set — using '${SINGLE_CLUSTER}' from project.conf SINGLE_CLUSTER." >&2
        echo "$SINGLE_CLUSTER"; return
        ;;
      *)
        echo "[hpc] WARNING: ignoring invalid SINGLE_CLUSTER='${SINGLE_CLUSTER}' (must be chpc or ris)" >&2
        ;;
    esac
  fi

  # 5. SSH probe (last resort: no env var, not on a cluster, no sticky
  #    file, no SINGLE_CLUSTER pin). The probe order is NOT authoritative —
  #    whichever login node answers first wins — so this path announces
  #    itself loudly.
  if [ -n "${RIS_LOGIN_HOST:-}" ] && ssh -o ConnectTimeout=3 -o BatchMode=yes "$RIS_LOGIN_HOST" true 2>/dev/null; then
    echo "[hpc] HPC_TARGET auto-detected as 'ris' via SSH probe — order is a race; create ${pref_file} to pin." >&2
    echo "ris"; return
  fi
  if [ -n "${CHPC_LOGIN_HOST:-${CHPC_LOGIN_CANDIDATES%% *}}" ] && ssh -o ConnectTimeout=3 -o BatchMode=yes "${CHPC_LOGIN_HOST:-${CHPC_LOGIN_CANDIDATES%% *}}" true 2>/dev/null; then
    echo "[hpc] HPC_TARGET auto-detected as 'chpc' via SSH probe — order is a race; create ${pref_file} to pin." >&2
    echo "chpc"; return
  fi

  # 6. Fail explicitly — never silently guess wrong
  echo "ERROR: Cannot detect HPC target. Set HPC_TARGET=chpc|ris or create ${DOTFOLDER}/.hpc_target" >&2
  exit 1
}
HPC_TARGET="$(_detect_hpc_target)"

# _site_assign DEST SRC [DEST SRC ...] — DEST=<site value SRC>, exiting the sourcing shell when
# SRC is unset (the same fail-loud contract as the HPC_TARGET checks above and below).
_site_assign() {
  local _v
  while [ $# -ge 2 ]; do
    _v="$(site_value "$2")" || exit 1
    printf -v "$1" '%s' "$_v"
    shift 2
  done
}

_site_assign REMOTE_USER HPC_USER
case "$HPC_TARGET" in
  chpc)
    _site_assign HPC_SCRATCH CHPC_SCRATCH SLURM_ACCOUNT CHPC_SLURM_ACCOUNT \
      PARTITION_CPU CHPC_PARTITION_CPU PARTITION_GPU CHPC_PARTITION_GPU \
      PARTITION_SHORT CHPC_PARTITION_SHORT CONDA_PREFIX_HPC CHPC_CONDA_PREFIX
    [ -n "${CHPC_LOGIN_CANDIDATES:-}" ] || { site_value CHPC_LOGIN_CANDIDATES >/dev/null; exit 1; }
    HPC_PROJECTS="${HPC_SCRATCH}/PycharmProjects"
    # A healthy login node answers ssh AND has the shared /scratch tree mounted.
    # The `-` default lets CHPC_SCRATCH_PROBE_PATH= (empty) switch the check off.
    CHPC_SCRATCH_PROBE_PATH="${CHPC_SCRATCH_PROBE_PATH-${HPC_PROJECTS}}"
    export CHPC_SCRATCH_PROBE_PATH
    # Precedence: CHPC_LOGIN_HOST (verbatim) > first healthy, non-excluded node in
    # CHPC_LOGIN_CANDIDATES > fallback: the first candidate.
    # Non-fatal: sourcing config.sh must not hard-fail off-cluster.
    if declare -f resolve_chpc_login_host >/dev/null 2>&1; then
      REMOTE_HOST="$(resolve_chpc_login_host)" || REMOTE_HOST="${CHPC_LOGIN_HOST:-${CHPC_LOGIN_CANDIDATES%% *}}"
    else
      REMOTE_HOST="${CHPC_LOGIN_HOST:-${CHPC_LOGIN_CANDIDATES%% *}}"
    fi
    export REMOTE_HOST
    # Optional, project-flavoured data roots (empty when the site file leaves them out):
    # the canonical outputs tree and the SLURM precompute staging directory. On CHPC the
    # staging dir is on fast /scratch and a promote step copies to the canonical tree.
    CEPH_DATA_ROOT="${CHPC_CEPH_DATA_ROOT:-}"
    PRECOMPUTE_STAGING_DIR="${CHPC_PRECOMPUTE_STAGING_DIR:-}"
    # CONDA_PREFIX_HPC is an absolute cluster path (site file), never ${HOME}-relative: this
    # file is sourced on the Mac and inside sbatch jobs, where ${HOME} differs.
    CONTAINER_SUPPORT=false
    CONTAINER_IMAGE=""
    CONTAINER_MOUNTS=""
    ;;
  ris)
    _site_assign REMOTE_HOST RIS_LOGIN_HOST HPC_SCRATCH RIS_SCRATCH \
      SLURM_ACCOUNT RIS_SLURM_ACCOUNT PARTITION_CPU RIS_PARTITION_CPU \
      PARTITION_GPU RIS_PARTITION_GPU PARTITION_SHORT RIS_PARTITION_SHORT \
      CONDA_PREFIX_HPC RIS_CONDA_PREFIX
    HPC_PROJECTS="${HPC_SCRATCH}/PycharmProjects"
    # RIS has no /scratch <-> canonical-tree split: precompute writes directly to the
    # canonical location, no promote step. Both optional, as on CHPC.
    CEPH_DATA_ROOT="${RIS_CEPH_DATA_ROOT:-}"
    PRECOMPUTE_STAGING_DIR="${RIS_PRECOMPUTE_STAGING_DIR:-}"
    CONTAINER_SUPPORT=true
    CONTAINER_IMAGE="${RIS_CONTAINER_IMAGE:-}"
    CONTAINER_MOUNTS="${RIS_CONTAINER_MOUNTS:-}"
    ;;
  *)
    echo "ERROR: Unknown HPC_TARGET='${HPC_TARGET}'. Use 'chpc' or 'ris'." >&2
    exit 1
    ;;
esac
REMOTE="${REMOTE_USER}@${REMOTE_HOST}"

# ---------------------------------------------------------------------------
# Git remote naming
#
# Each HPC target gets its own local git remote (named after HPC_TARGET, e.g.
# `chpc` or `ris`) so both clusters can coexist as parallel push destinations.
# The legacy `hpc` remote — created before the dual-target split — is still
# honoured by the fan-out logic in supervisor-finalize.sh and /commit during
# migration. Once a target's per-name remote is set up, the legacy `hpc`
# remote may be removed manually:  git remote remove hpc
# ---------------------------------------------------------------------------

LOCAL_REMOTE_NAME="${HPC_TARGET}"

# All known HPC-class remote names, ordered for fan-out iteration.
# Add new clusters here as they come online.
HPC_REMOTE_NAMES=(chpc ris hpc)

# ---------------------------------------------------------------------------
# Globus endpoints (used by hpc/globus_sync.sh for bulk data transfer
# between MacBook, CHPC, and RIS).
#
# All six come from the site file (optional: empty until a site uses Globus). Look up a
# collection's UUID once with `globus endpoint search '<name>'`. In the site file, write each
# as GLOBUS_ENDPOINT_X="${GLOBUS_ENDPOINT_X:-<uuid>}" so a per-shell env var still wins.
#
# Path prefixes compose absolute Globus paths from project-relative subpaths:
#   GLOBUS_PATH_CHPC  a collection rooted AT a filesystem drops that root's prefix
#                     (e.g. a collection over /ceph serves /ceph/x as /x); data on a
#                     filesystem the collection does not expose must be staged first.
#   GLOBUS_PATH_RIS   a collection rooted at "/" with ACL-gated visibility needs the FULL
#                     POSIX prefix; collection-relative paths there return 403
#                     EndpointPermissionDenied.
#   GLOBUS_PATH_MACBOOK  Globus Connect Personal serves only the paths allow-listed in
#                     ~/.globusonline/lta/config-paths; by default ~/ appears as /~/.
# ---------------------------------------------------------------------------
GLOBUS_ENDPOINT_CHPC="${GLOBUS_ENDPOINT_CHPC:-}"
GLOBUS_ENDPOINT_RIS="${GLOBUS_ENDPOINT_RIS:-}"
GLOBUS_ENDPOINT_MACBOOK="${GLOBUS_ENDPOINT_MACBOOK:-}"
GLOBUS_PATH_CHPC="${GLOBUS_PATH_CHPC:-}"
GLOBUS_PATH_RIS="${GLOBUS_PATH_RIS:-}"
GLOBUS_PATH_MACBOOK="${GLOBUS_PATH_MACBOOK:-}"

require_ssh() {
  # Route the reachability gate through the CHPC circuit breaker so a probe
  # against degraded CHPC login nodes counts toward the failure streak (and is
  # refused once the breaker trips) instead of hammering the server. For RIS /
  # non-CHPC $REMOTE, chpc_ssh bypasses the breaker and behaves like plain ssh.
  # Healthy path is unchanged: success returns 0 and the caller proceeds.
  #
  # Distinguish a SYNTHETIC refusal (breaker OPEN / degraded → rc 3, rate limit
  # → rc 4; NO ssh was spawned) from a genuine unreachable result (rc 255 / any
  # other), so the error message is accurate instead of misdirecting the
  # operator to `ssh-add` when the key is fine and the breaker simply tripped.
  local rc=0
  chpc_ssh -q -o BatchMode=yes "$REMOTE" "exit" 2>/dev/null || rc=$?
  [ "$rc" -eq 0 ] && return 0
  case "$rc" in
    3) echo "ERROR: CHPC ssh circuit breaker OPEN or DEGRADED mode active — refusing to probe ${REMOTE} (no ssh attempted). CHPC networking may be degraded. Clear with 'chpc_ssh_reset' / 'chpc_degraded off', or wait for the cooldown." >&2 ;;
    4) echo "ERROR: CHPC ssh rate limit hit — too many recent attempts to ${REMOTE} (no ssh attempted). Back off, or clear the counter with 'chpc_ssh_rate_reset'." >&2 ;;
    *) echo "ERROR: Cannot reach ${REMOTE}. Try: ssh-add ~/.ssh/id_rsa" >&2 ;;
  esac
  exit 1
}

# Echo the DIRECT HPC python interpreter path for the active target's conda env,
# so callers can run `$(hpc_python) …` over ssh instead of the slower
# `source …/conda.sh && conda activate …` shell dance (which spawns extra
# subshells — costly, and best avoided while CHPC's login nodes are under
# ceph-maintenance load). Standard conda layout: <prefix>/envs/<env>/bin/python.
# CONDA_PREFIX_HPC and CONDA_ENV come from the per-target stanza above and
# hpc/project.conf respectively.
hpc_python() {
  printf '%s\n' "${CONDA_PREFIX_HPC}/envs/${CONDA_ENV}/bin/python"
}

# Fail-fast ssh options for CHPC probes (connect timeout + server-alive
# keepalives so a wedged connection dies instead of blocking in D-state).
# Overridable per-shell via CHPC_SSH_CONNECT_TIMEOUT. Validated to a
# non-negative integer (case-guarded inline so this does not depend on
# ssh_breaker.sh's _chpc_ssh_int, which may be absent in a minimal fixture);
# a fat-fingered "10m" falls back to 10 instead of producing a broken -o arg.
CHPC_SSH_CONNECT_TIMEOUT="${CHPC_SSH_CONNECT_TIMEOUT:-10}"
case "$CHPC_SSH_CONNECT_TIMEOUT" in ''|*[!0-9]*) CHPC_SSH_CONNECT_TIMEOUT=10 ;; esac

# Returns 0 if the named git remote exists in the cwd repo, 1 otherwise.
remote_exists() {
  git config --get "remote.${1}.url" >/dev/null 2>&1
}

# Resolve the canonical project name from the *primary* git worktree.
#
# Under a secondary git worktree, $1's basename carries a branch slug
# (e.g. <project>-<branch>) that matches no HPC path — only the
# primary clone is synced via hpc/push.sh, so submit.sh / fetch.sh must
# target ${HPC_PROJECTS}/<project> regardless of which worktree
# they are invoked from. The primary worktree is always the first
# `worktree` entry of `git worktree list --porcelain`. Falls back to the
# directory basename outside a git repo (e.g. a tarball deployment).
#
# Usage: PROJECT_NAME="$(resolve_project_name "$PROJECT_ROOT")"
resolve_project_name() {
  local project_root="$1" primary_wt
  primary_wt="$(git -C "$project_root" worktree list --porcelain 2>/dev/null \
    | awk '$1=="worktree" && !seen {print $2; seen=1}')" || primary_wt=""
  if [ -n "$primary_wt" ]; then
    basename "$primary_wt"
  else
    basename "$project_root"
  fi
}
