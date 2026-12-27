#!/usr/bin/env bash
# worktree-session-lock.sh — deterministic per-working-tree Claude session lock.
#
# Motivation (analytic_signal_sst, 2026-06-04): two Claude Code sessions ran
# in the SAME worktree directory (`…-fix-known-issues`). They shared one git
# index, so one session's `git add`/`git commit` scooped the other's staged
# files into the wrong commit — the c230d6c-class race that the worktree
# workflow is supposed to prevent. `/worktree-push` could not detect the
# already-live session because there was no lock; it only checked whether the
# directory/branch existed (a proxy that can't tell a live session from an
# abandoned worktree).
#
# This script provides the missing primitive: a lock keyed on the working
# tree's git directory (so it is naturally per-worktree and lives *inside*
# `.git/`, untracked), recording WHICH Claude session owns the tree. The
# SessionStart hook acquires it; the worktree-* commands check it and refuse
# to act for a non-owning live session.
#
# Identity model — must be CONSISTENT between the SessionStart hook and a
# plain Bash tool call so ownership comparisons agree:
#   OWNER token   = $CLAUDE_CODE_SESSION_ID  (exported into every tool call's
#                   env AND available to the hook), else `--session-id`, else
#                   `claudepid:<pid>` discovered by walking the process
#                   ancestry for the `claude` CLI, else `pid:<$$>`.
#   liveness PID  = the `claude` session PID from ancestry (for `kill -0`),
#                   guarded by a comm-pattern match to defeat PID reuse.
#   heartbeat     = wall-clock backstop: a lock whose heartbeat is within the
#                   TTL is considered live even if the PID can't be probed.
#
# Subcommands:
#   acquire        Acquire/refresh the lock for the current session. Exit 3 if
#                  a DIFFERENT live session holds it (unless --force).
#   check          Exit 0 if free or self-owned; exit 3 if held by another live
#                  session. Emits KEY=VALUE status on stdout.
#   release        Remove the lock if self-owned (or --force).
#   status         Print lock info; always exit 0 (diagnostics).
#   session-start  Hook entrypoint: acquire-with-warn. NEVER exits non-zero
#                  (so it cannot break session start). Prints a loud warning
#                  block to stdout — which Claude Code folds into session
#                  context — when a different live session already owns the tree.
#                  A lock whose recorded same-host PID is provably dead is
#                  reclaimed SILENTLY (self-heal), even if its heartbeat is
#                  still inside the TTL — so a stale lock no longer warns.
#   session-end    Hook entrypoint: release the lock iff self-owned. NEVER
#                  exits non-zero. Prevents orphaned locks on a graceful exit
#                  (the complement to the session-start self-heal).
#
# Flags:
#   --session-id <id>  Override the OWNER token (hook passes parsed stdin id;
#                      tests pass a deterministic fake).
#   --force            Steal a live lock (acquire) / remove a foreign lock
#                      (release).
#   --ttl <minutes>    Heartbeat staleness window. Default 90.
#   --gitdir <path>    Lock-directory override (testing). Default:
#                      `git rev-parse --absolute-git-dir`.
#   --quiet            Suppress the human-readable stderr line.
#
# Exit codes:
#   0  success / free / self-owned
#   2  usage error
#   3  conflict — a different live session holds the lock
#   4  not inside a git work tree (check/acquire/release/status)
#
# Test seam: set CLAUDE_WT_LOCK_PROC_PATTERN to change the comm substring that
# marks the liveness PID as "still a Claude process" (default `claude`); tests
# point it at `sleep` so a real background process can stand in for a session.

set -uo pipefail

PROG="worktree-session-lock.sh"
LOCK_PROC_PATTERN="${CLAUDE_WT_LOCK_PROC_PATTERN:-claude}"

# ---- arg parse -------------------------------------------------------------
CMD="${1:-}"
[ -n "$CMD" ] && shift || true

SESSION_ID_OVERRIDE=""
FORCE=0
TTL_MIN=90
GITDIR_OVERRIDE=""
QUIET=0

