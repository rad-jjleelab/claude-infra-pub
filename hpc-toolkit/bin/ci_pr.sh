#!/bin/bash
################################################################################
# hpc/ci_pr.sh — MacBook-side driver for the HPC-based PR CI gate.
#
# Substrate for SPEC_development_workflow.md Pattern A′ (the HPC-CI variant of
# Pattern A, post 2026-05-25 Actions back-out). Replaces .github/workflows/ci.yml
# without using GitHub Actions runner minutes.
#
# Usage:
#   bash hpc/ci_pr.sh <branch>                       # Auto: load-balance + CPU
#   bash hpc/ci_pr.sh <branch> --gpu                 # Force a GPU shard too
#   bash hpc/ci_pr.sh <branch> --cluster=chpc        # Force CHPC (no LB)
#   bash hpc/ci_pr.sh <branch> --cluster=ris         # Force RIS (no LB)
#   bash hpc/ci_pr.sh <branch> --sha=<sha>           # Override target SHA (deliberate)
#   bash hpc/ci_pr.sh <branch> --sha=<sha> --await-origin [--origin-was=<sha0>]
#                                                    # Auto-fire form (hooks/pre-push):
#                                                    # wait for <sha> to land on origin;
#                                                    # <sha0> = origin's value before the push
#   bash hpc/ci_pr.sh <branch> --dry-run             # Show plan, no submit
#
# What it does:
#   1. Resolves <branch> to a SHA and BINDS it (see "Origin binding" below).
#   2. Probes CHPC + RIS queue depths via hpc/queue_depth.sh (skipped if
#      --cluster is forced).
#   3. Picks the cluster with the shorter CPU queue. Ties broken by config-
#      file preference (default: CHPC). For GPU runs, RIS preferred when both
#      are idle (per memory: RIS GPU gives 3-4x SST speedup).
#   4. Pushes TARGET_SHA to that cluster as <branch> via hpc/push.sh
#      --integration-test <branch> --integration-sha <TARGET_SHA>.
#   5. Submits hpc/ci_pr.sbatch (CPU) and optionally hpc/ci_pr_gpu.sbatch
#      (GPU) on the chosen cluster via hpc/submit.sh.
#   6. Posts an initial "pending" commit status to GitHub via gh API.
#   7. Prints JOB_ID, log location, polling command, and how to verify in
#      the PR's Checks panel.
#
# Origin binding (operator ruling R1, 2026-11-02 — promoted from idif2026):
#   The hpc-ci status is posted against TARGET_SHA, and the cluster is handed
#   EXACTLY TARGET_SHA (push.sh --integration-sha pins the refspec), so a local
#   branch that moves meanwhile cannot be built under TARGET_SHA's status. The
#   cluster's deploy checkout is SHARED, though: the sbatch builds CI_SHA in a
#   per-job worktree when the checkout is not at CI_SHA when the job starts, and
#   posts state=error ("could not run") if the shared checkout moves off CI_SHA
#   DURING the job. A move that returns to CI_SHA before the job ends (A→B→A) is
#   not caught; only an always-isolated build (asst's _ci_prolog.sh, R2) closes
#   that. TARGET_SHA must be a commit origin actually holds. This driver NEVER pushes to origin itself (it
#   used to, without SKIP_HPC_CI, re-entering the pre-push hook); the operator's
#   own `git push origin` publishes the sha.
#     default      TARGET_SHA = origin/<branch> (after a bounded best-effort
#                  fetch); REFUSED (2) if the local branch differs (ahead OR
#                  behind) — you probably meant to test commits you have not
#                  pushed. origin/<branch> absent → warn, bind to the local tip.
#     --sha        deliberate operator intent: bypasses the divergence refusal;
#                  the cluster builds the stated sha (it must be a local commit,
#                  or fetchable from origin/<branch>; else REFUSED 2).
#     --sha + --await-origin
#                  "this sha is EXPECTED on origin": poll origin (ls-remote) up to
#                  CI_PR_AWAIT_ORIGIN_TRIES (15) × CI_PR_AWAIT_ORIGIN_SLEEP (2 s),
#                  each query bounded by CI_PR_ORIGIN_TIMEOUT (20 s). With
#                  CI_PR_AWAIT_PUSH_PID set (the hook sets it to the pushing git
#                  process), polling starts only after that push exits.
#                  REFUSED (2) if it definitively did not land (origin moved to a
#                  different commit, or the push finished and origin still holds
#                  its old value); NOT OBSERVED (6) if origin still holds its old
#                  value and the push may still be in flight; exit 5 if origin
#                  could not be queried at all.
#     --origin-was origin's value BEFORE the push (pre-push stdin field 4; all
#                  zeros = new branch). Optional; without it the first value
#                  origin reports is the baseline.
#
# The sbatch script itself posts the terminal status (success / failure) via
# hpc/post_pr_status.py when it exits. This driver returns once the submit
# is confirmed; the actual CI runs asynchronously.
#
# Authentication assumed:
#   - SSH to the clusters' login nodes named in the site file (operator's keys).
#   - gh CLI authenticated on BOTH HPC hosts (one-time setup; see
#     hpc/post_pr_status.py header).
#
# Exit codes:
#   0  — submission successful (sbatch JOB_ID printed)
#   1  — argument parse error (incl. --await-origin without --sha)
#   2  — branch resolution / cluster-push failure, or an origin-binding REFUSAL
#        (ran, and the sha is not safely bindable or deliverable — nothing was
#        submitted)
#   3  — sbatch submission failure
#   4  — gh status post failure (non-fatal: the SLURM job continues)
#   5  — origin-binding COULD NOT BE VERIFIED (origin unreachable or timed out
#        under --await-origin, or while fetching a --sha absent locally) —
#        distinct from a refusal; nothing was submitted
#   6  — NOT OBSERVED under --await-origin: the window ran out with origin still
#        at its pre-push value and the push not known to have finished (it may
#        still be uploading). Neither landed nor refused; nothing was submitted
################################################################################

