#!/usr/bin/env bash
################################################################################
# pattern-a-doctor.sh — report a project's Pattern A′ state (read-only).
#
# Spec: claude-infra specs/SPEC_pattern_a_onboarding.md §2.
#
# Usage:
#   pattern-a-doctor.sh --session-start   compact block for the SessionStart hook;
#                                         always exit 0; silent outside a git work tree
#   pattern-a-doctor.sh [--full]          human report; --full adds GitHub/remote checks
#                                         and exits 1 when any ⛔ is found
#   pattern-a-doctor.sh --format kv       KEY=VALUE lines (tests, scripts)
#   -C <path>                             inspect <path> instead of $PWD
#
# Findings: ✅ fine · ⚠️ attention · ⛔ rule broken. Never modifies anything.
# PATTERN_A_TOOLKIT_DIR overrides where the current toolkit VERSION is read (tests).
################################################################################
set -uo pipefail

MODE=report; FORMAT=human; FULL=0; DIR="$PWD"
while [ $# -gt 0 ]; do
    case "$1" in
        --session-start) MODE=session; shift ;;
        --full) FULL=1; shift ;;
        --format) FORMAT="${2:?--format requires kv|human}"; shift 2 ;;
        --format=*) FORMAT="${1#--format=}"; shift ;;
        -C) DIR="${2:?-C requires a path}"; shift 2 ;;
        -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
        *) echo "pattern-a-doctor: unknown argument: $1" >&2; exit 2 ;;
    esac
done

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
TK_DIR="${PATTERN_A_TOOLKIT_DIR:-$SELF_DIR/../hpc-toolkit}"