while [ $# -gt 0 ]; do
    case "$1" in
        --session-id) SESSION_ID_OVERRIDE="${2:?--session-id requires a value}"; shift 2 ;;
        --session-id=*) SESSION_ID_OVERRIDE="${1#--session-id=}"; shift ;;
        --force) FORCE=1; shift ;;
        --ttl) TTL_MIN="${2:?--ttl requires minutes}"; shift 2 ;;
        --ttl=*) TTL_MIN="${1#--ttl=}"; shift ;;
        --gitdir) GITDIR_OVERRIDE="${2:?--gitdir requires a path}"; shift 2 ;;
        --gitdir=*) GITDIR_OVERRIDE="${1#--gitdir=}"; shift ;;
        --quiet) QUIET=1; shift ;;
        *) echo "ERROR: $PROG: unknown argument: $1" >&2; exit 2 ;;
    esac
done

case "$TTL_MIN" in *[!0-9]*|'') echo "ERROR: $PROG: --ttl must be an integer" >&2; exit 2 ;; esac

_log() { [ "$QUIET" = 1 ] || echo "$*" >&2; }

# ---- identity helpers ------------------------------------------------------

# Walk the process ancestry looking for the `claude` CLI process. Echoes its
# PID, or nothing if not found / not running under Claude.
_claude_pid() {
    # Test seam (mirrors CLAUDE_WT_LOCK_PROC_PATTERN), deterministic regardless of
    # whether a real `claude` process happens to be an ancestor of the test runner:
    #   unset/empty → real ancestry walk (production default)
    #   "none"      → simulate NO claude ancestor (pure token-identity test model)
    #   <pid>       → return that fixed PID (same-process /clear self-recognition)
    case "${CLAUDE_WT_LOCK_CLAUDE_PID:-}" in
        "")    : ;;
        none)  return 1 ;;
        *)     echo "$CLAUDE_WT_LOCK_CLAUDE_PID"; return 0 ;;
    esac
    local p="$$" depth=0 pp comm
    while [ "${p:-0}" -gt 1 ] && [ "$depth" -lt 16 ]; do
        # ps prints "<ppid> <comm>"; comm may contain spaces, so read ppid then rest.
        local line; line="$(ps -o ppid=,comm= -p "$p" 2>/dev/null)" || break
        line="${line#"${line%%[![:space:]]*}"}"   # ltrim
        pp="${line%%[[:space:]]*}"
        comm="${line#*[[:space:]]}"
        case "$comm" in
            */claude|claude|*claude) echo "$p"; return 0 ;;
        esac
        case "$pp" in ''|*[!0-9]*) break ;; esac
        p="$pp"; depth=$((depth + 1))
    done
    return 1
}

# The OWNER token: stable identity for THIS session, consistent across the
# hook and ordinary tool calls.
_owner_token() {
    if [ -n "$SESSION_ID_OVERRIDE" ]; then echo "$SESSION_ID_OVERRIDE"; return 0; fi
    if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then echo "$CLAUDE_CODE_SESSION_ID"; return 0; fi
    local cp; if cp="$(_claude_pid)"; then echo "claudepid:$cp"; return 0; fi
    echo "pid:$$"
}

# True when the current process IS the live owner the lock records — even if the
# OWNER *token* drifted. The /clear case: a `/clear` does NOT restart the
# `claude` process, but the SessionStart:clear hook env can lack
# $CLAUDE_CODE_SESSION_ID, so _owner_token() falls back to claudepid:/pid: and no
# longer reproduces the acquire-time session-id token — yet it is the SAME
# session. Matching the lock's recorded PID against our own `claude` ancestor PID
# recognizes that same-process self and prevents a spurious self-collision (and
# the downstream worktree-* guard refusals). Conservative: the recorded PID must
# be numeric, same-host, and equal to our live claude-ancestor PID. Requires
# _read_lock to have populated L_OWNER / L_PID / L_HOST first.
_owner_is_self() {
    [ "${L_OWNER:-}" = "$(_owner_token)" ] && return 0
    # Same-process fallback (token drift across /clear): lock PID == our claude pid.
    [ -n "${L_PID:-}" ] || return 1
    case "$L_PID" in *[!0-9]*) return 1 ;; esac
    if [ -n "${L_HOST:-}" ] && [ "$L_HOST" != "$(hostname 2>/dev/null || echo unknown)" ]; then
        return 1
    fi
    local cp; cp="$(_claude_pid 2>/dev/null || true)"
    [ -n "$cp" ] && [ "$cp" = "$L_PID" ] && return 0
    return 1
}