# ── DEPRECATED (operator ruling 2026-12-18): Mac-to-cluster code push. Removal 2027-01-08.
# First action: warn on stderr, then continue as before. Wording: hpc/lib_deprecation.sh.
# shellcheck source=lib_deprecation.sh
if . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_deprecation.sh" 2>/dev/null; then
  hpc_code_push_deprecation_warn ci_pr.sh
else
  echo "⚠️  DEPRECATED: hpc/ci_pr.sh pushes code from the Mac to a cluster (hpc/lib_deprecation.sh missing; see docs/hpc-toolkit-reference.md)." >&2
fi

set -euo pipefail

HPC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${HPC_DIR}/.." && pwd)"

# Source config.sh (which sources project.conf) for PROJECT_NAME,
# CONDA_ENV, DEFAULT_BRANCH, GH_REPO, SINGLE_CLUSTER, etc. Required
# under `set -u`; without it the post-Phase-0 refactor references
# below trip unbound-variable.
# shellcheck source=config.sh
. "${HPC_DIR}/config.sh"
# Bounded origin queries + the await loop (shared with hooks/pre-push).
# shellcheck source=lib_origin_bind.sh
. "${HPC_DIR}/lib_origin_bind.sh"

# ── Argument parsing ──────────────────────────────────────────────────────────

BRANCH=""
FORCE_CLUSTER=""
GPU_SHARD=false
OVERRIDE_SHA=""
AWAIT_ORIGIN=false
ORIGIN_WAS=""
ORIGIN_WAS_SET=false
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cluster=*) FORCE_CLUSTER="${1#*=}" ;;
    --cluster)   shift; FORCE_CLUSTER="${1:?--cluster requires chpc|ris}" ;;
    --gpu)       GPU_SHARD=true ;;
    --sha=*)     OVERRIDE_SHA="${1#*=}" ;;
    --sha)       shift; OVERRIDE_SHA="${1:?--sha requires 40-char hex}" ;;
    --await-origin) AWAIT_ORIGIN=true ;;
    --origin-was=*) ORIGIN_WAS="${1#*=}"; ORIGIN_WAS_SET=true ;;
    --origin-was)   shift; ORIGIN_WAS="${1:?--origin-was requires 40-char hex}"; ORIGIN_WAS_SET=true ;;
    --dry-run)   DRY_RUN=true ;;
    -h|--help)
      awk 'NR >= 3 && /^#####/ { exit } NR >= 3' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    -*)
      echo "ERROR: unknown flag '$1'" >&2
      exit 1
      ;;
    *)
      if [[ -z "$BRANCH" ]]; then
        BRANCH="$1"
      else
        echo "ERROR: unexpected positional arg '$1'" >&2
        exit 1
      fi
      ;;
  esac
  shift
done

