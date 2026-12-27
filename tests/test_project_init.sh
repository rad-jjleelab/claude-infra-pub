#!/usr/bin/env bash
# Tests for bin/project-init.sh (SPEC_pattern_a_onboarding §1, AC-1..AC-4).
#
# WHY: vat2026 adopted Pattern A′ mid-flight with its primary on a feature branch. A project
# made by /project-init has the structure before any feature work exists.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INIT="${ROOT}/bin/project-init.sh"
DOC="${ROOT}/bin/pattern-a-doctor.sh"
TMP="$(mktemp -d -t project-init-test.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_has()   { if printf '%s' "$3" | grep -q -- "$2"; then echo "  ok   $1"; else echo "  FAIL $1 (no '$2')"; fail=1; fi; }
_file()  { if [ -e "$2" ]; then echo "  ok   $1"; else echo "  FAIL $1 (missing $2)"; fail=1; fi; }
kv()     { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

[ -f "$INIT" ] || { echo "  FAIL project-init not found at $INIT"; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.test
unset CLAUDE_CODE_SESSION_ID || true

# ── AC-1: new project ─────────────────────────────────────────────────────────
P="$TMP/newproj"
out=$(bash "$INIT" "$P" --gh-repo owner/newproj 2>&1); rc=$?
_check "new: exit 0" 0 "$rc"
for f in hpc/project.conf hpc/primary_branch_guard.sh hooks/pre-commit hooks/pre-push \
         .github/PULL_REQUEST_TEMPLATE.md CLAUDE.md \
         specs/infrastructure/SPEC_development_workflow.md \
         docs/known_issues_detail.md docs/known_issues.md scripts/build_known_issues_index.py; do
    _file "new: $f" "$P/$f"
done
_check "new: on main" main "$(git -C "$P" branch --show-current)"
_check "new: committed (clean tree)" "" "$(git -C "$P" status --porcelain)"
_check "new: relative hooksPath" hooks "$(git -C "$P" config core.hooksPath)"
_check "new: refs/ ignored" 0 "$(git -C "$P" check-ignore -q refs/pdf/x.pdf; echo $?)"
_has   "new: CLAUDE.md names the project" "newproj" "$(cat "$P/CLAUDE.md")"
_has   "new: workflow spec carries GH repo" "owner/newproj" "$(cat "$P/specs/infrastructure/SPEC_development_workflow.md")"
_check "new: known-issues index fresh" 0 "$(cd "$P" && python3 scripts/build_known_issues_index.py --check >/dev/null 2>&1; echo $?)"
_check "new: no origin remote without --github" "" "$(git -C "$P" remote)"
k=$(cd "$P" && PATTERN_A_TOOLKIT_DIR="$ROOT/hpc-toolkit" bash "$DOC" --format kv)
_check "new: doctor finds 0 stops" 0 "$(kv "$k" N_STOP)"
_check "new: doctor finds 0 warnings" 0 "$(kv "$k" N_WARN)"
_has   "new: prints the branch-protection next step" "strict" "$out"
_has   "new: ends with a doctor report" "Pattern A′:" "$out"

# A commit in the new primary on a feature branch is refused by its own hook.
git -C "$P" switch -q -c feature/x; echo a > "$P/a.txt"; git -C "$P" add a.txt
git -C "$P" commit -q -m a >/dev/null 2>&1; rc=$?
_check "new: off-main commit refused by the installed hook" refused "$([ "$rc" -ne 0 ] && echo refused || echo committed)"
git -C "$P" reset -q; rm -f "$P/a.txt"; git -C "$P" switch -q main

# ── AC-2: adopt ───────────────────────────────────────────────────────────────
A="$TMP/adopt"; mkdir -p "$A"; git -C "$A" init -q -b main
echo "# mine" > "$A/CLAUDE.md"; git -C "$A" add -A; git -C "$A" commit -q -m mine
git -C "$A" switch -q -c feature/early
out=$(bash "$INIT" "$A" --adopt --gh-repo owner/adopt 2>&1); rc=$?
_check "adopt off main: refused" 1 "$rc"
_has   "adopt off main: says why" "not on 'main'" "$out"
git -C "$A" switch -q main
out=$(bash "$INIT" "$A" --adopt --gh-repo owner/adopt 2>&1); rc=$?
_check "adopt on main: exit 0" 0 "$rc"
_check "adopt: existing CLAUDE.md kept" "# mine" "$(head -1 "$A/CLAUDE.md")"
_has   "adopt: reports the skip" "skip.*CLAUDE.md" "$out"
_file  "adopt: toolkit installed" "$A/hpc/project.conf"
out=$(bash "$INIT" "$TMP/newproj2-missing" --adopt --gh-repo o/r 2>&1); rc=$?
_check "adopt of a missing path: refused" 1 "$rc"
out=$(bash "$INIT" "$P" --gh-repo o/r 2>&1); rc=$?
_check "new on an existing repo without --adopt: refused" 1 "$rc"

# ── AC-3: dry run changes nothing ─────────────────────────────────────────────
D="$TMP/dry"; mkdir -p "$D"; git -C "$D" init -q -b main; git -C "$D" commit -q --allow-empty -m i
snap() { (cd "$D" && find . -path ./.git/objects -prune -o -type f -print | sort | xargs shasum 2>/dev/null; git config --list --local | sort); }
before=$(snap)
out=$(bash "$INIT" "$D" --adopt --gh-repo o/dry --dry-run 2>&1); rc=$?
_check "dry-run: exit 0" 0 "$rc"
_has   "dry-run: prints planned actions" "WOULD" "$out"
_check "dry-run: nothing changed" "$before" "$(snap)"
out=$(bash "$INIT" "$TMP/dry-new" --gh-repo o/dn --dry-run 2>&1)
_check "dry-run new: path not created" 0 "$([ -e "$TMP/dry-new" ] && echo 1 || echo 0)"

# ── AC-4: network steps are opt-in ────────────────────────────────────────────
_has   "no --github: says how to create the repo" "--github" "$(bash "$INIT" "$TMP/x4" --gh-repo o/x4 --dry-run 2>&1)"
out=$(bash "$INIT" "$TMP/x5" --gh-repo o/x5 --github --dry-run 2>&1)
_has   "--github dry-run: plans a private repo" "gh repo create o/x5 --private" "$out"
out=$(bash "$INIT" "$TMP/x6" --gh-repo o/x6 --hpc --dry-run 2>&1)
_has   "--hpc dry-run: plans setup_remotes" "setup_remotes.sh" "$out"
out=$(bash "$INIT" "$TMP/x7" 2>&1); rc=$?
_check "missing --gh-repo: usage error" 2 "$rc"

[ "$fail" = 0 ] && echo "PASS test_project_init" || { echo "FAIL test_project_init"; exit 1; }
