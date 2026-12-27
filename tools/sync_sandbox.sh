#!/bin/bash
# sync_sandbox.sh — Synchronize a sandbox repo with its canonical PycharmProjects copy
#
# Usage: sync_sandbox.sh [--dry-run] [--force] [--sandbox PATH] [--target PATH]
#
#   --dry-run     Show what would happen without executing
#   --force       Skip devcontainer activity check
#   --sandbox     Sandbox repo path (default: auto-detected from .host-configs)
#   --target      Target repo path (default: ~/PycharmProjects/cortical-notebooks)
#
# Both repos must share the same origin remote. The script:
#   1. Auto-commits any dirty trees in both repos
#   2. Pushes sandbox → origin
#   3. Fetches + rebases target on origin/main
#   4. Pushes target → origin + hpc
#   5. Re-syncs sandbox from origin
#   6. Verifies both repos are at the same HEAD

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────

DRY_RUN=false
FORCE=false
SANDBOX=""
TARGET=""
BRANCH="main"

# ── Helpers ───────────────────────────────────────────────────────────────────

find_sandbox() {
    local candidate="$HOME/PycharmProjects/analytic_signal_sst/.host-configs/auxiliary-projects/cortical-notebooks"
    if [[ -d "$candidate/.git" ]]; then
        echo "$candidate"
    else
        echo "ERROR: Sandbox not found at $candidate" >&2
        exit 1
    fi
}

# Run a git command, or print it in dry-run mode.
# Usage: run_git <dir> <git-args...>
run_git() {
    local dir="$1"; shift
    if $DRY_RUN; then
        echo "   [DRY-RUN] git -C $dir $*"
    else
        git -C "$dir" "$@"
    fi
}

# Auto-commit if the working tree is dirty.
# Uses --no-verify because the sandbox's installed package may lag behind
# its source (chicken-and-egg: we need to sync before tests can pass).
# Stages tracked modified files + untracked files (respecting .gitignore).
# Prints [OK] or [SKIP] status line.
auto_commit() {
    local dir="$1"
    local label="$2"
    local status
    status="$(git -C "$dir" status --porcelain 2>/dev/null)"
    if [[ -n "$status" ]]; then
        local file_count
        file_count="$(echo "$status" | wc -l | tr -d ' ')"
        local msg="chore: pre-sync snapshot ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
        # Stage tracked modifications and deletions
        run_git "$dir" add -u
        # Stage new untracked files (respects .gitignore)
        run_git "$dir" add .
        run_git "$dir" commit --no-verify -m "$msg"
        echo "   [OK] ${label}: committed ${file_count} files"
    else
        echo "   [SKIP] ${label}: working tree clean"
    fi
}

# Check whether the devcontainer is running an active Claude Code agent.
# Returns 0 (safe) or 1 (blocked).
check_devcontainer_active() {
    local project_root="${SANDBOX%%/.host-configs/*}"
    if [[ -z "$project_root" || "$project_root" == "$SANDBOX" ]]; then
        # Sandbox path doesn't contain .host-configs — skip check
        return 0
    fi

    local cid
    cid="$(docker ps -q --filter "label=devcontainer.local_folder=$project_root" 2>/dev/null)"
    if [[ -z "$cid" ]]; then
        echo "   [OK] devcontainer not running"
        return 0
    fi

    # Check 1: git lock file indicates operation in progress
    if docker exec "$cid" test -f /workspace/.git/index.lock 2>/dev/null; then
        echo "   [BLOCKED] git operation in progress inside devcontainer (${cid:0:12})" >&2
        return 1
    fi

    # Check 2: active tool-execution processes spawned by Claude Code agent
    # Filter out idle interactive shells (stat column contains 'S' with '+' = foreground stopped)
    local tool_procs
    tool_procs="$(docker exec "$cid" ps -eo pid,stat,comm --no-headers 2>/dev/null \
        | awk '$3 ~ /^(bash|python|python3|git|conda|pip|pytest)$/ && $2 !~ /Ss\+/ && $2 !~ /T/' \
    )" || true
    if [[ -n "$tool_procs" ]]; then
        echo "   [BLOCKED] active tool processes in devcontainer (${cid:0:12}):" >&2
        echo "$tool_procs" | sed 's/^/      /' >&2
        return 1
    fi

    echo "   [OK] devcontainer idle (${cid:0:12})"
    return 0
}