if [[ -z "$BRANCH" ]]; then
  echo "Usage: ci_pr.sh <branch> [--cluster=chpc|ris] [--gpu] [--sha=<sha> [--await-origin [--origin-was=<sha>]]] [--dry-run]" >&2
  exit 1
fi

if [[ "$AWAIT_ORIGIN" == "true" && -z "$OVERRIDE_SHA" ]]; then
  echo "ERROR: --await-origin requires --sha=<sha> (it names the sha that is expected to land on origin)" >&2
  exit 1
fi
if [[ "$ORIGIN_WAS_SET" == "true" ]]; then
  if [[ "$AWAIT_ORIGIN" != "true" ]]; then
    echo "ERROR: --origin-was only has meaning with --await-origin" >&2
    exit 1
  fi
  if ! [[ "$ORIGIN_WAS" =~ ^[0-9a-f]{40}$ ]]; then
    echo "ERROR: --origin-was must be a 40-char hex sha (all zeros = branch absent), got '${ORIGIN_WAS}'" >&2
    exit 1
  fi
fi

# ── Branch / SHA resolution ───────────────────────────────────────────────────

cd "$PROJECT_ROOT"

# Sanity: refuse to gate the default branch; this script is for PR branches.
if [[ "$BRANCH" == "${DEFAULT_BRANCH}" ]]; then
  echo "REFUSED: ci_pr.sh is for PR gates, not ${DEFAULT_BRANCH}. Pattern A′ gates PR branches; ${DEFAULT_BRANCH} is post-merge." >&2
  exit 1
fi

# The local tip is read for the binding DIAGNOSTICS below. It is not what the
# cluster receives: push.sh is handed TARGET_SHA itself (--integration-sha), so a
# commit made after this read cannot be built under TARGET_SHA's status.
_LOCAL_TIP="$(git rev-parse --verify --quiet "refs/heads/${BRANCH}^{commit}" 2>/dev/null || true)"

