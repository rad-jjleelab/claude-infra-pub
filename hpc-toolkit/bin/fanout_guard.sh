#!/usr/bin/env bash
# hpc/fanout_guard.sh — refuse to fan out `main` to the HPC bares while a protected
# SLURM campaign is live. WS2 of the HPC hardening sweep.
#
# WHY. A `git push` to the CHPC/RIS bare repo fires a `post-receive` that `git reset --hard`s
# the shared working checkout. An array/finalize/verify job that imports the package through
# the editable install reads that checkout live — so a fanout mid-campaign can swap code out
# from under it (2026-07-15, array 7134277: the pin was PARTIAL; only a behavioral freeze
# protected it). `worktree-land.sh` runs this guard before fanning out and DEFERS on a
# non-zero exit (`FANOUT_RESULT=deferred_arrays_live`). `hpc/push.sh` consults it too.
#
# CONTRACT (what worktree-land / push.sh depend on):
#   exit 0  → safe to fan out (no protected campaign live)
#   exit 1  → DEFER: a sentinel is set, or a cluster has the operator's live array jobs
#   The guard is CONSERVATIVE about the sentinel (a reliable, operator/launcher-managed
#   signal) and BEST-EFFORT about the ssh-squeue probe (a transient ssh failure must not
#   wedge every fanout forever — it warns and does not block on an unreachable cluster).
#
# SIGNALS (either defers):
#   1. Sentinel file — ${SST_ARRAY_IN_FLIGHT_SENTINEL:-~/.analytic_signal_sst/.array_in_flight}.
#      A launcher creates it when it submits a protected campaign and removes it when the
#      campaign (array → finalize → verify) drains. This is the AUTHORITATIVE signal.
#   2. squeue probe — the operator's RUNNING/PENDING jobs on each configured cluster that
#      would be harmed by a reset. A backstop for a forgotten sentinel. Overridable for
#      testing via $SST_FANOUT_GUARD_PROBE (a command emitting "<jobid> <workdir>" per job).
#
#      A job is PROTECTED when either:
#        (a) it is an ARRAY task (jobid contains `_<task>`) — campaign-scoped, conservative
#            regardless of WorkDir; or
#        (b) its WorkDir IS the shared checkout (`…/PycharmProjects/<project>`) AND it has
#            not RE-ROOTED, so it imports the package from the tree a post-receive resets.
#
#      Re-rooting (2026-07-28): `hpc/_ci_prolog.sh` gives every CI job its own worktree at
#      the exact CI_SHA under `${HPC_PROJECTS}/ci_runs/<kind>_<jobid>`, and runs the tests
#      THERE. SLURM's WorkDir records only where `sbatch` was launched — the shared WT — so
#      classifying by WorkDir alone flagged every CI job and serialised hpc-ci per cluster,
#      a FALSE POSITIVE: a reset of the shared WT cannot reach a per-job worktree. The probe
#      therefore reports a third field, `1` when that ci_runs/ directory exists. This is
#      EMPIRICAL rather than name-based (no `ci_pr_*` allowlist to drift), and it is
#      self-correcting: the marker appears only once the prolog has re-rooted, so during the
#      seconds when the job genuinely IS reading the shared WT — sourcing the prolog itself —
#      no marker exists and the guard still defers.
#      A WorkDir under `_pinned_snapshots/` is IMMUNE by construction — snapshot isolation
#      exists precisely so a reset cannot reach it — and must not defer.
#
#      (b) was added 2026-07-27. The guard had been array-scoped only, so a single `ci_pr`
#      job — whose WorkDir IS the shared checkout — was invisible to it: the guard returned
#      "safe" while a sibling worktree's CI was live, and worktree-land would have
#      `git reset --hard`ed the checkout underneath a running job. Caught by inspection
#      before it corrupted a run; the array case had the same shape in 2026-07-15.
#
# Bypass: worktree-land `--force-fanout`, or `FANOUT_GUARD=none` (both operator-explicit).

