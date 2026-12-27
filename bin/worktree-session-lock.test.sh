#!/usr/bin/env bash
# worktree-session-lock.test.sh — exercise the per-worktree session lock.
#
# Self-contained: each case uses an isolated --gitdir under a tmp root, so no
# real git work tree is needed and the suite never touches a live lock.
# Liveness is driven through the heartbeat path by pointing the comm-pattern
# test seam at a string that won't match the real `claude` process; one case
# flips it to `sleep` to prove the PID-liveness path.
#
# Run:  bash ~/.claude/bin/worktree-session-lock.test.sh
# Exit: 0 on all-pass, 1 on any failure.

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-session-lock.sh"
WORK_ROOT="$(mktemp -d -t wt-session-lock-test.XXXXXX)"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty WORK_ROOT reach `cd`/`rm -rf`
PASS=0
FAIL=0
FAILED_CASES=()

# Default: never let the recorded PID count as live, so heartbeat/TTL governs.
export CLAUDE_WT_LOCK_PROC_PATTERN="zzz_no_such_proc"
# Default: simulate NO `claude` ancestor so identity is pure token-based — the
# multi-session cases below model distinct sessions within ONE test process via
# distinct session-id tokens, which the PID-based self-recognition would
# otherwise merge if a real `claude` process is an ancestor of the test runner.
# Case 17 overrides this to exercise the same-process /clear self-recognition.
export CLAUDE_WT_LOCK_CLAUDE_PID="none"
# Neutralize the ambient session id so unmarked invocations are deterministic.
unset CLAUDE_CODE_SESSION_ID || true

cleanup() { rm -rf "$WORK_ROOT"; }
trap cleanup EXIT

newgd() { local d; d="$(mktemp -d "$WORK_ROOT/gd.XXXXXX")"; printf '%s\n' "$d"; }

# run <gitdir> <session-id|-> <args...> ; sets globals OUT and RC.
# NOTE: must NOT be called inside $() — the RC assignment would happen in the
# command-substitution subshell and never reach the caller. Call directly,
# then read $OUT / $RC.
RC=0
OUT=""
run() {
    local gd="$1" sid="$2"; shift 2
    if [ "$sid" = "-" ]; then
        OUT="$(bash "$SCRIPT" "$@" --gitdir "$gd" --quiet 2>/dev/null)"; RC=$?
    else
        OUT="$(bash "$SCRIPT" "$@" --gitdir "$gd" --session-id "$sid" --quiet 2>/dev/null)"; RC=$?
    fi
}

get_key() { printf '%s\n' "$2" | grep -E "^$1=" | tail -1 | sed "s/^$1=//"; }

age_lock() {  # <gitdir> <seconds_to_subtract>
    local lf="$1/claude-session.lock" old
    old="$(grep '^HEARTBEAT_EPOCH=' "$lf" | cut -d= -f2)"
    grep -v '^HEARTBEAT_EPOCH=' "$lf" > "$lf.t"
    echo "HEARTBEAT_EPOCH=$(( old - $2 ))" >> "$lf.t"
    mv "$lf.t" "$lf"
}

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS+1)); printf '  ✓ %s\n' "$label"
    else
        FAIL=$((FAIL+1)); FAILED_CASES+=("$label: expected '$expected', got '$actual'")
        printf '  ✗ %s — expected %q, got %q\n' "$label" "$expected" "$actual"
    fi
}
assert_rc() { assert_eq "$1 (rc)" "$2" "$3"; }

echo "worktree-session-lock.test.sh"

# 1. free → check
gd="$(newgd)"
run "$gd" sessA check
assert_eq "free: STATE" "free" "$(get_key STATE "$OUT")"
assert_rc "free: check" 0 "$RC"

# 2. acquire (A) → self + lock file present
run "$gd" sessA acquire
assert_eq "acquire A: STATE" "self" "$(get_key STATE "$OUT")"
assert_rc "acquire A" 0 "$RC"
assert_eq "acquire A: lock file exists" "yes" "$([ -f "$gd/claude-session.lock" ] && echo yes || echo no)"
assert_eq "acquire A: OWNER" "sessA" "$(get_key OWNER "$OUT")"

# 3. check as A (self)
run "$gd" sessA check
assert_eq "check A self: STATE" "self" "$(get_key STATE "$OUT")"
assert_rc "check A self" 0 "$RC"

# 4. check as B while A live → held, rc 3
run "$gd" sessB check
assert_eq "check B: STATE" "held" "$(get_key STATE "$OUT")"
assert_rc "check B held" 3 "$RC"

# 5. acquire B without --force while A live → refused rc 3, owner unchanged
run "$gd" sessB acquire
assert_rc "acquire B refused" 3 "$RC"
run "$gd" sessA status
assert_eq "owner still A after refusal" "sessA" "$(get_key OWNER "$OUT")"

