#!/bin/bash
# hpc/lib_origin_bind.sh — bind an hpc-ci status to a sha that origin actually holds.
#
# Sourced (not executed) by hpc/ci_pr.sh and by hooks/pre-push's docs-only fast path,
# so the "did this sha land on origin?" question has ONE answer in the toolkit (DRY).
# Bash 3.2 compatible: both callers run on the MacBook under /bin/bash.
#
# Why bounded (2026-11-03, R1 fix round 1): a bare `git ls-remote origin` has no
# time limit. A stalled ssh/https transport (or a credential prompt in a nohup'd job)
# hangs the background auto-fire indefinitely instead of reporting "could not verify"
# within the documented bound. Every origin query here goes through ci_bounded.
#
# Tunables (environment):
#   CI_PR_AWAIT_ORIGIN_TRIES  polls before giving up            (default 15)
#   CI_PR_AWAIT_ORIGIN_SLEEP  seconds between polls             (default 2)
#   CI_PR_ORIGIN_TIMEOUT      seconds allowed per origin query  (default 20)
#   CI_PR_AWAIT_PUSH_PID      pid of the `git push` that delivers the sha (set by
#                             hooks/pre-push to its $PPID). When set, polling starts
#                             only after that process exits, so the window measures
#                             "after the push finished", not "while the pack uploads".
#   CI_PR_AWAIT_PUSH_MAX      seconds to wait for that pid          (default 900)
# Worst case for ci_await_origin_sha: PUSH_MAX + TRIES × (TIMEOUT + SLEEP) seconds.

# A credential prompt must never block a background job; fail the query instead.
export GIT_TERMINAL_PROMPT=0

# ci_bounded <secs> <cmd> [args…]
#   Run <cmd> with a wall-clock limit. Returns <cmd>'s rc, or 124 on timeout
#   (the coreutils `timeout` convention; macOS ships no `timeout`).
#   The watchdog's stdio goes to /dev/null so a $(…) capture of <cmd> is not held
#   open by the watchdog's sleep after <cmd> finishes.
ci_bounded() {
    local _secs="$1"; shift
    "$@" &
    local _pid=$!
    ( sleep "$_secs" && kill -TERM "$_pid" ) >/dev/null 2>&1 </dev/null &
    local _wd=$!
    local _rc=0
    wait "$_pid" || _rc=$?
    # Stop the watchdog: kill its sleep first, so it exits without killing <cmd>'s pid.
    pkill -P "$_wd" sleep 2>/dev/null || true
    kill "$_wd" 2>/dev/null || true
    wait "$_wd" 2>/dev/null || true
    # 143 = 128+SIGTERM: our watchdog fired (or <cmd> was TERMed some other way).
    [ "$_rc" -eq 143 ] && _rc=124
    return "$_rc"
}

# ci_origin_head <branch>
#   Print origin's sha for refs/heads/<branch> ("" when the branch is absent).
#   Returns 0 when origin answered (absent included), non-zero when it could not be
#   queried at all (unreachable, auth failure, timeout → 124).
ci_origin_head() {
    local _out _rc=0
    _out="$(ci_bounded "${CI_PR_ORIGIN_TIMEOUT:-20}" \
        git ls-remote origin "refs/heads/$1" 2>/dev/null)" || _rc=$?
    [ "$_rc" -eq 0 ] || return "$_rc"
    printf '%s\n' "$_out" | awk 'NR==1{print $1}'
}

# ci_await_origin_sha <branch> <sha> [<origin-before>]
#   Poll origin until refs/heads/<branch> == <sha>. <origin-before> is what origin held
#   before the push (pre-push stdin field 4; all-zeros = branch absent). When it is
#   omitted, the first value origin reports is taken as the baseline.
#   Outputs for the caller: CI_AWAIT_SEEN (last value origin reported; "" = absent or
#   never answered), CI_AWAIT_BASE (the baseline), CI_AWAIT_TRIES, and
#   CI_AWAIT_PUSH_DONE (true when CI_PR_AWAIT_PUSH_PID was set and that push exited
#   before polling began).
#   Returns (absent is not passing; "not seen yet" is not "rejected"):
#     0  LANDED: origin holds <sha> on <branch>
#     2  REFUSED: origin answered and <sha> definitively did not land. Either origin
#        moved to a DIFFERENT commit, or the push is known to have finished
#        (CI_AWAIT_PUSH_DONE) and origin still holds the baseline (a rejected push)
#     5  COULD NOT VERIFY: origin never answered (unreachable / timed out)
#     6  NOT OBSERVED: origin still holds the baseline when the window ran out, and
#        nothing says the push has finished. It may still be uploading, or it may have
#        been refused server-side; the two cannot be told apart here
# shellcheck disable=SC2034  # CI_AWAIT_* are outputs for the caller
ci_await_origin_sha() {
    local _branch="$1" _sha="$2"
    local _tries="${CI_PR_AWAIT_ORIGIN_TRIES:-15}" _sleep="${CI_PR_AWAIT_ORIGIN_SLEEP:-2}"
    local _i=0 _queried=false _head _have_base=false _base=""
    if [ "$#" -ge 3 ]; then
        _have_base=true; _base="$3"
        [ "$_base" = "0000000000000000000000000000000000000000" ] && _base=""
    fi
    CI_AWAIT_SEEN=""; CI_AWAIT_BASE="$_base"; CI_AWAIT_TRIES="$_tries"; CI_AWAIT_PUSH_DONE=false
    # Let the delivering push finish first (bash 3.2: no `wait` on a non-child; poll).
    if [ -n "${CI_PR_AWAIT_PUSH_PID:-}" ]; then
        local _w=0 _max="${CI_PR_AWAIT_PUSH_MAX:-900}"
        while kill -0 "$CI_PR_AWAIT_PUSH_PID" 2>/dev/null && [ "$_w" -lt "$_max" ]; do
            sleep 1; _w=$((_w + 1))
        done
        kill -0 "$CI_PR_AWAIT_PUSH_PID" 2>/dev/null || CI_AWAIT_PUSH_DONE=true
    fi
    while [ "$_i" -lt "$_tries" ]; do
        if _head="$(ci_origin_head "$_branch")"; then
            _queried=true
            CI_AWAIT_SEEN="$_head"
            [ "$_head" = "$_sha" ] && return 0
            if [ "$_have_base" = "false" ]; then _have_base=true; _base="$_head"; CI_AWAIT_BASE="$_head"; fi
        fi
        _i=$((_i + 1))
        if [ "$_i" -lt "$_tries" ] && [ "$_sleep" != "0" ]; then sleep "$_sleep"; fi
    done
    [ "$_queried" = "true" ] || return 5
    [ "$CI_AWAIT_SEEN" != "$_base" ] && return 2
    [ "$CI_AWAIT_PUSH_DONE" = "true" ] && return 2
    return 6
}