# ── DEPRECATED (operator ruling 2026-12-18): Mac-to-cluster code push. Removal 2027-01-08.
# First action: warn on stderr, then continue as before. Wording: hpc/lib_deprecation.sh.
# shellcheck source=lib_deprecation.sh
if . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_deprecation.sh" 2>/dev/null; then
  hpc_code_push_deprecation_warn fanout_guard.sh
else
  echo "⚠️  DEPRECATED: hpc/fanout_guard.sh pushes code from the Mac to a cluster (hpc/lib_deprecation.sh missing; see docs/hpc-toolkit-reference.md)." >&2
fi

set -euo pipefail

SENTINEL="${SST_ARRAY_IN_FLIGHT_SENTINEL:-${HOME}/.analytic_signal_sst/.array_in_flight}"

# --- 0. Which project does this guard speak for? --------------------------------------
# A fanout resets only ITS OWN project's shared checkout, so the guard must know which
# WorkDirs are even reachable by the reset it is gating. Derived from the PRIMARY worktree
# (never the current one — a secondary is named `<project>-<seat>` and would scope the
# guard to a directory that exists on no cluster). Overridable for tests and for a project
# whose HPC directory name differs from its local clone name.
_GUARD_PROJECT="${SST_FANOUT_GUARD_PROJECT:-}"
if [ -z "$_GUARD_PROJECT" ]; then
  # ⚠️ Derive from THIS SCRIPT's location, never from $PWD. The guard is invoked as
  # `bash <repo>/hpc/fanout_guard.sh` from fanout_main.sh and push.sh, whose cwd is not
  # guaranteed to be the project; a cwd-derived identity would name the wrong project,
  # rule (2) would then treat the real shared checkout as "someone else's", and the guard
  # would fail OPEN on precisely the jobs it exists to protect.
  # ⚠️ FIRST source of truth: hpc/project.conf's PROJECT_NAME. Derivation from git or the
  # script path is NOT reliable in CI: `_ci_prolog.sh` re-roots the job into
  # `ci_runs/<kind>_<jobid>`, so a location-derived name becomes `ci_pr_<jobid>` and the
  # guard stops recognising its own checkout — failing OPEN. Measured on CHPC job 7419885,
  # where every "must still protect" case flipped to immune. project.conf is per-project,
  # hand-edited, and travels with the tree, so it survives re-rooting.
  _guard_here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"
  if [ -f "${_guard_here}/hpc/project.conf" ]; then
    _GUARD_PROJECT="$(sed -n 's/^PROJECT_NAME="\${PROJECT_NAME:-\([^}"]*\)}".*/\1/p' \
                      "${_guard_here}/hpc/project.conf" 2>/dev/null | head -1)"
    [ -n "$_GUARD_PROJECT" ] || _GUARD_PROJECT="$(sed -n 's/^PROJECT_NAME=["'"'"']\?\([A-Za-z0-9_.-]*\).*/\1/p' \
                      "${_guard_here}/hpc/project.conf" 2>/dev/null | head -1)"
  fi
fi
if [ -z "$_GUARD_PROJECT" ]; then
  # The primary worktree, not this one: a secondary is named `<project>-<seat>` and would
  # scope the guard to a directory that exists on no cluster.
  _guard_primary="$(git -C "${_guard_here:-.}" worktree list --porcelain 2>/dev/null \
                     | sed -n '1s/^worktree //p')"
  [ -n "$_guard_primary" ] || _guard_primary="$_guard_here"
  _GUARD_PROJECT="$(basename "${_guard_primary}" 2>/dev/null)"
fi
# Fail CLOSED: with no project identity, rule (2) is SKIPPED entirely (see below), so every
# PycharmProjects tree is treated as ours — the pre-2026-08-22 behaviour. Over-broad, but
# never under-protective.
#
# ⛔ Do NOT "simplify" this to a wildcard sentinel like `_GUARD_PROJECT='*'`. The rule (2)
# patterns quote the variable, so a `*` there is a LITERAL asterisk, matches nothing, and
# every job falls through to immune — failing OPEN, the exact inverse of the intent. That
# was written and caught by the regression test below on 2026-08-22; the empty-string +
# skip form is the one that actually fails closed.

# --- 1. Sentinel (authoritative) ------------------------------------------------------
if [ -f "$SENTINEL" ]; then
  echo "fanout_guard: DEFER — array-in-flight sentinel present: ${SENTINEL}" >&2
  echo "  A protected SLURM campaign is marked live. Remove the sentinel once it drains," >&2
  echo "  or pass --force-fanout / FANOUT_GUARD=none to override." >&2
  exit 1
fi

# --- 2. squeue probe (best-effort backstop) -------------------------------------------
# Emits one line per live (RUNNING/PENDING) array task the operator owns, across clusters.
# The default probe ssh's to each target; tests inject a fake via $SST_FANOUT_GUARD_PROBE.
# Resolve the cluster login hosts WITHOUT hardcoding them (SPEC-SEC §6.4): source the
# health-aware resolvers hpc/config.sh ships. SST_FANOUT_GUARD_HOSTS overrides (tests / ad hoc).
_guard_hosts() {
  if [ -n "${SST_FANOUT_GUARD_HOSTS:-}" ]; then
    printf '%s\n' ${SST_FANOUT_GUARD_HOSTS}
    return 0
  fi
  local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=/dev/null
  [ -f "${here}/lib_chpc_login.sh" ] && . "${here}/lib_chpc_login.sh" 2>/dev/null || true
  # shellcheck source=/dev/null
  [ -f "${here}/lib_ris_login.sh" ] && . "${here}/lib_ris_login.sh" 2>/dev/null || true
  declare -f resolve_chpc_login_host >/dev/null 2>&1 && resolve_chpc_login_host 2>/dev/null || true
  declare -f resolve_ris_login_host  >/dev/null 2>&1 && resolve_ris_login_host  2>/dev/null || true
}

_default_probe() {
  local user reachable_any=0
  user="$(whoami)"
  local host
  for host in $(_guard_hosts); do
    [ -n "$host" ] || continue
    # -r expands array jobs to one line per task; %i is the JobID, %Z the WorkDir. Emit BOTH
    # and let _is_protected_line classify — an array task looks like <id>_<task>, and a
    # non-array job matters when its WorkDir is the shared checkout.
    # Emit "<jobid> <workdir> <rerooted>". `ci_runs` is a sibling of the shared WT, so it
    # is derived from the WorkDir itself — no HPC_PROJECTS lookup needed on this side.
    if out="$(ssh -o ConnectTimeout=10 -o BatchMode=yes "${user}@${host}" \
                  "squeue -u ${user} -h -t RUNNING,PENDING -r -o '%i %Z' 2>/dev/null \
                   | while read -r _id _wd; do \
                       if [ -n \"\$_wd\" ] && ls -d \"\$(dirname \"\$_wd\")/ci_runs\"/*_\"\$_id\" \
                            >/dev/null 2>&1; then echo \"\$_id \$_wd 1\"; \
                       else echo \"\$_id \$_wd 0\"; fi; \
                     done" 2>/dev/null)"; then
      reachable_any=1
      printf '%s\n' "$out"
    else
      echo "fanout_guard: WARN — could not reach ${host} to probe squeue (best-effort)" >&2
    fi
  done
  # If NO cluster was reachable, say so on fd 3 so the caller can decide (we do not block).
  [ "$reachable_any" -eq 0 ] && echo "UNREACHABLE" >&3 || true
}

# Classify one probe line "<jobid> [workdir]". exit 0 = PROTECTED (a fanout would harm it).
# Risk direction is "skip a gate", so anything unclassifiable is treated as NOT protected
# only when there is no positive evidence of exposure — an array task always is.
_is_protected_line() {
  local line="$1" jobid rest workdir rerooted
  jobid="${line%% *}"
  rest=""
  case "$line" in *' '*) rest="${line#* }" ;; esac
  # Optional THIRD field: the re-root marker. Absent (a simpler probe, or an older
  # cluster-side shell) means "0", preserving the conservative WorkDir verdict —
  # the risk direction here is "skip a gate", so silence must never mean immune.
  workdir="$rest"
  rerooted=0
  case "$rest" in
    *' 1') workdir="${rest% 1}"; rerooted=1 ;;
    *' 0') workdir="${rest% 0}" ;;
  esac

  # ⚠️ ORDER IS LOAD-BEARING. Until 2026-08-22 the array test came FIRST and returned
  # before the immunity rules below could run, so an array task in a pinned snapshot was
  # classified protected while an otherwise identical NON-array job at the same path was
  # correctly immune — same path, opposite verdicts, decided solely by array-ness. That
  # made the header's "IMMUNE by construction" claim false for exactly the jobs a
  # production campaign consists of. Measured on live RIS data that day: 1043 of 1043
  # live tasks classified protected, every one snapshot-isolated, 0 legitimately at risk.
  # Immunity rules must therefore precede the protection rules. Do not reorder.

  # (1) Snapshot-isolated → immune. Snapshot isolation exists precisely so a reset cannot
  # reach the tree; this is unconditional and must be reachable for array tasks too.
  case "$workdir" in */_pinned_snapshots/*) return 1 ;; esac

  # (2) Another PROJECT's checkout → immune. A fanout resets only its OWN project's shared
  # checkout, served by its own bare repo; it cannot reach a sibling project's tree. The
  # pre-2026-08-22 rule matched `*/PycharmProjects/*`, so ANY project's checkout counted as
  # "the shared checkout" and one project's campaign vetoed every other project's hpc-ci
  # for the campaign's whole duration (up to 12 h). Reported from dynesty/idif2026.
  # Skipped when identity is unknown — see the fail-closed note at _GUARD_PROJECT.
  if [ -n "$_GUARD_PROJECT" ]; then
    # ⚠️ Match the project as a PATH COMPONENT at any depth, NOT as a direct child of
    # PycharmProjects. Projects nest: dynesty/idif2026 lives at
    # `…/PycharmProjects/dynesty/idif2026`, so a `*/PycharmProjects/<project>` pattern
    # fails to recognise that project's OWN checkout and the guard falls through to
    # "someone else's" — immune — failing OPEN on exactly the jobs it must protect.
    # A trailing-component match also avoids sibling-prefix collisions: `/<project>` does
    # not match `/<project>-chore-x`.
    case "$workdir" in
      *"/${_GUARD_PROJECT}"|*"/${_GUARD_PROJECT}/"*) : ;;
      */PycharmProjects/*) return 1 ;;
    esac
  fi

  # (3) ⛔ RE-ROOTING DOES NOT CONFER IMMUNITY. Retired 2026-08-22 — do not restore.
  #
  # The rule was `[ "$rerooted" = "1" ] && return 1`, added 2026-07-28 on the premise that
  # "a reset of the shared WT cannot reach the tree this job is actually reading". That
  # premise is FALSE. A re-rooted `ci_pr` job keeps four live dependencies on the SHARED
  # checkout, all of them AFTER `_ci_prolog.sh:161` cds into JOB_DIR:
  #
  #   1. `ci_pr.sbatch:116-119` sources `lib_ci_stages.sh` from `${PROJECT_ROOT}` FIRST,
  #      and `_ci_prolog.sh:101` sets `PROJECT_ROOT="$PWD"` BEFORE the cd — so it is the
  #      shared WT and is never re-pointed (one assignment in the file). Deliberate: the
  #      harness is "CI infrastructure trusted from main, not the branch under test".
  #   2. `_ci_prolog.sh:364` runs `pip install -e "${_CI_PROLOG_SHARED_WT}[dev,io,viz]"`,
  #      so the egg-link target is the shared WT — a STANDING import path for the whole
  #      job. `PYTHONPATH=${JOB_DIR}/src` ordering is the only thing keeping imports off
  #      it, and `:378` documents subprocesses that do not inherit it.
  #   3. `_ci_prolog.sh:120` sets `LOG_DIR="${PROJECT_ROOT}/logs/…"` — the job WRITES into
  #      the shared checkout for its entire run.
  #   4. the `brainsmash-interop` refresh reinstalls from the shared tree as well.
  #
  # The marker is created at the START of the prolog; measured on job 7419884 the install
  # step alone spans 30 s inside a prolog that also does `git worktree add` and a tag
  # fetch. Immunity was therefore granted at least a minute before the last
  # shared-checkout read — and the egg-link exposure is not time-bounded at all.
  #
  # ⇒ A job whose WorkDir is OUR shared checkout is PROTECTED whether or not it re-rooted.
  # `$rerooted` is still parsed — the probe emits the field and tests cover it — but it no
  # longer decides anything.
  #
  # COST, stated plainly: this restores per-cluster serialisation of `hpc-ci`, the very
  # thing 2026-07-28 removed. That is the correct trade only until the harness is made
  # self-contained (copy `lib_ci_stages.sh` into JOB_DIR; target the editable install and
  # LOG_DIR at JOB_DIR). Once a re-rooted job genuinely reads nothing from the shared tree,
  # immunity can be EARNED back — by making the premise true, not by re-asserting it.

  # (4) Empty / unknown WorkDir → PROTECTED. The risk direction here is "skip a gate", so
  # silence must never mean immune. (Pre-2026-08-22 this fell through to `return 1`,
  # contradicting the rule stated at the top of this function.)
  [ -z "$workdir" ] && return 0

  # (5) Protected only if the WorkDir actually IS our checkout — array or not. A reset
  # swaps its code underneath a running job; that is the case the guard exists for.
  #
  # ⚠️ NOT a catch-all `return 0`. A job outside any PycharmProjects tree — an ad-hoc
  # scratch dir under the cluster's scratch root (a real shape: the feature-spirals seat
  # runs probes from one) — is unreachable by a reset of our checkout and must stay
  # immune. An
  # earlier draft of this repair protected it, re-introducing a false positive of exactly
  # the kind the repair exists to remove. Caught by tests/test_fanout_guard.sh
  # ("clear for a job outside the project checkout").
  if [ -n "$_GUARD_PROJECT" ]; then
    case "$workdir" in
      *"/${_GUARD_PROJECT}"|*"/${_GUARD_PROJECT}/"*) return 0 ;;
    esac
    return 1
  fi
  # Identity unknown → fall back to the pre-2026-08-22 rule: any PycharmProjects tree is
  # treated as ours. Over-broad, never under-protective.
  case "$workdir" in */PycharmProjects/*) return 0 ;; esac
  return 1
}

PROBE="${SST_FANOUT_GUARD_PROBE:-_default_probe}"

probe_out="$(${PROBE} 3>/tmp/fanout_guard_reach.$$ 2>/dev/null || true)"
unreachable="$(cat /tmp/fanout_guard_reach.$$ 2>/dev/null || true)"
rm -f /tmp/fanout_guard_reach.$$

live=0
example=""
while IFS= read -r _line; do
  [ -n "$_line" ] || continue
  [ "$_line" = "UNREACHABLE" ] && continue
  if _is_protected_line "$_line"; then
    live=$((live + 1))
    [ -n "$example" ] || example="$_line"
  fi
done <<EOF
$probe_out
EOF

if [ "${live:-0}" -gt 0 ]; then
  echo "fanout_guard: DEFER — ${live} live job(s) would be harmed by a reset (squeue probe)." >&2
  echo "  e.g. ${example}" >&2
  echo "  These are array tasks and/or jobs whose WorkDir IS the shared checkout, which they" >&2
  echo "  import live. A fanout fires a post-receive 'git reset --hard' on that checkout." >&2
  echo "  Wait for them to drain, set the sentinel, or override with --force-fanout /" >&2
  echo "  FANOUT_GUARD=none." >&2
  exit 1
fi

if [ "${unreachable:-}" = "UNREACHABLE" ]; then
  echo "fanout_guard: WARN — no cluster reachable to confirm; relying on the sentinel" >&2
  echo "  (none set). Proceeding. If a campaign is live, set the sentinel next time." >&2
fi

exit 0