if [[ -n "$OVERRIDE_SHA" ]]; then
  # Explicit sha. Normalise to the full 40-char object name: the Statuses API needs
  # it, and the --await-origin comparison below is a string equality.
  TARGET_SHA="$(git rev-parse --verify --quiet "${OVERRIDE_SHA}^{commit}" 2>/dev/null || true)"
  if [[ -z "$TARGET_SHA" ]]; then
    if [[ "$OVERRIDE_SHA" =~ ^[0-9a-f]{40}$ ]]; then
      TARGET_SHA="$OVERRIDE_SHA"   # not in the local object store; taken as stated
    else
      echo "ERROR: --sha '${OVERRIDE_SHA}' is not a local commit and not a 40-char hex sha" >&2
      exit 1
    fi
  fi

  if [[ "$AWAIT_ORIGIN" == "true" ]]; then
    # ── AUTO-FIRE ORIGIN WAIT (--await-origin) ───────────────────────────────
    # hooks/pre-push fires us in the BACKGROUND with --sha, before the push it is
    # gating has landed: origin/<branch> does not hold the sha yet, so resolving
    # from origin would race. That is why the hook passes --sha. But a bare --sha
    # bypasses the binding checks, so a push that is subsequently REJECTED
    # (non-fast-forward, failed lease, hook veto) would build and green a sha
    # origin never received. --await-origin splits the two: wait (bounded) for
    # the sha to land, then refuse if it never does. origin is queried directly
    # (ls-remote), not through a possibly stale remote-tracking ref.
    _await_rc=0
    if [[ "$ORIGIN_WAS_SET" == "true" ]]; then
      ci_await_origin_sha "$BRANCH" "$TARGET_SHA" "$ORIGIN_WAS" || _await_rc=$?
    else
      ci_await_origin_sha "$BRANCH" "$TARGET_SHA" || _await_rc=$?
    fi
    if [[ "$_await_rc" -eq 5 ]]; then
      # Absent is not passing: "could not look" must not read as "looked, absent".
      echo "COULD NOT VERIFY: origin could not be queried for ${BRANCH} in ${CI_AWAIT_TRIES} attempt(s)" >&2
      echo "  (each bounded by CI_PR_ORIGIN_TIMEOUT=${CI_PR_ORIGIN_TIMEOUT:-20}s)." >&2
      echo "  expected: ${TARGET_SHA}" >&2
      echo "  We could not verify that this sha reached origin, so nothing was submitted." >&2
      echo "  Check the network / origin remote, then re-run:" >&2
      echo "    bash hpc/ci_pr.sh ${BRANCH} --sha=${TARGET_SHA} --await-origin" >&2
      exit 5
    fi
    if [[ "$_await_rc" -eq 6 ]]; then
      # Window exhausted with origin unchanged and the push not known to be done:
      # "not seen yet" must not read as "rejected" (verifier, R1 fix round 2).
      echo "NOT OBSERVED: ${TARGET_SHA:0:8} did not appear on origin/${BRANCH} within ${CI_AWAIT_TRIES} poll(s)." >&2
      echo "  expected: ${TARGET_SHA}" >&2
      echo "  origin:   ${CI_AWAIT_SEEN:-<branch absent on origin>} (unchanged since the push began)" >&2
      echo "  The push may still be uploading, or it was refused server-side; this run" >&2
      echo "  cannot tell which. Nothing was submitted. Once" >&2
      echo "    git ls-remote origin refs/heads/${BRANCH}" >&2
      echo "  shows ${TARGET_SHA:0:8}, gate it with:" >&2
      echo "    bash hpc/ci_pr.sh ${BRANCH} --sha=${TARGET_SHA} --await-origin" >&2
      echo "  (or raise CI_PR_AWAIT_ORIGIN_TRIES for slow pushes)." >&2
      exit 6
    fi
    if [[ "$_await_rc" -ne 0 ]]; then
      echo "REFUSED: ${TARGET_SHA:0:8} did not land on origin/${BRANCH}." >&2
      echo "  waited:   ${CI_AWAIT_TRIES} attempt(s)" >&2
      echo "  expected: ${TARGET_SHA}" >&2
      echo "  origin:   ${CI_AWAIT_SEEN:-<branch absent on origin>}" >&2
      echo "" >&2
      if [[ "${CI_AWAIT_SEEN}" != "${CI_AWAIT_BASE}" ]]; then
        echo "  origin moved to a DIFFERENT commit (was ${CI_AWAIT_BASE:-<absent>}): another" >&2
        echo "  push won, or this one was rejected and someone else's landed." >&2
      else
        echo "  The push finished and origin still holds its old value: the push was" >&2
        echo "  rejected (non-fast-forward, a failed --force-with-lease, or a hook veto)." >&2
      fi
      echo "  Building and greening a commit origin never received is a FALSE" >&2
      echo "  GREEN. Re-push (git push origin ${BRANCH}); the hook re-fires the gate." >&2
      exit 2
    fi
    # Landed. Sync the remote-tracking ref (best effort, bounded) for later readers.
    ci_bounded "${CI_PR_ORIGIN_TIMEOUT:-20}" git fetch --quiet origin "$BRANCH" 2>/dev/null || true
    # The local branch may have moved on since the push (a new commit / amend). That
    # is harmless now: the cluster is handed TARGET_SHA itself, and the next push
    # re-fires the gate for the new tip. Say so, so the log is not puzzling.
    _now_tip="$(git rev-parse --verify --quiet "refs/heads/${BRANCH}^{commit}" 2>/dev/null || true)"
    if [[ -n "$_now_tip" && "$_now_tip" != "$TARGET_SHA" ]]; then
      echo "[ci_pr] NOTE: local ${BRANCH} is now ${_now_tip:0:8}; gating the pushed ${TARGET_SHA:0:8} (pinned delivery). Push the new tip to gate it." >&2
    fi
  elif [[ -n "$_LOCAL_TIP" && "$_LOCAL_TIP" != "$TARGET_SHA" ]]; then
    # Bare --sha is the operator's deliberate override and keeps its escape-hatch
    # semantics (an operator naming a sha by hand may mean one origin lacks).
    # Delivery is pinned, so the cluster builds the stated sha, not the local tip.
    echo "[ci_pr] NOTE: --sha ${TARGET_SHA:0:8} != local ${BRANCH} ${_LOCAL_TIP:0:8}; the cluster builds and the status posts against ${TARGET_SHA:0:8} (deliberate override)." >&2
  fi
