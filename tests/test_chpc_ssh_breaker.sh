#!/usr/bin/env bash
# Tests for the CHPC ssh circuit breaker (hpc-toolkit/bin/ssh_breaker.sh).
#
# WHY: CHPC's admin asked that our scripts stop *repeatedly retrying ssh* to the
# login nodes when those nodes have networking trouble (a poll loop hammered them
# ~5pm). chpc_ssh() sits in front of every CHPC ssh and REFUSES further attempts
# once a failure streak trips the breaker, so a `while true … ssh … sleep` loop
# gives up instead of overloading the server.
#
# Determinism is driven WITHOUT touching the network: we source the lib, point
# CHPC_SSH_BREAKER_STATE at a temp dir, drive the clock via CHPC_SSH_NOW, and
# override the injectable transport `_chpc_ssh_transport` with a mock that
# (a) returns a scripted rc and (b) `touch`es a sentinel so we can assert whether
# an ssh was actually attempted. No test here ever spawns a real ssh.
set -uo pipefail
# Site values come from a fixture with example values: the toolkit has no site defaults.
export CLAUDE_INFRA_SITE_CONF="$(cd "$(dirname "$0")" && pwd)/fixtures/site.conf"
# shellcheck source=fixtures/site.conf
set -a; . "$CLAUDE_INFRA_SITE_CONF"; set +a   # exported: tests run toolkit code in clean child shells

LIB="$(cd "$(dirname "$0")/.." && pwd)/hpc-toolkit/bin/ssh_breaker.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }

[ -f "$LIB" ] || { echo "  FAIL ssh_breaker.sh not found at $LIB"; exit 1; }
# shellcheck source=/dev/null
. "$LIB"

# Isolate all state under the temp dir; never touch the real HOME/XDG path.
export CHPC_SSH_BREAKER_STATE="$TMP/state/chpc_ssh_breaker"
# Non-CHPC classification must not be forced to chpc by an ambient env var.
unset HPC_TARGET || true
# A CHPC host token used across the CHPC-path scenarios.
CHPC_HOST="alice@hpc-login.hpc.example.org"

SENTINEL="$TMP/sentinel"
MOCK_RC=0
# Mock transport: proves it ran (touch) and returns the scripted rc.
_chpc_ssh_transport() { touch "$SENTINEL"; return "${MOCK_RC:-0}"; }

_reset() { chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1; rm -f "$SENTINEL"; unset CHPC_SSH_NOW || true; }
_sent()  { if [ -f "$SENTINEL" ]; then echo yes; else echo no; fi; }
_openf() { local v; v="$(_chpc_ssh_state_get open)"; echo "${v:-0}"; }
_count() { local v; v="$(_chpc_ssh_state_get count)"; echo "${v:-0}"; }

# ── 1. Fresh state + passing transport → rc 0, breaker closed ─────────────────
_reset
MOCK_RC=0; CHPC_SSH_NOW=1000
chpc_ssh "$CHPC_HOST" true; rc=$?
_check "fresh pass: rc 0"            0   "$rc"
_check "fresh pass: transport ran"   yes "$(_sent)"
_check "fresh pass: breaker closed"  0   "$(_openf)"

# ── 2. 9 fails still allow the 10th; the 10th trips; the 11th is REFUSED ──────
_reset
MOCK_RC=255; CHPC_SSH_NOW=5000          # fixed clock ⇒ only the count can trip it
for i in $(seq 1 9); do chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done
_check "9 fails: count==9"            9   "$(_count)"
_check "9 fails: still closed"        0   "$(_openf)"
rm -f "$SENTINEL"
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?   # 10th attempt
_check "10th fail: transport ran"    yes "$(_sent)"
_check "10th fail: returns ssh rc"   255 "$rc"
_check "10th fail: breaker OPEN"     1   "$(_openf)"
rm -f "$SENTINEL"
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?   # 11th call
_check "11th call: REFUSED rc 3"     3   "$rc"
_check "11th call: transport NOT run" no "$(_sent)"