_now_epoch() { date +%s; }
_iso_utc()   { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---- lock-file resolution --------------------------------------------------
_resolve_gitdir() {
    if [ -n "$GITDIR_OVERRIDE" ]; then
        mkdir -p "$GITDIR_OVERRIDE" 2>/dev/null || true
        printf '%s\n' "$GITDIR_OVERRIDE"
        return 0
    fi
    git rev-parse --absolute-git-dir 2>/dev/null
}

LOCK_FILE=""
_set_lock_file() {
    local gd; gd="$(_resolve_gitdir)"
    if [ -z "$gd" ]; then return 1; fi
    LOCK_FILE="$gd/claude-session.lock"
    return 0
}

# ---- lock-file IO ----------------------------------------------------------
# Parsed fields from the current lock (populated by _read_lock).
L_OWNER=""; L_PID=""; L_SESSION_ID=""; L_HOST=""; L_WORKTREE=""
L_TTY=""; L_ACQUIRED_AT=""; L_HEARTBEAT_AT=""; L_HEARTBEAT_EPOCH=""

_read_lock() {
    L_OWNER=""; L_PID=""; L_SESSION_ID=""; L_HOST=""; L_WORKTREE=""
    L_TTY=""; L_ACQUIRED_AT=""; L_HEARTBEAT_AT=""; L_HEARTBEAT_EPOCH=""
    [ -f "$LOCK_FILE" ] || return 1
    local k v line
    while IFS= read -r line || [ -n "$line" ]; do
        k="${line%%=*}"; v="${line#*=}"
        case "$k" in
            OWNER) L_OWNER="$v" ;;
            PID) L_PID="$v" ;;
            SESSION_ID) L_SESSION_ID="$v" ;;
            HOSTNAME) L_HOST="$v" ;;
            WORKTREE) L_WORKTREE="$v" ;;
            TTY) L_TTY="$v" ;;
            ACQUIRED_AT) L_ACQUIRED_AT="$v" ;;
            HEARTBEAT_AT) L_HEARTBEAT_AT="$v" ;;
            HEARTBEAT_EPOCH) L_HEARTBEAT_EPOCH="$v" ;;
        esac
    done < "$LOCK_FILE"
    return 0
}

# Liveness: PID still a Claude process, OR heartbeat within TTL.
_pid_live() {
    local pid="$1"
    [ -n "$pid" ] || return 1
    case "$pid" in *[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    local comm; comm="$(ps -o comm= -p "$pid" 2>/dev/null)"
    case "$comm" in *"$LOCK_PROC_PATTERN"*) return 0 ;; *) return 1 ;; esac
}

_heartbeat_live() {
    local hb="$1"
    [ -n "$hb" ] || return 1
    case "$hb" in *[!0-9]*) return 1 ;; esac
    local now age; now="$(_now_epoch)"; age=$(( now - hb ))
    [ "$age" -ge 0 ] && [ "$age" -lt $(( TTL_MIN * 60 )) ]
}

# Provably dead: the recorded PID is a real, same-host PID that `kill -0`
# reports gone (ESRCH). Returns 0 only when we can PROVE the owner is dead, so
# the lock is reclaimable RIGHT NOW regardless of how fresh its heartbeat is.
# Returns 1 (cannot prove dead) when there is no PID, the PID is non-numeric,
# the lock was created on another host (PID not probe-able here), or `kill -0`
# succeeds. NOTE: deliberately distinct from `! _pid_live` — a PID that is
# ALIVE but whose comm doesn't match the pattern (PID reuse, or the test seam)
# is NOT "provably dead"; that ambiguous case still falls back to the heartbeat.
_pid_provably_dead() {
    local pid="$1"
    [ -n "$pid" ] || return 1
    case "$pid" in *[!0-9]*) return 1 ;; esac
    [ -n "$L_HOST" ] && [ "$L_HOST" = "$(hostname 2>/dev/null || echo unknown)" ] || return 1
    kill -0 "$pid" 2>/dev/null && return 1
    return 0
}