else
  # Default: bind to what GitHub sees. Refresh the remote-tracking ref first
  # (best effort, offline-tolerant, bounded) so a stale ref cannot fake a divergence.
  ci_bounded "${CI_PR_ORIGIN_TIMEOUT:-20}" git fetch --quiet origin "$BRANCH" 2>/dev/null || true
  if git rev-parse --verify "origin/${BRANCH}" >/dev/null 2>&1; then
    TARGET_SHA="$(git rev-parse "origin/${BRANCH}")"

    # ── SHA-BINDING GUARD ────────────────────────────────────────────────────
    # TARGET_SHA is what the terminal hpc-ci status is posted against (CI_SHA),
    # but push.sh pushes and the job BUILDS the local branch. If they disagree,
    # CI builds one commit and greens another: a FALSE GREEN that branch
    # protection admits. Strictly worse than a phantom pending (which BLOCKS a
    # merge and self-corrects). Divergence is symmetric — ahead or behind.
    # Refuse rather than silently retarget: the operator pushes, or says --sha.
    if [[ -n "$_LOCAL_TIP" && "$_LOCAL_TIP" != "$TARGET_SHA" ]]; then
      echo "REFUSED: ${BRANCH} would be BUILT at one commit and GREENED at another." >&2
      echo "  local  ${BRANCH} = ${_LOCAL_TIP}   <- pushed to the cluster and built" >&2
      echo "  origin/${BRANCH} = ${TARGET_SHA}   <- hpc-ci status would post here" >&2
      echo "" >&2
      echo "  Posting a green on a commit that was never built is a FALSE GREEN;" >&2
      echo "  branch protection would admit it. Resolve, do not override blindly:" >&2
      echo "    git push origin ${BRANCH}          # bind the gate to what you built" >&2
      echo "    bash hpc/ci_pr.sh ${BRANCH} --sha=<sha>  # or state the target deliberately" >&2
      exit 2
    fi
  elif [[ -n "$_LOCAL_TIP" ]]; then
    # Absent is benign for BINDING: the local tip is the only candidate. But this
    # driver no longer pushes origin, so GitHub cannot take a status on the sha
    # until the operator publishes it (the pending/terminal posts will 422).
    TARGET_SHA="$_LOCAL_TIP"
    echo "[ci_pr] WARNING: origin/${BRANCH} not found; using local ref tip ${TARGET_SHA:0:8}." >&2
    echo "[ci_pr]          hpc-ci cannot post until it is on origin: git push origin ${BRANCH}" >&2
  else
    echo "ERROR: branch '${BRANCH}' not found locally or on origin" >&2
    exit 2
  fi
fi

# ── Deliverability: the cluster is handed TARGET_SHA itself ───────────────────
# push.sh --integration-sha can only deliver a commit in the local object store. A
# --sha naming a commit this clone lacks gets one bounded fetch of origin/<branch>;
# still absent → REFUSED (2), fetch impossible → COULD NOT VERIFY (5). Never fall
# back to the local branch: that is the build-one-green-another hole.
if ! git cat-file -e "${TARGET_SHA}^{commit}" 2>/dev/null; then
  _fetch_rc=0
  ci_bounded "${CI_PR_ORIGIN_TIMEOUT:-20}" git fetch --quiet origin "$BRANCH" 2>/dev/null || _fetch_rc=$?
  if ! git cat-file -e "${TARGET_SHA}^{commit}" 2>/dev/null; then
    if [[ "$_fetch_rc" -ne 0 ]]; then
      echo "COULD NOT VERIFY: ${TARGET_SHA} is not a local commit and origin/${BRANCH} could not be fetched (rc=${_fetch_rc}); nothing was submitted." >&2
      exit 5
    fi
    echo "REFUSED: cannot deliver ${TARGET_SHA}: it is not a commit in this clone or on origin/${BRANCH}." >&2
    echo "  The cluster must build exactly the sha the status posts against; nothing was submitted." >&2
    exit 2
  fi
fi

echo "[ci_pr] branch=${BRANCH} sha=${TARGET_SHA:0:8} gpu=${GPU_SHARD} dry-run=${DRY_RUN}"

