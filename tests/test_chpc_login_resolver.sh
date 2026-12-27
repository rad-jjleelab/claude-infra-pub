#!/usr/bin/env bash
# Tests for CHPC login-node resolution in hpc-toolkit/bin/: lib_chpc_login.sh
# (resolve_chpc_login_host), lib_remote_url.sh (resolve_remote_push_url,
# with_resolved_remote), config.sh's chpc branch, and hpc-toolkit-sync.sh --only.
#
# WHY: `hpc-login.hpc.example.org` round-robins login01 and login02, and CHPC often
# fails to mount /scratch on one of them. On 2026-10-26 two vat2026 hpc-ci pushes
# landed on login02 while its /scratch lacked the bare repo ("does not appear to be
# a git repository"). Operator: "CHPC frequently has problems mounting /scratch.
# Can we safely migrate the adaptive behavior to somewhere recognized by all
# projects touched by Claude?" An ssh-only probe cannot see that failure, so the
# probe also requires CHPC_SCRATCH_PROBE_PATH to exist on the node.
#
# Determinism WITHOUT the network: probes are stubbed through the injectable
# CHPC_LOGIN_PROBE_CMD seam, or a fake `ssh` placed first on PATH that answers by
# node. No test spawns real ssh.
set -uo pipefail
# Site values come from a fixture with example values: the toolkit has no site defaults.
export CLAUDE_INFRA_SITE_CONF="$(cd "$(dirname "$0")" && pwd)/fixtures/site.conf"
# shellcheck source=fixtures/site.conf
set -a; . "$CLAUDE_INFRA_SITE_CONF"; set +a   # exported: tests run toolkit code in clean child shells

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${ROOT}/hpc-toolkit/bin"
LIB="${BIN}/lib_chpc_login.sh"
URL_LIB="${BIN}/lib_remote_url.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want '$2', got '$3')"; fail=1; fi; }

N01="hpc-login1.hpc.example.org"
N02="hpc-login2.hpc.example.org"
ALL_UP="true # {node}"
O1_DOWN='if [ "{node}" = "hpc-login1.hpc.example.org" ]; then exit 1; fi'

for f in "$LIB" "$URL_LIB"; do
  [ -f "$f" ] || { echo "  FAIL missing $f"; exit 1; }
done

_resolve() {  # _resolve <env assignments...> — run the resolver in a clean bash
  env -u CHPC_LOGIN_HOST CHPC_LOGIN_QUIET=1 "$@" bash -c ". '$LIB' && resolve_chpc_login_host" 2>"$TMP/err"
}

# ── 1. Selection order and failover (stubbed probe) ───────────────────────────
_check "override wins verbatim" "hpc-login-99.hpc.example.org" \
  "$(CHPC_LOGIN_HOST=hpc-login-99.hpc.example.org CHPC_LOGIN_PROBE_CMD='exit 1' bash -c ". '$LIB' && resolve_chpc_login_host" 2>/dev/null)"
_check "default prefers hpc-login1" "$N01" "$(_resolve CHPC_LOGIN_PROBE_CMD="$ALL_UP")"
_check "fails over to hpc-login2" "$N02" "$(_resolve CHPC_LOGIN_PROBE_CMD="$O1_DOWN")"
_check "all down: falls back to hpc-login1" "$N01" "$(_resolve CHPC_LOGIN_PROBE_CMD='exit 1 # {node}')"
grep -q WARNING "$TMP/err"; _check "all down: warns" 0 "$?"

# ── 2. The real probe also requires /scratch (fake ssh on PATH) ───────────────
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/ssh" <<'EOF'
#!/usr/bin/env bash
# Fake ssh: FAKE_SSH_DOWN / FAKE_NO_SCRATCH name nodes that are unreachable / lack /scratch.
host=""; for a in "$@"; do case "$a" in *@*) host="${a#*@}" ;; esac; done
cmd="${!#}"
case " ${FAKE_SSH_DOWN:-} " in *" $host "*) exit 255 ;; esac
case "$cmd" in
  *"test -d"*) case " ${FAKE_NO_SCRATCH:-} " in *" $host "*) exit 1 ;; esac ;;
esac
exit 0
EOF
chmod +x "$TMP/fakebin/ssh"
_real() { env PATH="$TMP/fakebin:$PATH" CHPC_LOGIN_PROBE_CMD= "$@" bash -c "unset CHPC_LOGIN_HOST; CHPC_LOGIN_QUIET=1; . '$LIB' && resolve_chpc_login_host" 2>/dev/null; }
SP="CHPC_SCRATCH_PROBE_PATH=/scratch/alice/PycharmProjects"
_check "real probe: both healthy → 01" "$N01" "$(_real "$SP")"
_check "real probe: 01 /scratch unmounted → 02" "$N02" "$(_real "$SP" FAKE_NO_SCRATCH="$N01")"
_check "real probe: 01 ssh down → 02" "$N02" "$(_real "$SP" FAKE_SSH_DOWN="$N01")"
_check "real probe: no path configured → /scratch not checked" "$N01" \
  "$(_real CHPC_SCRATCH_PROBE_PATH= FAKE_NO_SCRATCH="$N01")"

