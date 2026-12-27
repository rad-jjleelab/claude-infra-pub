#!/usr/bin/env bash
# Tests for hpc-toolkit-sync.sh's provenance-marker pre-flight (lib/toolkit_marker.sh).
#
# WHY: idif2026's hand-ported hpc/ carried only a comment saying "never sync"; the sync
# read nothing, and the doctor's hint pointed at it. A full sync would have reverted the
# port's guards (--await-origin, fanout lib_guard) with no error (audit 2026-11-02).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d -t tk-sync-marker.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.test

# Fake toolkit: the real sync script and marker library, controlled bin/ content.
TK="$TMP/toolkit"; mkdir -p "$TK/bin" "$TK/lib" "$TK/hooks" "$TK/templates"
cp "$ROOT/hpc-toolkit/hpc-toolkit-sync.sh" "$TK/"; cp "$ROOT/hpc-toolkit/lib/toolkit_marker.sh" "$TK/lib/"
cp "$ROOT/hpc-toolkit/lib/intrinsic_couplings.conf" "$TK/lib/"   # real file; its names are not in this fake bin/
echo 2026.11.02 > "$TK/VERSION"
for f in a.sh b.sh c.sh new.sh; do echo "toolkit $f" > "$TK/bin/$f"; done
echo "toolkit job" > "$TK/bin/job.sbatch.template"
echo "toolkit hook" > "$TK/hooks/pre-commit"; echo "tpl" > "$TK/templates/PULL_REQUEST_TEMPLATE.md"
SYNC="$TK/hpc-toolkit-sync.sh"
sha() { shasum -a 256 "$1" | awk '{print $1}'; }

# Project with hpc/{a,b,c}.sh + job.sbatch, all locally edited; marker written by $2.
mk() {
    local d="$TMP/$1"; rm -rf "$d"; mkdir -p "$d/hpc" "$d/hooks"; git -C "$d" init -q -b main
    for f in a.sh b.sh c.sh job.sbatch; do echo "local $f" > "$d/hpc/$f"; done
    echo "local hook" > "$d/hooks/pre-commit"
    [ -n "${2:-}" ] && printf '%b' "$2" > "$d/hpc/.hpc_toolkit_version"
    git -C "$d" add -A; git -C "$d" commit -q -m init; echo "$d"
}
run() { bash "$SYNC" "$@" >"$TMP/out" 2>&1; echo $?; }
unchanged() { [ -z "$(git -C "$1" status --porcelain)" ] && echo 1 || echo 0; }

# 1. Legacy marker = toolkit mode: full sync copies and re-stamps (and exits 0).
P=$(mk legacy '2026.06.09\n')
_check "legacy: dry-run exits 0" 0 "$(run "$P" --dry-run)"
_check "legacy: full sync exits 0" 0 "$(run "$P")"
_check "legacy: file overwritten" "toolkit a.sh" "$(cat "$P/hpc/a.sh")"
_check "legacy: template name mapped" "toolkit job" "$(cat "$P/hpc/job.sbatch")"
_check "legacy: re-stamped" 2026.11.02 "$(cat "$P/hpc/.hpc_toolkit_version")"

# 2. Absent marker: full sync refused, nothing touched.
P=$(mk absent)
_check "absent: full sync refused (2)" 2 "$(run "$P")"
_check "absent: nothing copied" 1 "$(unchanged "$P")"
_check "absent: dry-run still reports refusal (2)" 2 "$(run "$P" --dry-run)"
_check "absent: dry-run copied nothing" 1 "$(unchanged "$P")"

# 3. Hand-ported: full sync refused; --override-fork proceeds but never re-stamps.
HP="mode=hand-ported\nport_origin=asst@5c50b58\nreconciled_against=2026.06.09\nfile.a.sh=forked upstream=asst\nfile.b.sh=toolkit@2026.06.09:SHA_B\nfile.new.sh=declined\ncoupled=b.sh,c.sh\nhooks=forked\n"
P=$(mk hp "$HP")
_check "hand-ported: full sync refused (2)" 2 "$(run "$P")"
_check "hand-ported: nothing copied" 1 "$(unchanged "$P")"
_check "hand-ported: --override-fork lifts full-sync and hooks refusals" 0 "$(run "$P" --override-fork --force-hooks)"
_check "hand-ported override: marker not re-stamped" 1 "$(grep -c '^mode=hand-ported' "$P/hpc/.hpc_toolkit_version")"

# 4. --only per-file rules in a hand-ported tree.
P=$(mk only "$HP")
_check "--only forked file refused" 2 "$(run "$P" --only a.sh)"
_check "--only declined file refused" 2 "$(run "$P" --only new.sh)"
_check "--only coupled half refused" 2 "$(run "$P" --only b.sh)"
_check "--only untracked existing file (c.sh) refused" 2 "$(run "$P" --only c.sh,b.sh)"
_check "  …and nothing was copied" 1 "$(unchanged "$P")"
_check "--only coupled pair with override" 0 "$(run "$P" --only b.sh,c.sh --override-fork)"
_check "  marker records b.sh sha" "toolkit@2026.11.02:$(sha "$P/hpc/b.sh")" "$(sed -n 's/^file.b.sh=//p' "$P/hpc/.hpc_toolkit_version")"
_check "  marker gains c.sh entry" 1 "$(grep -c '^file.c.sh=toolkit@2026.11.02:' "$P/hpc/.hpc_toolkit_version")"
git -C "$P" commit -qam sync
P2=$(mk only-new "mode=hand-ported\nreconciled_against=2026.06.09\n")
_check "--only brand-new file allowed" 0 "$(run "$P2" --only new.sh)"
_check "  new file recorded" 1 "$(grep -c '^file.new.sh=toolkit@' "$P2/hpc/.hpc_toolkit_version")"