# ── Degraded-mode routing (operationalize "no hpc-ci through CHPC") ────────────
# When CHPC is degraded (ceph maintenance / operator directive), hpc-ci MUST NOT
# run on CHPC. Refuse an explicit CHPC target; force RIS for the load-balanced
# path so the gate still runs. chpc_is_degraded comes from ssh_breaker.sh
# (sourced by config.sh).
if chpc_is_degraded; then
  echo "[ci_pr] CHPC DEGRADED mode active — hpc-ci disabled on CHPC." >&2
  if [[ "$FORCE_CLUSTER" == "chpc" ]]; then
    echo "REFUSED: --cluster=chpc but CHPC is degraded; hpc-ci disabled on CHPC. Use --cluster ris." >&2
    exit 1
  fi
  if [[ -z "$FORCE_CLUSTER" && "${SINGLE_CLUSTER:-}" == "chpc" ]]; then
    echo "REFUSED: project pins SINGLE_CLUSTER=chpc but CHPC is degraded; cannot route hpc-ci." >&2
    echo "  Re-run when CHPC recovers, or override with --cluster ris." >&2
    exit 1
  fi
  # Load-balanced / RIS-pinned path: force RIS and skip the CHPC queue probe.
  # But RIS is the ONLY remaining target now, so if it is itself disabled there
  # is no viable cluster — refuse (symmetric with the SINGLE_CLUSTER=chpc case
  # above), rather than falling through to force a submit onto a disabled RIS.
  if declare -f hpc_cluster_is_disabled >/dev/null 2>&1 && hpc_cluster_is_disabled ris; then
    echo "REFUSED: CHPC is degraded (hpc-ci disabled on CHPC) and RIS is disabled via HPC_CI_DISABLED_CLUSTERS='${HPC_CI_DISABLED_CLUSTERS:-}' — no viable cluster for hpc-ci." >&2
    echo "  Re-enable RIS (HPC_CI_DISABLED_CLUSTERS=) or wait for CHPC to recover." >&2
    exit 1
  fi
  FORCE_CLUSTER="ris"
  echo "[ci_pr] routing hpc-ci to RIS (CHPC degraded)." >&2
fi

# ── Cluster selection ─────────────────────────────────────────────────────────
# Selection precedence (first match wins):
#   1. --cluster=<name> CLI flag (operator override)
#   2. SINGLE_CLUSTER from hpc/project.conf (chpc-only / ris-only projects;
#      brainsmash* set this to "chpc")
#   3. Queue-depth load balancing across both clusters (analytic_signal_sst
#      default — SINGLE_CLUSTER empty)

if [[ -n "$FORCE_CLUSTER" ]]; then
  case "$FORCE_CLUSTER" in
    chpc|ris) CLUSTER="$FORCE_CLUSTER" ;;
    *) echo "ERROR: --cluster must be chpc or ris, got '${FORCE_CLUSTER}'" >&2; exit 1 ;;
  esac
  echo "[ci_pr] cluster=${CLUSTER} (forced via --cluster)"
elif [[ -n "${SINGLE_CLUSTER:-}" ]]; then
  case "$SINGLE_CLUSTER" in
    chpc|ris) CLUSTER="$SINGLE_CLUSTER" ;;
    *) echo "ERROR: SINGLE_CLUSTER in project.conf must be chpc or ris, got '${SINGLE_CLUSTER}'" >&2; exit 1 ;;
  esac
  echo "[ci_pr] cluster=${CLUSTER} (project.conf SINGLE_CLUSTER; load-balancing skipped)"
else
  CHPC_DEPTH=$(bash "${HPC_DIR}/queue_depth.sh" chpc cpu)
  RIS_DEPTH=$(bash "${HPC_DIR}/queue_depth.sh" ris cpu)
  echo "[ci_pr] queue depths: chpc=${CHPC_DEPTH} ris=${RIS_DEPTH}"

  # Tie-break preference: CHPC for CPU (tier1_cpu free + closer to /ceph data
  # cache). Override via $CI_PR_CLUSTER_PREF env var if needed.
  PREF="${CI_PR_CLUSTER_PREF:-chpc}"
  if [[ "$CHPC_DEPTH" -lt "$RIS_DEPTH" ]]; then
    CLUSTER="chpc"
  elif [[ "$RIS_DEPTH" -lt "$CHPC_DEPTH" ]]; then
    CLUSTER="ris"
  else
    CLUSTER="$PREF"
  fi
  echo "[ci_pr] cluster=${CLUSTER} (chosen by queue-depth + pref=${PREF})"
fi

# GPU shard cluster: RIS preferred when GPU is requested (memory:
# ris_gpu_favored_for_precompute — 3-4x speedup over CHPC free_gpu).
GPU_CLUSTER=""
if [[ "$GPU_SHARD" == "true" ]]; then
  if [[ -n "$FORCE_CLUSTER" ]]; then
    GPU_CLUSTER="$FORCE_CLUSTER"
  else
    RIS_GPU_DEPTH=$(bash "${HPC_DIR}/queue_depth.sh" ris gpu)
    CHPC_GPU_DEPTH=$(bash "${HPC_DIR}/queue_depth.sh" chpc gpu)
    echo "[ci_pr] gpu queue depths: chpc=${CHPC_GPU_DEPTH} ris=${RIS_GPU_DEPTH}"
    # Prefer RIS even at slight depth disadvantage (≤2 jobs queue tolerance).
    if [[ $((RIS_GPU_DEPTH - 2)) -le "$CHPC_GPU_DEPTH" ]]; then
      GPU_CLUSTER="ris"
    else
      GPU_CLUSTER="chpc"
    fi
  fi
  echo "[ci_pr] gpu_cluster=${GPU_CLUSTER}"
