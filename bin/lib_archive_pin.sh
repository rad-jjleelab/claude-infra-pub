#!/usr/bin/env bash
# lib_archive_pin.sh — pin a PR's merged head as refs/archive/pr/<N> before the
# squash-merged branch tip is deleted (worktree-land.sh steps 5-6).
#
# Why: the squash leaves the pre-squash branch commits reachable only from the branch
# tip. Deleting it (origin, HPC bares, local `git branch -D`) makes them unreachable,
# and any doc / result JSON that cited one of those SHAs loses its anchor at the next
# `git gc`. GitHub keeps refs/pull/N/head, so origin needs no pin; the HPC bares and
# the local clone do. Pushing a non-main ref to a bare is safe even when FANOUT_GATE is
# blocked: its post-receive hook touches the shared checkout only for refs/heads/main.
#
# archive_pin_tip <top> <pr_number> <sha> [remote ...]
#   Echoes one line: "local:<created|exists|conflict|missing_object|failed> r:<pushed|failed> ..."
#   Never fails (always returns 0) and never overwrites an existing ref.
# Uses `_bounded <secs> cmd...` when the caller defines it; otherwise runs unbounded.

_ap_run() {
    if declare -F _bounded >/dev/null 2>&1; then _bounded "$@"; else shift; "$@"; fi
}

archive_pin_tip() {
    local top="$1" pr="$2" sha="$3"; shift 3
    local ref="refs/archive/pr/$pr" out="" cur r

    if [ -z "$sha" ] || ! git -C "$top" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        # The merged head may not be local if someone updated the PR from elsewhere.
        _ap_run 45 git -C "$top" fetch origin "refs/pull/$pr/head" >&2 2>&1 || true
        if [ -z "$sha" ] || ! git -C "$top" cat-file -e "${sha}^{commit}" 2>/dev/null; then
            echo "local:missing_object"; return 0
        fi
    fi
    cur=$(git -C "$top" rev-parse --verify --quiet "$ref" 2>/dev/null || true)
    if [ -z "$cur" ]; then
        # Empty old-value => create-only: refuses if the ref appeared meanwhile.
        if git -C "$top" update-ref "$ref" "$sha" "" 2>/dev/null; then out="local:created"
        else out="local:failed"; fi
    elif [ "$cur" = "$sha" ]; then
        out="local:exists"
    else
        echo "WARNING: $ref already -> ${cur:0:8} (not ${sha:0:8}); leaving it alone" >&2
        out="local:conflict"
    fi
    if [ "$out" = "local:created" ] || [ "$out" = "local:exists" ]; then
        for r in "$@"; do
            if _ap_run 45 git -C "$top" push "$r" "$ref:$ref" >&2 2>&1; then
                out="$out $r:pushed"
            else
                out="$out $r:failed"
            fi
        done
    fi
    echo "$out"
    return 0
}