# ── 3. Window trip: 2 fails, first one 200 s in the past → opens on the 2nd ───
# A connectivity failure is rc 255 (transport failure); rc 1..254 means the node
# was reachable (see test 8), so the streak tests use 255.
_reset
MOCK_RC=255
CHPC_SSH_NOW=1000; chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1
_check "window: after 1st still closed" 0 "$(_openf)"
CHPC_SSH_NOW=1200                        # 200 s later, count is only 2
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "window: 2nd returns ssh rc"  255 "$rc"
_check "window: count<10 but OPEN"   1   "$(_openf)"
_check "window: count==2"            2   "$(_count)"

# ── 4. Success resets: N fails, then a success → count 0; a later fail is fresh ─
_reset
MOCK_RC=255; CHPC_SSH_NOW=2000
for i in 1 2 3; do chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done
_check "reset: 3 fails counted"      3   "$(_count)"
MOCK_RC=0; chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1
_check "reset: success zeroes count" 0   "$(_count)"
_check "reset: success closes"       0   "$(_openf)"
MOCK_RC=255; chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1
_check "reset: fresh streak count 1" 1   "$(_count)"

# ── 5. Non-CHPC host → transport runs even when the breaker is OPEN (bypass) ──
_reset
# Force an OPEN breaker state on disk, then prove a non-CHPC ssh ignores it.
MOCK_RC=255; CHPC_SSH_NOW=7000
for i in $(seq 1 10); do chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done
_check "bypass: CHPC breaker is OPEN" 1  "$(_openf)"
rm -f "$SENTINEL"; MOCK_RC=0
chpc_ssh "user@example.com" true; rc=$?
_check "bypass: non-CHPC transport ran" yes "$(_sent)"
_check "bypass: non-CHPC rc passthrough" 0  "$rc"

# ── 6. Cooldown / half-open: past cooldown → attempt again; success closes it ─
_reset
MOCK_RC=255; CHPC_SSH_NOW=8000
for i in $(seq 1 10); do chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done   # trip
_check "cooldown: tripped OPEN"      1   "$(_openf)"
rm -f "$SENTINEL"
# Advance the clock past the default 600 s cooldown; next call goes half-open.
CHPC_SSH_NOW=9000; MOCK_RC=0
chpc_ssh "$CHPC_HOST" true; rc=$?
_check "cooldown: half-open attempts" yes "$(_sent)"
_check "cooldown: half-open rc 0"    0   "$rc"
_check "cooldown: success re-closes" 0   "$(_openf)"

# ── 7. CHPC_SSH_DISABLE=1 → transport always runs, state never written ────────
_reset
export CHPC_SSH_DISABLE=1
MOCK_RC=1; CHPC_SSH_NOW=9500
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "disable: transport ran"      yes "$(_sent)"
_check "disable: rc passthrough"     1   "$rc"
_check "disable: no state file"      no  "$([ -f "$CHPC_SSH_BREAKER_STATE" ] && echo yes || echo no)"
unset CHPC_SSH_DISABLE

# ── 8. rc semantics: rc 1..254 (remote cmd failed, node REACHABLE) is a breaker
#       SUCCESS; only rc 255 (transport failure) advances the breaker (finding 5).
_reset
MOCK_RC=1; CHPC_SSH_NOW=6000
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "rc1: passthrough to caller"     1   "$rc"
_check "rc1: does NOT advance breaker"  0   "$(_count)"
_check "rc1: breaker stays closed"      0   "$(_openf)"
MOCK_RC=200
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1
_check "rc200: still no streak"         0   "$(_count)"
MOCK_RC=255
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1
_check "rc255: advances the streak"     1   "$(_count)"

