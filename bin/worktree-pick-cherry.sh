#!/usr/bin/env bash
# worktree-pick-cherry.sh — land preserved orphan commits onto a fresh main base.
#
# The companion to worktree-preserve-cherry.sh. After a /worktree-pop, the
# orphan commits live only on the preservation ref. Because the original branch
# squash-diverged from main, you must NOT merge/PR it (that re-proposes the
# whole merged PR) — you CHERRY-PICK the orphans onto a branch freshly based on
# main. This helper does that, and — because cherry-picks can conflict when main
# moved under the orphan — fails SAFE: on conflict it records which commit and
# files clashed, aborts to restore a clean tree, and emits manual-resolution
# guidance rather than leaving a half-applied state.
#
# Usage:
#   worktree-pick-cherry.sh --orphans "<sha> [<sha> ...]" \
#       [--onto <base>] [--new-branch <name>] [--remote <name>]
#   worktree-pick-cherry.sh --from <preservation-branch> --boundary <sha> ...
#       (computes orphans = <boundary>..<preservation-branch>)
#
# Defaults: --onto origin/main, --remote origin, --new-branch derived.
#
# Exit codes:
#   0  all orphans cherry-picked cleanly
#   1  not inside a git work tree
#   2  usage error
#   3  working tree not clean (cherry-pick needs a clean tree)
#   4  new branch already exists
#   5  cherry-pick conflict (aborted; see CONFLICT report)

set -uo pipefail

PROG="worktree-pick-cherry.sh"

ORPHANS_ARG=""
FROM_BRANCH=""
BOUNDARY=""
ONTO="origin/main"
NEW_BRANCH=""
REMOTE="origin"
while [ $# -gt 0 ]; do
    case "$1" in
        --orphans) ORPHANS_ARG="${2:?--orphans needs sha(s)}"; shift 2 ;;
        --orphans=*) ORPHANS_ARG="${1#--orphans=}"; shift ;;
        --from) FROM_BRANCH="${2:?--from needs a branch}"; shift 2 ;;
        --from=*) FROM_BRANCH="${1#--from=}"; shift ;;
        --boundary) BOUNDARY="${2:?--boundary needs a sha}"; shift 2 ;;
        --boundary=*) BOUNDARY="${1#--boundary=}"; shift ;;
        --onto) ONTO="${2:?--onto needs a ref}"; shift 2 ;;
        --onto=*) ONTO="${1#--onto=}"; shift ;;
        --new-branch) NEW_BRANCH="${2:?--new-branch needs a name}"; shift 2 ;;
        --new-branch=*) NEW_BRANCH="${1#--new-branch=}"; shift ;;
        --remote) REMOTE="${2:?--remote needs a name}"; shift 2 ;;
        --remote=*) REMOTE="${1#--remote=}"; shift ;;
        *) echo "ERROR: $PROG: unknown arg: $1" >&2; exit 2 ;;
    esac
done

git rev-parse --show-toplevel >/dev/null 2>&1 || {
    echo "ERROR: $PROG: not inside a git repository" >&2; exit 1
}
[ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] || {
    echo "ERROR: $PROG: not inside a work tree" >&2; exit 1
}

# --- working tree must be clean (cherry-pick refuses on a dirty tree) ---------
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    echo "ERROR: $PROG: working tree not clean — commit/stash first" >&2
    exit 3
fi

# --- fetch refs (best-effort; local-only fixtures skip the network) ----------
_base_remote="${ONTO%%/*}"
git fetch "$_base_remote" >/dev/null 2>&1 || true
[ -n "$FROM_BRANCH" ] && git fetch "$REMOTE" "$FROM_BRANCH" >/dev/null 2>&1 || true

# --- resolve the orphan SHA list ---------------------------------------------
ORPHANS=""
if [ -n "$ORPHANS_ARG" ]; then
    ORPHANS="$(printf '%s' "$ORPHANS_ARG" | tr ',' ' ')"
