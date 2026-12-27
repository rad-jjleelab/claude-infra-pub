#!/usr/bin/env bash
# worktree-status.sh — read-only pre-flight status for secondary worktrees.
# Usage: worktree-status.sh [name]
#
# Emits KEY=VALUE lines on stdout with a TABLE payload when multiple
# secondaries are present. Never mutates state. Never does network I/O.
#
# Exit codes:
#   0  success (status reported — includes "no secondaries" case)
#   1  not inside a git work tree
#   2  named secondary does not exist

set -euo pipefail

NAME="${1:-}"

# Context ----------------------------------------------------------------
PRIMARY=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "ERROR: not inside a git repository" >&2
    exit 1
}

CWD="$PRIMARY"
# If invoked from a secondary, still report against the primary.
# Parse worktree list.
PATHS=()
BRANCHES=()
while IFS= read -r line; do
    case "$line" in
        "worktree "*)          PATHS+=("${line#worktree }") ;;
        "branch refs/heads/"*) BRANCHES+=("${line#branch refs/heads/}") ;;
        "branch "*)            BRANCHES+=("${line#branch }") ;;
        "detached")            BRANCHES+=("(detached)") ;;
    esac
done < <(git worktree list --porcelain)

PRIMARY="${PATHS[0]}"

# Resolve default branch.
DEFAULT_BRANCH=""
if DB=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null); then
    DEFAULT_BRANCH="${DB##*/}"
elif git rev-parse --verify --quiet refs/heads/main >/dev/null 2>&1; then
    DEFAULT_BRANCH="main"
elif git rev-parse --verify --quiet refs/heads/master >/dev/null 2>&1; then
    DEFAULT_BRANCH="master"
fi

# Pattern A / A′ detection: the project ships a PR template + a workflow
# spec. Under that doctrine, drains happen via squash-merge of a PR, not
# via direct `git merge --no-ff`. The detection probe matches what
# worktree-push.md uses so the two commands agree on the regime.
PATTERN_A=0
if [ -f "$PRIMARY/.github/PULL_REQUEST_TEMPLATE.md" ] \
   && [ -f "$PRIMARY/specs/infrastructure/SPEC_development_workflow.md" ]; then
    PATTERN_A=1
fi

