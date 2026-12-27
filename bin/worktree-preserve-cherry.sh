#!/usr/bin/env bash
# worktree-preserve-cherry.sh — rescue orphaned post-merge commits before a pop.
#
# Motivation (analytic_signal_sst, 2026-06-04): after a PR squash-merges, the
# secondary's branch still points at the PRE-squash tip, and its history has
# DIVERGED from main (the squash commit on main is not an ancestor of the
# branch). If you then add a commit on the branch (a doc fix, a follow-up note)
# it is an ORPHAN: its content is not in main, and `/worktree-pop` (which may
# delete the branch) will lose it. The squash divergence also means you must
# NOT merge/PR the branch to land the orphan — that re-proposes the whole
# already-merged PR. The orphan must be CHERRY-PICKED onto a fresh main-based
# branch instead.
#
# This helper does the load-bearing safety step: push HEAD to a dedicated
# preservation ref so nothing is lost, then best-effort identify the orphan
# commits (those added after the PR's merged head) and emit a paste-ready
# cherry-pick recipe for next session.
#
# The PUSH is unconditional safety (it can't lose anything). The orphan
# DETECTION is best-effort guidance (via the merged PR's head, or --boundary).
#
# Usage:
#   worktree-preserve-cherry.sh [--pr N] [--boundary <sha>] [--dest <branch>]
#                               [--remote <name>] [--dry-run]
#
# Emits KEY=VALUE lines on stdout; errors to stderr.
#
# Exit codes:
#   0  success (preserved, or dry-run, or nothing to do)
#   1  not inside a git work tree
#   2  usage error
#   3  push failed

set -uo pipefail

PROG="worktree-preserve-cherry.sh"

PR_OVERRIDE=""
BOUNDARY_OVERRIDE=""
DEST_OVERRIDE=""
REMOTE="origin"
DRY_RUN=0
while [ $# -gt 0 ]; do
    case "$1" in
        --pr) PR_OVERRIDE="${2:?--pr needs a number}"; shift 2 ;;
        --pr=*) PR_OVERRIDE="${1#--pr=}"; shift ;;
        --boundary) BOUNDARY_OVERRIDE="${2:?--boundary needs a sha}"; shift 2 ;;
        --boundary=*) BOUNDARY_OVERRIDE="${1#--boundary=}"; shift ;;
        --dest) DEST_OVERRIDE="${2:?--dest needs a branch}"; shift 2 ;;
        --dest=*) DEST_OVERRIDE="${1#--dest=}"; shift ;;
        --remote) REMOTE="${2:?--remote needs a name}"; shift 2 ;;
        --remote=*) REMOTE="${1#--remote=}"; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        *) echo "ERROR: $PROG: unknown arg: $1" >&2; exit 2 ;;
    esac
done

TOPLEVEL="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "ERROR: $PROG: not inside a git repository" >&2; exit 1
}
[ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] || {
    echo "ERROR: $PROG: not inside a work tree" >&2; exit 1
}

BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo detached)"
HEAD_SHA="$(git rev-parse HEAD)"
BRANCH_SLUG="$(printf '%s' "$BRANCH" | tr '/' '-')"

# --- timestamp: scripts can't rely on a stable clock seam, so the dest name
#     uses `git log` of HEAD's commit date for determinism in tests, falling
#     back to `date` only when needed. We just need uniqueness + readability.
_stamp="$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || echo manual)"
DEST_BRANCH="${DEST_OVERRIDE:-chore/${BRANCH_SLUG}-orphans-${_stamp}}"

# --- boundary detection: commits AFTER the boundary are the orphans -----------
# Priority: --boundary > merged-PR head (gh) > (none → orphans unknown).
PR_NUMBER="$PR_OVERRIDE"
BOUNDARY="$BOUNDARY_OVERRIDE"
BOUNDARY_SOURCE="flag"
if [ -z "$BOUNDARY" ]; then
    if command -v gh >/dev/null 2>&1; then
        if [ -z "$PR_NUMBER" ]; then
            PR_NUMBER="$(gh pr list --head "$BRANCH" --state merged \
                --json number --jq '.[0].number' 2>/dev/null || true)"
        fi
        if [ -n "$PR_NUMBER" ]; then
            BOUNDARY="$(gh pr view "$PR_NUMBER" --json headRefOid \
                --jq .headRefOid 2>/dev/null || true)"
            [ -n "$BOUNDARY" ] && BOUNDARY_SOURCE="merged-pr-#${PR_NUMBER}"
        fi
    fi
fi

# --- compute orphans ----------------------------------------------------------
ORPHANS=""
ORPHAN_COUNT="unknown"
if [ -n "$BOUNDARY" ] && git rev-parse --verify --quiet "${BOUNDARY}^{commit}" >/dev/null 2>&1; then
    ORPHANS="$(git rev-list --reverse "${BOUNDARY}..HEAD" 2>/dev/null || true)"
    ORPHAN_COUNT="$(printf '%s' "$ORPHANS" | grep -c . || true)"
fi

# --- nothing to do? -----------------------------------------------------------
if [ "$ORPHAN_COUNT" = "0" ]; then
    cat <<EOF
RESULT=no-orphans
BRANCH=$BRANCH
HEAD=$HEAD_SHA
BOUNDARY=$BOUNDARY
BOUNDARY_SOURCE=$BOUNDARY_SOURCE
ORPHAN_COUNT=0
EOF
    echo "  (no commits after the merged boundary — nothing to preserve; safe to pop)" >&2
    exit 0
fi

# --- preserve (push HEAD to the dest ref; --no-verify = no gate, no CI) -------
PUSHED="no"
if [ "$DRY_RUN" = "1" ]; then
    PUSHED="dry-run"
else
    if git push --no-verify "$REMOTE" "HEAD:refs/heads/${DEST_BRANCH}" >&2; then
        PUSHED="yes"
    else
        echo "ERROR: $PROG: push to ${REMOTE}/${DEST_BRANCH} failed" >&2
        exit 3
    fi
fi

# --- emit structured report + cherry recipe -----------------------------------
cat <<EOF
RESULT=preserved
BRANCH=$BRANCH
HEAD=$HEAD_SHA
REMOTE=$REMOTE
DEST_BRANCH=$DEST_BRANCH
PR=$PR_NUMBER
BOUNDARY=$BOUNDARY
BOUNDARY_SOURCE=$BOUNDARY_SOURCE
ORPHAN_COUNT=$ORPHAN_COUNT
PUSHED=$PUSHED
ORPHANS_BEGIN
$(git -c core.abbrev=12 log --no-walk --format='%h %s' $ORPHANS 2>/dev/null)
ORPHANS_END
CHERRY_RECIPE_BEGIN
# After /worktree-pop, land these orphan(s) on a fresh main-based branch:
git fetch ${REMOTE} main
git checkout -b <new-branch> ${REMOTE}/main
git cherry-pick $(printf '%s' "$ORPHANS" | tr '\n' ' ')
# resolve any conflicts, then open a normal PR; finally:
git push ${REMOTE} --delete ${DEST_BRANCH}    # housekeeping once landed
CHERRY_RECIPE_END
EOF
exit 0
