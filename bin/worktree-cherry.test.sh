#!/usr/bin/env bash
# worktree-cherry.test.sh — exercise worktree-preserve-cherry.sh and
# worktree-pick-cherry.sh against local fixtures (no gh, no network).
#
# Run:  bash ~/.claude/bin/worktree-cherry.test.sh
# Exit: 0 on all-pass, 1 on any failure.

set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
PRESERVE="$DIR/worktree-preserve-cherry.sh"
PICK="$DIR/worktree-pick-cherry.sh"
WORK_ROOT="$(mktemp -d -t wt-cherry-test.XXXXXX)"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty WORK_ROOT reach `cd`/`rm -rf`
PASS=0; FAIL=0; FAILED=()

cleanup() { rm -rf "$WORK_ROOT"; }
trap cleanup EXIT

git_q() { git -c user.name=t -c user.email=t@t.test "$@"; }

newgd() { mktemp -d "$WORK_ROOT/gd.XXXXXX"; }

# commit <repo> <file> <content> <msg> ; echoes the new sha
commit() {
    local repo="$1" file="$2" content="$3" msg="$4"
    printf '%s\n' "$content" > "$repo/$file"
    git_q -C "$repo" add -A
    git_q -C "$repo" commit -q -m "$msg"
    git -C "$repo" rev-parse HEAD
}

RC=0; OUT=""
# Run a command with cwd=<dir>, capturing stdout into OUT and exit into RC.
# The cd lives INSIDE the $() subshell so OUT/RC land in the parent shell
# (a bare `( cd d && run )` would strand the assignments in a subshell).
run_in() { local d="$1"; shift; OUT="$(cd "$d" && "$@" 2>/dev/null)"; RC=$?; }

get_key() { printf '%s\n' "$2" | grep -E "^$1=" | tail -1 | sed "s/^$1=//"; }

assert_eq() {
    if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"
    else FAIL=$((FAIL+1)); FAILED+=("$1: expected '$2' got '$3'"); printf '  ✗ %s — expected %q got %q\n' "$1" "$2" "$3"; fi
}

echo "worktree-cherry.test.sh"

# ── preserve: fixture = main + feat branch with boundary then 2 orphans ──────
echo "preserve:"
bare="$WORK_ROOT/bare.git"; git init -q --bare "$bare"
work="$WORK_ROOT/work"; git init -q -b main "$work"
git_q -C "$work" remote add origin "$bare"
commit "$work" README.md "base" "init" >/dev/null
git_q -C "$work" push -q origin main
git_q -C "$work" checkout -q -b feature/x
commit "$work" a.txt "a" "pre-squash content" >/dev/null
BOUNDARY=$(git -C "$work" rev-parse HEAD)          # pretend feature/x squash-merged here
O1=$(commit "$work" b.txt "b" "orphan 1")
O2=$(commit "$work" c.txt "c" "orphan 2")

# dry-run: detects 2 orphans, pushes nothing
run_in "$work" bash "$PRESERVE" --boundary "$BOUNDARY" --dest chore/x-orphans --dry-run
assert_eq "preserve dry-run rc" 0 "$RC"
assert_eq "preserve dry-run RESULT" "preserved" "$(get_key RESULT "$OUT")"
assert_eq "preserve dry-run ORPHAN_COUNT" 2 "$(get_key ORPHAN_COUNT "$OUT")"
assert_eq "preserve dry-run PUSHED" "dry-run" "$(get_key PUSHED "$OUT")"
assert_eq "preserve dry-run emits cherry recipe" "yes" "$(printf '%s' "$OUT" | grep -q 'CHERRY_RECIPE_BEGIN' && echo yes || echo no)"
assert_eq "preserve dry-run did NOT push" "" "$(git -C "$work" ls-remote origin chore/x-orphans 2>/dev/null)"

# real push: dest branch lands on the bare at HEAD
run_in "$work" bash "$PRESERVE" --boundary "$BOUNDARY" --dest chore/x-orphans
assert_eq "preserve push rc" 0 "$RC"
assert_eq "preserve push PUSHED" "yes" "$(get_key PUSHED "$OUT")"
assert_eq "preserve push dest on bare = HEAD" "$(git -C "$work" rev-parse HEAD)" \
    "$(git -C "$work" ls-remote origin chore/x-orphans 2>/dev/null | awk '{print $1}')"

# no-orphans: boundary == HEAD
run_in "$work" bash "$PRESERVE" --boundary "$(git -C "$work" rev-parse HEAD)" --dry-run
assert_eq "preserve no-orphans RESULT" "no-orphans" "$(get_key RESULT "$OUT")"
assert_eq "preserve no-orphans count" 0 "$(get_key ORPHAN_COUNT "$OUT")"