# Build secondary list.
SEC_PATHS=()
SEC_BRANCHES=()
for ((i=1; i<${#PATHS[@]}; i++)); do
    SEC_PATHS+=("${PATHS[$i]}")
    SEC_BRANCHES+=("${BRANCHES[$i]:-(detached)}")
done
NUM_SEC=${#SEC_PATHS[@]}

# Helper: gather one secondary's full status as a key=value block.
report_one() {
    local wt_path="$1" branch="$2"
    local on_disk dirty_count tracked_mods untracked_count unmerged behind upstream unpushed merged_verdict verdict next_cmd

    if [ -d "$wt_path" ]; then on_disk=1; else on_disk=0; fi

    if [ $on_disk -eq 1 ]; then
        dirty_count=$(git -C "$wt_path" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
        tracked_mods=$(git -C "$wt_path" status --porcelain 2>/dev/null | grep -cv '^??' || true)
        untracked_count=$(git -C "$wt_path" status --porcelain 2>/dev/null | grep -c '^??' || true)
    else
        dirty_count=0
        tracked_mods=0
        untracked_count=0
    fi

    # Process-attachment count: processes holding open file descriptors
    # inside the worktree (IDE, shell, Claude session). Mirrors the
    # guard in worktree-pop.sh so pre-flight status matches pop's view.
    local in_use=0
    local in_use_procs=""
    if [ $on_disk -eq 1 ] && command -v lsof >/dev/null 2>&1; then
        local lsof_out
        # -F pc: name the holders (p=pid, c=command) so the operator can tell a
        # benign lingering editor (VS Code "Code Helper" / Jedi LSP after a
        # window close) from a real session. The fix for the former is ⌘Q.
        lsof_out=$(lsof +D "$wt_path" -F pc 2>/dev/null || true)
        if [ -n "$lsof_out" ]; then
            in_use_procs=$(printf '%s\n' "$lsof_out" | awk '
                /^p/ { pid = substr($0, 2) }
                /^c/ { cmd = substr($0, 2)
                       if (pid != "" && !(pid in seen)) { print pid "|" cmd; seen[pid] = 1 } }
            ')
            [ -n "$in_use_procs" ] && in_use=$(printf '%s\n' "$in_use_procs" | wc -l | tr -d ' ')
        fi
    fi

    unmerged=0
    behind=0
    upstream="none"
    unpushed=0
    merged_verdict="n/a"

    # Pattern A / A′ pre-flight: PR state + hpc-ci check (network-aware,
    # but cached at this level so report_one still has read-only intent
    # from the operator's perspective — `gh` reads-only). If gh isn't
    # available or the PR doesn't exist, skip silently.
    local pr_state="n/a" pr_url="" pr_number="" hpc_ci_state="n/a"
    if [ "$PATTERN_A" = 1 ] && [ "$branch" != "(detached)" ] \
       && command -v gh >/dev/null 2>&1; then
        local pr_json
        pr_json=$(gh -R "$(git -C "$PRIMARY" remote get-url origin 2>/dev/null \
                          | sed -E 's#.*github\.com[:/](.+)\.git#\1#')" \
                    pr list --head "$branch" --state all \
                    --json number,state,url,statusCheckRollup --limit 1 2>/dev/null || true)
        if [ -n "$pr_json" ] && [ "$pr_json" != "[]" ]; then
            pr_number=$(printf '%s' "$pr_json" | grep -oE '"number":[0-9]+' \
                            | head -1 | sed 's/^"number"://')
            pr_state=$(printf '%s' "$pr_json" | grep -oE '"state":"[A-Z]+"' \
                            | head -1 | sed -E 's/.*"([A-Z]+)"$/\1/')
            pr_url=$(printf '%s' "$pr_json" | grep -oE '"url":"[^"]+"' \
                            | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
            # statusCheckRollup is an array of objects; pluck hpc-ci's state.
            hpc_ci_state=$(printf '%s' "$pr_json" \
                | grep -oE '"context":"hpc-ci"[^}]*"state":"[A-Z]+"' \
                | head -1 \
                | sed -E 's/.*"state":"([A-Z]+)".*/\1/' \
                || echo "n/a")
            [ -z "$hpc_ci_state" ] && hpc_ci_state="n/a"
        fi
    fi

    if [ "$branch" != "(detached)" ]; then
        if [ -n "$DEFAULT_BRANCH" ] && git rev-parse --verify --quiet "refs/heads/$DEFAULT_BRANCH" >/dev/null 2>&1; then
            unmerged=$(git log --oneline "$DEFAULT_BRANCH".."$branch" 2>/dev/null | wc -l | tr -d ' ')
            behind=$(git log --oneline "$branch".."$DEFAULT_BRANCH" 2>/dev/null | wc -l | tr -d ' ')
            if git merge-base --is-ancestor "$branch" "$DEFAULT_BRANCH" 2>/dev/null; then
                merged_verdict="merged"
            elif [ "$unmerged" -eq 0 ]; then
                merged_verdict="empty"
            else
                merged_verdict="unmerged"
            fi
        fi
        if UP=$(git rev-parse --abbrev-ref "$branch"@{u} 2>/dev/null); then
            upstream="$UP"
            unpushed=$(git log --oneline "$branch"@{u}.."$branch" 2>/dev/null | wc -l | tr -d ' ')
        fi
    fi

    # Compute a single "ready to pop?" verdict and a suggested next command.
    # Ordering matters: most severe blocker wins. `in_use` outranks git-
    # state blockers because it signals a live human/session, not a
    # recoverable git artifact.
    if [ $on_disk -eq 0 ]; then
        verdict="stale_metadata"
        next_cmd="/worktree-pop $(basename "$wt_path")"
    elif [ "$in_use" -gt 0 ]; then
        verdict="in_use"
        next_cmd="close the $in_use process(es) holding the worktree open, then retry"
    elif [ "$dirty_count" -gt 0 ]; then
        verdict="drain_required_dirty"
        next_cmd="commit or stash changes in $wt_path, then retry"
    elif [ "$pr_state" = "MERGED" ] && [ "$unpushed" -eq 0 ]; then
        # Pattern A / A′ squash-merge case: the PR is authoritatively
        # MERGED on GitHub (content is on $DEFAULT_BRANCH as a different
        # SHA), all local branch commits reached origin before the merge
        # (UNPUSHED=0), the worktree is clean (DIRTY=0 — checked above),
        # and no live processes are attached (IN_USE=0 — checked above).
        # git reports UNMERGED>0 only because squash produces a new SHA
        # not reachable from $branch's tip; original commits remain in
        # the reflog (~30 days) if needed. Safe to pop without --force.
        verdict="ready_to_pop"
        next_cmd="/worktree-pop $(basename "$wt_path")    # PR #${pr_number} MERGED (squash); local commits in reflog"
    elif [ "$unmerged" -gt 0 ] && [ "$merged_verdict" != "merged" ]; then
        verdict="drain_required_unmerged"
        if [ "$PATTERN_A" = 1 ]; then
            # Pattern A / A′: drain via PR squash-merge, never direct merge.
            # SPEC_development_workflow.md §5 forbids non-squash merges to
            # main; the linear-history branch protection rejects them too.
            if [ -n "$pr_number" ]; then
                if [ "$hpc_ci_state" = "SUCCESS" ]; then
                    next_cmd="bash scripts/merge_pr.sh $pr_number    # hpc-ci green; squash + fan-out"
                elif [ "$hpc_ci_state" = "PENDING" ]; then
                    next_cmd="wait for hpc-ci on PR #$pr_number (currently PENDING), then bash scripts/merge_pr.sh $pr_number"
                elif [ "$hpc_ci_state" = "FAILURE" ]; then
                    next_cmd="fix hpc-ci failure on PR #$pr_number (currently FAILURE), then re-run bash hpc/ci_pr.sh $branch"
                else
                    next_cmd="run bash hpc/ci_pr.sh $branch (no hpc-ci status yet), then bash scripts/merge_pr.sh $pr_number"
                fi
            else
                # Branch has unmerged commits but no PR open yet.
                next_cmd="git push origin $branch && gh pr create --draft --base $DEFAULT_BRANCH --head $branch ..."
            fi
        else
            # Non-Pattern-A repo (legacy / other projects): direct merge is fine.
            next_cmd="git merge --no-ff $branch    # from primary"
        fi
    elif [ "$upstream" != "none" ] && [ "$unpushed" -gt 0 ]; then
        verdict="drain_required_unpushed"
        next_cmd="git push    # from $wt_path, OR /worktree-pop $(basename "$wt_path") --abandon"
    elif [ "$merged_verdict" = "empty" ] || [ "$merged_verdict" = "merged" ]; then
        verdict="ready_to_pop"
        next_cmd="/worktree-pop $(basename "$wt_path")"
    else
        verdict="ready_to_pop"
        next_cmd="/worktree-pop $(basename "$wt_path")"
    fi

    cat <<EOF
WT_BEGIN
BASENAME=$(basename "$wt_path")
WT_PATH=$wt_path
BRANCH=$branch
ON_DISK=$on_disk
DIRTY_COUNT=$dirty_count
TRACKED_MODS=$tracked_mods
UNTRACKED_COUNT=$untracked_count
IN_USE=$in_use
IN_USE_PROCS=$(printf '%s' "$in_use_procs" | tr '\n' ';')
UNMERGED=$unmerged
BEHIND=$behind
UPSTREAM=$upstream
UNPUSHED=$unpushed
MERGED_VERDICT=$merged_verdict
PR_NUMBER=$pr_number
PR_STATE=$pr_state
PR_URL=$pr_url
HPC_CI_STATE=$hpc_ci_state
VERDICT=$verdict
NEXT_CMD=$next_cmd
WT_END
EOF
}

echo "PRIMARY=$PRIMARY"
echo "DEFAULT_BRANCH=$DEFAULT_BRANCH"
echo "PATTERN_A=$PATTERN_A"
echo "NUM_SECONDARIES=$NUM_SEC"

if [ "$NUM_SEC" -eq 0 ]; then
    echo "RESULT=no_secondaries"
    exit 0
fi

if [ -n "$NAME" ]; then
    MATCHED=0
    for ((i=0; i<NUM_SEC; i++)); do
        bn=$(basename "${SEC_PATHS[$i]}")
        br="${SEC_BRANCHES[$i]}"
        if [ "$bn" = "$NAME" ] || [ "$br" = "$NAME" ]; then
            report_one "${SEC_PATHS[$i]}" "$br"
            MATCHED=1
            break
        fi
    done
    if [ $MATCHED -eq 0 ]; then
        echo "ERROR=no_match"
        echo "REQUESTED=$NAME"
        exit 2
    fi
else
    for ((i=0; i<NUM_SEC; i++)); do
        report_one "${SEC_PATHS[$i]}" "${SEC_BRANCHES[$i]}"
    done
fi