TOP=$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null) || exit 0
GITDIR=$(git -C "$TOP" rev-parse --absolute-git-dir 2>/dev/null)
PRIMARY=$(git -C "$TOP" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')
[ -n "$PRIMARY" ] || PRIMARY="$TOP"
ROLE=primary; case "$GITDIR" in */worktrees/*) ROLE=seat ;; esac
BRANCH=$(git -C "$TOP" branch --show-current 2>/dev/null); BRANCH="${BRANCH:-(detached)}"

PATTERN_A=0; [ -f "$PRIMARY/hpc/project.conf" ] && PATTERN_A=1

# Default branch and primary state: the guard is the single implementation.
PB="$PRIMARY/hpc/primary_branch_guard.sh"; [ -f "$PB" ] || PB="$TK_DIR/bin/primary_branch_guard.sh"
PRIMARY_BRANCH=""; DEFAULT_BRANCH=""; PRIMARY_ON_DEFAULT=1
if [ -f "$PB" ]; then
    ST=$(bash "$PB" --status -C "$PRIMARY" 2>/dev/null)
    PRIMARY_BRANCH=$(printf '%s\n' "$ST" | sed -n 's/^PRIMARY_BRANCH=//p')
    DEFAULT_BRANCH=$(printf '%s\n' "$ST" | sed -n 's/^DEFAULT_BRANCH=//p')
    PRIMARY_ON_DEFAULT=$(printf '%s\n' "$ST" | sed -n 's/^PRIMARY_ON_DEFAULT=//p')
fi

# Worktrees held by another live Claude session (same lock file as worktree-session-lock.sh).
ME="${CLAUDE_CODE_SESSION_ID:-}"; HOST=$(hostname 2>/dev/null)
LIVE_SEATS=0; LIVE_NAMES=""
while IFS= read -r wt; do
    g=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || continue
    lock="$g/claude-session.lock"; [ -f "$lock" ] || continue
    sid=$(sed -n 's/^SESSION_ID=//p' "$lock" | head -1); [ -n "$sid" ] || sid=$(sed -n 's/^OWNER=//p' "$lock" | head -1)
    pid=$(sed -n 's/^PID=//p' "$lock" | head -1); h=$(sed -n 's/^HOSTNAME=//p' "$lock" | head -1)
    [ -n "$sid" ] && [ "$sid" != "$ME" ] || continue
    [ -z "$h" ] || [ "$h" = "$HOST" ] || continue
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    kill -0 "$pid" 2>/dev/null || continue
    [ "$wt" = "$TOP" ] && continue
    LIVE_SEATS=$((LIVE_SEATS + 1)); LIVE_NAMES="$LIVE_NAMES $(basename "$wt")"
done < <(git -C "$TOP" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')

# Provenance marker: one parser shared with hpc-toolkit-sync.sh. A hand-ported hpc/ is
# never "behind" the toolkit — it is reconciled per file, so no full-sync hint for it.
MARKER="$PRIMARY/hpc/.hpc_toolkit_version"
# shellcheck source=../hpc-toolkit/lib/toolkit_marker.sh
source "$SELF_DIR/../hpc-toolkit/lib/toolkit_marker.sh"
tkm_read "$MARKER"
TOOLKIT_PROJECT="$TKM_VERSION"
TOOLKIT_CURRENT=$(cat "$TK_DIR/VERSION" 2>/dev/null || true)
TOOLKIT_MODE="$TKM_MODE"; [ "$TKM_STATE" = valid ] || TOOLKIT_MODE="$TKM_STATE"
TOOLKIT_DRIFT=0
[ "$PATTERN_A" = 1 ] && [ "$TOOLKIT_MODE" = toolkit ] && [ -n "$TOOLKIT_CURRENT" ] \
    && [ "$TOOLKIT_PROJECT" != "$TOOLKIT_CURRENT" ] && TOOLKIT_DRIFT=1
# Files the marker says are byte-identical to a toolkit release, but no longer are.
N_FORKED="$TKM_N_FORKED"; TRACKED_EDITED=""
if [ "$PATTERN_A" = 1 ] && [ "$TKM_STATE" = valid ]; then
    while IFS=$'\t' read -r f v; do
        case "$v" in toolkit@*:*) ;; *) continue ;; esac
        [ -f "$PRIMARY/hpc/$f" ] && [ "$(tkm_sha256 "$PRIMARY/hpc/$f")" = "${v##*:}" ] && continue
        TRACKED_EDITED="$TRACKED_EDITED $f"
    done < <(tkm_list_files "$MARKER")
fi
N_TRACKED_EDITED=$(printf '%s' "$TRACKED_EDITED" | wc -w | tr -d ' ')

# Repo-level setting only: a global core.hooksPath (the user's ~/.config/git/hooks dispatcher)
# chains to .git/hooks, never to the project's hooks/, so it does not count.
HP=$(git -C "$TOP" config --worktree --get core.hooksPath 2>/dev/null \
     || git -C "$TOP" config --local --get core.hooksPath 2>/dev/null || true)
case "$HP" in "") HOOKS_MODE=unset ;; /*) HOOKS_MODE=absolute ;; *) HOOKS_MODE=relative ;; esac
HOOK_GUARD=0; grep -q 'primary_branch_guard' "$TOP/hooks/pre-commit" 2>/dev/null && HOOK_GUARD=1
REFS_IGNORED=0; git -C "$TOP" check-ignore -q refs/pdf/x.pdf 2>/dev/null && REFS_IGNORED=1

# ── Findings ─────────────────────────────────────────────────────────────────
N_STOP=0; N_WARN=0; LINES=()
_ok()   { LINES+=("✅ $1"); }
_warn() { LINES+=("⚠️ $1"); N_WARN=$((N_WARN + 1)); }
_stop() { LINES+=("⛔ $1"); N_STOP=$((N_STOP + 1)); }

if [ "$PATTERN_A" = 0 ]; then
    _warn "Pattern A′ not adopted (no hpc/project.conf). Every project supports it: run /project-init --adopt"
else
    _ok "Pattern A′ adopted; this is the $ROLE on '$BRANCH'"
    if [ "$PRIMARY_ON_DEFAULT" = 0 ]; then
        _stop "primary clone is on '$PRIMARY_BRANCH', not '$DEFAULT_BRANCH' — seats run its hooks; move it (see primary_branch_guard.sh)"
    fi
    case "$HOOKS_MODE" in
        unset)    _stop "core.hooksPath unset: no project hooks run (git config core.hooksPath hooks)" ;;
        absolute) _warn "core.hooksPath is absolute ($HP): every seat runs the primary's hooks; prefer 'hooks'" ;;
    esac
    [ "$HOOK_GUARD" = 1 ] || _warn "hooks/pre-commit does not call hpc/primary_branch_guard.sh"
    case "$TOOLKIT_MODE" in
        toolkit)
            [ "$TOOLKIT_DRIFT" = 1 ] && _warn "toolkit ${TOOLKIT_PROJECT} behind ${TOOLKIT_CURRENT} (hpc-toolkit-sync.sh --dry-run first)" ;;
        hand-ported)
            [ -n "$TOOLKIT_CURRENT" ] && [ "$TOOLKIT_PROJECT" != "$TOOLKIT_CURRENT" ] \
                && LINES+=("ℹ️ hpc/ hand-ported ($N_FORKED forked), reconciled against ${TOOLKIT_PROJECT:-nothing}; toolkit is ${TOOLKIT_CURRENT} — reconcile per file (--only), never a full sync") ;;
        absent)
            _warn "no hpc/.hpc_toolkit_version: provenance unknown — record mode=hand-ported or the installed version; do NOT full-sync" ;;
        invalid)
            _warn "hpc/.hpc_toolkit_version unparseable (${TKM_ERROR}); sync will refuse until fixed" ;;
    esac
    [ "$N_TRACKED_EDITED" -gt 0 ] \
        && _warn "hpc/ edited since synced from toolkit:${TRACKED_EDITED} — mark forked or re-sync with --only"
fi
[ "$REFS_IGNORED" = 1 ] || _warn "refs/ is not in .gitignore (reference PDFs must never be committed)"
[ "$LIVE_SEATS" -gt 0 ] && LINES+=("ℹ️ live sessions hold:$LIVE_NAMES — write only in your own worktree")

if [ "$FULL" = 1 ] && [ "$PATTERN_A" = 1 ]; then
    ORIGIN=$(git -C "$TOP" remote get-url origin 2>/dev/null || true)
    if [ -z "$ORIGIN" ]; then
        _warn "no origin remote (GitHub control plane): /project-init --adopt --github <owner/name>"
    else
        SLUG=$(printf '%s' "$ORIGIN" | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')
        P=$(gh api "repos/$SLUG/branches/${DEFAULT_BRANCH:-main}/protection" 2>/dev/null || true)
        if [ -z "$P" ]; then
            _warn "no branch protection on ${DEFAULT_BRANCH:-main} (after the first green hpc-ci)"
        else
            printf '%s' "$P" | grep -q '"hpc-ci"' || _stop "branch protection does not require hpc-ci"
            printf '%s' "$P" | grep -q '"strict":true' && _stop "branch protection is strict; Pattern A′ requires non-strict"
        fi
    fi
    for r in chpc ris; do git -C "$TOP" remote get-url "$r" >/dev/null 2>&1 || _warn "no '$r' remote (bash hpc/setup_remotes.sh)"; done
fi

if [ "$FORMAT" = kv ]; then
    printf '%s\n' "IN_GIT=1" "PATTERN_A=$PATTERN_A" "ROLE=$ROLE" "BRANCH=$BRANCH" \
        "PRIMARY=$PRIMARY" "PRIMARY_BRANCH=$PRIMARY_BRANCH" "DEFAULT_BRANCH=$DEFAULT_BRANCH" \
        "PRIMARY_ON_DEFAULT=$PRIMARY_ON_DEFAULT" "LIVE_SEATS=$LIVE_SEATS" \
        "TOOLKIT_PROJECT=$TOOLKIT_PROJECT" "TOOLKIT_CURRENT=$TOOLKIT_CURRENT" \
        "TOOLKIT_DRIFT=$TOOLKIT_DRIFT" "TOOLKIT_MODE=$TOOLKIT_MODE" "N_FORKED=$N_FORKED" \
        "N_TRACKED_EDITED=$N_TRACKED_EDITED" "HOOKS_MODE=$HOOKS_MODE" "HOOK_GUARD=$HOOK_GUARD" \
        "REFS_IGNORED=$REFS_IGNORED" "N_STOP=$N_STOP" "N_WARN=$N_WARN"
else
    echo "Pattern A′: $N_STOP ⛔, $N_WARN ⚠️ — $(basename "$PRIMARY") ($ROLE, $BRANCH)"
    for l in "${LINES[@]}"; do echo "  $l"; done | head -11
fi

[ "$MODE" = session ] && exit 0
[ "$FULL" = 1 ] && [ "$N_STOP" -gt 0 ] && exit 1
exit 0
