#!/usr/bin/env bash
# scripts/setup_sandbox_bridge.sh — one-time host-side setup for the
# Path A′ sandbox-clone topology.
#
# See specs/ralph_wiggum/supervisor.md §1.2 ([P4], [P10], [SB1]..[SB6]), §8.1,
# §10 Step 1.
#
# Creates ../<repo-basename>-sandbox.git as a bare repository and wires
# the host's primary clone with a `sandbox` remote that resolves to it.
# Idempotent; safe to re-run. Runs ONLY on the host (refuses inside the
# devcontainer).
#
# Exit codes:
#   0  success (whether or not changes were made)
#   1  wrong environment (inside container, no git, unwritable parent)
#   2  bare repo exists at expected path but is not a valid bare repo
#   3  sandbox remote exists with a URL that does not resolve to the
#      expected bare

set -euo pipefail

die() { echo "ERROR: $*" >&2; exit "${2:-1}"; }

# ---------- guards ----------
guard_not_in_container() {
    if [ "${BRAINSMASH_HOST_PROFILE:-}" = "devcontainer" ]; then
        die "refuse to run inside the devcontainer (sandbox cannot build its own bridge; see SPEC-SUP [SB1][SB4])"
    fi
}

guard_in_clone_root() {
    local toplevel
    toplevel="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    [ -n "$toplevel" ] || die "not inside a git work tree"
    [ "$toplevel" = "$PWD" ] || \
        die "run from the primary clone root: $toplevel (cwd: $PWD)"
}

