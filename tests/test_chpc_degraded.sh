#!/usr/bin/env bash
# Tests for CHPC degraded mode + the git-push participation helpers in
# hpc-toolkit/bin/ssh_breaker.sh.
#
# WHY: While CHPC's ceph filesystem is degraded (vendor maintenance), the
# operator flips a degraded switch that ROUTES WORK AWAY from CHPC — hpc-ci
# forced to RIS, fanout skips the chpc remote — and CHPC ssh is refused
# outright, EXCEPT for the lightweight health check the operator promised
# admins. A `git push` (not an ssh call) must also be able to participate in the
# same circuit breaker, via chpc_ssh_guard / chpc_ssh_record_{failure,success}.
#
# Determinism WITHOUT the network: source the lib, point CHPC_SSH_BREAKER_STATE
# and CHPC_DEGRADED_SENTINEL at a temp dir, drive the clock via CHPC_SSH_NOW,
# and override the injectable transport with a mock that `touch`es a sentinel so
# we can assert whether an ssh was actually attempted. No test spawns real ssh.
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
export CHPC_DEGRADED_SENTINEL="$TMP/chpc_degraded"
unset HPC_TARGET CHPC_DEGRADED CHPC_SSH_HEALTHCHECK || true
CHPC_HOST="alice@hpc-login.hpc.example.org"

SENTINEL="$TMP/sentinel"
MOCK_RC=0
_chpc_ssh_transport() { touch "$SENTINEL"; return "${MOCK_RC:-0}"; }
_reset() { chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1; rm -f "$SENTINEL"; unset CHPC_SSH_NOW || true; }
_sent()  { if [ -f "$SENTINEL" ]; then echo yes; else echo no; fi; }
_openf() { local v; v="$(_chpc_ssh_state_get open)"; echo "${v:-0}"; }
_count() { local v; v="$(_chpc_ssh_state_get count)"; echo "${v:-0}"; }

# ── 1. Sentinel present → chpc_ssh REFUSES a CHPC host, no transport spawned ──
_reset
: > "$CHPC_DEGRADED_SENTINEL"        # operator would touch this; here it's a temp path
MOCK_RC=0; CHPC_SSH_NOW=1000
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "degraded: chpc_ssh refuses rc 3"       3   "$rc"
_check "degraded: transport NOT run"           no  "$(_sent)"

# ── 2. CHPC_SSH_HEALTHCHECK=1 → allowed even while degraded ───────────────────
rm -f "$SENTINEL"; MOCK_RC=0
CHPC_SSH_HEALTHCHECK=1 chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "degraded+healthcheck: allowed rc 0"    0   "$rc"
_check "degraded+healthcheck: transport ran"   yes "$(_sent)"

# ── 3. Non-CHPC host still bypasses while degraded ────────────────────────────
rm -f "$SENTINEL"; MOCK_RC=0
chpc_ssh "user@example.com" true >/dev/null 2>&1; rc=$?
_check "degraded: non-CHPC bypass rc 0"        0   "$rc"
_check "degraded: non-CHPC transport ran"      yes "$(_sent)"

# ── 4. env CHPC_DEGRADED=1 also activates (sentinel absent) ───────────────────
rm -f "$CHPC_DEGRADED_SENTINEL" "$SENTINEL"; MOCK_RC=0
CHPC_DEGRADED=1 chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "env degraded: refuses rc 3"            3   "$rc"
_check "env degraded: transport NOT run"       no  "$(_sent)"

# ── 5. Not degraded → normal pass ─────────────────────────────────────────────
rm -f "$SENTINEL"; MOCK_RC=0
chpc_ssh "$CHPC_HOST" true >/dev/null 2>&1; rc=$?
_check "not degraded: passes rc 0"             0   "$rc"
_check "not degraded: transport ran"           yes "$(_sent)"

# ── 6. chpc_degraded on/off/status toggles the sentinel ───────────────────────
rm -f "$CHPC_DEGRADED_SENTINEL"
chpc_degraded status | grep -qi 'off'; _check "status: off before on" 0 "$?"
chpc_degraded on >/dev/null 2>&1
_check "on: sentinel created"    yes "$([ -e "$CHPC_DEGRADED_SENTINEL" ] && echo yes || echo no)"
if chpc_is_degraded; then _r=0; else _r=1; fi
_check "on: chpc_is_degraded 0"  0   "$_r"
chpc_degraded status | grep -qi 'ON'; _check "status: ON after on" 0 "$?"
chpc_degraded off >/dev/null 2>&1
_check "off: sentinel removed"   no  "$([ -e "$CHPC_DEGRADED_SENTINEL" ] && echo yes || echo no)"
if chpc_is_degraded; then _r=0; else _r=1; fi
_check "off: chpc_is_degraded 1" 1   "$_r"

# ── 7. git-push participation helpers: guard / record_failure / record_success ─
_reset
rm -f "$CHPC_DEGRADED_SENTINEL"       # ensure not degraded for the breaker checks
# non-CHPC guard always allowed (bypass)
chpc_ssh_guard "user@example.com"; _check "guard: non-CHPC → 0"        0 "$?"
# CHPC guard allowed while the breaker is closed
CHPC_SSH_NOW=2000 chpc_ssh_guard "$CHPC_HOST"; _check "guard: CHPC closed → 0" 0 "$?"
# 10 recorded failures trip the breaker OPEN (fixed clock ⇒ count trips it)
for i in $(seq 1 10); do CHPC_SSH_NOW=2000 chpc_ssh_record_failure "$CHPC_HOST" 2>/dev/null; done
_check "record_failure: trips OPEN"  1 "$(_openf)"
_check "record_failure: count==10"   10 "$(_count)"
# guard now REFUSES within the cooldown, spawning no ssh
CHPC_SSH_NOW=2100 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1; _check "guard: OPEN → 3" 3 "$?"
# a success record closes the breaker
chpc_ssh_record_success "$CHPC_HOST"
_check "record_success: closes"      0 "$(_openf)"
_check "record_success: zeroes count" 0 "$(_count)"
# non-CHPC record helpers no-op (return 0, never touch CHPC state)
chpc_ssh_record_failure "user@example.com"; _check "record_failure: non-CHPC → 0" 0 "$?"
chpc_ssh_record_success "user@example.com"; _check "record_success: non-CHPC → 0" 0 "$?"

# ── 8. Degraded guard: a git push is refused too, unless healthcheck ──────────
_reset
: > "$CHPC_DEGRADED_SENTINEL"
CHPC_SSH_NOW=3000 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1; _check "guard: degraded → 3" 3 "$?"
CHPC_SSH_HEALTHCHECK=1 CHPC_SSH_NOW=3000 chpc_ssh_guard "$CHPC_HOST"; _check "guard: degraded+healthcheck → 0" 0 "$?"

# ── 9. Healthcheck IGNORES degraded, but an OPEN breaker STILL refuses ─────────
# This is the exact contract stage_slurm_src relies on: the degraded-window
# stage is permitted (healthcheck), yet if CHPC is genuinely unreachable (the
# breaker is OPEN) the guard must refuse — so the stage aborts instead of
# hammering dead login nodes.
_reset
: > "$CHPC_DEGRADED_SENTINEL"
for i in $(seq 1 10); do CHPC_SSH_NOW=4000 chpc_ssh_record_failure "$CHPC_HOST" 2>/dev/null; done
CHPC_SSH_HEALTHCHECK=1 CHPC_SSH_NOW=4100 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1
_check "guard: healthcheck+degraded+OPEN → 3" 3 "$?"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
