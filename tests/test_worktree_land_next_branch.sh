#!/usr/bin/env bash
# worktree-land.sh mints the NEXT branch after a landing. Operator ruling 2026-10-01:
# "adjust the branch name so that n repetitions of '-cont' -> '-cont{n}'". So the first
# continuation is `<branch>-cont1`, the next `<branch>-cont2`, …, and a LEGACY tail of
# repeated `-cont` collapses into the count (×18 was measured on the F-ladder seat).
# The rule lives in bin/lib_next_branch.sh::next_branch_name so it can be tested here
# without a git repo, a PR, or gh.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../bin/lib_next_branch.sh
source "${ROOT}/bin/lib_next_branch.sh"
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }

_check "first continuation is -cont1"        "feature/x-cont1"  "$(next_branch_name feature/x)"
_check "numbered tail increments"            "feature/x-cont2"  "$(next_branch_name feature/x-cont1)"
_check "two-digit tails increment"           "chore/y-cont19"   "$(next_branch_name chore/y-cont18)"
_check "legacy single -cont collapses to 2"  "fix/z-cont2"      "$(next_branch_name fix/z-cont)"
_check "legacy repeated -cont collapses"     "chore/d-cont19"   "$(next_branch_name "chore/d$(printf -- '-cont%.0s' $(seq 18))")"
_check "mixed legacy after a number"         "fix/w-cont5"      "$(next_branch_name fix/w-cont3-cont)"
_check "'-cont' inside the stem is untouched" "fix/a-context-cont1" "$(next_branch_name fix/a-context)"
_check "'-continued' is not a -cont tail"    "fix/b-continued-cont1" "$(next_branch_name fix/b-continued)"
_check "trailing digits that are not a tail" "chore/v12-cont1"  "$(next_branch_name chore/v12)"
exit $fail
