#!/usr/bin/env bash
# Install git hooks from the version-controlled hooks/ directory.
# Usage: bash scripts/install_hooks.sh
#
# Primary mechanism (git >= 2.9): git config core.hooksPath hooks/
# Fallback (older git): copy hooks into .git/hooks/
#
# Per specs/ralph_wiggum/UPGRADE_PLAN.md §P3.3, the four hooks are:
#   pre-commit       — gitleaks + entropy + ruff (always present from P0)
#   pre-push         — Tier 2 + forensic-ref allowlist (P0 + P1.3)
#   post-commit      — host primary clone auto-syncs main/ralph/* to sandbox bare (P2)
#   post-checkout    — container clone audits HEAD movements (P2)
#
# Pre-P2, only the first two are present.  This script discovers what's
# actually in hooks/ and installs whatever it finds; missing P2 hooks
# produce an INFO line, but missing P0 hooks fail the install.

set -euo pipefail

# --dry-run: run the discovery + validation blocks WITHOUT installing
# (no `git config core.hooksPath` change, no `.git/hooks/*` writes).
# Lets CI invoke the validation block (§P3.3, lines below) as a
# parity check against `hooks/pre-commit` and `hooks/pre-push` without
# mutating the developer's clone. Closes the CI ↔ local-hook parity
# gap for the install_hooks.sh validation block — see
# `docs/known_issues.md` (2026-05-27 closure PR).
DRY_RUN=false
if [ "${1:-}" = "--dry-run" ]; then
    DRY_RUN=true
    shift
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
SRC_DIR="$REPO_ROOT/hooks"

# The canonical five-hook set for the Path A′ topology
# (specs/ralph_wiggum/supervisor.md §14 + UPGRADE_PLAN.md §P2.3 / §P3.3
# / §P3.gap-1).
#
# post-merge (added P3.gap-1): ensures the §10.1 security-count trail
# stays in lock-step with merged supervisor work. Without it, the
# parity test fails on every supervisor merge and requires a manual
# fixup commit (the eb2eb05/8511dbe pattern observed twice in 2026-05).
EXPECTED_HOOKS=(pre-commit pre-push post-commit post-checkout post-merge)

# ---------------------------------------------------------------------------
# Discovery + reporting
# ---------------------------------------------------------------------------

echo "── install_hooks.sh — Ralph Wiggum hook fleet ──"
echo "  source: $SRC_DIR"
echo

PRESENT=()
MISSING=()
for hook in "${EXPECTED_HOOKS[@]}"; do
    src="$SRC_DIR/$hook"
    if [ -f "$src" ]; then
        if [ ! -x "$src" ]; then
            echo "⚠ $hook present but not executable; chmod +x $src"
            chmod +x "$src"
        fi
        PRESENT+=("$hook")
    else
        MISSING+=("$hook")
    fi
done

echo "── present hooks (${#PRESENT[@]}/${#EXPECTED_HOOKS[@]}) ──"
for h in "${PRESENT[@]}"; do
    echo "  ✓ $h"
done

if [ ${#MISSING[@]} -gt 0 ]; then
    echo
    echo "── missing hooks (${#MISSING[@]}) ──"
    for h in "${MISSING[@]}"; do
        case "$h" in
            post-commit|post-checkout)
                echo "  • $h (P2 — Path A′ topology change; not yet landed; see specs/ralph_wiggum/UPGRADE_PLAN.md)"
                ;;
            *)
                echo "  ✗ $h (REQUIRED — should be in $SRC_DIR/)"
                ;;
        esac
    done
fi

# ---------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------

# Check git version for core.hooksPath support (introduced in git 2.9)
GIT_VERSION="$(git --version | sed 's/git version //')"
GIT_MAJOR="$(echo "$GIT_VERSION" | cut -d. -f1)"
GIT_MINOR="$(echo "$GIT_VERSION" | cut -d. -f2)"

echo
if [ "$DRY_RUN" = "true" ]; then
    echo "── --dry-run: skipping core.hooksPath / .git/hooks/ installation ──"
    echo "  (validation block below still runs — that's the parity check)"
