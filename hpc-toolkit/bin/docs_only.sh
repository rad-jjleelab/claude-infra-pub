#!/usr/bin/env bash
# docs_only.sh — classify a diff range as documentation-only.
#
# Exit 0  iff the diff <base>...<head> is NON-EMPTY and EVERY changed path is a
#         documentation path (conservative allowlist below).
# Exit 1  if the diff is empty, or any changed path is non-documentation
#         (code, config, tests, hooks, CI, data, notebooks, …).
# Exit 2  on a git error (caller should treat as "not docs-only" and run full CI).
#
# Used by both the toolkit pre-push (instant local fast-path) and ci_pr.sbatch
# (compute-node fast-path) so the classification is identical everywhere (DRY).
#
# Allowlist (intentionally tight — when unsure, a path is NOT docs):
#   *.md  *.rst  docs/**  specs/**  LICENSE*  AUTHORS*  CITATION*
# Everything else — incl. *.py *.yaml *.yml *.toml *.cfg *.ini *.txt *.json
# *.sh *.ipynb src/** tests/** hooks/** .github/** pyproject.toml requirements* —
# makes the diff NOT docs-only.
set -uo pipefail

base="${1:-}"
head="${2:-HEAD}"
if [ -z "$base" ]; then
  echo "usage: docs_only.sh <base-ref> [head-ref]" >&2
  exit 2
fi

files="$(git diff --name-only "${base}...${head}" 2>/dev/null)" || exit 2
[ -n "$files" ] || exit 1   # empty diff is not a docs-only fast-path candidate

while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in
    *.md|*.rst|docs/*|specs/*|LICENSE*|AUTHORS*|CITATION*) : ;;  # documentation
    *) exit 1 ;;                                                  # any non-doc path
  esac
done <<EOF
$files
EOF

exit 0
