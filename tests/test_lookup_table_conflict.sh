#!/usr/bin/env bash
# Tests for worktree-land.sh's lookup-table disqualifier on the admin_stale_base path.
#
# The generated lookup tables (specs/README.md, docs/README.md) are derived FROM the
# tree — including each indexed file's frontmatter title/description — so any change
# under specs/ or docs/ can alter them. That makes them the one way a documentation-only
# BASE delta can genuinely interact with a code PR that skips a rebase.
#
# The first implementation declined whenever EITHER side touched a table, which is
# over-broad: if the PR changes nothing under specs/, a regenerated specs/README.md on
# the base cannot be stale with respect to it. That cost needless rebase+re-CI cycles
# (2026-07-28, twice), and an over-broad gate trains people to override gates.
#
# Precise rule: conflict iff one side changed the TABLE and the other side changed
# something else the table indexes (or both changed the table).
set -uo pipefail

LAND="$(cd "$(dirname "$0")/.." && pwd)/bin/worktree-land.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }

# Extract the function under test into a harness (the script is not sourceable: it
# runs a full landing when sourced).
sed -n '/^_lookup_table_conflict()/,/^}/p' "$LAND" > "$TMP/fn.sh"
[ -s "$TMP/fn.sh" ] || { echo "  FAIL _lookup_table_conflict not found in $LAND"; exit 1; }

# Build a repo with a base branch and a head branch whose deltas we control.
REPO="$TMP/repo"; mkdir -p "$REPO"; cd "$REPO"
# NB: never name a fixture branch `head` — on a case-insensitive filesystem (macOS)
# refs/heads/head collides with HEAD and every rev-parse warns "refname is ambiguous".
git init -q .; git config user.email t@t; git config user.name t
mkdir -p specs docs src
echo x > specs/README.md; echo x > docs/README.md; echo x > src/a.py; echo x > specs/one.md
git add -A; git commit -qm base0
BASE0="$(git rev-parse HEAD)"   # a SHA, not a ref name: a `base0` tag AND branch
                                # would make every later rev-parse ambiguous and
                                # spray warnings over the results.

_scenario() {  # <name> <base-edits> <head-edits> -> echoes conflict rc
    local name="$1" base_edits="$2" head_edits="$3"
    git checkout -q -B wl_base "$BASE0"
    for f in $base_edits; do echo "$RANDOM" >> "$f"; done
    git add -A; git commit -qm "base:$name" >/dev/null
    git checkout -q -B wl_head "$BASE0"
    for f in $head_edits; do echo "$RANDOM" >> "$f"; done
    git add -A; git commit -qm "head:$name" >/dev/null
    TOP="$REPO" bash -c "source '$TMP/fn.sh'; TOP='$REPO'; _lookup_table_conflict wl_base wl_head; echo \$?"
}

# 1. Base regenerated specs/README.md; head touched only code -> NO conflict (permit).
rc=$(_scenario codeonly "specs/README.md" "src/a.py")
_check "permit: base regenerated specs/README.md, head is code-only" 1 "$rc"

# 2. Base regenerated specs/README.md; head edited a spec -> conflict (decline).
rc=$(_scenario headspec "specs/README.md" "specs/one.md")
_check "decline: base regenerated the table, head changed a file it indexes" 0 "$rc"

# 3. Head regenerated the table; base changed a spec -> conflict (symmetric).
rc=$(_scenario basespec "specs/one.md" "specs/README.md")
_check "decline: head regenerated the table, base changed a file it indexes" 0 "$rc"

# 4. Both regenerated the same table -> conflict.
rc=$(_scenario bothtable "specs/README.md" "specs/README.md")
_check "decline: both sides regenerated the same table" 0 "$rc"

# 5. Base touched docs/README.md; head touched a SPEC (different table) -> permit.
rc=$(_scenario crosstable "docs/README.md" "specs/one.md")
_check "permit: the two sides touch DIFFERENT tables' territories" 1 "$rc"

# 6. Neither side touches specs/ or docs/ -> permit.
rc=$(_scenario neither "src/a.py" "src/a.py")
_check "permit: neither side touches a lookup table's tree" 1 "$rc"

[ "$fail" -eq 0 ] && echo "PASS" || { echo "FAILURES"; exit 1; }