elif [ -n "$FROM_BRANCH" ] && [ -n "$BOUNDARY" ]; then
    # A freshly-preserved branch (from /worktree-preserve-cherry) typically
    # exists ONLY as a remote-tracking ref — there's no local branch by the
    # bare name, so `${BOUNDARY}..${FROM_BRANCH}` would resolve to nothing.
    # Resolve to a real committish: local branch → <remote>/<branch> →
    # FETCH_HEAD (the fetch above populated the latter two).
    _from_ref="$FROM_BRANCH"
    if ! git rev-parse --verify --quiet "${_from_ref}^{commit}" >/dev/null 2>&1; then
        if git rev-parse --verify --quiet "${REMOTE}/${FROM_BRANCH}^{commit}" >/dev/null 2>&1; then
            _from_ref="${REMOTE}/${FROM_BRANCH}"
        elif git rev-parse --verify --quiet "FETCH_HEAD^{commit}" >/dev/null 2>&1; then
            _from_ref="FETCH_HEAD"
        else
            echo "ERROR: $PROG: --from '$FROM_BRANCH' does not resolve locally," \
                 "as ${REMOTE}/${FROM_BRANCH}, or via fetch" >&2
            exit 2
        fi
    fi
    ORPHANS="$(git rev-list --reverse "${BOUNDARY}..${_from_ref}" 2>/dev/null || true)"
else
    echo "ERROR: $PROG: provide --orphans \"<sha>...\" OR --from <branch> --boundary <sha>" >&2
    exit 2
fi
ORPHANS="$(printf '%s' "$ORPHANS" | xargs 2>/dev/null || true)"   # normalize whitespace
if [ -z "$ORPHANS" ]; then
    echo "ERROR: $PROG: no orphan commits resolved" >&2
    exit 2
fi

# --- verify the base resolves -------------------------------------------------
git rev-parse --verify --quiet "${ONTO}^{commit}" >/dev/null 2>&1 || {
    echo "ERROR: $PROG: base ref does not resolve: $ONTO" >&2; exit 2
}

# --- derive the new branch name ----------------------------------------------
if [ -z "$NEW_BRANCH" ]; then
    _first="$(printf '%s' "$ORPHANS" | awk '{print $1}')"
    NEW_BRANCH="chore/cherry-${_first:0:8}"
fi
if git rev-parse --verify --quiet "refs/heads/${NEW_BRANCH}" >/dev/null 2>&1; then
    echo "ERROR: $PROG: branch already exists: $NEW_BRANCH (pass --new-branch)" >&2
    exit 4
fi

# --- create the fresh branch off the base ------------------------------------
git checkout -b "$NEW_BRANCH" "$ONTO" >&2 || {
    echo "ERROR: $PROG: could not create $NEW_BRANCH off $ONTO" >&2; exit 2
}

# --- cherry-pick, failing SAFE on conflict ------------------------------------
PICKED=0
# shellcheck disable=SC2086
for _sha in $ORPHANS; do
    if git cherry-pick -x "$_sha" >&2 2>&1; then
        PICKED=$((PICKED + 1))
        continue
    fi
    # Conflict (or empty pick). Capture context, then abort to a clean state.
    _conf_files="$(git diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ')"
    git cherry-pick --abort >/dev/null 2>&1 || true
    git checkout - >/dev/null 2>&1 || true   # leave the original branch checked out
    git branch -D "$NEW_BRANCH" >/dev/null 2>&1 || true
    cat <<EOF
RESULT=conflict
NEW_BRANCH=$NEW_BRANCH
ONTO=$ONTO
PICKED_BEFORE_CONFLICT=$PICKED
CONFLICT_SHA=$_sha
CONFLICT_FILES=$_conf_files
MANUAL_RECIPE_BEGIN
# Cherry-pick conflicted on $_sha — main moved under the orphan. Resolve by hand:
git checkout -b $NEW_BRANCH $ONTO
git cherry-pick -x $ORPHANS
# fix conflicts in: $_conf_files
git add <resolved-files> && git cherry-pick --continue
MANUAL_RECIPE_END
EOF
    echo "✗ $PROG: cherry-pick conflict on $_sha — aborted to a clean state (see report)" >&2
    exit 5
done

cat <<EOF
RESULT=picked
NEW_BRANCH=$NEW_BRANCH
ONTO=$ONTO
PICKED=$PICKED
NEXT_STEPS_BEGIN
git push -u $REMOTE $NEW_BRANCH
gh pr create --base main --head $NEW_BRANCH   # fill the PR template
NEXT_STEPS_END
EOF
exit 0