_lock_is_live() {
    # A same-host owner we can prove is dead is stale immediately — the
    # heartbeat TTL is only a backstop for PIDs we genuinely cannot probe.
    _pid_provably_dead "$L_PID" && return 1
    _pid_live "$L_PID" && return 0
    _heartbeat_live "$L_HEARTBEAT_EPOCH" && return 0
    return 1
}

_write_lock() {
    local owner pid sid host wt tty now iso tmp
    owner="$(_owner_token)"
    pid="$(_claude_pid || true)"
    # Mirror _owner_token's precedence so SESSION_ID and OWNER stay consistent.
    sid="${SESSION_ID_OVERRIDE:-${CLAUDE_CODE_SESSION_ID:-}}"
    host="$(hostname 2>/dev/null || echo unknown)"
    wt="$(git rev-parse --show-toplevel 2>/dev/null || echo "${GITDIR_OVERRIDE:-unknown}")"
    tty="$(tty 2>/dev/null || echo none)"
    now="$(_now_epoch)"; iso="$(_iso_utc)"
    tmp="$(mktemp "${LOCK_FILE}.XXXXXX")" || return 1
    {
        echo "OWNER=$owner"
        echo "PID=${pid:-}"
        echo "SESSION_ID=$sid"
        echo "HOSTNAME=$host"
        echo "WORKTREE=$wt"
        echo "TTY=$tty"
        echo "ACQUIRED_AT=${L_ACQUIRED_AT:-$iso}"
        echo "HEARTBEAT_AT=$iso"
        echo "HEARTBEAT_EPOCH=$now"
    } > "$tmp"
    mv -f "$tmp" "$LOCK_FILE"
}

_emit_status() {
    local state="$1"
    echo "STATE=$state"
    echo "LOCK_FILE=$LOCK_FILE"
    echo "OWNER=${L_OWNER:-}"
    echo "PID=${L_PID:-}"
    echo "SESSION_ID=${L_SESSION_ID:-}"
    echo "WORKTREE=${L_WORKTREE:-}"
    echo "ACQUIRED_AT=${L_ACQUIRED_AT:-}"
    echo "HEARTBEAT_AT=${L_HEARTBEAT_AT:-}"
    echo "MINE=$(_owner_token)"
}

# ---- subcommands -----------------------------------------------------------
cmd_check() {
    _set_lock_file || { echo "ERROR: $PROG: not inside a git work tree" >&2; exit 4; }
    if ! _read_lock; then _emit_status free; return 0; fi
    local mine; mine="$(_owner_token)"
    if _owner_is_self; then _emit_status self; return 0; fi
    if _lock_is_live; then
        _emit_status held
        _log "✗ $PROG: worktree held by another live session (owner=$L_OWNER pid=${L_PID:-?} since ${L_ACQUIRED_AT:-?})"
        return 3
    fi
    _emit_status stale
    return 0
}

cmd_acquire() {
    _set_lock_file || { echo "ERROR: $PROG: not inside a git work tree" >&2; exit 4; }
    local mine; mine="$(_owner_token)"
    if _read_lock && ! _owner_is_self && _lock_is_live; then
        if [ "$FORCE" != 1 ]; then
            _emit_status held
            _log "✗ $PROG: refusing to acquire — live session owner=$L_OWNER pid=${L_PID:-?}"
            return 3
        fi
        _log "⚠ $PROG: --force stealing lock from owner=$L_OWNER pid=${L_PID:-?}"
        L_ACQUIRED_AT=""   # reset acquisition stamp on steal
    fi
    # Refresh heartbeat / (re)acquire. Preserve ACQUIRED_AT when self-owned.
    if ! _owner_is_self; then L_ACQUIRED_AT=""; fi
    _write_lock || { echo "ERROR: $PROG: failed to write lock" >&2; return 2; }
    _read_lock
    _emit_status self
    return 0
}

cmd_release() {
    _set_lock_file || { echo "ERROR: $PROG: not inside a git work tree" >&2; exit 4; }
    if ! _read_lock; then _emit_status free; return 0; fi
    local mine; mine="$(_owner_token)"
    if _owner_is_self || [ "$FORCE" = 1 ]; then
        rm -f "$LOCK_FILE"
        _log "✓ $PROG: released lock"
        echo "STATE=released"
        return 0
    fi
    if _lock_is_live; then
        _emit_status held
        _log "✗ $PROG: refusing to release — lock owned by live session $L_OWNER (use --force)"
        return 3
    fi
    rm -f "$LOCK_FILE"
    echo "STATE=released-stale"
    return 0
}

