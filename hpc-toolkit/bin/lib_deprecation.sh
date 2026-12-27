# shellcheck shell=bash
################################################################################
# hpc/lib_deprecation.sh — the ONE place that words and dates the deprecation of
# the Mac-to-cluster code-push scripts.
#
# WHY. Operator rulings: 2026-12-16, pushing code from the operator's Mac to the
# clusters' bare git repos is insecure and deprecated; the clusters pull code from
# GitHub instead (idif2026 hpc/ci_from_github.sh, PR #209). 2026-12-18, every
# Mac-to-HPC code-push path is deprecated with a clear warning, and removed from
# every codebase on 2026-12-25; 2026-12-21, that date moved to 2027-01-08 to match
# idif2026 (its PR #229). Job submission, status and result fetching over
# ssh (submit.sh, status.sh, fetch.sh, wait_and_fetch.sh, the nightly/monthly
# triggers) are NOT deprecated: only code pushes are.
#
# Sourced (never executed) by:
#   - each deprecated script, whose first action is hpc_code_push_deprecation_warn;
#   - claude-infra bin/worktree-{pr,merge-pr,land}.sh, which warn before calling one;
#   - hpc-toolkit-sync.sh / install.sh / upgrade-existing.sh, which stop installing
#     the deprecated scripts once the removal date is reached;
#   - tests/test_hpc_code_push_removal_date.sh, the dated removal check.
# Bash 3.2 compatible (the MacBook runs /bin/bash). Prints only to stderr.
#
# Test seam: HPC_DEPRECATION_TODAY=YYYY-MM-DD overrides today's date.
################################################################################

HPC_CODE_PUSH_REMOVAL_DATE="2027-01-08"
HPC_CODE_PUSH_REPLACEMENT='hpc/ci_from_github.sh, run on a cluster login node as `idif2026-ci <PR|branch>` (the cluster pulls the code from GitHub)'
# Basenames under hpc-toolkit/bin (installed as <project>/hpc/<name>).
HPC_CODE_PUSH_DEPRECATED="ci_pr.sh push.sh lib_push.sh setup_remotes.sh fanout_main.sh fanout_guard.sh install_fanout_launchd.sh stage_slurm_src.sh"

# hpc_code_push_today — today as YYYY-MM-DD (local time), or the test override.
hpc_code_push_today() {
  if [ -n "${HPC_DEPRECATION_TODAY:-}" ]; then echo "$HPC_DEPRECATION_TODAY"; else date +%Y-%m-%d; fi
}

# hpc_code_push_is_deprecated <basename> — exit 0 iff the file is a deprecated code-push script.
hpc_code_push_is_deprecated() {
  case " ${HPC_CODE_PUSH_DEPRECATED} " in *" ${1%.template} "*) return 0 ;; esac
  return 1
}

# hpc_code_push_removed — exit 0 iff today is on or after the removal date.
hpc_code_push_removed() {
  local _t _r
  _t="$(hpc_code_push_today | tr -d -)"; _r="$(echo "$HPC_CODE_PUSH_REMOVAL_DATE" | tr -d -)"
  [ "$_t" -ge "$_r" ]
}

# hpc_code_push_days_left — whole days from today to the removal date (negative once past).
hpc_code_push_days_left() {
  local _t _r
  _t="$(_hpc_code_push_epoch "$(hpc_code_push_today)")" || return 1
  _r="$(_hpc_code_push_epoch "$HPC_CODE_PUSH_REMOVAL_DATE")" || return 1
  echo $(( (_r - _t) / 86400 ))
}

# Midnight UTC of a YYYY-MM-DD date as epoch seconds: BSD date (macOS), then GNU date.
_hpc_code_push_epoch() {
  date -u -j -f '%Y-%m-%d %H:%M:%S' "$1 00:00:00" +%s 2>/dev/null \
    || date -u -d "$1" +%s 2>/dev/null
}

# hpc_code_push_install_gate <basename> <installer> [<dst>]
#   For the toolkit installers. exit 0 = install <basename>; exit 1 = skip it.
#   Not deprecated → 0, silently. Deprecated before the removal date → 0, with a
#   warning. On/after the removal date → 1, saying so (and, when <dst> names an
#   installed copy, that the project still carries it and should delete it).
hpc_code_push_install_gate() {
  local _b="${1%.template}" _i="$2" _dst="${3:-}"
  hpc_code_push_is_deprecated "$_b" || return 0
  if hpc_code_push_removed; then
    echo "  ⛔ ${_i}: NOT installing hpc/${_b} — deprecated Mac-to-cluster code push, removed ${HPC_CODE_PUSH_REMOVAL_DATE}. Replacement: ${HPC_CODE_PUSH_REPLACEMENT}." >&2
    if [ -n "$_dst" ] && [ -e "$_dst" ]; then
      echo "     ${_dst} is still in the project from an earlier install: delete it." >&2
    fi
    return 1
  fi
  echo "  ⚠️  ${_i}: installing DEPRECATED hpc/${_b} (Mac-to-cluster code push). From ${HPC_CODE_PUSH_REMOVAL_DATE} it is no longer installed; $(hpc_code_push_days_left 2>/dev/null || echo '?') day(s) left. Replacement: ${HPC_CODE_PUSH_REPLACEMENT}." >&2
  return 0
}

# hpc_code_push_deprecation_warn <script> [<caller>]
#   Without <caller>: the deprecated <script> warns about itself, once per shell (so
#   push.sh sourcing lib_push.sh prints one notice, not two).
#   With <caller>: <caller> is about to run <script>; always prints.
hpc_code_push_deprecation_warn() {
  local _s="$1" _c="${2:-}" _when
  if [ -z "$_c" ]; then
    [ -n "${_HPC_CODE_PUSH_WARNED:-}" ] && return 0
    _HPC_CODE_PUSH_WARNED=1
  fi
  if hpc_code_push_removed; then
    _when="was due for removal on ${HPC_CODE_PUSH_REMOVAL_DATE} and should no longer exist"
  else
    _when="will be removed on ${HPC_CODE_PUSH_REMOVAL_DATE}"
  fi
  {
    echo "⚠️  DEPRECATED: hpc/${_s} pushes code from the operator's Mac to a cluster (CHPC/RIS),"
    echo "    which the operator ruled insecure (2026-12-16); clusters must pull code from GitHub."
    [ -n "$_c" ] && echo "    ${_c} is about to run it."
    echo "    Replacement: ${HPC_CODE_PUSH_REPLACEMENT}."
    echo "    hpc/${_s} ${_when}."
  } >&2
}