# ── pick: clean cherry-pick onto main ────────────────────────────────────────
echo "pick (clean):"
pw="$WORK_ROOT/pick_clean"; git init -q -b main "$pw"
commit "$pw" base.txt "base" "init" >/dev/null
git_q -C "$pw" checkout -q -b feature/y
PO1=$(commit "$pw" orphan.txt "orphan-content" "orphan add")
git_q -C "$pw" checkout -q main
run_in "$pw" bash "$PICK" --orphans "$PO1" --onto main --new-branch chore/pick-clean
assert_eq "pick clean rc" 0 "$RC"
assert_eq "pick clean RESULT" "picked" "$(get_key RESULT "$OUT")"
assert_eq "pick clean PICKED" 1 "$(get_key PICKED "$OUT")"
assert_eq "pick clean now on new branch" "chore/pick-clean" "$(git -C "$pw" rev-parse --abbrev-ref HEAD)"
assert_eq "pick clean carried the file" "orphan-content" "$(cat "$pw/orphan.txt" 2>/dev/null)"

# ── pick: --from a REMOTE-ONLY branch (the 2026-06-04 primary-clone bug) ─────
echo "pick (--from remote-only ref):"
rb="$WORK_ROOT/bare_from.git"; git init -q --bare "$rb"
rc="$WORK_ROOT/from_remote"; git init -q -b main "$rc"
git_q -C "$rc" remote add origin "$rb"
RBASE=$(commit "$rc" base.txt "base" "init")
git_q -C "$rc" push -q origin main
git_q -C "$rc" checkout -q -b feat/preserved
RORPH=$(commit "$rc" preserved.txt "preserved-content" "orphan on preserved")
git_q -C "$rc" push -q origin feat/preserved
git_q -C "$rc" checkout -q main
git_q -C "$rc" branch -D feat/preserved      # now feat/preserved is REMOTE-ONLY
run_in "$rc" bash "$PICK" --from feat/preserved --boundary "$RBASE" --onto main --remote origin --new-branch chore/from-remote
assert_eq "pick --from remote-only rc" 0 "$RC"
assert_eq "pick --from remote-only RESULT" "picked" "$(get_key RESULT "$OUT")"
assert_eq "pick --from remote-only PICKED" 1 "$(get_key PICKED "$OUT")"
assert_eq "pick --from remote-only carried the file" "preserved-content" "$(cat "$rc/preserved.txt" 2>/dev/null)"

# ── pick: conflict → abort to clean state, no new branch left behind ─────────
echo "pick (conflict):"
cw="$WORK_ROOT/pick_conflict"; git init -q -b main "$cw"
commit "$cw" shared.txt "base" "init" >/dev/null
git_q -C "$cw" checkout -q -b feature/z
CO1=$(commit "$cw" shared.txt "orphan-version" "orphan edits shared")
git_q -C "$cw" checkout -q main
commit "$cw" shared.txt "main-moved" "main moves under orphan" >/dev/null
run_in "$cw" bash "$PICK" --orphans "$CO1" --onto main --new-branch chore/pick-conflict
assert_eq "pick conflict rc" 5 "$RC"
assert_eq "pick conflict RESULT" "conflict" "$(get_key RESULT "$OUT")"
assert_eq "pick conflict names the sha" "${CO1:0:8}" "$(get_key CONFLICT_SHA "$OUT" | cut -c1-8)"
assert_eq "pick conflict names shared.txt" "yes" "$(get_key CONFLICT_FILES "$OUT" | grep -q shared.txt && echo yes || echo no)"
assert_eq "pick conflict restored clean tree" "" "$(git -C "$cw" status --porcelain)"
assert_eq "pick conflict back on main" "main" "$(git -C "$cw" rev-parse --abbrev-ref HEAD)"
assert_eq "pick conflict left no half-branch" "absent" \
    "$(git -C "$cw" rev-parse --verify --quiet refs/heads/chore/pick-conflict >/dev/null 2>&1 && echo present || echo absent)"

# ── pick: dirty tree refused ─────────────────────────────────────────────────
echo "pick (guards):"
echo "dirty" > "$pw/scratch.txt"
run_in "$pw" bash "$PICK" --orphans "$PO1" --onto main --new-branch chore/whatever
assert_eq "pick dirty-tree rc" 3 "$RC"
rm -f "$pw/scratch.txt"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -gt 0 ]; then printf 'FAILED:\n'; for c in "${FAILED[@]}"; do printf '  - %s\n' "$c"; done; exit 1; fi
exit 0
