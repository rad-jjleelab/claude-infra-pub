#!/usr/bin/env bash
# Tests for config.sh (findings 9 + 6a) and verify_code_version.sh (finding 11).
#
#   * finding 9  — config.sh must source ssh_breaker.sh CONDITIONALLY, so a
#     minimal fixture without it does not abort the sourcing script under set -e.
#   * finding 6a — require_ssh must print an ACCURATE message for a synthetic
#     refusal (breaker OPEN rc3 / rate rc4 — no ssh spawned), NOT the misleading
#     "Cannot reach … ssh-add" reserved for a genuine unreachable result.
#   * finding 11 — verify_code_version.sh's C-extension import probe must run
#     inside the ACTIVATED conda env (activate.d sets LD_LIBRARY_PATH that
#     compiled extensions need), not via a direct interpreter path.
#
# No real ssh: the require_ssh case forces the breaker OPEN so chpc_ssh refuses
# before spawning ssh; HPC_TARGET=chpc pins config.sh so it never SSH-probes.
set -uo pipefail
# Site values come from a fixture with example values: the toolkit has no site defaults.
export CLAUDE_INFRA_SITE_CONF="$(cd "$(dirname "$0")" && pwd)/fixtures/site.conf"
# shellcheck source=fixtures/site.conf
set -a; . "$CLAUDE_INFRA_SITE_CONF"; set +a   # exported: tests run toolkit code in clean child shells

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${ROOT}/hpc-toolkit/bin/config.sh"
VERIFY="${ROOT}/hpc-toolkit/bin/verify_code_version.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }

[ -f "$CONFIG" ] || { echo "  FAIL config.sh not found at $CONFIG"; exit 1; }
[ -f "$VERIFY" ] || { echo "  FAIL verify_code_version.sh not found at $VERIFY"; exit 1; }

# ── 1. config.sh sources cleanly WITHOUT ssh_breaker.sh under set -e (finding 9)
# Fixture dir holds ONLY a copy of config.sh (no ssh_breaker.sh alongside).
mkdir -p "$TMP/fix"
cp "$CONFIG" "$TMP/fix/config.sh"
( set -e; export HPC_TARGET=chpc; source "$TMP/fix/config.sh" >/dev/null 2>&1 ); rc=$?
_check "config: sources w/o breaker (no abort under set -e)" 0 "$rc"

# ── 2. require_ssh prints an ACCURATE breaker message, not ssh-add (finding 6a)
mkdir -p "$TMP/st"
export CHPC_SSH_BREAKER_STATE="$TMP/st/chpc_ssh_breaker"
export CHPC_SSH_RATE_STATE="$TMP/st/chpc_ssh_rate"
export CHPC_DEGRADED_SENTINEL="$TMP/st/degraded"
printf 'count=10\nfirst_fail=1000\nopen=1\ntrip_at=1000\n' > "$CHPC_SSH_BREAKER_STATE"
(
  export HPC_TARGET=chpc CHPC_SSH_NOW=1100
  # shellcheck source=/dev/null
  source "$CONFIG"
  require_ssh
) >/dev/null 2>"$TMP/req_err"; rc=$?
_check "require_ssh: exits 1 on refusal"          1 "$rc"
_check "require_ssh: says breaker OPEN/DEGRADED"   0 "$(grep -qi 'breaker OPEN\|DEGRADED' "$TMP/req_err" && echo 0 || echo 1)"
_check "require_ssh: does NOT misdirect to ssh-add" 1 "$(grep -qi 'ssh-add' "$TMP/req_err" && echo 0 || echo 1)"

# ── 3. verify_code_version.sh import probe runs inside `conda activate` (find 11)
grep -q 'conda activate' "$VERIFY"
_check "verify: probe uses conda activate"        0 "$?"
grep -q 'conda activate ${CONDA_ENV} && python -c' "$VERIFY"
_check "verify: activated env wraps the import"   0 "$?"
# The direct-interpreter form must be gone from the import probe.
grep -q '${HPC_PYTHON} -c' "$VERIFY"
_check "verify: no direct-interpreter import"     1 "$?"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