fi

# ── Dry-run preview ───────────────────────────────────────────────────────────

if [[ "$DRY_RUN" == "true" ]]; then
  echo
  echo "Would push branch '${BRANCH}' (pinned to ${TARGET_SHA:0:8}) to cluster '${CLUSTER}' (bare repo, --integration-test)."
  if [[ -n "$GPU_CLUSTER" && "$GPU_CLUSTER" != "$CLUSTER" ]]; then
    echo "Would push branch '${BRANCH}' (pinned to ${TARGET_SHA:0:8}) to cluster '${GPU_CLUSTER}' (bare repo, --integration-test)."
  fi
  echo "Origin binding: sha=${TARGET_SHA:0:8} (this driver never pushes origin)."
  echo "Would submit hpc/ci_pr.sbatch on cluster '${CLUSTER}'."
  if [[ -n "$GPU_CLUSTER" ]]; then
    echo "Would also submit hpc/ci_pr_gpu.sbatch on cluster '${GPU_CLUSTER}'."
  fi
  echo "Would post commit status (AFTER cluster pushes + submits): state=pending sha=${TARGET_SHA:0:8} context=hpc-ci"
  exit 0
fi

# ── Push branch to chosen cluster(s) ──────────────────────────────────────────

echo "[ci_pr] pushing branch to ${CLUSTER}..."
# SKIP_HPC_CI=1 stops the pre-push auto-fire from running ci_pr.sh again
# (we ARE ci_pr.sh — would be infinite recursion otherwise). Belt-and-
# suspenders with hooks/pre-push's $1=="origin" check, but explicit at
# the call site so the protection survives any future hook refactor.
# No `| tail -5` so the operator sees live output (tail buffers until EOF).
# --integration-sha pins the delivered commit to TARGET_SHA (never the branch ref
# re-resolved at push time — that let a mid-wait commit be built under this status).
SKIP_HPC_CI=1 HPC_TARGET="$CLUSTER" bash "${HPC_DIR}/push.sh" --source-only \
  --integration-test "$BRANCH" --integration-sha "$TARGET_SHA" --project "$PROJECT_NAME" 2>&1 || {
    echo "ERROR: push to ${CLUSTER} failed" >&2
    exit 2
}

if [[ -n "$GPU_CLUSTER" && "$GPU_CLUSTER" != "$CLUSTER" ]]; then
  echo "[ci_pr] pushing branch to ${GPU_CLUSTER} for GPU shard..."
  SKIP_HPC_CI=1 HPC_TARGET="$GPU_CLUSTER" bash "${HPC_DIR}/push.sh" --source-only \
    --integration-test "$BRANCH" --integration-sha "$TARGET_SHA" --project "$PROJECT_NAME" 2>&1 || {
      echo "ERROR: push to ${GPU_CLUSTER} failed" >&2
      exit 2
  }
fi

# ── Submit CPU sbatch ─────────────────────────────────────────────────────────

echo "[ci_pr] submitting hpc/ci_pr.sbatch on ${CLUSTER}..."
# submit.sh's SSH `cd ${HPC_PROJECT} && sbatch ... ${SCRIPT}` resolves
# ${SCRIPT} relative to the HPC project root — pass the repo-relative
# path, not the MacBook absolute one. ("sbatch: Unable to open file
# <macbook-absolute-path>" is the symptom of getting this wrong.)
SUBMIT_OUT=$(HPC_TARGET="$CLUSTER" bash "${HPC_DIR}/submit.sh" hpc/ci_pr.sbatch \
  --export="ALL,CI_BRANCH=${BRANCH},CI_SHA=${TARGET_SHA},CI_GH_REPO=${GH_REPO}" \
  --job-name="ci_pr_${BRANCH//\//_}_${TARGET_SHA:0:8}" \
  2>&1) || {
    echo "ERROR: sbatch submission failed:" >&2
    echo "$SUBMIT_OUT" >&2
    exit 3
}
# submit.sh prints one JSON envelope, but a cluster MOTD/banner on the ssh stdout
# (RIS prints one) can precede it; parse the LAST line that is a JSON object.
CPU_JOB_ID=$(echo "$SUBMIT_OUT" | python3 -c "import json,sys; ls=[l for l in sys.stdin.read().splitlines() if l.lstrip().startswith('{')]; print(json.loads(ls[-1])['job_id'])" 2>/dev/null || true)
echo "[ci_pr] CPU JOB_ID=${CPU_JOB_ID:-unknown}"

