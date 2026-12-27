#!/usr/bin/env bash
# Tests for hpc-toolkit/bin/stage_slurm_src.sh — deliver a git SHA's source tree
# to a pinned /scratch snapshot via a SINGLE rsync, admin-safe under degraded
# mode (the one "absolutely necessary" CHPC op during the ceph window).
#
# Determinism WITHOUT the network: source ssh_breaker.sh (so the breaker helpers
# exist and can be steered via temp state paths + the injectable clock), source
# stage_slurm_src.sh (so _stage_main + the injectable _stage_rsync load without
# running main), then OVERRIDE:
#   * _stage_rsync        — copies locally into a fake "remote" dir + touches a
#                           sentinel proving the (single) transfer ran.
#   * _chpc_ssh_transport — the breaker's injectable ssh; runs the remote command
#                           against the fake remote (absolute /scratch,/storage
#                           paths rewritten under $REMOTE_ROOT) + touches a
#                           sentinel proving an ssh was attempted.
# A real temp git repo supplies the SHA. No test spawns a real ssh/rsync.
#
# Rate limiting is exercised in tests/test_chpc_rate_limit.sh; here we set
# CHPC_SSH_RATE_LIMIT=0 so a stage's handful of attempts is never throttled.
set -uo pipefail
# Site values come from a fixture with example values: the toolkit has no site defaults.
export CLAUDE_INFRA_SITE_CONF="$(cd "$(dirname "$0")" && pwd)/fixtures/site.conf"
# shellcheck source=fixtures/site.conf
set -a; . "$CLAUDE_INFRA_SITE_CONF"; set +a   # exported: tests run toolkit code in clean child shells

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BREAKER="${ROOT}/hpc-toolkit/bin/ssh_breaker.sh"
STAGE="${ROOT}/hpc-toolkit/bin/stage_slurm_src.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_yn() { if [ -e "$1" ]; then echo yes; else echo no; fi; }

[ -f "$BREAKER" ] || { echo "  FAIL ssh_breaker.sh not found at $BREAKER"; exit 1; }
[ -f "$STAGE" ]   || { echo "  FAIL stage_slurm_src.sh not found at $STAGE"; exit 1; }
# shellcheck source=/dev/null
. "$BREAKER"
# shellcheck source=/dev/null
. "$STAGE"

# ── Isolation: temp state paths; no real HOME/XDG/HPC ever touched ────────────
export CHPC_SSH_BREAKER_STATE="$TMP/state/chpc_ssh_breaker"
export CHPC_DEGRADED_SENTINEL="$TMP/chpc_degraded"
export CHPC_SSH_RATE_STATE="$TMP/state/chpc_ssh_rate"
export CHPC_SSH_RATE_LIMIT=0        # stage tests do not exercise the rate limiter
unset HPC_TARGET CHPC_DEGRADED CHPC_SSH_HEALTHCHECK CHPC_SSH_NOW || true
CHPC_HOST="alice@hpc-login.hpc.example.org"

REMOTE_ROOT="$TMP/remote"           # fake HPC filesystem root
RSYNC_SENTINEL="$TMP/rsync_ran"
SSH_SENTINEL="$TMP/ssh_ran"

# Mock rsync: last two positional args are <src/> and <user@host:/abs/dest/>.
_stage_rsync() {
  : > "$RSYNC_SENTINEL"
  local src dst target
  src="${@: -2:1}"
  dst="${@: -1}"; dst="${dst#*:}"               # strip user@host:
  target="${REMOTE_ROOT}${dst}"
  rm -rf "$target"; mkdir -p "$target"
  cp -a "${src}." "$target/" 2>/dev/null || cp -R "${src}." "$target/"
  return "${RSYNC_RC:-0}"
}

# Mock ssh transport: run the remote command against the fake remote.
_chpc_ssh_transport() {
  : > "$SSH_SENTINEL"
  local cmd; cmd="${@: -1}"
  cmd="${cmd//\/scratch\//${REMOTE_ROOT}\/scratch\/}"
  cmd="${cmd//\/storage\//${REMOTE_ROOT}\/storage\/}"
  eval "$cmd"
}

