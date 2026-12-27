# hooks/ralph_extras.sh — Ralph Wiggum extension to the hpc-toolkit base hooks.
#
# SOURCED (not executed) by the hpc-toolkit base hooks/pre-commit and
# hooks/pre-push via their source-if-present seam. It carries ONLY the
# Ralph-loop-specific phases; gitleaks / ruff / black / Pattern-A′ HPC-CI stay
# in the base. The base hooks set RALPH_HOOK_PHASE before sourcing; this file
# dispatches on it. A copy in a non-Ralph repo is harmless — every branch below
# is a strict no-op unless the Ralph context is actually present.
#
# Invariant: this file NEVER re-implements a base-hook phase. It only ADDS
# Ralph phases the base lacks. See ~/.claude/docs/ralph-toolkit-reference.md
# and specs/ralph_wiggum/hooks.md.
#
# NOTE (Phase 1): this is the initial extension carved from the analytic_signal_sst
# reference hooks. Phase 2 of the migration plan re-expresses asst's merged
# hooks as base + this extension and proves zero behaviour change against asst
# as the conformance oracle; the exact phase set may be refined there.

case "${RALPH_HOOK_PHASE:-}" in
  pre-commit)
    # No Ralph-GENERIC pre-commit phase. asst's additional pre-commit gates
    # (entropy scanner, SPEC-SEC §10.1 count auto-bump, U(1) equivariance,
    # sensitive-path lint) are PROJECT-domain per the §5 security split and
    # live in the project's own hooks/pre-commit, not in this toolkit.
    :
    ;;

  pre-push)
    # ── Forensic-ref allowlist (specs/ralph_wiggum forensic-ref-pushes) ──────
    # The supervisor publishes three write-only forensic ref classes to the
    # sandbox bare:
    #   refs/quarantine/*  refs/supervisor-logs/*  refs/sandbox-lock/*
    # A push whose refs are ALL forensic must skip the mid-tier gate — gating a
    # quarantined tip would discard the broken-state evidence we are preserving,
    # and a sandbox-lock push would pay a redundant Tier-2 run at supervisor
    # startup. If even one branch/tag ref rides along, fall through and let the
    # base gate run (fail-closed). Reads _PUSH_REFS_RAW[] buffered by the base.
    if [ "${#_PUSH_REFS_RAW[@]}" -gt 0 ]; then
        _ralph_all_forensic=true
        _ralph_any=false
        for _rline in "${_PUSH_REFS_RAW[@]}"; do
            [ -z "$_rline" ] && continue
            _ralph_any=true
            # Format: <local_ref> <local_sha> <remote_ref> <remote_sha>
            _rref=$(echo "$_rline" | awk '{print $3}')
            case "$_rref" in
                refs/quarantine/*|refs/supervisor-logs/*|refs/sandbox-lock/*) ;;
                *) _ralph_all_forensic=false ;;
            esac
        done
        unset _rline _rref
        if [ "$_ralph_any" = true ] && [ "$_ralph_all_forensic" = true ]; then
            echo "  [ralph] forensic-only push (quarantine/supervisor-logs/sandbox-lock) — skipping mid-tier gate"
            unset _ralph_all_forensic _ralph_any
            exit 0
        fi
        unset _ralph_all_forensic _ralph_any
    fi

    # ── L5a intra-sandbox external-push guard ────────────────────────────────
    # Inside the devcontainer sandbox the ONLY legitimate push target is the
    # sandbox bare (origin → /sandbox-remote, plus the `sandbox` remote). Block
    # a push aimed at any other remote so container-side credentials / exfil
    # paths stay closed. On the host this is inert — the guard only arms under
    # BRAINSMASH_HOST_PROFILE=devcontainer.
    if [ "${BRAINSMASH_HOST_PROFILE:-}" = "devcontainer" ]; then
        case "${_PUSH_REMOTE_NAME:-}" in
            origin|sandbox|/sandbox-remote|"") ;;   # the in-sandbox bare bridge
            *)
                echo "✗ [ralph] external push blocked from devcontainer sandbox (remote='${_PUSH_REMOTE_NAME}')." >&2
                echo "  Inside the sandbox push only to origin (=/sandbox-remote); publish from the host." >&2
                exit 1
                ;;
        esac
    fi
    ;;
esac