# ── Optional GPU sbatch ───────────────────────────────────────────────────────

GPU_JOB_ID=""
if [[ -n "$GPU_CLUSTER" ]]; then
  echo "[ci_pr] submitting hpc/ci_pr_gpu.sbatch on ${GPU_CLUSTER}..."
  GPU_SUBMIT_OUT=$(HPC_TARGET="$GPU_CLUSTER" bash "${HPC_DIR}/submit.sh" hpc/ci_pr_gpu.sbatch \
    --export="ALL,CI_BRANCH=${BRANCH},CI_SHA=${TARGET_SHA},CI_GH_REPO=${GH_REPO}" \
    --job-name="ci_pr_gpu_${BRANCH//\//_}_${TARGET_SHA:0:8}" \
    2>&1) || {
      echo "ERROR: GPU sbatch submission failed:" >&2
      echo "$GPU_SUBMIT_OUT" >&2
      # Don't abort the CPU job; just skip GPU.
      GPU_JOB_ID=""
  }
  if [[ -z "$GPU_JOB_ID" ]]; then
    GPU_JOB_ID=$(echo "$GPU_SUBMIT_OUT" | python3 -c "import json,sys; ls=[l for l in sys.stdin.read().splitlines() if l.lstrip().startswith('{')]; print(json.loads(ls[-1])['job_id'])" 2>/dev/null || true)
  fi
  echo "[ci_pr] GPU JOB_ID=${GPU_JOB_ID:-unknown}"
fi

# ── Post initial 'pending' status ─────────────────────────────────────────────

# The MacBook posts the pending state immediately (the SLURM job's prolog could
# also post, but doing it here gives instant feedback in the PR UI). The
# sbatch's epilog posts the terminal state. Local gh CLI must be authenticated
# (it is, per operator's existing setup).
#
# TARGET_SHA is already bound to a sha origin holds (origin/<branch>, or
# --await-origin's verified landing), so the Statuses API can find it. The one
# exception is a deliberate bare --sha / an absent origin branch, where a 422
# here is expected and cosmetic. This driver no longer pushes origin to "make"
# the sha exist: that push ran without SKIP_HPC_CI (re-entering pre-push) and
# published whatever the local branch held, not TARGET_SHA.

TARGET_URL_DESC="logs/ci_pr_${CPU_JOB_ID:-pending}/ on ${CLUSTER}"
DESC="queued: cpu_job=${CPU_JOB_ID:-?}"
if [[ -n "$GPU_CLUSTER" ]]; then
  DESC="${DESC} gpu_job=${GPU_JOB_ID:-?}"
fi
if ! python3 "${HPC_DIR}/post_pr_status.py" \
    --sha "$TARGET_SHA" \
    --repo "${GH_REPO}" \
    --state pending \
    --context hpc-ci \
    --description "${DESC}" \
    2>&1; then
  echo "[ci_pr] WARNING: failed to post pending status (sbatch will still run; status will be posted from HPC)" >&2
fi

# ── Summary ───────────────────────────────────────────────────────────────────

cat <<EOF

[ci_pr] submitted.
  branch:           ${BRANCH}
  sha:              ${TARGET_SHA}
  cpu_job:          ${CPU_JOB_ID:-unknown} on ${CLUSTER}
  gpu_job:          ${GPU_JOB_ID:-N/A} on ${GPU_CLUSTER:-N/A}
  pending_status:   posted (visible in PR Checks panel as 'hpc-ci')
  poll_command:     bash hpc/status.sh ${CPU_JOB_ID:-} ${GPU_JOB_ID:-}
  log_target:       ${TARGET_URL_DESC}

The SLURM job will post the terminal status (success / failure) when it exits.
PR will become mergeable when 'hpc-ci' goes green (assuming branch protection
requires that context — see ../specs/infrastructure/SPEC_development_workflow.md
Pattern A′).
EOF