# ── Argument parsing ─────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            ;;
        --force)
            FORCE=true
            ;;
        --sandbox)
            [[ -n "${2:-}" ]] || { echo "ERROR: --sandbox requires an argument" >&2; exit 1; }
            SANDBOX="$2"; shift
            ;;
        --target)
            [[ -n "${2:-}" ]] || { echo "ERROR: --target requires an argument" >&2; exit 1; }
            TARGET="$2"; shift
            ;;
        -h|--help)
            sed -n '2,/^$/s/^# \?//p' "$0"
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            echo "Usage: sync_sandbox.sh [--dry-run] [--force] [--sandbox PATH] [--target PATH]" >&2
            exit 1
            ;;
    esac
    shift
done

# Resolve defaults
SANDBOX="${SANDBOX:-$(find_sandbox)}"
TARGET="${TARGET:-$HOME/PycharmProjects/cortical-notebooks}"

# Validate paths
if [[ ! -d "$SANDBOX/.git" ]]; then
    echo "ERROR: Not a git repository: $SANDBOX" >&2
    exit 1
fi
if [[ ! -d "$TARGET/.git" ]]; then
    echo "ERROR: Not a git repository: $TARGET" >&2
    exit 1
fi

PROJECT_NAME="${TARGET##*/}"

# ── Main ──────────────────────────────────────────────────────────────────────

echo "━━ sync_sandbox: ${PROJECT_NAME} ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "   Sandbox: $SANDBOX"
echo "   Target:  $TARGET"
echo "   Branch:  $BRANCH"
$DRY_RUN && echo "   Mode:    DRY RUN"
$FORCE && echo "   Mode:    FORCE (skipping devcontainer check)"
echo ""

# Phase 0 — Check devcontainer activity
echo "==> Phase 0: Check devcontainer activity"
if $FORCE; then
    echo "   [SKIP] --force: skipping devcontainer check"
else
    if ! check_devcontainer_active; then
        echo ""
        echo "   Aborting. Use --force to override." >&2
        exit 1
    fi
fi
echo ""

# Phase 1 — Auto-commit dirty trees
echo "==> Phase 1: Auto-commit dirty trees"
auto_commit "$SANDBOX" "sandbox"
auto_commit "$TARGET" "target"
echo ""

# Phase 2 — Push sandbox to origin
# Uses --no-verify because the sandbox's pre-push hook tests against the
# installed package, which lags behind the sandbox source until sync completes.
echo "==> Phase 2: Push sandbox → origin"
if $DRY_RUN; then
    local_head="$(git -C "$SANDBOX" rev-parse HEAD)"
    remote_head="$(git -C "$SANDBOX" rev-parse "origin/$BRANCH" 2>/dev/null || echo "none")"
    if [[ "$local_head" == "$remote_head" ]]; then
        echo "   [SKIP] sandbox already up to date with origin"
    else
        echo "   [DRY-RUN] git -C $SANDBOX push --no-verify origin $BRANCH"
    fi
else
    push_output="$(git -C "$SANDBOX" push --no-verify origin "$BRANCH" 2>&1)" || {
        echo "   [FAIL] push to origin failed:" >&2
        echo "$push_output" | sed 's/^/   /' >&2
        exit 1
    }
    if echo "$push_output" | grep -q "Everything up-to-date"; then
        echo "   [SKIP] sandbox already up to date with origin"
    else
        echo "   [OK] pushed to origin"
    fi
