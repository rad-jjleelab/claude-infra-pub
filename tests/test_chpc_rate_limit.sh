#!/usr/bin/env bash
# Tests for the CHPC ssh ROLLING-WINDOW RATE LIMITER in
# hpc-toolkit/bin/ssh_breaker.sh.
#
# WHY: CHPC admins' primary complaint was the sheer VOLUME of ssh attempts
# (including successful ones — an unmultiplexed fanout poller retrying = an
# effective DoS). The failure-streak breaker only reacts to FAILURES; this is an
# independent cap on attempt VOLUME regardless of outcome: at most
# CHPC_SSH_RATE_LIMIT CHPC ssh attempts per rolling CHPC_SSH_RATE_WINDOW_SEC.
#
# Determinism WITHOUT the network: source the lib, point the state paths at a
# temp dir, drive the clock via CHPC_SSH_NOW, and override _chpc_ssh_transport
# with a mock that (a) returns a scripted rc and (b) touches a sentinel so we can
# assert whether an ssh was actually attempted. No test here spawns a real ssh.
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

export CHPC_SSH_BREAKER_STATE="$TMP/state/chpc_ssh_breaker"
export CHPC_SSH_RATE_STATE="$TMP/state/chpc_ssh_rate"
export CHPC_DEGRADED_SENTINEL="$TMP/chpc_degraded"
export CHPC_SSH_RATE_LIMIT=5        # small limit so the window is easy to saturate
export CHPC_SSH_RATE_WINDOW_SEC=60
unset HPC_TARGET CHPC_DEGRADED CHPC_SSH_HEALTHCHECK || true
CHPC_HOST="alice@hpc-login.hpc.example.org"

SENTINEL="$TMP/sentinel"
MOCK_RC=0
_chpc_ssh_transport() { touch "$SENTINEL"; return "${MOCK_RC:-0}"; }
_reset() { chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1; rm -f "$SENTINEL"; unset CHPC_SSH_NOW || true; }
_sent()  { if [ -f "$SENTINEL" ]; then echo yes; else echo no; fi; }

# ── 1. LIMIT attempts within the window pass; the (LIMIT+1)th is REFUSED (4) ──
_reset
MOCK_RC=0; CHPC_SSH_NOW=1000
for i in $(seq 1 5); do
  rm -f "$SENTINEL"
  chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
  _check "rate: attempt $i allowed rc 0" 0   "$rc"
  _check "rate: attempt $i transport ran" yes "$(_sent)"
done
rm -f "$SENTINEL"
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "rate: 6th REFUSED rc 4"        4   "$rc"
_check "rate: 6th transport NOT run"   no  "$(_sent)"

# ── 2. Advance past the window → old timestamps pruned → allowed again ────────
CHPC_SSH_NOW=1100; rm -f "$SENTINEL"       # 100 s later > 60 s window
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "window rolled: allowed rc 0"   0   "$rc"
_check "window rolled: transport ran"  yes "$(_sent)"

# ── 3. Non-CHPC host is never rate-limited (and never written to the rate file) ─
_reset
MOCK_RC=0; CHPC_SSH_NOW=2000
for i in $(seq 1 20); do rm -f "$SENTINEL"; chpc_ssh "user@example.com" true >/dev/null 2>&1; done
_check "non-CHPC: 20th still ran"      yes "$(_sent)"
_check "non-CHPC: rate file untouched" no  "$([ -f "$CHPC_SSH_RATE_STATE" ] && echo yes || echo no)"

# ── 4. CHPC_SSH_RATE_LIMIT=0 disables the limiter ─────────────────────────────
# (per-command env prefix only — a bare `VAR=0` line here would reassign the
#  exported limit for the whole file and silently disable tests 5–6.)
_reset
for i in $(seq 1 12); do rm -f "$SENTINEL"; CHPC_SSH_RATE_LIMIT=0 CHPC_SSH_NOW=3000 chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?; done
_check "disabled: 12th still allowed"  0   "$rc"
_check "disabled: 12th transport ran"  yes "$(_sent)"

# ── 5. The limiter also applies through chpc_ssh_guard (a git-push burst) ─────
_reset
CHPC_SSH_NOW=4000
for i in $(seq 1 5); do CHPC_SSH_NOW=4000 chpc_ssh_guard "$CHPC_HOST"; _check "guard burst $i allowed" 0 "$?"; done
CHPC_SSH_NOW=4000 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1
_check "guard burst: 6th REFUSED rc 4" 4 "$?"

# ── 6. SUCCESSFUL attempts count toward the limit (distinct from the breaker) ─
# All transports SUCCEED (MOCK_RC=0) so the failure breaker never trips; the cap
# is reached on volume alone.
_reset
MOCK_RC=0; CHPC_SSH_NOW=5000
for i in $(seq 1 5); do rm -f "$SENTINEL"; chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; done
_check "success-count: breaker closed" 0 "$(_chpc_ssh_state_get open | sed 's/^$/0/')"
rm -f "$SENTINEL"
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "success-count: 6th REFUSED rc 4" 4  "$rc"
_check "success-count: 6th no transport" no "$(_sent)"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