elif [ "$GIT_MAJOR" -gt 2 ] || { [ "$GIT_MAJOR" -eq 2 ] && [ "$GIT_MINOR" -ge 9 ]; }; then
    # Primary mechanism: point git at the version-controlled hooks/
    # directory.  All four hooks become active automatically when added
    # to hooks/; no per-hook copy step needed.
    git config core.hooksPath hooks/
    echo "✓ core.hooksPath set to hooks/ (git $GIT_VERSION)"
    echo "  Hooks always in sync with the repository — no copy step needed."
    echo "  When P2 lands post-commit / post-checkout, drop them into hooks/"
    echo "  and they activate immediately on the next git operation."
else
    # Fallback for git < 2.9: copy each present hook into .git/hooks/.
    DST_DIR="$REPO_ROOT/.git/hooks"
    mkdir -p "$DST_DIR"
    echo "⚠ git $GIT_VERSION does not support core.hooksPath (requires >= 2.9)"
    echo "  Falling back to copy-based installation."
    echo

    for hook in "${PRESENT[@]}"; do
        src="$SRC_DIR/$hook"
        dst="$DST_DIR/$hook"
        cp "$src" "$dst"
        chmod +x "$dst"
        echo "  ✓ $hook installed"
    done
fi

# ---------------------------------------------------------------------------
# Validation (UPGRADE_PLAN.md §P3.3 — fail loudly on missing required hooks)
# ---------------------------------------------------------------------------

echo
echo "── validation ──"

REQUIRED_NOW=(pre-commit pre-push)
fail=0
for h in "${REQUIRED_NOW[@]}"; do
    case " ${PRESENT[*]} " in
        *" $h "*) ;;
        *) echo "✗ REQUIRED hook missing: $h"; fail=1 ;;
    esac
done

# Generic Ralph regression guard on pre-push:
#   - the forensic-ref allowlist (P1.3 / forensic-ref-pushes.md §4.2), which
#     under the base+extension seam lives in hooks/ralph_extras.sh.
# A future careless edit that drops it is exactly what this validator catches.
if [ -f "$SRC_DIR/pre-push" ]; then
    # The forensic-ref allowlist may live inline in pre-push (legacy) OR in
    # the ralph-toolkit extension hooks/ralph_extras.sh that pre-push sources
    # via the base+extension seam (migration plan Phase 1). Search the composed
    # hook system: pre-push plus its sourced extension when present.
    _FORENSIC_SRCS="$SRC_DIR/pre-push"
    [ -f "$SRC_DIR/ralph_extras.sh" ] && _FORENSIC_SRCS="$_FORENSIC_SRCS $SRC_DIR/ralph_extras.sh"
    if ! grep -qh 'refs/quarantine/\*|refs/supervisor-logs/\*' $_FORENSIC_SRCS; then
        echo "✗ pre-push (or hooks/ralph_extras.sh) is missing the forensic-ref allowlist (P1.3 / forensic-ref-pushes.md)"
        fail=1
    fi
    # sandbox-lock joined the forensic-ref allowlist after the supervisor's
    # set_sandbox_lock startup push was observed to silently fail under the
    # original gate (Tier-2 invocation on a 1-SHA-touching ref, swallowed
    # by `|| true`). Pin its presence so a future cleanup can't quietly
    # re-introduce the bug — finalize-side safety relies on the lock ref
    # actually appearing on the bare.
    if ! grep -qh 'refs/sandbox-lock/\*' $_FORENSIC_SRCS; then
        echo "✗ pre-push (or hooks/ralph_extras.sh) is missing refs/sandbox-lock/* in the forensic-ref allowlist"
        echo "  (without this, supervisor startup's set_sandbox_lock push fails silently)"
        fail=1
    fi
fi

# NOTE (ralph-toolkit generification): project-specific pre-push / post-merge
# validations — e.g. analytic_signal_sst's branch-keyed dedup stamp
# (BRANCH_SLUG), the SPEC-SEC §10.1 fast-path parity check, and the post-merge
# auto_bump_security_count.py invocation — are PROJECT-domain and are
# intentionally NOT validated by this toolkit installer (§5 security/DRY
# split). A project that wants such gates keeps its own
# scripts/install_hooks.sh with them appended after the generic block above.

if [ "$fail" -eq 0 ]; then
    echo "  ✓ all required hooks present and feature-complete"
else
    echo
    echo "✗ install_hooks.sh validation failed — fix the above and re-run."
    exit 1
fi

echo
echo "── bypass reminders ──"
echo "  git commit --no-verify   # skip pre-commit"
echo "  git push --no-verify     # skip pre-push (forensic refs auto-skip per forensic-ref-pushes.md §4.2)"
