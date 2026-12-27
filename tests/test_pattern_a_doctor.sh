#!/usr/bin/env bash
# Tests for bin/pattern-a-doctor.sh (SPEC_pattern_a_onboarding §2, AC-5, AC-7).
#
# WHY: vat2026's primary sat off main for days with nothing reporting it; every session
# needs the project's Pattern A′ state in context at start, cheaply and without blocking.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOC="${ROOT}/bin/pattern-a-doctor.sh"
TMP="$(mktemp -d -t pa-doctor-test.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_has()   { if printf '%s' "$3" | grep -q -- "$2"; then echo "  ok   $1"; else echo "  FAIL $1 (no '$2')"; fail=1; fi; }
kv()     { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

[ -f "$DOC" ] || { echo "  FAIL doctor not found at $DOC"; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.test
unset CLAUDE_CODE_SESSION_ID DEFAULT_BRANCH || true

# A fake toolkit dir so the "current version" is under test control.
TK="$TMP/toolkit"; mkdir -p "$TK/bin"; echo 2026.10.26.1 > "$TK/VERSION"
cp "$ROOT/hpc-toolkit/bin/primary_branch_guard.sh" "$TK/bin/"
export PATTERN_A_TOOLKIT_DIR="$TK"

# Compliant Pattern A′ repo on main.
mk_pa() {
    local d="$1"; mkdir -p "$d/hpc" "$d/hooks"
    git -C "$d" init -q -b main
    echo 'DEFAULT_BRANCH="${DEFAULT_BRANCH:-main}"' > "$d/hpc/project.conf"
    echo 2026.10.26.1 > "$d/hpc/.hpc_toolkit_version"
    cp "$TK/bin/primary_branch_guard.sh" "$d/hpc/"
    printf '#!/bin/sh\nbash hpc/primary_branch_guard.sh\n' > "$d/hooks/pre-commit"
    echo 'refs/' > "$d/.gitignore"
    git -C "$d" add -A; git -C "$d" commit -q -m init
    git -C "$d" config core.hooksPath hooks
}

# ── 1. Outside git: silent, exit 0 ────────────────────────────────────────────
mkdir -p "$TMP/plain"
out=$(cd "$TMP/plain" && bash "$DOC" --session-start); rc=$?
_check "outside git: exit 0" 0 "$rc"
_check "outside git: silent" "" "$out"

# ── 2. Plain repo without Pattern A′ ──────────────────────────────────────────
git -C "$TMP/plain" init -q -b main; git -C "$TMP/plain" commit -q --allow-empty -m i
k=$(cd "$TMP/plain" && bash "$DOC" --format kv)
_check "plain repo: PATTERN_A=0" 0 "$(kv "$k" PATTERN_A)"
out=$(cd "$TMP/plain" && bash "$DOC" --session-start); rc=$?
_check "plain repo: exit 0" 0 "$rc"
_has   "plain repo: adoption hint" "/project-init --adopt" "$out"

# ── 3. Compliant repo: nothing to report ──────────────────────────────────────
R="$TMP/ok"; mk_pa "$R"
k=$(cd "$R" && bash "$DOC" --format kv)
_check "compliant: N_STOP=0" 0 "$(kv "$k" N_STOP)"
_check "compliant: N_WARN=0" 0 "$(kv "$k" N_WARN)"
_check "compliant: ROLE=primary" primary "$(kv "$k" ROLE)"
_check "compliant: HOOKS_MODE=relative" relative "$(kv "$k" HOOKS_MODE)"
out=$(cd "$R" && bash "$DOC" --session-start)
_check "session block ≤ 12 lines" 1 "$([ "$(printf '%s\n' "$out" | wc -l)" -le 12 ] && echo 1 || echo 0)"
_has   "summary line first" "Pattern A′: 0 ⛔, 0 ⚠️" "$(printf '%s\n' "$out" | head -1)"

# ── 4. Primary off default → ⛔ ───────────────────────────────────────────────
git -C "$R" switch -q -c feature/x
k=$(cd "$R" && bash "$DOC" --format kv)
_check "off default: PRIMARY_ON_DEFAULT=0" 0 "$(kv "$k" PRIMARY_ON_DEFAULT)"
_check "off default: N_STOP=1" 1 "$(kv "$k" N_STOP)"
out=$(cd "$R" && bash "$DOC" --session-start); rc=$?
_check "off default: session-start still exit 0" 0 "$rc"
_has   "off default: ⛔ line" "⛔.*feature/x" "$out"
git -C "$R" switch -q main

# ── 5. Seat role, live foreign session ────────────────────────────────────────
git -C "$R" worktree add -q "$TMP/ok-seat" -b fix/s
G=$(git -C "$TMP/ok-seat" rev-parse --absolute-git-dir)
printf 'OWNER=other\nPID=%s\nSESSION_ID=other\nHOSTNAME=%s\n' "$$" "$(hostname)" > "$G/claude-session.lock"
k=$(cd "$R" && bash "$DOC" --format kv)
_check "live seats counted" 1 "$(kv "$k" LIVE_SEATS)"
k=$(cd "$TMP/ok-seat" && bash "$DOC" --format kv)
_check "seat: ROLE=seat" seat "$(kv "$k" ROLE)"
_check "seat: BRANCH" fix/s "$(kv "$k" BRANCH)"

# ── 6. Warnings: toolkit drift, absolute hooks path, refs not ignored, no guard line ──
echo 2026.06.09 > "$R/hpc/.hpc_toolkit_version"
k=$(cd "$R" && bash "$DOC" --format kv)
_check "drift: TOOLKIT_DRIFT=1" 1 "$(kv "$k" TOOLKIT_DRIFT)"
git -C "$R" config core.hooksPath "$R/hooks"
k=$(cd "$R" && bash "$DOC" --format kv)
_check "absolute hooks: HOOKS_MODE=absolute" absolute "$(kv "$k" HOOKS_MODE)"
: > "$R/.gitignore"
k=$(cd "$R" && bash "$DOC" --format kv)
_check "refs not ignored: REFS_IGNORED=0" 0 "$(kv "$k" REFS_IGNORED)"
echo '#!/bin/sh' > "$R/hooks/pre-commit"
k=$(cd "$R" && bash "$DOC" --format kv)
_check "hook without guard: HOOK_GUARD=0" 0 "$(kv "$k" HOOK_GUARD)"
_check "four warnings, no stop" "0 4" "$(kv "$k" N_STOP) $(kv "$k" N_WARN)"
git -C "$R" config --unset core.hooksPath
k=$(cd "$R" && bash "$DOC" --format kv)
_check "unset hooks in Pattern A′ repo → stop" 1 "$(kv "$k" N_STOP)"

# ── 7. Full mode: exit 1 on ⛔, never touches the network without an origin ────
out=$(cd "$R" && bash "$DOC" --full 2>&1); rc=$?
_check "full: exit 1 on stop" 1 "$rc"
_has   "full: reports missing origin" "origin" "$out"

# ── 8. Read-only ──────────────────────────────────────────────────────────────
before=$(cd "$R" && git status --porcelain; git -C "$R" config --list --local | sort)
(cd "$R" && bash "$DOC" --full >/dev/null 2>&1; bash "$DOC" --session-start >/dev/null 2>&1)
after=$(cd "$R" && git status --porcelain; git -C "$R" config --list --local | sort)
_check "doctor modifies nothing" "$before" "$after"

# ── 9. Provenance marker modes (hand-ported trees never get a full-sync hint) ──
M="$TMP/marker"; mk_pa "$M"
k=$(cd "$M" && bash "$DOC" --format kv)
_check "legacy marker: TOOLKIT_MODE=toolkit" toolkit "$(kv "$k" TOOLKIT_MODE)"
rm "$M/hpc/.hpc_toolkit_version"
k=$(cd "$M" && bash "$DOC" --format kv); out=$(cd "$M" && bash "$DOC" --session-start)
_check "absent marker: TOOLKIT_MODE=absent" absent "$(kv "$k" TOOLKIT_MODE)"
_check "absent marker: no drift claim" 0 "$(kv "$k" TOOLKIT_DRIFT)"
_has   "absent marker: warns, says do not full-sync" "do NOT full-sync" "$out"
SHA=$(shasum -a 256 "$M/hpc/primary_branch_guard.sh" | awk '{print $1}')
printf 'mode=hand-ported  # ported by hand\nport_origin=asst@abc 2026-05-28\nreconciled_against=2026.06.09\nfile.primary_branch_guard.sh=toolkit@2026.06.09:%s\nfile.push.sh=forked upstream=asst\nfile.ci_pr.sh=forked upstream=asst+tk\nhooks=forked\n' "$SHA" > "$M/hpc/.hpc_toolkit_version"
k=$(cd "$M" && bash "$DOC" --format kv); out=$(cd "$M" && bash "$DOC" --session-start)
_check "hand-ported: TOOLKIT_MODE" hand-ported "$(kv "$k" TOOLKIT_MODE)"
_check "hand-ported: N_FORKED=2" 2 "$(kv "$k" N_FORKED)"
_check "hand-ported: not a warning" 0 "$(kv "$k" N_WARN)"
_has   "hand-ported: info line, per file" "ℹ️ hpc/ hand-ported (2 forked).*--only" "$out"
if printf '%s' "$out" | grep -q 'hpc-toolkit-sync.sh'; then echo "  FAIL hand-ported: still names the sync"; fail=1; else echo "  ok   hand-ported: never names the sync"; fi
echo '# local edit' >> "$M/hpc/primary_branch_guard.sh"
k=$(cd "$M" && bash "$DOC" --format kv)
_check "tracked toolkit file edited → warning" "1 1" "$(kv "$k" N_TRACKED_EDITED) $(kv "$k" N_WARN)"
printf 'mode=forkish\n' > "$M/hpc/.hpc_toolkit_version"
k=$(cd "$M" && bash "$DOC" --format kv)
_check "invalid marker: TOOLKIT_MODE=invalid" invalid "$(kv "$k" TOOLKIT_MODE)"

[ "$fail" = 0 ] && echo "PASS test_pattern_a_doctor" || { echo "FAIL test_pattern_a_doctor"; exit 1; }