fi
echo ""

# Phase 3 — Fetch + rebase in target
echo "==> Phase 3: Fetch + rebase in target"
if $DRY_RUN; then
    echo "   [DRY-RUN] git -C $TARGET fetch origin"
    echo "   [DRY-RUN] git -C $TARGET rebase origin/$BRANCH"
else
    git -C "$TARGET" fetch origin 2>/dev/null

    # Check if rebase is needed
    local_head="$(git -C "$TARGET" rev-parse HEAD)"
    remote_head="$(git -C "$TARGET" rev-parse "origin/$BRANCH")"

    if [[ "$local_head" == "$remote_head" ]]; then
        echo "   [SKIP] target already up to date"
    else
        if ! git -C "$TARGET" rebase "origin/$BRANCH" 2>/dev/null; then
            echo "   [FAIL] Rebase conflict. Conflicting files:" >&2
            git -C "$TARGET" diff --name-only --diff-filter=U 2>/dev/null | sed 's/^/      /' >&2
            git -C "$TARGET" rebase --abort 2>/dev/null
            echo "" >&2
            echo "   To resolve manually:" >&2
            echo "     cd $TARGET" >&2
            echo "     git rebase origin/$BRANCH" >&2
            echo "     # fix conflicts, then: git rebase --continue" >&2
            echo "     # re-run this script" >&2
            exit 1
        fi
        echo "   [OK] rebased on origin/$BRANCH"
    fi
fi
echo ""

# Phase 4 — Push target to origin + hpc
echo "==> Phase 4: Push target → origin + hpc"
for remote in origin hpc; do
    if $DRY_RUN; then
        echo "   [DRY-RUN] git -C $TARGET push $remote $BRANCH"
    else
        if git -C "$TARGET" remote get-url "$remote" >/dev/null 2>&1; then
            if git -C "$TARGET" push "$remote" "$BRANCH" 2>/dev/null; then
                echo "   [OK] $remote"
            else
                if [[ "$remote" == "hpc" ]]; then
                    echo "   [WARN] $remote: push failed (SSH unreachable?). Push manually later."
                else
                    echo "   [FAIL] $remote: push failed" >&2
                    exit 1
                fi
            fi
        else
            echo "   [SKIP] $remote: remote not configured"
        fi
    fi
done
echo ""

# Phase 5 — Re-sync sandbox
echo "==> Phase 5: Re-sync sandbox"
if $DRY_RUN; then
    echo "   [DRY-RUN] git -C $SANDBOX pull --rebase origin $BRANCH"
else
    pull_output="$(git -C "$SANDBOX" pull --rebase origin "$BRANCH" 2>&1)" || {
        echo "   [FAIL] pull --rebase failed in sandbox:" >&2
        echo "$pull_output" | sed 's/^/   /' >&2
        exit 1
    }
    if echo "$pull_output" | grep -q "Already up to date"; then
        echo "   [SKIP] sandbox already up to date"
    else
        echo "   [OK] sandbox synced"
    fi
fi
echo ""

# Phase 6 — Verify
echo "==> Phase 6: Verify"
if $DRY_RUN; then
    echo "   [DRY-RUN] would compare HEAD commits"
else
    sandbox_head="$(git -C "$SANDBOX" rev-parse HEAD)"
    target_head="$(git -C "$TARGET" rev-parse HEAD)"
    short_head="${target_head:0:7}"

    if [[ "$sandbox_head" == "$target_head" ]]; then
        echo "   [OK] both repos at ${short_head}"
    else
        echo "   [WARN] HEADs differ:"
        echo "      sandbox: ${sandbox_head:0:7}"
        echo "      target:  ${target_head:0:7}"
    fi

    echo ""
    echo "   Recent commits:"
    git -C "$TARGET" log --oneline -5 | sed 's/^/      /'
fi

echo ""
echo "━━ sync complete ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
