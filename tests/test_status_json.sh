#!/usr/bin/env bash
# Tests for hpc-toolkit/bin/status.sh's "ALWAYS emit exactly one JSON object"
# contract (finding 4).
#
# WHY: status.sh is the hottest CHPC path (every poll). Two failure modes broke
# the contract:
#   (a) an EMPTY batched probe (breaker OPEN rc3 / rate rc4 / ssh timeout) hit a
#       `grep` under `set -euo pipefail` and ABORTED with no JSON at all — a
#       poll loop then saw an empty read and could hang / misbehave.
#   (b) a TRUNCATED batched response (missing the @@STATUS_SPLIT@@ delimiters)
#       parsed into a bogus state (e.g. state="0"), which wait_and_fetch never
#       recognises as terminal → it polls forever.
# The fix: emit a valid UNKNOWN JSON (the shape wait_and_fetch's UNKNOWN branch
# expects, which DOES give up after UNKNOWN_LIMIT) in both cases.
#
# Determinism WITHOUT the network:
#   * HPC_TARGET=chpc pins config.sh so it never SSH-probes to detect a cluster.
#   * The empty-probe case forces the breaker OPEN on disk so the real chpc_ssh
#     REFUSES without spawning ssh.
#   * The truncated / well-formed cases export an override of status.sh's
#     injectable `_status_batched_probe` (survives the child's re-source of
#     ssh_breaker.sh, which does not define that name). No real ssh is ever run.
set -uo pipefail
# Site values come from a fixture with example values: the toolkit has no site defaults.
export CLAUDE_INFRA_SITE_CONF="$(cd "$(dirname "$0")" && pwd)/fixtures/site.conf"
# shellcheck source=fixtures/site.conf
set -a; . "$CLAUDE_INFRA_SITE_CONF"; set +a   # exported: tests run toolkit code in clean child shells

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATUS="${ROOT}/hpc-toolkit/bin/status.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }

[ -f "$STATUS" ] || { echo "  FAIL status.sh not found at $STATUS"; exit 1; }

# Never touch a real cluster or the real breaker state.
export HPC_TARGET=chpc
export CHPC_SSH_BREAKER_STATE="$TMP/state/chpc_ssh_breaker"
export CHPC_SSH_RATE_STATE="$TMP/state/chpc_ssh_rate"
export CHPC_SSH_RATE_LIMIT=0
export CHPC_DEGRADED_SENTINEL="$TMP/chpc_degraded"

# Extract the "state" field and assert the whole thing is parseable JSON.
_state() { printf '%s' "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state",""))' 2>/dev/null; }
_is_json() { printf '%s' "$1" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null && echo yes || echo no; }

# ── 1. Empty batched probe (breaker OPEN → chpc_ssh refuses, no ssh) → UNKNOWN ─
mkdir -p "$TMP/state"
printf 'count=10\nfirst_fail=1000\nopen=1\ntrip_at=1000\n' > "$CHPC_SSH_BREAKER_STATE"
out="$(CHPC_SSH_NOW=1100 bash "$STATUS" 12345 2>/dev/null)"; rc=$?
_check "empty probe: exit 0"        0         "$rc"
_check "empty probe: valid JSON"    yes       "$(_is_json "$out")"
_check "empty probe: state UNKNOWN" UNKNOWN   "$(_state "$out")"
rm -f "$CHPC_SSH_BREAKER_STATE"

# ── 2. Truncated response (no delimiters, arbitrary text) → UNKNOWN ───────────
_status_batched_probe() { printf 'RUNNING'; }        # missing @@STATUS_SPLIT@@
export -f _status_batched_probe
out="$(bash "$STATUS" 12345 2>/dev/null)"; rc=$?
_check "truncated: exit 0"          0         "$rc"
_check "truncated: valid JSON"      yes       "$(_is_json "$out")"
_check "truncated: state UNKNOWN"   UNKNOWN   "$(_state "$out")"

# ── 3. Truncated to a bare array-count "0" → UNKNOWN (NOT the bogus state="0") ─
_status_batched_probe() { printf '0'; }
export -f _status_batched_probe
out="$(bash "$STATUS" 12345 2>/dev/null)"; rc=$?
_check "trunc-zero: valid JSON"     yes       "$(_is_json "$out")"
_check "trunc-zero: NOT state 0"    UNKNOWN   "$(_state "$out")"

# ── 4. Well-formed response still parses correctly (no false UNKNOWN) ─────────
_status_batched_probe() { printf '0\n@@STATUS_SPLIT@@\nRUNNING|None|00:01:23\n@@STATUS_SPLIT@@\n'; }
export -f _status_batched_probe
out="$(bash "$STATUS" 12345 2>/dev/null)"; rc=$?
_check "wellformed: exit 0"         0         "$rc"
_check "wellformed: valid JSON"     yes       "$(_is_json "$out")"
_check "wellformed: state RUNNING"  RUNNING   "$(_state "$out")"
unset -f _status_batched_probe

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
