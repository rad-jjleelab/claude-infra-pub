#!/usr/bin/env bash
# Tests for the "primary clone stays on the default branch" guard (Pattern A′).
#
# WHY (vat2026, 2026-10-26): the primary clone sat on feature/ptac-rederivation
# while four secondary seats ran. Every seat's hooks and hpc/ helpers run out of
# the primary's tree (core.hooksPath and worktree-land use $PRIMARY/...), so a
# seat that fixed a hook could only make it effective by committing INTO the
# primary — which two seats did, three times, with `git -C <primary>
# cherry-pick`. The last pick landed after the PR's final push and missed the
# squash-merge. analytic_signal_sst's rule ("The primary stays on main") was
# advisory only; these tests pin the enforcement:
#   1. primary_branch_guard.sh refuses a commit in a primary that is off the
#      default branch (exit 3), with an explicit one-shot override;
#   2. the toolkit pre-commit hook calls it;
#   3. worktree-push.sh refuses while the primary is off default (exit 8,
#      --allow-primary-off-default overrides);
#   4. worktree-land.sh refuses (REFUSE=primary_off_default, exit 24).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GUARD="${ROOT}/hpc-toolkit/bin/primary_branch_guard.sh"
HOOK="${ROOT}/hpc-toolkit/hooks/pre-commit"
PUSH="${ROOT}/bin/worktree-push.sh"
LAND="${ROOT}/bin/worktree-land.sh"
TMP="$(mktemp -d -t primary-guard-test.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_has()   { if printf '%s' "$3" | grep -q -- "$2"; then echo "  ok   $1"; else echo "  FAIL $1 (no '$2' in output)"; fail=1; fi; }

