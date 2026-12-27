#!/usr/bin/env bash
# worktree-land.sh pins the merged PR head as refs/archive/pr/<N> before deleting the
# branch tip, so pre-squash commits cited by docs survive `git gc`. The logic lives in
# bin/lib_archive_pin.sh::archive_pin_tip and is exercised here against real throwaway
# repos (a work clone, one good bare remote, one unreachable remote) - no gh needed.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../bin/lib_archive_pin.sh
source "${ROOT}/bin/lib_archive_pin.sh"
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want '$2', got '$3')"; fail=1; fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
[ -n "$T" ] && [ -d "$T" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty T reach `cd`/`rm -rf`
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
G() { git -c user.name=t -c user.email=t@example.invalid "$@"; }
G init -q "$T/w"; G -C "$T/w" commit -q --allow-empty -m one
SHA1=$(git -C "$T/w" rev-parse HEAD)
G -C "$T/w" commit -q --allow-empty -m two
SHA2=$(git -C "$T/w" rev-parse HEAD)
git init -q --bare "$T/good.git"
git -C "$T/w" remote add good "$T/good.git"
git -C "$T/w" remote add dead "$T/nonexistent.git"

# 1. created at the merged SHA, pushed to the good remote, push failure non-fatal
out=$(archive_pin_tip "$T/w" 7 "$SHA2" good dead 2>/dev/null); rc=$?
_check "returns 0 despite a failing remote"  "0" "$rc"
_check "report line"  "local:created good:pushed dead:failed" "$out"
_check "local ref at merged SHA"  "$SHA2" "$(git -C "$T/w" rev-parse refs/archive/pr/7)"
_check "bare ref at merged SHA"   "$SHA2" "$(git -C "$T/good.git" rev-parse refs/archive/pr/7)"

# 2. idempotent when the same SHA is already pinned
out=$(archive_pin_tip "$T/w" 7 "$SHA2" good 2>/dev/null)
_check "same SHA again is 'exists'"  "local:exists good:pushed" "$out"

# 3. create-only: a different pre-existing value is never overwritten, nothing pushed
out=$(archive_pin_tip "$T/w" 7 "$SHA1" good 2>/dev/null)
_check "different SHA is a conflict, no push"  "local:conflict" "$out"
_check "local ref untouched"  "$SHA2" "$(git -C "$T/w" rev-parse refs/archive/pr/7)"
_check "bare ref untouched"   "$SHA2" "$(git -C "$T/good.git" rev-parse refs/archive/pr/7)"

# 4. empty remote list (project without HPC)
out=$(archive_pin_tip "$T/w" 8 "$SHA1" 2>/dev/null)
_check "no remotes: local only"  "local:created" "$out"

# 5. unknown object cannot be pinned, still non-fatal
out=$(archive_pin_tip "$T/w" 9 "0123456789012345678901234567890123456789" 2>/dev/null); rc=$?
_check "missing object reported"  "local:missing_object" "$out"
_check "missing object returns 0" "0" "$rc"
_check "no ref created for missing object" "" "$(git -C "$T/w" rev-parse --verify -q refs/archive/pr/9 || true)"

# 6. wired into the script before step 5 and reported in both reports
S="${ROOT}/bin/worktree-land.sh"
_check "pin precedes tip deletion" "1" "$(awk '/archive_pin_tip "\$TOP"/{p=NR} /^BARE_CLEANUP=skipped/{b=NR} END{print (p>0 && b>p)}' "$S")"
_check "ARCHIVE_PIN in success + switch_failed reports" "2" "$(grep -c '^ARCHIVE_PIN=\${ARCHIVE_PIN:-skipped}' "$S")"
exit $fail
