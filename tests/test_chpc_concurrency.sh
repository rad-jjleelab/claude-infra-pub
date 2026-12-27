#!/usr/bin/env bash
# Concurrency tests for the CHPC ssh circuit breaker's shared-state critical
# sections (hpc-toolkit/bin/ssh_breaker.sh — finding 1).
#
# WHY: both the rolling-window RATE limiter (prune→count→append) and the
# FAILURE-streak counter (read→increment→write) are read-modify-writes of a
# shared state file. Without a lock, N concurrent processes each read the same
# value and one another's updates are LOST — the recorded count undershoots the
# number of attempts, defeating the cap / delaying the trip. A portable
# mkdir-based lock (macOS has no flock) must make each critical section atomic
# so the recorded count == the number of attempts.
#
# Determinism WITHOUT the network: source the lib, isolate state under a temp
# dir, and pin the clock via CHPC_SSH_NOW so every racer lands in the SAME
# rolling window. Concurrency is real: background subshells + wait. No real ssh.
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
unset HPC_TARGET CHPC_DEGRADED CHPC_SSH_HEALTHCHECK || true
CHPC_HOST="alice@hpc-login.hpc.example.org"
N=25                                   # concurrent racers

# Count valid (numeric) timestamp lines in the rate file.
_rate_lines() {
  local f="$CHPC_SSH_RATE_STATE" c=0 line
  [ -f "$f" ] || { echo 0; return; }
  while IFS= read -r line; do
    case "$line" in ''|*[!0-9]*) continue ;; esac
    c=$(( c + 1 ))
  done < "$f"
  echo "$c"
}

# ── 1. Failure-counter integrity: N concurrent record_failures → count == N ───
# MAX high so the breaker never trips mid-run (which would not change that every
# increment must still be recorded). A lost update would make count < N.
chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1
export CHPC_SSH_MAX_FAILURES=100000
export CHPC_SSH_RATE_LIMIT=0            # do not let the rate cap interfere here
for _i in $(seq 1 "$N"); do
  ( CHPC_SSH_NOW=1000 chpc_ssh_record_failure "$CHPC_HOST" >/dev/null 2>&1 ) &
done
wait
_check "concurrent failures: count == N (no lost updates)" "$N" "$(_chpc_ssh_state_get count)"

# ── 2. Rate-record integrity: N concurrent allowed attempts → exactly N stamps ─
# LIMIT high so all N are allowed; each must append exactly once. A lost update
# would leave fewer than N timestamps in the file.
chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1
export CHPC_SSH_RATE_LIMIT=100000
for _i in $(seq 1 "$N"); do
  ( CHPC_SSH_NOW=2000 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1 ) &
done
wait
_check "concurrent guards: rate file has exactly N stamps" "$N" "$(_rate_lines)"

# ── 3. Cap enforcement under contention: LIMIT allowed, the rest REFUSED (rc4) ─
# With a real lock exactly LIMIT racers get rc0; without it, more slip through.
chpc_ssh_reset >/dev/null 2>&1; chpc_ssh_rate_reset >/dev/null 2>&1
export CHPC_SSH_RATE_LIMIT=5
ALLOWED_DIR="$TMP/allowed"; mkdir -p "$ALLOWED_DIR"
for i in $(seq 1 "$N"); do
  (
    if CHPC_SSH_NOW=3000 chpc_ssh_guard "$CHPC_HOST" >/dev/null 2>&1; then
      : > "$ALLOWED_DIR/$i"           # record this racer was allowed
    fi
  ) &
done
wait
allowed_count="$(find "$ALLOWED_DIR" -type f | wc -l | tr -d ' ')"
_check "concurrent cap: exactly LIMIT allowed"        5 "$allowed_count"
_check "concurrent cap: exactly LIMIT stamps recorded" 5 "$(_rate_lines)"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