[ -f "$GUARD" ] || { echo "  FAIL primary_branch_guard.sh not found at $GUARD"; exit 1; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.test
unset DEFAULT_BRANCH ALLOW_PRIMARY_OFF_DEFAULT || true

# Fresh primary on main with one commit; $2 (optional) = Pattern A files too.
mk_repo() {
    local d="$1"; mkdir -p "$d"
    git -C "$d" init -q -b main
    git -C "$d" commit -q --allow-empty -m init
    if [ "${2:-}" = patternA ]; then
        mkdir -p "$d/.github" "$d/specs/infrastructure"
        echo t > "$d/.github/PULL_REQUEST_TEMPLATE.md"
        echo s > "$d/specs/infrastructure/SPEC_development_workflow.md"
        git -C "$d" add -A && git -C "$d" commit -q -m "pattern A"
    fi
}

# ── 1. Guard, check mode ──────────────────────────────────────────────────────
R="$TMP/r1"; mk_repo "$R"
bash "$GUARD" -C "$R" >/dev/null 2>&1;                       _check "primary on main → 0" 0 $?
git -C "$R" switch -q -c feature/x
out=$(bash "$GUARD" -C "$R" 2>&1); rc=$?
_check "primary on feature → 3" 3 "$rc"
_has   "refusal names the rule" "primary clone must stay on" "$out"
_has   "refusal gives the recipe" "git worktree add" "$out"
ALLOW_PRIMARY_OFF_DEFAULT=1 bash "$GUARD" -C "$R" >/dev/null 2>&1
_check "override → 0" 0 $?
git -C "$R" switch -q main
git -C "$R" worktree add -q "$TMP/r1-seat" -b fix/y
git -C "$R" switch -q feature/x
bash "$GUARD" -C "$TMP/r1-seat" >/dev/null 2>&1
_check "commit in a secondary is never refused (primary off main)" 0 $?
git -C "$R" switch -q --detach
bash "$GUARD" -C "$R" >/dev/null 2>&1;                       _check "detached primary → 3" 3 $?

# DEFAULT_BRANCH from hpc/project.conf wins over main.
R2="$TMP/r2"; mk_repo "$R2"; git -C "$R2" branch -q -m main trunk
mkdir -p "$R2/hpc"; echo 'DEFAULT_BRANCH="${DEFAULT_BRANCH:-trunk}"' > "$R2/hpc/project.conf"
bash "$GUARD" -C "$R2" >/dev/null 2>&1;                      _check "project.conf default (trunk) → 0" 0 $?
git -C "$R2" switch -q -c main
bash "$GUARD" -C "$R2" >/dev/null 2>&1;                      _check "on main when default is trunk → 3" 3 $?

# ── 2. Status mode (always exit 0; reports the PRIMARY's branch from anywhere) ──
R3="$TMP/r3"; mk_repo "$R3"; git -C "$R3" worktree add -q "$TMP/r3-seat" -b fix/z
git -C "$R3" switch -q -c feature/p
st=$(bash "$GUARD" --status -C "$TMP/r3-seat"); rc=$?
_check "status exit 0" 0 "$rc"
_has   "status IS_PRIMARY=0 in seat" "IS_PRIMARY=0" "$st"
_has   "status PRIMARY_BRANCH" "PRIMARY_BRANCH=feature/p" "$st"
_has   "status DEFAULT_BRANCH" "DEFAULT_BRANCH=main" "$st"
_has   "status PRIMARY_ON_DEFAULT=0" "PRIMARY_ON_DEFAULT=0" "$st"

# ── 3. Toolkit pre-commit hook calls the guard ────────────────────────────────
R4="$TMP/r4"; mk_repo "$R4"; mkdir -p "$R4/hpc"; cp "$GUARD" "$R4/hpc/"
git -C "$R4" config core.hooksPath "$ROOT/hpc-toolkit/hooks"
git -C "$R4" switch -q -c feature/h; echo a > "$R4/a.txt"; git -C "$R4" add a.txt
out=$(git -C "$R4" commit -q -m a 2>&1); rc=$?
[ "$rc" -ne 0 ] && rc=refused || rc=committed
_check "hook refuses a commit in an off-main primary" refused "$rc"
git -C "$R4" switch -q main 2>/dev/null || git -C "$R4" stash -q
git -C "$R4" switch -q main; echo b > "$R4/b.txt"; git -C "$R4" add b.txt
git -C "$R4" commit -q -m b >/dev/null 2>&1; rc=$?
_check "hook allows a commit in a primary on main" 0 "$rc"

# ── 4. worktree-push refuses while the primary is off default ─────────────────
R5="$TMP/r5"; mk_repo "$R5"; git -C "$R5" switch -q -c feature/q
out=$(cd "$R5" && bash "$PUSH" fix/new 2>&1); rc=$?
_check "worktree-push exit 8" 8 "$rc"
_has   "worktree-push names the primary branch" "feature/q" "$out"
out=$(cd "$R5" && bash "$PUSH" --allow-primary-off-default fix/new2 2>&1); rc=$?
_check "worktree-push override → 0" 0 "$rc"

# ── 5. worktree-land refuses from a seat while the primary is off default ─────
R6="$TMP/r6"; mk_repo "$R6" patternA
git -C "$R6" worktree add -q "$TMP/r6-seat" -b fix/l
echo c > "$TMP/r6-seat/c.txt"; git -C "$TMP/r6-seat" add c.txt; git -C "$TMP/r6-seat" commit -q -m c
git -C "$R6" switch -q -c feature/stale
out=$(cd "$TMP/r6-seat" && bash "$LAND" 2>&1); rc=$?
_check "worktree-land exit 24" 24 "$rc"
_has   "worktree-land REFUSE line" "REFUSE=primary_off_default" "$out"

# ── 6. install.sh refuses a project whose clone is off the default branch ─────
INSTALL="${ROOT}/hpc-toolkit/install.sh"
R7="$TMP/r7"; mk_repo "$R7"; git -C "$R7" switch -q -c feature/adopt
out=$(bash "$INSTALL" "$R7" --gh-repo o/r --dry-run 2>&1); rc=$?
_check "install.sh refuses off-default clone" 1 "$rc"
_has   "install.sh names the rule" "Pattern A" "$out"
out=$(bash "$INSTALL" "$R7" --gh-repo o/r --dry-run --allow-primary-off-default 2>&1); rc=$?
_check "install.sh override proceeds (dry-run)" 0 "$rc"

[ "$fail" = 0 ] && echo "PASS test_primary_branch_guard" || { echo "FAIL test_primary_branch_guard"; exit 1; }
