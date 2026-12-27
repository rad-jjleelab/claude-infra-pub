#!/usr/bin/env bash
# Dated removal check for the deprecated Mac-to-cluster code-push scripts.
#
# WHY: operator rulings 2026-12-16 (pushing code from the Mac to the clusters' bare
# repos is insecure; clusters pull from GitHub via hpc/ci_from_github.sh) and
# 2026-12-18 (deprecate every Mac-to-HPC code-push path with a clear warning; remove
# them from every codebase on 2027-01-08). claude-infra's hpc-toolkit is the upstream
# that hpc-toolkit-sync.sh installs into the projects, so the scripts must leave HERE
# too, or a sync reinstalls them downstream.
#
# What it checks (no network, no ssh):
#   1. the helper hpc-toolkit/bin/lib_deprecation.sh: dates, wording, install gate;
#   2. every deprecated script warns as its first action; the worktree callers and the
#      pre-push hook warn before running one;
#   3. hpc-toolkit-sync.sh warns before the date and skips the scripts on/after it;
#   4. THE DATED CHECK: on/after 2027-01-08 it FAILS while any deprecated script still
#      exists in hpc-toolkit/bin; before then it reports the days left.
# HPC_DEPRECATION_TODAY=YYYY-MM-DD overrides today's date for every check.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/hpc-toolkit/bin"
LIB="$BIN/lib_deprecation.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/tk-deprecation.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_has()   { if grep -qF -- "$2" "$3"; then echo "  ok   $1"; else echo "  FAIL $1 (no '$2' in ${3##*/})"; fail=1; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.test

[ -f "$LIB" ] || { echo "  FAIL lib_deprecation.sh not found at $LIB"; exit 1; }
REAL_TODAY="${HPC_DEPRECATION_TODAY:-}"
# shellcheck source=../hpc-toolkit/bin/lib_deprecation.sh
. "$LIB"

# ── 1. Helper behaviour ───────────────────────────────────────────────────────
_check "removal date" 2027-01-08 "$HPC_CODE_PUSH_REMOVAL_DATE"
_check "days left on 2026-12-18" 21 "$(HPC_DEPRECATION_TODAY=2026-12-18 hpc_code_push_days_left)"
_check "days left on 2027-01-08" 0 "$(HPC_DEPRECATION_TODAY=2027-01-08 hpc_code_push_days_left)"
_check "not removed on 2027-01-07" 1 "$(HPC_DEPRECATION_TODAY=2027-01-07 hpc_code_push_removed; echo $?)"
_check "removed on 2027-01-08"     0 "$(HPC_DEPRECATION_TODAY=2027-01-08 hpc_code_push_removed; echo $?)"
_check "removed on 2027-01-15"     0 "$(HPC_DEPRECATION_TODAY=2027-01-15 hpc_code_push_removed; echo $?)"
_check "ci_pr.sh is deprecated"    0 "$(hpc_code_push_is_deprecated ci_pr.sh; echo $?)"
_check "submit.sh is NOT deprecated (job submission stays)" 1 "$(hpc_code_push_is_deprecated submit.sh; echo $?)"
_check "fetch.sh is NOT deprecated (result fetch stays)"    1 "$(hpc_code_push_is_deprecated fetch.sh; echo $?)"

( HPC_DEPRECATION_TODAY=2026-12-18 hpc_code_push_deprecation_warn push.sh ) 2>"$TMP/w" >"$TMP/w.out"
_check "warning goes to stderr only" 0 "$(wc -c <"$TMP/w.out" | tr -d ' ')"
_has "warning names the script"      "hpc/push.sh" "$TMP/w"
_has "warning says why"              "pushes code from the operator's Mac to a cluster" "$TMP/w"
_has "warning names the replacement" "hpc/ci_from_github.sh" "$TMP/w"
_has "warning names the login-node command" "idif2026-ci <PR|branch>" "$TMP/w"
_has "warning gives the removal date" "2027-01-08" "$TMP/w"
_check "self-warning prints once per shell" 1 \
  "$( ( hpc_code_push_deprecation_warn push.sh; hpc_code_push_deprecation_warn lib_push.sh ) 2>&1 | grep -c 'DEPRECATED')"
_check "caller warnings always print" 2 \
  "$( ( hpc_code_push_deprecation_warn ci_pr.sh x; hpc_code_push_deprecation_warn ci_pr.sh x ) 2>&1 | grep -c 'DEPRECATED')"
_check "install gate: ordinary file → install" 0 "$(HPC_DEPRECATION_TODAY=2026-12-18 hpc_code_push_install_gate submit.sh t 2>/dev/null; echo $?)"
_check "install gate: deprecated before date → install" 0 "$(HPC_DEPRECATION_TODAY=2026-12-18 hpc_code_push_install_gate ci_pr.sh t 2>/dev/null; echo $?)"
_check "install gate: deprecated on date → skip" 1 "$(HPC_DEPRECATION_TODAY=2027-01-08 hpc_code_push_install_gate ci_pr.sh t 2>/dev/null; echo $?)"

# ── 2. Every deprecated script warns first; callers warn before running one ───
for f in $HPC_CODE_PUSH_DEPRECATED; do
  [ -f "$BIN/$f" ] || continue
  # The warning must come before the first executable line (comments/blank skipped):
  # the line right after the header must be the guarded `. …/lib_deprecation.sh`.
  first="$(awk 'NR>1 && !/^[[:space:]]*#/ && !/^[[:space:]]*$/ {print; exit}' "$BIN/$f")"
  case "$first" in *lib_deprecation.sh*) r=1 ;; *) r=0 ;; esac
  _check "$f: first action sources lib_deprecation.sh" 1 "$r"
  _has "$f: warns about itself" "hpc_code_push_deprecation_warn $f" "$BIN/$f"
