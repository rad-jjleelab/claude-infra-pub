#!/usr/bin/env bash
# worktree-commit-scan.sh — emit a parseable list of candidate files for
# semi-automated commit inside a secondary worktree. Read-only; does not
# mutate the index or working tree.
#
# Usage: worktree-commit-scan.sh
#
# Output format (stdout):
#   HEADER block with context (WT_PATH, BRANCH, IS_SECONDARY, REMOTE_TOPO)
#   FILE_BEGIN / FILE_END blocks, one per candidate file:
#     STATUS       — two-char porcelain code (M , A , D , ??, MM, etc.)
#     PATH         — repo-relative path
#     OLD_PATH     — pre-rename path (only set on renames; empty otherwise)
#     KIND         — tracked_modified | tracked_deleted | untracked | renamed
#                  | tracked_added_staged
#     ADDED        — lines added (numstat; "-" for binary)
#     REMOVED      — lines removed (numstat; "-" for binary)
#     RISK         — high | low — see _classify_risk() below.
#                    "high" covers paths whose accidental commit can ship
#                    behavior changes, compromise security, or break the
#                    build (src/, tests/, scripts/, hpc/, slurm/, .github/,
#                    .claude/, root-level build/config files).
#                    "low" covers documentation, specs, and similarly safe
#                    text-only content. Consumers (e.g. /worktree-commit
#                    --fast) use this to gate fast-mode commits.
#     HUNK_HEADER  — first @@ hunk header incl. enclosing function, when present
#     PREVIEW      — up to PREVIEW_LINES lines of first-diff context (stripped)
#
# Exit codes:
#   0  success
#   1  not inside a git work tree
#   2  invoked from the primary worktree (must run inside a secondary)
#   3  a different live Claude session owns this worktree (commit would race
#      its index — the c230d6c-class incident). Override: WORKTREE_COMMIT_FORCE=1

set -euo pipefail

PREVIEW_LINES="${WORKTREE_COMMIT_SCAN_PREVIEW_LINES:-6}"

# Context ----------------------------------------------------------------
WT_PATH=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "ERROR: not inside a git repository" >&2
    exit 1
}

# Determine whether we are inside a secondary. The helper refuses when
# run from the primary to prevent accidental commits landing on main.
PRIMARY_PATH=""
while IFS= read -r line; do
    case "$line" in
        "worktree "*) PRIMARY_PATH="${line#worktree }"; break ;;
    esac
done < <(git worktree list --porcelain)

IS_SECONDARY=1
if [ "$WT_PATH" = "$PRIMARY_PATH" ]; then
    IS_SECONDARY=0
    echo "ERROR: worktree-commit must run inside a secondary worktree" >&2
    echo "ERROR: current path is the primary ($WT_PATH)" >&2
    echo "ERROR: secondaries are created via /worktree-push" >&2
    exit 2
fi

# Session-lock guard. Refuse to scan/commit when a DIFFERENT live Claude
# session owns this worktree — committing from a non-owning session is exactly
# the cross-session `git add` race (c230d6c) the worktree workflow exists to
# prevent. Self-owned / free / stale all proceed. Override:
# WORKTREE_COMMIT_FORCE=1.
LOCK_SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-session-lock.sh"
SESSION_LOCK="unchecked"
if [ -x "$LOCK_SCRIPT" ]; then
    if LOCK_OUT=$(bash "$LOCK_SCRIPT" check --quiet 2>/dev/null); then
        SESSION_LOCK=$(printf '%s\n' "$LOCK_OUT" | sed -n 's/^STATE=//p' | head -1)
    else
        SESSION_LOCK="conflict"
        if [ "${WORKTREE_COMMIT_FORCE:-0}" != "1" ]; then
            echo "ERROR: another live Claude session owns this worktree — refusing to commit" >&2
            printf '%s\n' "$LOCK_OUT" \
                | sed -n 's/^OWNER=/  owner=/p; s/^SESSION_ID=/  session=/p; s/^PID=/  pid=/p' >&2
            echo "ERROR: close that session, or override with WORKTREE_COMMIT_FORCE=1" >&2
            exit 3
        fi
        echo "WARNING: WORKTREE_COMMIT_FORCE=1 — proceeding despite a live foreign session lock" >&2
    fi
fi

BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "(detached)")

# Remote topology — useful so the slash command can warn "this branch
# has an upstream, a commit here will be pushed if you later run /commit".
UPSTREAM="none"
if UP=$(git rev-parse --abbrev-ref HEAD@{u} 2>/dev/null); then
    UPSTREAM="$UP"
fi

cat <<EOF
HEADER_BEGIN
WT_PATH=$WT_PATH
PRIMARY_PATH=$PRIMARY_PATH
BRANCH=$BRANCH
IS_SECONDARY=$IS_SECONDARY
UPSTREAM=$UPSTREAM
PREVIEW_LINES=$PREVIEW_LINES
SESSION_LOCK=$SESSION_LOCK
HEADER_END
EOF

# Build the candidate list from porcelain v1. We emit one block per
# candidate. Paths that contain spaces or non-ASCII work because we
# read them line-by-line without further splitting.
#
# porcelain v1 codes we care about (first two chars):
#   " M" / "M " / "MM" / "AM"  — tracked modified / staged
#   "A "                        — staged add (new file in index)
#   "D " / " D"                 — deleted
#   "R "                        — renamed
#   "??"                        — untracked
#   "!!"                        — ignored (we skip)
#
# We intentionally list ALL of them, staged or not, so the user can see
# the full picture. The slash command will stage anything not already
# staged before committing.