# 6. acquire B with --force → steal
run "$gd" sessB acquire --force
assert_eq "force acquire B: STATE" "self" "$(get_key STATE "$OUT")"
assert_rc "force acquire B" 0 "$RC"
assert_eq "force acquire B: OWNER" "sessB" "$(get_key OWNER "$OUT")"

# 7. stale lock → check is stale (rc 0); acquire by other succeeds w/o force
gd="$(newgd)"
run "$gd" sessA acquire
age_lock "$gd" 100000          # older than the 90-min TTL
run "$gd" sessB check
assert_eq "stale: STATE" "stale" "$(get_key STATE "$OUT")"
assert_rc "stale: check" 0 "$RC"
run "$gd" sessB acquire
assert_eq "acquire over stale: STATE" "self" "$(get_key STATE "$OUT")"
assert_rc "acquire over stale" 0 "$RC"
assert_eq "acquire over stale: OWNER" "sessB" "$(get_key OWNER "$OUT")"

# 8. release self → removed
gd="$(newgd)"
run "$gd" sessA acquire
run "$gd" sessA release
assert_eq "release self: STATE" "released" "$(get_key STATE "$OUT")"
assert_eq "release self: file gone" "gone" "$([ -f "$gd/claude-session.lock" ] && echo present || echo gone)"

# 9. release foreign live → refused; with force → removed
gd="$(newgd)"
run "$gd" sessA acquire
run "$gd" sessB release
assert_rc "release foreign refused" 3 "$RC"
assert_eq "release foreign: file still present" "present" "$([ -f "$gd/claude-session.lock" ] && echo present || echo gone)"
run "$gd" sessB release --force
assert_eq "release foreign --force: STATE" "released" "$(get_key STATE "$OUT")"

# 10. session-start conflict → warns, exits 0, does NOT steal
gd="$(newgd)"
run "$gd" sessA acquire
OUT="$(bash "$SCRIPT" session-start --gitdir "$gd" --session-id sessB --quiet </dev/null 2>/dev/null)"; RC=$?
assert_rc "session-start conflict exit0" 0 "$RC"
assert_eq "session-start conflict warns" "yes" "$(printf '%s' "$OUT" | grep -q 'WORKTREE SESSION COLLISION' && echo yes || echo no)"
run "$gd" sessA status
assert_eq "session-start did not steal" "sessA" "$(get_key OWNER "$OUT")"

# 11. session-start on free → acquires silently
gd="$(newgd)"
OUT="$(bash "$SCRIPT" session-start --gitdir "$gd" --session-id sessA --quiet </dev/null 2>/dev/null)"; RC=$?
assert_rc "session-start free exit0" 0 "$RC"
assert_eq "session-start free: no warning" "no" "$(printf '%s' "$OUT" | grep -q 'COLLISION' && echo yes || echo no)"
run "$gd" sessA status
assert_eq "session-start free: acquired" "sessA" "$(get_key OWNER "$OUT")"

# 12. identity via CLAUDE_CODE_SESSION_ID env (no --session-id)
gd="$(newgd)"
OUT="$(CLAUDE_CODE_SESSION_ID=env-sid-123 bash "$SCRIPT" acquire --gitdir "$gd" --quiet 2>/dev/null)"; RC=$?
assert_rc "env-id acquire" 0 "$RC"
assert_eq "env-id OWNER" "env-sid-123" "$(get_key OWNER "$OUT")"

# 13. PID-liveness path: a live `sleep` stands in for a session
gd="$(newgd)"
export CLAUDE_WT_LOCK_PROC_PATTERN="sleep"
sleep 300 & SLEEP_PID=$!
run "$gd" sessA acquire
# Force the recorded PID to the live sleep, then age the heartbeat to stale.
grep -v '^PID=' "$gd/claude-session.lock" > "$gd/claude-session.lock.t"
echo "PID=$SLEEP_PID" >> "$gd/claude-session.lock.t"
mv "$gd/claude-session.lock.t" "$gd/claude-session.lock"
age_lock "$gd" 100000
run "$gd" sessB check
assert_eq "pid-live: held despite stale heartbeat" "held" "$(get_key STATE "$OUT")"
assert_rc "pid-live: rc" 3 "$RC"
kill "$SLEEP_PID" 2>/dev/null; wait "$SLEEP_PID" 2>/dev/null
run "$gd" sessB check
assert_eq "pid-dead: now stale" "stale" "$(get_key STATE "$OUT")"
export CLAUDE_WT_LOCK_PROC_PATTERN="zzz_no_such_proc"