# 5. Dirty hpc/: refused even with --override-fork; dry-run is allowed.
P=$(mk dirty '2026.06.09\n'); echo edit >> "$P/hpc/a.sh"
_check "dirty: refused (2)" 2 "$(run "$P" --override-fork)"
_check "dirty: edit survives" 1 "$(grep -c '^edit$' "$P/hpc/a.sh")"
_check "dirty: dry-run allowed" 0 "$(run "$P" --dry-run)"

# 6. Unparseable marker: refused even with --override-fork.
P=$(mk bad 'mode=sorta\n')
_check "invalid: refused with override (2)" 2 "$(run "$P" --override-fork)"
P=$(mk bad2 'mode=toolkit\nflavour=x\n')
_check "unknown key: refused (2)" 2 "$(run "$P")"

# 7. kv toolkit-mode marker: full sync updates version= and keeps the other keys.
P=$(mk kv 'mode=toolkit\nversion=2026.06.09\nhooks=toolkit\n')
_check "kv toolkit: full sync exits 0" 0 "$(run "$P")"
_check "kv toolkit: version= updated" 1 "$(grep -c '^version=2026.11.02$' "$P/hpc/.hpc_toolkit_version")"
_check "kv toolkit: other keys kept" 1 "$(grep -c '^hooks=toolkit$' "$P/hpc/.hpc_toolkit_version")"

# 8. The toolkit's OWN couplings (lib/intrinsic_couplings.conf) bind --only whatever the
#    project marker says (R1 fix round 3, verifier minor: `--only ci_pr.sh` on a
#    toolkit-mode project left hpc/ci_pr.sh sourcing an absent lib_origin_bind.sh).
cp "$TK/lib/intrinsic_couplings.conf" "$TMP/intrinsic.real"
printf '# test\ncoupled=a.sh,new.sh\n' > "$TK/lib/intrinsic_couplings.conf"
P=$(mk intr '2026.06.09\n')
_check "intrinsic: marker declares no coupled= (precondition)" 0 "$(grep -c '^coupled=' "$P/hpc/.hpc_toolkit_version")"
_check "intrinsic: --only half the group refused (2)" 2 "$(run "$P" --only a.sh)"
_check "  …names the missing partner" 1 "$(grep -c 'coupled to hpc/new.sh' "$TMP/out")"
_check "  …and nothing was copied" 1 "$(unchanged "$P")"
_check "intrinsic: the other half alone refused too (symmetric)" 2 "$(run "$P" --only new.sh)"
_check "intrinsic: dry-run of half reports refusal (2)" 2 "$(run "$P" --only a.sh --dry-run)"
_check "intrinsic: the whole group allowed (0)" 0 "$(run "$P" --only a.sh,new.sh)"
_check "  …both copied (presence)" "toolkit a.sh|toolkit new.sh" "$(cat "$P/hpc/a.sh")|$(cat "$P/hpc/new.sh" 2>/dev/null)"
P=$(mk intr2 '2026.06.09\n')
_check "intrinsic: --override-fork lifts it (0)" 0 "$(run "$P" --only a.sh --override-fork)"
_check "intrinsic: an unrelated file alone still allowed (0)" 0 "$(run "$(mk intr3 '2026.06.09\n')" --only b.sh)"
# could-not-check is not "no couplings": a toolkit without the file refuses --only
rm -f "$TK/lib/intrinsic_couplings.conf"
P=$(mk intr4 '2026.06.09\n')
_check "intrinsic file missing: --only refused (2)" 2 "$(run "$P" --only b.sh)"
_check "  …says it cannot check" 1 "$(grep -c 'cannot check' "$TMP/out")"
_check "  …even with --override-fork (2)" 2 "$(run "$P" --only b.sh --override-fork)"
_check "intrinsic file missing: a full sync is unaffected (0)" 0 "$(run "$P")"
cp "$TMP/intrinsic.real" "$TK/lib/intrinsic_couplings.conf"

# 9. A full sync copies regular files only: a stray directory in the toolkit's bin/
#    (an ignored __pycache__) made `cp` fail and the sync exit 1 (R1 fix round 3).
mkdir -p "$TK/bin/__pycache__"; echo pyc > "$TK/bin/__pycache__/x.cpython-312.pyc"
P=$(mk stray '2026.06.09\n')
_check "stray dir: dry-run exits 0" 0 "$(run "$P" --dry-run)"
_check "stray dir: full sync exits 0" 0 "$(run "$P")"
_check "  …regular files still synced (presence)" "toolkit a.sh" "$(cat "$P/hpc/a.sh")"
_check "  …the directory not copied" no "$( [ -e "$P/hpc/__pycache__" ] && echo yes || echo no)"
_check "  …and reported as skipped" 1 "$(grep -c 'skipped: *__pycache__' "$TMP/out")"
rm -rf "$TK/bin/__pycache__"

[ "$fail" = 0 ] && echo "PASS test_hpc_toolkit_sync_marker" || { echo "FAIL test_hpc_toolkit_sync_marker"; exit 1; }
