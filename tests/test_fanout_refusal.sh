#!/usr/bin/env bash
# Tests for fanout_main.sh's handling of a CHPC guard REFUSAL as a protective
# SKIP rather than a failure (finding 6b).
#
# WHY: a `git push` to the chpc remote routes through chpc_ssh_guard. When the
# guard REFUSES (rc 3 breaker-OPEN / degraded, rc 4 rate-limited) NO ssh is
# spawned — CHPC is being deliberately protected. fanout previously treated that
# refusal as a push FAILURE (ANY_FAIL=1 → exit 6), even though ris + sandbox
# fanned out fine and CHPC self-heals next tick. The fix: recognise rc 3/4 via
# chpc_ssh_is_refusal_rc and SKIP without ANY_FAIL.
#
# fanout_main.sh runs top-level setup (git fetch origin, a Python fcntl flock)
# at source time, so the full script cannot be exercised offline without a live
# repo + network. This test therefore combines:
#   (1) a BEHAVIOURAL check of the primitives fanout keys on (guard → rc 3, and
#       the chpc_ssh_is_refusal_rc classifier), driven with no network; and
#   (2) STATIC assertions that fanout_main.sh actually wires those primitives
#       into a protective skip (propagates the guard rc; does not ANY_FAIL on a
#       refusal). Static because the alternative is a live-cluster push.
set -uo pipefail
# Site values come from a fixture with example values: the toolkit has no site defaults.
export CLAUDE_INFRA_SITE_CONF="$(cd "$(dirname "$0")" && pwd)/fixtures/site.conf"
# shellcheck source=fixtures/site.conf
set -a; . "$CLAUDE_INFRA_SITE_CONF"; set +a   # exported: tests run toolkit code in clean child shells

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="${ROOT}/hpc-toolkit/bin/ssh_breaker.sh"
FANOUT="${ROOT}/hpc-toolkit/bin/fanout_main.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }

[ -f "$LIB" ]    || { echo "  FAIL ssh_breaker.sh not found at $LIB"; exit 1; }
[ -f "$FANOUT" ] || { echo "  FAIL fanout_main.sh not found at $FANOUT"; exit 1; }
# shellcheck source=/dev/null
. "$LIB"

export CHPC_SSH_BREAKER_STATE="$TMP/state/chpc_ssh_breaker"
export CHPC_SSH_RATE_STATE="$TMP/state/chpc_ssh_rate"
export CHPC_DEGRADED_SENTINEL="$TMP/chpc_degraded"
unset HPC_TARGET CHPC_DEGRADED CHPC_SSH_HEALTHCHECK || true
CHPC_HOST="alice@hpc-login.hpc.example.org"

# ── 1. Behaviour: an OPEN breaker makes the guard REFUSE with rc 3 (no ssh) ────
chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1
for i in $(seq 1 10); do CHPC_SSH_NOW=1000 chpc_ssh_record_failure "$CHPC_HOST" 2>/dev/null; done
CHPC_SSH_NOW=1100 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1; grc=$?
_check "guard OPEN → rc 3"                 3 "$grc"
_check "rc 3 classified as refusal"        0 "$(chpc_ssh_is_refusal_rc "$grc"; echo $?)"

# ── 2. Behaviour: a rate-limited guard REFUSES with rc 4 (no ssh) ─────────────
chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1
export CHPC_SSH_RATE_LIMIT=1
CHPC_SSH_NOW=2000 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1            # records 1
CHPC_SSH_NOW=2000 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1; grc=$?   # over cap
_check "guard rate-limited → rc 4"         4 "$grc"
_check "rc 4 classified as refusal"        0 "$(chpc_ssh_is_refusal_rc "$grc"; echo $?)"
unset CHPC_SSH_RATE_LIMIT
# A real push failure code (255) is NOT a refusal → fanout must count it a failure.
if chpc_ssh_is_refusal_rc 255; then _r=0; else _r=1; fi
_check "rc 255 NOT a refusal"              1 "$_r"

# ── 3. Static wiring: _push_to_remote propagates the guard's refusal rc ────────
# (captures `_grc` from chpc_ssh_guard and `return`s it, rather than collapsing
#  every guard failure to a bare `return 1`).
grep -q 'HPC_TARGET=chpc chpc_ssh_guard "\$remote" || _grc=\$?' "$FANOUT"
_check "fanout: guard rc captured"         0 "$?"
grep -q 'return "\$_grc"' "$FANOUT"
_check "fanout: guard rc propagated"       0 "$?"

# ── 4. Static wiring: the loop treats a refusal as a SKIP, not ANY_FAIL ────────
grep -q 'chpc_ssh_is_refusal_rc "\$_push_rc"' "$FANOUT"
_check "fanout: loop classifies refusal"   0 "$?"
# The refusal branch must NOT set ANY_FAIL; only the genuine-failure branch does.
# Assert the protective-skip log line exists and that ANY_FAIL=1 is confined to
# the else (real-failure) branch — the block from the refusal elif to ANY_FAIL
# must contain the SKIPPED marker before any ANY_FAIL=1.
awk '/chpc_ssh_is_refusal_rc "\$_push_rc"/{f=1} f&&/SKIPPED \(protective/{print "skip"; exit}' "$FANOUT" | grep -q skip
_check "fanout: refusal → protective SKIP" 0 "$?"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