# 14. SELF-HEAL: same-host DEAD pid but FRESH heartbeat → stale immediately.
#     The dead owner must not be kept "live" by the heartbeat TTL backstop;
#     a new session reclaims at once instead of waiting out the 90-min window.
gd="$(newgd)"
export CLAUDE_WT_LOCK_PROC_PATTERN="sleep"
sleep 300 & SLEEP_PID=$!
run "$gd" sessA acquire
# Record the (now-live) sleep pid as owner; leave the heartbeat FRESH (no aging).
grep -v '^PID=' "$gd/claude-session.lock" > "$gd/claude-session.lock.t"
echo "PID=$SLEEP_PID" >> "$gd/claude-session.lock.t"
mv "$gd/claude-session.lock.t" "$gd/claude-session.lock"
kill "$SLEEP_PID" 2>/dev/null; wait "$SLEEP_PID" 2>/dev/null   # owner now provably dead
run "$gd" sessB check
assert_eq "self-heal: dead pid + fresh hb → stale" "stale" "$(get_key STATE "$OUT")"
assert_rc "self-heal: check rc0" 0 "$RC"
run "$gd" sessB acquire           # reclaim without --force
assert_eq "self-heal: acquire over dead-pid lock" "sessB" "$(get_key OWNER "$OUT")"
assert_rc "self-heal: acquire rc0" 0 "$RC"
export CLAUDE_WT_LOCK_PROC_PATTERN="zzz_no_such_proc"

# 15. session-end releases a SELF-owned lock (orphan prevention on clean exit).
gd="$(newgd)"
run "$gd" sessA acquire
OUT="$(bash "$SCRIPT" session-end --gitdir "$gd" --session-id sessA --quiet </dev/null 2>/dev/null)"; RC=$?
assert_rc "session-end self exit0" 0 "$RC"
assert_eq "session-end released self" "gone" "$([ -f "$gd/claude-session.lock" ] && echo present || echo gone)"

# 16. session-end NEVER releases a foreign lock (safety).
gd="$(newgd)"
run "$gd" sessA acquire
OUT="$(bash "$SCRIPT" session-end --gitdir "$gd" --session-id sessB --quiet </dev/null 2>/dev/null)"; RC=$?
assert_rc "session-end foreign exit0" 0 "$RC"
run "$gd" sessA status
assert_eq "session-end kept foreign lock" "sessA" "$(get_key OWNER "$OUT")"

# 17. /clear self-recognition: an OWNER-token drift (session-id present at
#     acquire, absent after /clear) must NOT collide with the SAME live process
#     (recognized by the recorded PID == our claude-ancestor PID). A genuinely
#     different session (different PID) on the same lock still collides.
gd="$(newgd)"
export CLAUDE_WT_LOCK_PROC_PATTERN="sleep"
sleep 300 & CLAUDE_PID=$!
export CLAUDE_WT_LOCK_CLAUDE_PID="$CLAUDE_PID"   # this process's "claude" pid
# Acquire WITH a session-id token (the pre-/clear env had CLAUDE_CODE_SESSION_ID).
OUT="$(CLAUDE_CODE_SESSION_ID=sess-preclear bash "$SCRIPT" acquire --gitdir "$gd" --quiet 2>/dev/null)"; RC=$?
assert_rc "clear-self: acquire pre-/clear" 0 "$RC"
assert_eq "clear-self: lock OWNER is the session token" "sess-preclear" \
    "$(grep '^OWNER=' "$gd/claude-session.lock" | cut -d= -f2)"
# Post-/clear: no session-id in env → _owner_token drifts to claudepid:$CLAUDE_PID,
# which != stored OWNER. Same PID ⇒ must read as SELF, not a collision.
run "$gd" - check
assert_eq "clear-self: drifted token still SELF" "self" "$(get_key STATE "$OUT")"
assert_rc "clear-self: check rc0" 0 "$RC"
OUT="$(bash "$SCRIPT" session-start --gitdir "$gd" --quiet </dev/null 2>/dev/null)"; RC=$?
assert_eq "clear-self: session-start does NOT warn collision" "no" \
    "$(printf '%s' "$OUT" | grep -q 'COLLISION' && echo yes || echo no)"
# A genuinely different session (no matching claude pid) on the same lock collides.
export CLAUDE_WT_LOCK_CLAUDE_PID="none"
run "$gd" sessOther check
assert_eq "clear-self: foreign session still held" "held" "$(get_key STATE "$OUT")"
assert_rc "clear-self: foreign rc3" 3 "$RC"
kill "$CLAUDE_PID" 2>/dev/null; wait "$CLAUDE_PID" 2>/dev/null
export CLAUDE_WT_LOCK_PROC_PATTERN="zzz_no_such_proc"
export CLAUDE_WT_LOCK_CLAUDE_PID="none"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -gt 0 ]; then
    printf 'FAILED:\n'; for c in "${FAILED_CASES[@]}"; do printf '  - %s\n' "$c"; done
    exit 1
fi
exit 0
