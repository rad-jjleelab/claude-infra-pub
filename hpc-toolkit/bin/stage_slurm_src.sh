#!/bin/bash
# shellcheck shell=bash
################################################################################
# stage_slurm_src.sh — deliver the source tree at a git SHA to a PINNED SNAPSHOT
# on the HPC's /scratch (BeeGFS) via a SINGLE rsync, bypassing the git-bare +
# post-receive `reset --hard` + hpc-ci entirely.
#
# WHY: during the ceph maintenance window (CHPC degraded), the operator still
# needs exactly one CHPC op — get a merged PR's source onto CHPC so a SLURM
# array can run. The normal `git push` → bare repo → post-receive `reset --hard`
# → hpc-ci path is heavy and touches degraded infra. This script instead:
#   * resolves the SHA locally (no remote git),
#   * `git archive`s the tree into a temp dir + stamps a `.git_sha` provenance,
#   * transfers it with ONE rsync to a staging dir on /scratch (a HEALTHY
#     filesystem, separate from the degraded CephFS),
#   * finalizes atomically into the immutable-by-sha snapshot layout that
#     pin_snapshot uses:  ${HPC_PROJECTS}/_pinned_snapshots/${PROJECT_NAME}/<sha12>
#     sealed with a `.complete` sentinel.
#
# It is the one "absolutely necessary" degraded-window CHPC op, and it is
# admin-safe: it routes every ssh through the CHPC circuit breaker with
# CHPC_SSH_HEALTHCHECK=1, so it is refused ONLY when the breaker is OPEN
# (recent CHPC unreachability) — NOT merely because degraded mode is active.
#
# Usage:
#   stage_slurm_src.sh <sha-or-ref> [--cluster chpc|ris] [--force] [--dry-run]
#
#   <sha>       git commit/ref to stage. Must be present locally (else error
#               with a `git fetch origin` hint). Resolved to a FULL sha and a
#               12-char SHA12.
#   --cluster   sets HPC_TARGET before config.sh resolves REMOTE/HPC_PROJECTS
#               (default: auto-detected/pinned target).
#   --force     re-transfer even if the snapshot already exists (.complete).
#   --dry-run   print the plan (SHA, DEST, REMOTE) and exit; no remote op.
#
# On success prints DEST on stdout (clean — it is the HPC_SUBMIT_DIR for the
# array) and a one-line note on stderr.
################################################################################

# ── DEPRECATED (operator ruling 2026-12-18): Mac-to-cluster code push. Removal 2027-01-08.
# First action: warn on stderr, then continue as before. Wording: hpc/lib_deprecation.sh.
# shellcheck source=lib_deprecation.sh
if . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_deprecation.sh" 2>/dev/null; then
  hpc_code_push_deprecation_warn stage_slurm_src.sh
else
  echo "⚠️  DEPRECATED: hpc/stage_slurm_src.sh pushes code from the Mac to a cluster (hpc/lib_deprecation.sh missing; see docs/hpc-toolkit-reference.md)." >&2
fi

_STAGE_HPC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Injectable rsync ──────────────────────────────────────────────────────────
# Default body is a real rsync. Tests override this to copy locally + touch a
# sentinel, so the single-transfer contract can be asserted without a network
# round-trip. The production path always routes through this default.
_stage_rsync() {
  rsync "$@"
}

_stage_usage() {
  cat <<'EOF'
Usage: stage_slurm_src.sh <sha-or-ref> [--cluster chpc|ris] [--force] [--dry-run]

  Deliver the source tree at <sha-or-ref> to a pinned /scratch snapshot on the
  HPC via a single rsync (no git-bare, no post-receive reset, no hpc-ci).

  --cluster chpc|ris  select the HPC target (default: auto-detected)
  --force             re-transfer even if the snapshot already exists
  --dry-run           print the plan and exit without any remote operation
EOF
}