# Helper: look up per-file numstat against HEAD. bash 3.2-safe (no
# associative arrays). We re-invoke git per file because the scan is
# bounded by the worktree's changed-file count (typically << 100), and
# one extra git call per file is cheaper than maintaining parallel
# arrays by hand.
numstat_for() {
    local p="$1"
    git diff --numstat HEAD -- "$p" 2>/dev/null | awk 'NR==1 {print $1"\t"$2; exit}'
}

# Per-path risk classification consumed by /worktree-commit --fast.
# Returns "high" for paths whose accidental commit could ship behavior
# changes, compromise security, or break the build. Returns "low" for
# documentation / spec / similarly safe content.
#
# Path semantics: $1 is a repo-relative path as porcelain reports it
# (forward slashes, no leading "./"). For renames, the caller has
# already updated $path to the NEW path before invoking us, so the
# classification reflects where the file is going to live.
#
# Defaults are PERMISSIVE: paths that match no high-risk pattern are
# "low". New directories that should be high-risk must be added to
# the case below explicitly. The /worktree-commit --fast contract
# notes this and recommends adding patterns rather than relying on
# default classification to be conservative.
_classify_risk() {
    local p="$1"
    case "$p" in
        # Directory prefixes — behavior, security, and build infra.
        src/*|tests/*|scripts/*|hpc/*|slurm/*|.github/*|.claude/*)
            echo "high"; return ;;
        # Root-level build / config files.
        pyproject.toml|package.json|Cargo.toml|go.mod|go.sum)
            echo "high"; return ;;
        .gitignore|.gitleaks.toml|.pre-commit-config.yaml|.secrets.baseline)
            echo "high"; return ;;
        # Anything env-like, anywhere in the tree.
        .env|.env.*|*/.env|*/.env.*)
            echo "high"; return ;;
        # Anything resembling a credential, anywhere in the tree.
        *credentials*|*.key|*.pem|*.p12|*.pfx)
            echo "high"; return ;;
    esac
    echo "low"
}

while IFS= read -r porcelain_line; do
    # porcelain v1: first two chars are status code, then a space, then path.
    status="${porcelain_line:0:2}"
    path="${porcelain_line:3}"

    # Skip empty and ignored
    [ -z "$status" ] && continue
    [ "$status" = "!!" ] && continue

    # Rename format: "R  old -> new"  (porcelain v1 with -z is cleaner,
    # but we want human-readable. Split on the arrow.)
    if [ "${status:0:1}" = "R" ]; then
        old_path="${path%% -> *}"
        new_path="${path##* -> }"
        path="$new_path"
        kind="renamed"
    else
        old_path=""
        kind=""
    fi

    # Strip any surrounding quotes git adds for non-ASCII paths.
    path="${path#\"}"
    path="${path%\"}"

    ns=$(numstat_for "$path")
    added="${ns%%$'\t'*}"
    removed="${ns##*$'\t'}"
    [ -z "$added" ] && added=0
    [ -z "$removed" ] && removed=0
    hunk_header=""
    preview=""

    case "$status" in
        "??")
            kind="untracked"
            if [ -f "$path" ]; then
                # Line count is the "added" magnitude for new files.
                added=$(wc -l < "$path" | tr -d ' ')
                removed=0
                # Preview: first PREVIEW_LINES of the file itself.
                preview=$(head -n "$PREVIEW_LINES" "$path" 2>/dev/null || true)
            else
                added=0
                removed=0
            fi
            ;;
        "D "|" D")
            kind="tracked_deleted"
            # Show the first few lines of the HEAD version for context.
            preview=$(git show "HEAD:$path" 2>/dev/null | head -n "$PREVIEW_LINES" || true)
            ;;
        "A ")
            kind="${kind:-tracked_added_staged}"
            # Staged adds: diff from /dev/null, show cached content.
            diff_text=$(git diff --cached -U0 -- "$path" 2>/dev/null || true)
            hunk_header=$(echo "$diff_text" | grep -m1 '^@@' || true)
            preview=$(echo "$diff_text" | grep -E '^[+-][^+-]' | head -n "$PREVIEW_LINES" || true)
            ;;
        *)
            kind="${kind:-tracked_modified}"
            # Diff against HEAD so we pick up both staged and unstaged changes.
            diff_text=$(git diff HEAD -U0 -- "$path" 2>/dev/null || true)
            if [ -z "$diff_text" ]; then
                # Fallback: staged-only diff (e.g., for renames with no content change).
                diff_text=$(git diff --cached -U0 -- "$path" 2>/dev/null || true)
            fi
            hunk_header=$(echo "$diff_text" | grep -m1 '^@@' || true)
            preview=$(echo "$diff_text" | grep -E '^[+-][^+-]' | head -n "$PREVIEW_LINES" || true)
            ;;
    esac

    # Classify risk against the new path (renames already updated $path
    # to the destination). Consumers see this as RISK= and gate fast-mode
    # commits on it.
    risk=$(_classify_risk "$path")

    # Emit the file block. Use a fixed marker to delimit PREVIEW content,
    # since the preview itself may contain '=' or key-like lines.
    cat <<EOF
FILE_BEGIN
STATUS=$status
PATH=$path
OLD_PATH=$old_path
KIND=$kind
ADDED=$added
REMOVED=$removed
RISK=$risk
HUNK_HEADER=$hunk_header
PREVIEW_BEGIN
$preview
PREVIEW_END
FILE_END
EOF

done < <(git status --porcelain=v1 2>/dev/null || true)