cmd_status() {
    _set_lock_file || { echo "ERROR: $PROG: not inside a git work tree" >&2; exit 4; }
    if ! _read_lock; then _emit_status free; return 0; fi
    local mine; mine="$(_owner_token)"
    if _owner_is_self; then _emit_status self
    elif _lock_is_live; then _emit_status held
    else _emit_status stale; fi
    return 0
}

# Hook entrypoint — never fail the session start. Reads stdin JSON (Claude
# Code passes hook payload there) for a session_id when the env var is absent.
cmd_session_start() {
    # Best-effort stdin parse (no jq dependency). Only used as a fallback.
    if [ -z "$SESSION_ID_OVERRIDE" ] && [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] && [ ! -t 0 ]; then
        local payload; payload="$(cat 2>/dev/null || true)"
        local sid; sid="$(printf '%s' "$payload" \
            | grep -oE '"session_id"[[:space:]]*:[[:space:]]*"[^"]+"' \
            | head -1 | sed -E 's/.*"session_id"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
        [ -n "$sid" ] && SESSION_ID_OVERRIDE="$sid"
    fi
    # No-op outside a git work tree (the hook is global; most repos are fine).
    if ! _set_lock_file; then exit 0; fi
    local mine; mine="$(_owner_token)"
    if _read_lock && ! _owner_is_self && _lock_is_live; then
        # Conflict: a DIFFERENT live session already owns this tree. Do NOT
        # steal — warn loudly. stdout is folded into the new session's context.
        cat <<EOF
⚠️  WORKTREE SESSION COLLISION — another Claude session is already active in
    this working tree. Two sessions sharing one git index will race on
    \`git add\`/\`git commit\` (the c230d6c-class incident).

    this tree : $(git rev-parse --show-toplevel 2>/dev/null)
    held by   : session=$L_SESSION_ID owner=$L_OWNER pid=${L_PID:-?}
    since     : ${L_ACQUIRED_AT:-?}  (heartbeat ${L_HEARTBEAT_AT:-?})

    Do ONE of the following before editing/committing here:
      • close THIS session and work in the other one, or
      • give this work its own worktree:  /worktree-push <branch>
    The worktree-* commands will refuse to commit/pop from this non-owning
    session until the collision is resolved (override: --force).
EOF
        exit 0
    fi
    # Free / self / stale → take (refresh) ownership silently.
    if ! _owner_is_self; then L_ACQUIRED_AT=""; fi
    _write_lock || true
    exit 0
}

# Hook entrypoint — release this session's own lock on a clean exit so it does
# not linger as an orphan (the heartbeat would otherwise keep it "live" for the
# whole TTL). Releases ONLY a self-owned lock; never touches a foreign lock and
# never fails the session teardown.
cmd_session_end() {
    if [ -z "$SESSION_ID_OVERRIDE" ] && [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] && [ ! -t 0 ]; then
        local payload; payload="$(cat 2>/dev/null || true)"
        local sid; sid="$(printf '%s' "$payload" \
            | grep -oE '"session_id"[[:space:]]*:[[:space:]]*"[^"]+"' \
            | head -1 | sed -E 's/.*"session_id"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
        [ -n "$sid" ] && SESSION_ID_OVERRIDE="$sid"
    fi
    if ! _set_lock_file; then exit 0; fi
    local mine; mine="$(_owner_token)"
    if _read_lock && _owner_is_self; then
        rm -f "$LOCK_FILE" 2>/dev/null || true
    fi
    exit 0
}

case "$CMD" in
    acquire)       cmd_acquire ;;
    check)         cmd_check ;;
    release)       cmd_release ;;
    status)        cmd_status ;;
    session-start) cmd_session_start ;;
    session-end)   cmd_session_end ;;
    ''|-h|--help|help)
        sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'
        [ "$CMD" = "" ] && exit 2 || exit 0
        ;;
    *) echo "ERROR: $PROG: unknown subcommand: $CMD" >&2; exit 2 ;;
esac