done
# Behaviour, not just text: a sourced-only library prints the warning at source time.
( HPC_DEPRECATION_TODAY=2026-12-18 . "$BIN/lib_push.sh" ) 2>"$TMP/lp" >/dev/null
_has "lib_push.sh warns when sourced" "hpc/lib_push.sh" "$TMP/lp"
_has "worktree-pr.sh warns before ci_pr.sh"           "hpc_code_push_deprecation_warn ci_pr.sh worktree-pr.sh" "$ROOT/bin/worktree-pr.sh"
_check "worktree-merge-pr.sh warns before each nohup ci_pr.sh" 2 \
  "$(grep -c 'hpc_code_push_deprecation_warn ci_pr.sh worktree-merge-pr.sh' "$ROOT/bin/worktree-merge-pr.sh")"
_has "worktree-merge-pr.sh warns before fanout_main.sh" "hpc_code_push_deprecation_warn fanout_main.sh worktree-merge-pr.sh" "$ROOT/bin/worktree-merge-pr.sh"
_has "worktree-land.sh warns before fanout_main.sh"     "hpc_code_push_deprecation_warn fanout_main.sh worktree-land.sh" "$ROOT/bin/worktree-land.sh"
_has "pre-push warns before its ci_pr.sh auto-fire"     "hpc_code_push_deprecation_warn ci_pr.sh" "$ROOT/hpc-toolkit/hooks/pre-push"
# The worktree scripts' relative path to the helper resolves in this tree.
_check "bin/../hpc-toolkit/bin/lib_deprecation.sh resolves" 1 "$([ -f "$ROOT/bin/../hpc-toolkit/bin/lib_deprecation.sh" ] && echo 1 || echo 0)"

# ── 3. hpc-toolkit-sync.sh: warn before the date, skip on/after it ────────────
TK="$TMP/toolkit"; mkdir -p "$TK/bin" "$TK/lib" "$TK/hooks" "$TK/templates"
cp "$ROOT/hpc-toolkit/hpc-toolkit-sync.sh" "$TK/"; cp "$ROOT/hpc-toolkit/lib/"* "$TK/lib/"
cp "$LIB" "$TK/bin/"; echo "toolkit ci_pr" > "$TK/bin/ci_pr.sh"; echo "toolkit submit" > "$TK/bin/submit.sh"
echo 2026.12.18 > "$TK/VERSION"; echo tpl > "$TK/templates/PULL_REQUEST_TEMPLATE.md"
mkp() {
  local d="$TMP/$1"; rm -rf "$d"; mkdir -p "$d/hpc"; git -C "$d" init -q -b main
  echo "2026.06.09" > "$d/hpc/.hpc_toolkit_version"; echo "old ci_pr" > "$d/hpc/ci_pr.sh"
  git -C "$d" add -A; git -C "$d" commit -q -m init; echo "$d"
}
P=$(mkp before)
_check "sync before date exits 0" 0 "$(HPC_DEPRECATION_TODAY=2026-12-18 bash "$TK/hpc-toolkit-sync.sh" "$P" >"$TMP/s1" 2>&1; echo $?)"
_check "  installs ci_pr.sh" "toolkit ci_pr" "$(cat "$P/hpc/ci_pr.sh")"
_has   "  warns that it installs a deprecated script" "installing DEPRECATED hpc/ci_pr.sh" "$TMP/s1"
_has   "  says how many days are left" "21 day(s) left" "$TMP/s1"
P=$(mkp after)
_check "sync on removal date exits 0" 0 "$(HPC_DEPRECATION_TODAY=2027-01-08 bash "$TK/hpc-toolkit-sync.sh" "$P" >"$TMP/s2" 2>&1; echo $?)"
_check "  does NOT install ci_pr.sh" "old ci_pr" "$(cat "$P/hpc/ci_pr.sh")"
_check "  still installs submit.sh" "toolkit submit" "$(cat "$P/hpc/submit.sh" 2>/dev/null)"
_has   "  says the project's old copy should be deleted" "still in the project" "$TMP/s2"
_check "sync --only ci_pr.sh on removal date is refused (1)" 1 \
  "$(HPC_DEPRECATION_TODAY=2027-01-08 bash "$TK/hpc-toolkit-sync.sh" "$P" --only ci_pr.sh >/dev/null 2>&1; echo $?)"
_has "install.sh gates its bin/ copy" 'hpc_code_push_install_gate "$base" "install.sh"' "$ROOT/hpc-toolkit/install.sh"
_has "upgrade-existing.sh knows the deprecation" "hpc_code_push_is_deprecated" "$ROOT/hpc-toolkit/upgrade-existing.sh"

# ── 4. THE DATED CHECK ────────────────────────────────────────────────────────
HPC_DEPRECATION_TODAY="$REAL_TODAY"
left=""
for f in $HPC_CODE_PUSH_DEPRECATED; do [ -e "$BIN/$f" ] && left="${left} $f"; done
if hpc_code_push_removed; then
  if [ -n "$left" ]; then
    echo "  FAIL removal date ${HPC_CODE_PUSH_REMOVAL_DATE} reached ($(hpc_code_push_today)); still present in hpc-toolkit/bin:${left}"
    echo "       Delete them (and their callers in bin/worktree-*.sh, hooks/pre-push, tests, docs)."
    fail=1
  else
    echo "  ok   removal date reached; no deprecated code-push script remains in hpc-toolkit/bin"
  fi
else
  echo "  ok   $(hpc_code_push_days_left) day(s) left until removal on ${HPC_CODE_PUSH_REMOVAL_DATE}; still present:${left:- none}"
fi

[ "$fail" -eq 0 ] && echo "PASS" || echo "FAILED"
exit "$fail"
