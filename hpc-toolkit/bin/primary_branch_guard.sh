#!/usr/bin/env bash
################################################################################
# hpc/primary_branch_guard.sh — the primary clone stays on the default branch.
#
# Pattern A′ rule (analytic_signal_sst docs/engineering/multi_session_discipline.md,
# "Required worktree workflow" item 6: "The primary stays on main"). Every seat runs
# hooks and hpc/ helpers out of the PRIMARY's tree (core.hooksPath, worktree-land's
# $PRIMARY/hpc/...), so a primary parked on a feature branch runs that branch's
# logic for every seat, and invites seats to commit into it. vat2026, 2026-10-26:
# three cross-seat cherry-picks into an off-main primary; one missed the
# squash-merge. This script turns the advisory rule into a gate.
#
# Usage:
#   primary_branch_guard.sh [-C <path>]            check mode (pre-commit)
#   primary_branch_guard.sh --status [-C <path>]   KEY=VALUE report, always exit 0
#
# Check mode exits:
#   0  not a git repo, not the primary clone, primary on default, or overridden
#   3  this IS the primary clone and it is off the default branch (or detached)
#   2  usage error
# Override (one command only): ALLOW_PRIMARY_OFF_DEFAULT=1 git commit ...
#
# Default branch: $DEFAULT_BRANCH, else hpc/project.conf, else origin/HEAD,
# else main, else master.
################################################################################
set -uo pipefail

MODE=check
DIR="$PWD"
while [ $# -gt 0 ]; do
    case "$1" in
        --status) MODE=status; shift ;;
        -C) DIR="${2:?-C requires a path}"; shift 2 ;;
        -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
        *) echo "primary_branch_guard: unknown argument: $1" >&2; exit 2 ;;
    esac
done

TOP=$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null) || exit 0

_real() { (cd "$1" 2>/dev/null && pwd -P); }
GITDIR=$(_real "$(git -C "$TOP" rev-parse --absolute-git-dir 2>/dev/null)")
COMMON=$(cd "$TOP" && _real "$(git rev-parse --git-common-dir 2>/dev/null)")
IS_PRIMARY=0
[ -n "$GITDIR" ] && [ "$GITDIR" = "$COMMON" ] && IS_PRIMARY=1

PRIMARY=$(git -C "$TOP" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')
[ -n "$PRIMARY" ] || PRIMARY="$TOP"
PRIMARY_BRANCH=$(git -C "$PRIMARY" branch --show-current 2>/dev/null || true)

DEFAULT="${DEFAULT_BRANCH:-}"
case "$DEFAULT" in __*__) DEFAULT="" ;; esac
if [ -z "$DEFAULT" ] && [ -f "$PRIMARY/hpc/project.conf" ]; then
    # Subshell: read one variable without leaking the rest of project.conf.
    DEFAULT=$( unset DEFAULT_BRANCH; . "$PRIMARY/hpc/project.conf" >/dev/null 2>&1
               printf '%s' "${DEFAULT_BRANCH:-}" )
    case "$DEFAULT" in __*__) DEFAULT="" ;; esac
fi
if [ -z "$DEFAULT" ]; then
    if DB=$(git -C "$PRIMARY" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null); then
        DEFAULT="${DB##*/}"
    elif git -C "$PRIMARY" rev-parse --verify -q refs/heads/main >/dev/null 2>&1; then
        DEFAULT=main
    elif git -C "$PRIMARY" rev-parse --verify -q refs/heads/master >/dev/null 2>&1; then
        DEFAULT=master
    fi
fi

ON_DEFAULT=1
if [ -n "$DEFAULT" ] && [ "$PRIMARY_BRANCH" != "$DEFAULT" ]; then ON_DEFAULT=0; fi

if [ "$MODE" = status ]; then
    echo "IS_PRIMARY=$IS_PRIMARY"
    echo "PRIMARY=$PRIMARY"
    echo "PRIMARY_BRANCH=${PRIMARY_BRANCH:-(detached)}"
    echo "DEFAULT_BRANCH=$DEFAULT"
    echo "PRIMARY_ON_DEFAULT=$ON_DEFAULT"
    exit 0
fi

[ "$IS_PRIMARY" = 1 ] && [ "$ON_DEFAULT" = 0 ] || exit 0

if [ "${ALLOW_PRIMARY_OFF_DEFAULT:-0}" = 1 ]; then
    echo "⚠ primary_branch_guard: primary on '${PRIMARY_BRANCH:-(detached)}', not '$DEFAULT' — allowed by ALLOW_PRIMARY_OFF_DEFAULT=1" >&2
    exit 0
fi

B="${PRIMARY_BRANCH:-<branch>}"
cat >&2 <<EOF
✗ primary_branch_guard: the primary clone must stay on '$DEFAULT' (Pattern A′).
  This is the primary clone ($PRIMARY), currently on '${PRIMARY_BRANCH:-(detached HEAD)}'.
  Every seat runs hooks and hpc/ helpers from this tree, so work belongs in a
  secondary worktree, and changes reach '$DEFAULT' by PR.
  Move the branch out (nothing is lost; the branch keeps its commits):
    git switch $DEFAULT && git pull --ff-only origin $DEFAULT
    git worktree add ../$(basename "$PRIMARY")-$(printf '%s' "$B" | tr '/' '-') $B
  If you are a SECONDARY seat that ran 'git -C <primary> ...': don't; commit on
  your own branch and open a PR.
  One-shot override (operator only): ALLOW_PRIMARY_OFF_DEFAULT=1 git commit ...
EOF
exit 3
