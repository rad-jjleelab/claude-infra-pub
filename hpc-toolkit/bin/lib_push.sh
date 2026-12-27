# shellcheck shell=bash
# lib_push.sh — sourceable git-push policy helpers for hpc/push.sh.
#
# Extracted so the force-with-lease policy is unit-testable without ssh/rsync.
# Sourced by hpc/push.sh. Project-agnostic: all values are arguments.

# push_ref_with_lease <remote> <push_ref> <refspec> <default_branch> \
#                     <is_integration> <dry_run>
#
# Pushes <refspec> to <remote>, applying `--force-with-lease` ONLY for an
# operator-owned integration-test (PR-gate) branch — i.e. when
# <is_integration>=1 AND <push_ref> != <default_branch>.
#
# Why: after a PR-gate branch is rebased or force-pushed, its tip is a
# non-descendant of the tip already on the HPC bare, so a plain push is
# non-fast-forward and REJECTED. `hpc/push.sh --integration-test` then submits
# no SLURM job, `hpc-ci` never posts, and the PR wedges. The PR-gate branch is
# operator-owned and already locally gated, so a lease-guarded force is safe and
# removes the wedge.
#
# The lease is pinned to the bare's CURRENT tip (read via `git ls-remote`), so
# if a concurrent writer moved the bare's ref between the read and the push, the
# lease fails and the push is rejected — never a blind `--force`.
#
# The default branch is NEVER force-pushed: it is append-only and
# branch-protected, so a non-ff on it signals a real problem the operator must
# resolve, not silently overwrite. A branch absent from the bare needs no force
# (the push is a fast-forward creation).
#
# With <dry_run>=1, the resolved `git push …` command is echoed instead of run.
# ── DEPRECATED (operator ruling 2026-12-18): Mac-to-cluster code push. Removal 2027-01-08.
# First action: warn on stderr, then continue as before. Wording: hpc/lib_deprecation.sh.
# shellcheck source=lib_deprecation.sh
if . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_deprecation.sh" 2>/dev/null; then
  hpc_code_push_deprecation_warn lib_push.sh
else
  echo "⚠️  DEPRECATED: hpc/lib_push.sh pushes code from the Mac to a cluster (hpc/lib_deprecation.sh missing; see docs/hpc-toolkit-reference.md)." >&2
fi

push_ref_with_lease() {
    local remote="$1" push_ref="$2" refspec="$3" default_branch="$4"
    local is_integration="$5" dry_run="$6"
    local -a force_args=()

    if [ "$is_integration" = "1" ] && [ "$push_ref" != "$default_branch" ]; then
        local bare_sha=""
        bare_sha=$(git ls-remote "$remote" "refs/heads/${push_ref}" 2>/dev/null \
            | awk 'NR==1 {print $1}') || true
        if [ -n "$bare_sha" ]; then
            force_args=(--force-with-lease="refs/heads/${push_ref}:${bare_sha}")
        fi
        # bare_sha empty → branch absent on the bare → creation is a
        # fast-forward; no force needed.
    fi

    if [ "$dry_run" = "1" ]; then
        # ${arr[*]:-} is empty-array-safe under `set -u`.
        echo "git push ${force_args[*]:-} ${remote} ${refspec}"
        return 0
    fi
    git push "${force_args[@]+"${force_args[@]}"}" "$remote" "$refspec"
}

# build_push_refspec <push_ref> <active_branch> [<pin_sha>]
#
# The refspec push.sh hands to push_ref_with_lease.
#   <pin_sha> given → "<pin_sha>:refs/heads/<push_ref>": deliver EXACTLY that
#     commit, whatever the branch ref points at by the time `git push` runs.
#     hpc/ci_pr.sh pins the sha its hpc-ci status is bound to (via
#     `push.sh --integration-sha`), so a commit/amend made while the gate waits
#     for origin cannot be BUILT under another sha's status (R1 fix round 1).
#   <push_ref> is the active branch → "HEAD:<push_ref>" (legacy behaviour).
#   otherwise → "refs/heads/<push_ref>:refs/heads/<push_ref>" (push by name; the
#     working tree is irrelevant, git pushes from the object store + refs).
build_push_refspec() {
    local push_ref="$1" branch="$2" pin_sha="${3:-}"
    if [ -n "$pin_sha" ]; then
        printf '%s\n' "${pin_sha}:refs/heads/${push_ref}"
    elif [ "$push_ref" = "$branch" ]; then
        printf '%s\n' "HEAD:${push_ref}"
    else
        printf '%s\n' "refs/heads/${push_ref}:refs/heads/${push_ref}"
    fi
}