# ---------- compute paths ----------
PRIMARY_CLONE="$PWD"
# Derive the repo identity from the MAIN working tree (via the common git dir)
# so this works identically from the main clone and from a linked worktree.
# A worktree's own basename is <repo>-<branch>, which would mis-name the bare
# (and break the devcontainer.json sandbox-bridge mount that expects
# ../<repo>-sandbox.git). PRIMARY_CLONE stays $PWD — the `sandbox` remote is
# added to the current repo's (shared) config either way.
_gc="$(git rev-parse --git-common-dir 2>/dev/null)"
case "$_gc" in /*) ;; *) _gc="$PWD/$_gc" ;; esac
MAIN_CLONE="$(cd "$(dirname "$_gc")" 2>/dev/null && pwd -P || echo "$PRIMARY_CLONE")"
REPO_NAME="$(basename "$MAIN_CLONE")"
PARENT_DIR="$(dirname "$MAIN_CLONE")"
BARE_REPO="$PARENT_DIR/${REPO_NAME}-sandbox.git"
REMOTE_NAME="sandbox"
# Store the sandbox remote with an absolute URL. Relative URLs like
# `../<repo>-sandbox.git` resolve against the invoking CWD, which breaks
# pushes from linked worktrees (e.g., review worktrees at
# `../<repo>-worktrees/<slug>-review/`) whose parent is `<repo>-worktrees/`,
# not the sibling of the primary clone. An absolute URL resolves identically
# from every worktree and the primary. The post-commit and supervisor-
# finalize tools both accept either form; standardizing on absolute keeps
# all callers working.
REMOTE_URL_ABSOLUTE="$BARE_REPO"

# ---------- bare repo ensure ----------
ensure_bare_repo() {
    if [ -d "$BARE_REPO" ]; then
        local is_bare
        is_bare="$(git -C "$BARE_REPO" config --get core.bare 2>/dev/null || echo)"
        [ "$is_bare" = "true" ] || die "$BARE_REPO exists but is not a bare repo" 2
        echo "bare repo already present: $BARE_REPO"
        return 0
    fi
    [ -w "$PARENT_DIR" ] || die "parent directory not writable: $PARENT_DIR"
    echo "creating bare repo: $BARE_REPO"
    git init --bare --initial-branch=main "$BARE_REPO" >/dev/null
    # Permit force-pushes on ralph/* (supervisor may rewind on quarantine),
    # forbid deletes of anything except refs/heads/ralph/* (finalize deletes
    # ralph branches after merge, which is fine).
    git -C "$BARE_REPO" config receive.denyNonFastForwards false
    git -C "$BARE_REPO" config receive.denyDeletes false
    # Small-repo GC defaults; this bare sees few objects per iteration.
    git -C "$BARE_REPO" config gc.auto 256
    # The bare is the sandbox's only remote. No signing of merges into it.
    git -C "$BARE_REPO" config transfer.fsckObjects true
}

# ---------- sandbox remote ensure ----------
_resolve_path() {
    # Resolve a possibly-relative URL to its absolute canonical path.
    # Works for filesystem paths only; non-fs URLs (ssh://...) return the
    # input unchanged so the equality check falls through to fail.
    local url="$1"
    case "$url" in
        /*|./*|../*)
            ( cd "$PRIMARY_CLONE" && cd "$(dirname "$url")" >/dev/null 2>&1 \
                && echo "$(pwd -P)/$(basename "$url")" ) || echo "$url"
            ;;
        *) echo "$url" ;;
    esac
}

ensure_sandbox_remote() {
    local existing
    existing="$(git remote get-url "$REMOTE_NAME" 2>/dev/null || true)"
    if [ -z "$existing" ]; then
        echo "adding remote: $REMOTE_NAME -> $REMOTE_URL_ABSOLUTE"
        git remote add "$REMOTE_NAME" "$REMOTE_URL_ABSOLUTE"
        return 0
    fi
    local resolved_existing resolved_expected
    resolved_existing="$(_resolve_path "$existing")"
    resolved_expected="$(cd "$BARE_REPO" && pwd -P)"
    if [ "$resolved_existing" != "$resolved_expected" ]; then
        die "remote '$REMOTE_NAME' already exists with URL: $existing (expected: $REMOTE_URL_ABSOLUTE)" 3
    fi
    # Upgrade relative-URL remotes to absolute so pushes from linked
    # worktrees resolve the same path as from the primary. Idempotent: a
    # remote already stored as an absolute path is left alone.
    if [ "$existing" != "$REMOTE_URL_ABSOLUTE" ]; then
        echo "upgrading remote URL: $existing -> $REMOTE_URL_ABSOLUTE"
        git remote set-url "$REMOTE_NAME" "$REMOTE_URL_ABSOLUTE"
    else
        echo "remote already configured: $REMOTE_NAME -> $existing"
    fi
}

# ---------- seed main ----------
seed_main() {
    if ! git rev-parse --verify --quiet main >/dev/null; then
        echo "warning: local 'main' branch does not exist; skipping seed"
        return 0
    fi
    echo "pushing main to $REMOTE_NAME ..."
    git push "$REMOTE_NAME" main
}

# ---------- summary ----------
print_summary() {
    local sandbox_head
    sandbox_head="$(git -C "$BARE_REPO" rev-parse --short refs/heads/main 2>/dev/null || echo '<no main yet>')"
    cat <<EOF

=== sandbox bridge ready ===
Primary clone : $PRIMARY_CLONE
Bare repo     : $BARE_REPO
Bare main     : $sandbox_head
Remote added  : $REMOTE_NAME  ($REMOTE_URL_ABSOLUTE)

Next steps:

  1. Each time 'main' advances on the host, push it to the sandbox so
     the container will see it on next rebuild. The post-commit hook
     does this automatically once installed:
       bash scripts/install_hooks.sh

  2. Open the devcontainer. On first create (and every rebuild, per
     the Path A′ ephemeral-workspace design) it clones from
     /sandbox-remote into a fresh /workspace volume.

  3. Inside the container, run the supervisor as usual:
       ./supervisor.sh --spec specs/<X>.md --dangerously-skip-permissions

  4. Observe from the host (read-only, while the supervisor runs):
       git fetch sandbox
       git log sandbox/ralph/<slug>

  5. Finalize on the host (MUST be run on the host, not in the container):
       ./supervisor-finalize.sh --spec specs/<X>.md --status
       ./supervisor-finalize.sh --spec specs/<X>.md --merge

To tear down the bridge (e.g., to re-seed from scratch):
  git remote remove sandbox
  rm -rf "$BARE_REPO"

EOF
}

main() {
    guard_not_in_container
    guard_in_clone_root
    ensure_bare_repo
    ensure_sandbox_remote
    seed_main
    print_summary
}

main "$@"
