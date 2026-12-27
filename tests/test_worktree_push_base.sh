#!/usr/bin/env bash
# Tests for worktree-push.sh's default base (SPEC_pattern_a_onboarding §4, AC-9).
#
# WHY: vat2026's seats were created with base HEAD while the primary sat on
# feature/ptac-rederivation, so every seat silently inherited that branch. A seat now starts
# from origin/<default> unless a stacked base is named explicitly; offline it falls back to
# the local default branch, never to HEAD.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PUSH="${ROOT}/bin/worktree-push.sh"
TMP="$(mktemp -d -t wt-push-base.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
kv()     { printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.test
unset CLAUDE_CODE_SESSION_ID || true

# origin (bare) ← primary clone (stale main) ; another clone advances origin/main.
git init -q --bare -b main "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/repo" 2>/dev/null
git -C "$TMP/repo" commit -q --allow-empty -m c1 && git -C "$TMP/repo" push -q origin main
git clone -q "$TMP/origin.git" "$TMP/other" 2>/dev/null
git -C "$TMP/other" commit -q --allow-empty -m c2 && git -C "$TMP/other" push -q origin main
ORIGIN_MAIN=$(git -C "$TMP/other" rev-parse HEAD)
LOCAL_MAIN=$(git -C "$TMP/repo" rev-parse main)

# ── 1. Default: origin/main after a fetch, not the stale local HEAD ──────────
out=$(cd "$TMP/repo" && bash "$PUSH" fix/a 2>/dev/null); rc=$?
_check "default: exit 0" 0 "$rc"
_check "default: base is fetched origin/main" "$ORIGIN_MAIN" "$(kv "$out" BASE_SHA)"
_check "default: BASE_SOURCE" origin_default "$(kv "$out" BASE_SOURCE)"
_check "default: not stacked" 0 "$(kv "$out" STACKED)"
_check "default: seat branch has no upstream" "" "$(git -C "$TMP/repo" rev-parse --abbrev-ref fix/a@{upstream} 2>/dev/null)"
_check "default: local main untouched" "$LOCAL_MAIN" "$(git -C "$TMP/repo" rev-parse main)"

# ── 2. Explicit stacked base ──────────────────────────────────────────────────
git -C "$TMP/repo" branch feature/s "$LOCAL_MAIN"
git -C "$TMP/repo" worktree add -q "$TMP/repo-s" feature/s
git -C "$TMP/repo-s" commit -q --allow-empty -m s1
S_SHA=$(git -C "$TMP/repo-s" rev-parse HEAD)
out=$(cd "$TMP/repo" && bash "$PUSH" fix/b feature/s 2>/dev/null)
_check "explicit: base is the named branch" "$S_SHA" "$(kv "$out" BASE_SHA)"
_check "explicit: BASE_SOURCE" explicit "$(kv "$out" BASE_SOURCE)"
_check "explicit: stacked" 1 "$(kv "$out" STACKED)"
out=$(cd "$TMP/repo" && bash "$PUSH" fix/c main 2>/dev/null)
_check "explicit main: not stacked" 0 "$(kv "$out" STACKED)"

# ── 3. Offline: local default, never HEAD (primary deliberately off main) ────
git -C "$TMP/repo" remote set-url origin "$TMP/does-not-exist.git"
git -C "$TMP/repo" switch -q -c feature/off
git -C "$TMP/repo" commit -q --allow-empty -m off
out=$(cd "$TMP/repo" && bash "$PUSH" --allow-primary-off-default fix/d 2>/dev/null)
_check "offline: base is local main" "$LOCAL_MAIN" "$(kv "$out" BASE_SHA)"
_check "offline: BASE_SOURCE" local_default "$(kv "$out" BASE_SOURCE)"
_check "offline: says why" 1 "$(kv "$out" BASE_NOTE | grep -qi 'fetch' && echo 1 || echo 0)"
git -C "$TMP/repo" switch -q main

# ── 4. No origin remote ───────────────────────────────────────────────────────
mkdir -p "$TMP/solo"; git -C "$TMP/solo" init -q -b main; git -C "$TMP/solo" commit -q --allow-empty -m i
out=$(cd "$TMP/solo" && bash "$PUSH" fix/e 2>/dev/null)
_check "no origin: BASE_SOURCE" local_default "$(kv "$out" BASE_SOURCE)"
_check "no origin: base is main" "$(git -C "$TMP/solo" rev-parse main)" "$(kv "$out" BASE_SHA)"

[ "$fail" = 0 ] && echo "PASS test_worktree_push_base" || { echo "FAIL test_worktree_push_base"; exit 1; }