# ── Real temp git repo for the SHA ────────────────────────────────────────────
REPO="$TMP/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name  "Test"
git -C "$REPO" config commit.gpgsign false
echo "hello" > "$REPO/README.md"
mkdir -p "$REPO/src"; echo "print('hi')" > "$REPO/src/app.py"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m "initial"
FULL="$(git -C "$REPO" rev-parse HEAD)"
SHA12="$(git -C "$REPO" rev-parse --short=12 HEAD)"
PNAME="$(basename "$REPO")"

CHPC_PROJECTS="/scratch/alice/PycharmProjects"
RIS_PROJECTS="/storage/alice/Active/PycharmProjects"
DEST_CHPC="${CHPC_PROJECTS}/_pinned_snapshots/${PNAME}/${SHA12}"
DEST_RIS="${RIS_PROJECTS}/_pinned_snapshots/${PNAME}/${SHA12}"
LDEST_CHPC="${REMOTE_ROOT}${DEST_CHPC}"
LDEST_RIS="${REMOTE_ROOT}${DEST_RIS}"

_prep() {   # fresh breaker/rate/remote/sentinels
  chpc_ssh_reset >/dev/null 2>&1
  chpc_ssh_rate_reset >/dev/null 2>&1
  rm -rf "$REMOTE_ROOT"; rm -f "$RSYNC_SENTINEL" "$SSH_SENTINEL" "$CHPC_DEGRADED_SENTINEL"
}

# ── 1. Fresh stage → single rsync, DEST/.complete + provenance, stdout==DEST ──
_prep
out="$( ( cd "$REPO" && _stage_main --cluster chpc "$FULL" ) 2>"$TMP/e1" )"; rc=$?
_check "fresh: exit 0"              0            "$rc"
_check "fresh: rsync invoked"       yes          "$(_yn "$RSYNC_SENTINEL")"
_check "fresh: stdout == DEST"      "$DEST_CHPC" "$out"
_check "fresh: .complete sealed"    yes          "$(_yn "$LDEST_CHPC/.complete")"
_check "fresh: .git_sha == FULL"    "$FULL"      "$(cat "$LDEST_CHPC/.git_sha" 2>/dev/null)"
_check "fresh: tree delivered"      yes          "$(_yn "$LDEST_CHPC/src/app.py")"

# ── 2. Cache HIT (pre-existing .complete) → no rsync; --force → rsync ─────────
mkdir -p "$LDEST_CHPC"; printf '%s\n' "$FULL" > "$LDEST_CHPC/.git_sha"; : > "$LDEST_CHPC/.complete"
rm -f "$RSYNC_SENTINEL" "$SSH_SENTINEL"
out="$( ( cd "$REPO" && _stage_main --cluster chpc "$FULL" ) 2>"$TMP/e2" )"; rc=$?
_check "cachehit: exit 0"           0            "$rc"
_check "cachehit: stdout == DEST"   "$DEST_CHPC" "$out"
_check "cachehit: rsync NOT run"    no           "$(_yn "$RSYNC_SENTINEL")"
rm -f "$RSYNC_SENTINEL"
out="$( ( cd "$REPO" && _stage_main --cluster chpc --force "$FULL" ) 2>"$TMP/e2b" )"; rc=$?
_check "force: exit 0"              0            "$rc"
_check "force: rsync IS run"        yes          "$(_yn "$RSYNC_SENTINEL")"

# ── 3. Degraded mode → still proceeds (healthcheck-permitted); NOT refused ────
_prep
: > "$CHPC_DEGRADED_SENTINEL"
out="$( ( cd "$REPO" && _stage_main --cluster chpc "$FULL" ) 2>"$TMP/e3" )"; rc=$?
_check "degraded: exit 0 (permitted)" 0          "$rc"
_check "degraded: rsync invoked"    yes          "$(_yn "$RSYNC_SENTINEL")"
_check "degraded: stdout == DEST"   "$DEST_CHPC" "$out"

