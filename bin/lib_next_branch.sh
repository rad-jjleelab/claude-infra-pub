#!/bin/bash
# shellcheck shell=bash
# lib_next_branch.sh — the ONE rule for the branch a landing continues on.
#
# Operator ruling 2026-10-01 (F-ladder seat): "adjust the branch name so that n
# repetitions of '-cont' -> '-cont{n}'". Before it, worktree-land.sh appended a bare
# "-cont" after every landing, so a long-lived seat reached
# chore/ddl-level2-diagnostic-cont-cont-…×18 — unreadable in `git branch`, in PR
# titles and in the handoff index. Now:
#   feature/x            -> feature/x-cont1
#   feature/x-cont1      -> feature/x-cont2
#   fix/z-cont           -> fix/z-cont2        (legacy single tail counts as 1)
#   chore/d-cont-cont-…  -> chore/d-cont{k+1}  (legacy repeated tail collapses)
#   fix/w-cont3-cont     -> fix/w-cont5        (mixed: both tails are counted)
# Only a TRAILING "-cont" / "-cont<digits>" is a tail: "-context", "-continued" and a
# "-cont" in the middle of the stem are part of the name and never touched.
#
# Sourced by bin/worktree-land.sh; tested by tests/test_worktree_land_next_branch.sh.

next_branch_name() {
    local base="$1" n=0
    while :; do
        if [[ "$base" == *-cont ]]; then
            base="${base%-cont}"; n=$((n + 1))
        elif [[ "$base" =~ ^(.*)-cont([0-9]+)$ ]]; then
            base="${BASH_REMATCH[1]}"; n=$((n + BASH_REMATCH[2]))
        else
            break
        fi
    done
    printf '%s-cont%d\n' "$base" $((n + 1))
}