_stage_main() {
  set -euo pipefail

  local sha="" cluster="" force=0 dry_run=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --cluster)   cluster="${2:?--cluster needs an argument (chpc|ris)}"; shift 2 ;;
      --cluster=*) cluster="${1#*=}"; shift ;;
      --force)     force=1; shift ;;
      --dry-run)   dry_run=1; shift ;;
      -h|--help)   _stage_usage; return 0 ;;
      --)          shift; break ;;
      -*)          echo "stage_slurm_src.sh: unknown option: $1" >&2; _stage_usage >&2; return 2 ;;
      *)           if [ -z "$sha" ]; then sha="$1"; else
                     echo "stage_slurm_src.sh: unexpected extra argument: $1" >&2; return 2
                   fi; shift ;;
    esac
  done
  [ -n "$sha" ] || { echo "stage_slurm_src.sh: missing <sha-or-ref>" >&2; _stage_usage >&2; return 2; }

  # ── 1. HPC_TARGET (from --cluster) then config.sh ──────────────────────────
  if [ -n "$cluster" ]; then
    case "$cluster" in
      chpc|ris) export HPC_TARGET="$cluster" ;;
      *) echo "stage_slurm_src.sh: invalid --cluster '${cluster}' (use chpc or ris)" >&2; return 2 ;;
    esac
  fi
  # config.sh gives REMOTE, HPC_PROJECTS, the breaker helpers, resolve_project_name.
  # shellcheck source=config.sh
  . "${_STAGE_HPC_DIR}/config.sh"

  # ── 2. Resolve FULL + SHA12 locally (error if absent) ──────────────────────
  local FULL SHA12
  if ! FULL="$(git rev-parse --verify --quiet "${sha}^{commit}" 2>/dev/null)"; then
    echo "stage_slurm_src.sh: commit '${sha}' not found locally." >&2
    echo "  run: git fetch origin      # then re-run stage_slurm_src.sh ${sha}" >&2
    return 1
  fi
  SHA12="$(git rev-parse --short=12 "$FULL")"

  local PROJECT_ROOT PROJECT_NAME SNAP_ROOT DEST BUILD
  PROJECT_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  PROJECT_NAME="$(resolve_project_name "$PROJECT_ROOT")"
  SNAP_ROOT="${HPC_PROJECTS}/_pinned_snapshots/${PROJECT_NAME}"
  DEST="${SNAP_ROOT}/${SHA12}"
  BUILD="${DEST}.building.$$"

  # ── dry-run: plan only, no remote op ───────────────────────────────────────
  if [ "$dry_run" = "1" ]; then
    echo "stage_slurm_src.sh --dry-run plan:"
    echo "  SHA     ${SHA12} (${FULL})"
    echo "  REMOTE  ${REMOTE}"
    echo "  DEST    ${DEST}"
    return 0
  fi

  # ── 3. Pre-flight the breaker as a health check (degraded-permitted) ───────
  # Every ssh this script issues is a HEALTHCHECK: under CHPC_SSH_HEALTHCHECK=1
  # the guard ignores degraded mode and refuses ONLY when the breaker is OPEN
  # (recent CHPC unreachability). For a non-CHPC $REMOTE (ris) the guard is a
  # pure bypass.
  export CHPC_SSH_HEALTHCHECK=1
  if ! chpc_ssh_guard "$REMOTE"; then
    echo "stage_slurm_src.sh: CHPC ssh circuit breaker is OPEN (CHPC unreachable);" \
         "refusing to stage. No transfer attempted." >&2
    return 4
  fi

  # ── 4. Cache HIT — immutable-by-sha, skip unless --force ───────────────────
  # We ask the remote to echo HIT/MISS (command always exits 0) rather than
  # letting `test -f` return 1, so a cache MISS is not mis-recorded by the
  # breaker as an ssh failure — while a real connection failure still surfaces.
  local hit
  hit="$(chpc_ssh "$REMOTE" "test -f '${DEST}/.complete' && echo HIT || echo MISS" 2>/dev/null || echo MISS)"
  if [ "$hit" = "HIT" ] && [ "$force" != "1" ]; then
    printf '%s\n' "$DEST"
    echo "stage_slurm_src.sh: snapshot ${SHA12} already complete at ${DEST} (cache hit; no transfer)." >&2
    return 0
  fi

  # ── 5. Build locally: archive the tree + stamp provenance ──────────────────
  local tmp
  tmp="$(mktemp -d)"
  # Expand $tmp into the trap NOW (it is function-local and gone by the time the
  # EXIT trap fires) and preserve the real exit status across cleanup, so the
  # rm's own rc never masquerades as this command's exit code.
  trap "ec=\$?; rm -rf '$tmp' 2>/dev/null; exit \$ec" EXIT
  git archive "$FULL" | tar -x -C "$tmp"
  printf '%s\n' "$FULL" > "$tmp/.git_sha"

  # ── 6. Transfer via a SINGLE rsync to a staging dir ────────────────────────
  local ssh_opts rc=0
  ssh_opts="ssh -o ConnectTimeout=${CHPC_SSH_CONNECT_TIMEOUT:-10} -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o BatchMode=yes"
  if _stage_rsync -a --delete -e "$ssh_opts" "$tmp/" "${REMOTE}:${BUILD}/"; then
    chpc_ssh_record_success "$REMOTE"
  else
    rc=$?
    chpc_ssh_record_failure "$REMOTE"
    echo "stage_slurm_src.sh: rsync to ${REMOTE}:${BUILD} failed (rc ${rc})." \
         "Staging dir left in place for inspection." >&2
    return "$rc"
  fi

  # ── 7. Finalize atomically ─────────────────────────────────────────────────
  # Distinguish a SYNTHETIC refusal (breaker OPEN rc3 / rate limit rc4 — no ssh
  # spawned, e.g. the breaker tripped between the rsync and here) from a genuine
  # finalize error. On refusal the rsync ALREADY delivered the tree to ${BUILD};
  # report that path for a retry and try to clean the orphan (best-effort — the
  # cleanup ssh may itself be refused, in which case the operator removes it).
  local frc=0
  chpc_ssh "$REMOTE" \
      "mkdir -p '${SNAP_ROOT}' && rm -rf '${DEST}' && mv '${BUILD}' '${DEST}' && touch '${DEST}/.complete'" || frc=$?
  if [ "$frc" -ne 0 ]; then
    if chpc_ssh_is_refusal_rc "$frc"; then
      echo "stage_slurm_src.sh: finalize REFUSED by the CHPC ssh breaker/rate limit (rc ${frc}) — snapshot NOT finalized." \
           "The single rsync already delivered the tree to ${REMOTE}:${BUILD}. Re-run this command later to finalize" \
           "(it will re-transfer), or finalize by hand once CHPC recovers. Attempting best-effort cleanup of the orphan…" >&2
      if ! chpc_ssh "$REMOTE" "rm -rf '${BUILD}'" >/dev/null 2>&1; then
        echo "stage_slurm_src.sh: could NOT remove orphaned staging dir (cleanup also refused/failed);" \
             "remove it manually: ${REMOTE}:${BUILD}" >&2
      fi
      return 4
    fi
    echo "stage_slurm_src.sh: finalize (atomic mv into place) failed on ${REMOTE} (rc ${frc}). Staging dir left at ${REMOTE}:${BUILD}." >&2
    return 5
  fi

  # ── 8. Report ──────────────────────────────────────────────────────────────
  printf '%s\n' "$DEST"
  echo "staged ${SHA12} → ${DEST} (single rsync to /scratch; no git-bare, no post-receive reset, no hpc-ci)" >&2
  return 0
}

# Only run when executed directly; sourcing (tests) just loads the functions so
# the mocks (_stage_rsync, _chpc_ssh_transport) can be injected before running.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  _stage_main "$@"
fi