# ── 3. Remote URL rewriting ───────────────────────────────────────────────────
_url() {  # _url <resolver output> <remote> <url>
  bash -c "resolve_chpc_login_host() { printf '%s' '$1'; }; . '$URL_LIB'; resolve_remote_push_url '$2' '$3'"
}
U="alice@hpc-login.hpc.example.org:/scratch/alice/PycharmProjects/p.git"
_check "chpc scp URL → resolved node" "alice@${N02}:/scratch/alice/PycharmProjects/p.git" "$(_url "$N02" chpc "$U")"
_check "empty resolver → URL unchanged" "$U" "$(_url "" chpc "$U")"
_check "https URL unchanged" "https://github.com/x/y.git" "$(_url "$N02" chpc https://github.com/x/y.git)"
_check "remote without resolver unchanged" "alice@cl2-login-001:/p.git" "$(_url "$N02" ris alice@cl2-login-001:/p.git)"

# with_resolved_remote rewrites every git leg (ls-remote and push) via insteadOf,
# without editing .git/config.
git init -q "$TMP/repo"
git -C "$TMP/repo" remote add chpc "$U"
got="$(cd "$TMP/repo" && bash -c "resolve_chpc_login_host() { printf '%s' '$N02'; }; . '$URL_LIB'; with_resolved_remote chpc git ls-remote --get-url chpc")"
_check "with_resolved_remote: git sees the resolved URL" "alice@${N02}:/scratch/alice/PycharmProjects/p.git" "$got"
_check "with_resolved_remote: .git/config untouched" "$U" "$(git -C "$TMP/repo" remote get-url chpc)"
got="$(cd "$TMP/repo" && bash -c "resolve_chpc_login_host() { :; }; . '$URL_LIB'; with_resolved_remote chpc git ls-remote --get-url chpc")"
_check "with_resolved_remote: no resolution → configured URL" "$U" "$got"

# ── 4. config.sh routes CHPC through the resolver ─────────────────────────────
_cfg() { env -u CHPC_LOGIN_HOST HPC_TARGET=chpc CHPC_LOGIN_QUIET=1 "$@" bash -c ". '$BIN/config.sh' >/dev/null 2>&1; echo \"\$REMOTE_HOST|\${CHPC_SCRATCH_PROBE_PATH:-}\""; }
_check "config.sh: REMOTE_HOST = hpc-login1, /scratch probed" "${N01}|/scratch/alice/PycharmProjects" \
  "$(_cfg CHPC_LOGIN_PROBE_CMD="$ALL_UP")"
_check "config.sh: fails over to hpc-login2" "${N02}|/scratch/alice/PycharmProjects" \
  "$(_cfg CHPC_LOGIN_PROBE_CMD="$O1_DOWN")"
# Site hosts live only in the site file (2026-12-20): no toolkit script or sbatch template names
# an institutional host outside comments.
offenders="$(grep -nE '[A-Za-z0-9-]+\.[A-Za-z0-9.-]*\.edu\b' "$BIN"/*.sh "$BIN"/*.template 2>/dev/null | grep -vE ':[0-9]+:\s*#' || true)"
_check "no toolkit script names a .edu host outside comments" "" "$offenders"

# ── 5. hpc-toolkit-sync.sh --only copies just the named files ─────────────────
mkdir -p "$TMP/proj/hpc"
printf 'project-owned\n' > "$TMP/proj/hpc/push.sh"
bash "$ROOT/hpc-toolkit/hpc-toolkit-sync.sh" "$TMP/proj" --only lib_chpc_login.sh,lib_remote_url.sh >/dev/null 2>&1
_check "--only: rc 0" 0 "$?"
cmp -s "$LIB" "$TMP/proj/hpc/lib_chpc_login.sh"; _check "--only: lib_chpc_login.sh copied" 0 "$?"
cmp -s "$URL_LIB" "$TMP/proj/hpc/lib_remote_url.sh"; _check "--only: lib_remote_url.sh copied" 0 "$?"
_check "--only: other hpc files untouched" "project-owned" "$(cat "$TMP/proj/hpc/push.sh")"
_check "--only: no other files added" "3" "$(find "$TMP/proj/hpc" -type f | wc -l | tr -d ' ')"
bash "$ROOT/hpc-toolkit/hpc-toolkit-sync.sh" "$TMP/proj" --only no_such_file.sh >/dev/null 2>&1
_check "--only: unknown file refused" 1 "$?"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