# ── 4. Breaker OPEN → guard refuses; no rsync; non-zero exit ──────────────────
_prep
for i in $(seq 1 10); do CHPC_SSH_NOW=5000 chpc_ssh_record_failure "$CHPC_HOST" 2>/dev/null; done
out="$( ( cd "$REPO" && CHPC_SSH_NOW=5100 _stage_main --cluster chpc "$FULL" ) 2>"$TMP/e4" )"; rc=$?
_check "open: non-zero exit"        nonzero      "$([ "$rc" -ne 0 ] && echo nonzero || echo zero)"
_check "open: rsync NOT run"        no           "$(_yn "$RSYNC_SENTINEL")"
_check "open: SSH NOT spawned"      no           "$(_yn "$SSH_SENTINEL")"

# ── 5. Unknown/absent SHA → git-fetch hint, non-zero, no remote op ────────────
_prep
out="$( ( cd "$REPO" && _stage_main --cluster chpc 0000000000000000deadbeef ) 2>"$TMP/e5" )"; rc=$?
_check "unknown: non-zero exit"     nonzero      "$([ "$rc" -ne 0 ] && echo nonzero || echo zero)"
_check "unknown: git-fetch hint"    yes          "$(grep -q 'git fetch origin' "$TMP/e5" && echo yes || echo no)"
_check "unknown: rsync NOT run"     no           "$(_yn "$RSYNC_SENTINEL")"
_check "unknown: SSH NOT spawned"   no           "$(_yn "$SSH_SENTINEL")"

# ── 6. --dry-run → prints plan; no rsync, no ssh ──────────────────────────────
_prep
out="$( ( cd "$REPO" && _stage_main --cluster chpc --dry-run "$FULL" ) 2>"$TMP/e6" )"; rc=$?
_check "dryrun: exit 0"             0            "$rc"
_check "dryrun: rsync NOT run"      no           "$(_yn "$RSYNC_SENTINEL")"
_check "dryrun: SSH NOT spawned"    no           "$(_yn "$SSH_SENTINEL")"
_check "dryrun: plan has DEST"      yes          "$(printf '%s' "$out" | grep -q "$DEST_CHPC" && echo yes || echo no)"
_check "dryrun: plan has SHA12"     yes          "$(printf '%s' "$out" | grep -q "$SHA12" && echo yes || echo no)"

# ── 7. Non-CHPC (--cluster ris) → breaker + degraded BYPASSED; proceeds ───────
_prep
: > "$CHPC_DEGRADED_SENTINEL"       # degraded + a tripped CHPC breaker must not matter for ris
for i in $(seq 1 10); do CHPC_SSH_NOW=5000 chpc_ssh_record_failure "$CHPC_HOST" 2>/dev/null; done
out="$( ( cd "$REPO" && CHPC_SSH_NOW=5100 _stage_main --cluster ris "$FULL" ) 2>"$TMP/e7" )"; rc=$?
_check "ris: exit 0 (bypassed)"     0            "$rc"
_check "ris: rsync invoked"         yes          "$(_yn "$RSYNC_SENTINEL")"
_check "ris: stdout == DEST(ris)"   "$DEST_RIS"  "$out"
_check "ris: .complete sealed"      yes          "$(_yn "$LDEST_RIS/.complete")"

# ── 8. Finalize REFUSED (rate limit) after a successful rsync (finding 6c) ────
# The rate limiter counts the guard + cache-probe attempts; with LIMIT=2 the
# finalize ssh is the 3rd CHPC attempt in the window → refused (rc 4). The rsync
# already delivered, so the stage must report "NOT finalized" + the orphan path
# (distinct from a genuine finalize error), NOT seal .complete, and exit 4.
_prep
out="$( ( cd "$REPO" && CHPC_SSH_RATE_LIMIT=2 CHPC_SSH_NOW=6000 _stage_main --cluster chpc "$FULL" ) 2>"$TMP/e8" )"; rc=$?
_check "finalize-refused: exit 4"        4    "$rc"
_check "finalize-refused: rsync DID run" yes  "$(_yn "$RSYNC_SENTINEL")"
_check "finalize-refused: NOT sealed"    no   "$(_yn "$LDEST_CHPC/.complete")"
_check "finalize-refused: says NOT finalized" yes "$(grep -q 'NOT finalized' "$TMP/e8" && echo yes || echo no)"
_check "finalize-refused: reports BUILD path" yes "$(grep -q "${DEST_CHPC}.building" "$TMP/e8" && echo yes || echo no)"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