# ── 9. Fail-fast options injected for CHPC, NOT for non-CHPC (finding 3) ───────
_reset
ARGCAP="$TMP/argcap"
_chpc_ssh_transport() { printf '%s\n' "$*" > "$ARGCAP"; touch "$SENTINEL"; return "${MOCK_RC:-0}"; }
MOCK_RC=0; CHPC_SSH_NOW=6500
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1
_check "failfast: CHPC gets ConnectTimeout" yes "$(grep -q 'ConnectTimeout' "$ARGCAP" && echo yes || echo no)"
_check "failfast: CHPC gets ServerAlive"    yes "$(grep -q 'ServerAliveInterval=15' "$ARGCAP" && echo yes || echo no)"
rm -f "$ARGCAP"
chpc_ssh "user@example.com" true >/dev/null 2>&1
_check "failfast: non-CHPC NO ConnectTimeout" no "$(grep -q 'ConnectTimeout' "$ARGCAP" && echo yes || echo no)"
# Restore the plain mock for the remaining tests.
_chpc_ssh_transport() { touch "$SENTINEL"; return "${MOCK_RC:-0}"; }

# ── 10. Host parse skips the ARGUMENT of every arg-taking flag (finding 7) ─────
# `-i keyfile <chpc-host>` must classify as CHPC (engage breaker), not bypass.
h="$(_chpc_ssh_target_host -i /path/to/key hpc-login.hpc.example.org true)"
_check "hostparse: -i arg skipped"   "hpc-login.hpc.example.org" "$h"
h="$(_chpc_ssh_target_host -p 22 -L 8080:localhost:80 alice@hpc-login.hpc.example.org true)"
_check "hostparse: -p/-L args skipped" "alice@hpc-login.hpc.example.org" "$h"
# And the behavioural consequence: with the breaker OPEN, `-i key <chpc>` is REFUSED.
_reset
MOCK_RC=255; CHPC_SSH_NOW=6600
for i in $(seq 1 10); do chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done   # trip OPEN
rm -f "$SENTINEL"
chpc_ssh -i /path/to/key "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "hostparse: -i CHPC engages breaker (rc3)" 3 "$rc"
_check "hostparse: -i CHPC no transport"          no "$(_sent)"

# ── 11. Non-numeric knob does NOT silently disable the breaker (finding 2) ─────
# CHPC_SSH_COOLDOWN_SEC=10m must be treated as the default (600), so an OPEN
# breaker still REFUSES within the cooldown instead of resetting via a bad `-lt`.
_reset
MOCK_RC=255; CHPC_SSH_NOW=7000
for i in $(seq 1 10); do chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done   # trip OPEN
_check "knob: tripped OPEN"           1   "$(_openf)"
rm -f "$SENTINEL"
CHPC_SSH_COOLDOWN_SEC=10m CHPC_SSH_NOW=7100 chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "knob: bad cooldown → still REFUSED" 3   "$rc"
_check "knob: bad cooldown → no transport"  no  "$(_sent)"

# ── 12. Real single-probe half-open: after cooldown ONE failed probe RE-OPENS ─
#       immediately (not a fresh MAX_FAILURES streak) (finding 8).
_reset
MOCK_RC=255; CHPC_SSH_NOW=10000
for i in $(seq 1 10); do chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done   # trip OPEN
_check "halfopen: tripped OPEN"       1   "$(_openf)"
rm -f "$SENTINEL"
# Past the 600 s cooldown: exactly one probe is allowed, and it FAILS.
CHPC_SSH_NOW=11000; MOCK_RC=255
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "halfopen: probe attempted"    yes "$(_sent)"
_check "halfopen: probe returns rc"   255 "$rc"
_check "halfopen: RE-OPENED"          1   "$(_openf)"
# The very next call (within the new cooldown) is REFUSED — proving it did NOT
# restart a fresh streak that would allow up to MAX more attempts.
rm -f "$SENTINEL"; CHPC_SSH_NOW=11001
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "halfopen: next call REFUSED"  3   "$rc"
_check "halfopen: next call no txport" no "$(_sent)"

# ── 13. Refusal-code classifier (finding 6 documented predicate) ──────────────
chpc_ssh_is_refusal_rc 3; _check "is_refusal 3 → yes" 0 "$?"
chpc_ssh_is_refusal_rc 4; _check "is_refusal 4 → yes" 0 "$?"
if chpc_ssh_is_refusal_rc 255; then _r=0; else _r=1; fi
_check "is_refusal 255 → no" 1 "$_r"
if chpc_ssh_is_refusal_rc 1; then _r=0; else _r=1; fi
_check "is_refusal 1 → no"   1 "$_r"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
