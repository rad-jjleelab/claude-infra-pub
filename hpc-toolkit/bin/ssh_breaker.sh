# shellcheck shell=bash
################################################################################
# ssh_breaker.sh — HPC login-node ssh circuit breaker (CHPC **and** RIS).
#
# WHY: CHPC's admin asked that our scripts stop *repeatedly retrying ssh* to the
# login nodes when those nodes have networking trouble (a `while true … ssh …
# sleep` poll loop overloaded them ~5pm 2026-08-07). This lib wraps every cluster
# ssh in chpc_ssh(), which REFUSES further attempts once a failure streak trips
# the breaker — so a retry loop gives up instead of hammering the server.
#
# RIS COVERAGE ADDED 2026-08-21. Until then this file protected CHPC only, and said so:
# "NON-CHPC hosts (RIS, GitHub, anything else) BYPASS the breaker entirely." That was an
# accident of which cluster complained first, not a judgement that RIS was safe. The
# fanout launchd agent polls BOTH clusters every 600s with no backoff — its own log line
# is "Will retry on next fanout tick" — so a RIS degradation drew the same unthrottled
# retry storm CHPC had been protected from, on the order of hundreds of connection
# attempts per day. RIS now gets the identical breaker with INDEPENDENT state.
#
# ⚠️ The state is per-cluster, and that is load-bearing rather than tidy. A shared state
# file would let a CHPC outage halt every RIS submission too, converting a one-cluster
# incident into a two-cluster one — strictly worse than the unthrottled behaviour this
# replaces. Pinned in both directions by tests/test_ssh_breaker_ris.py.
#
# The function is still named chpc_ssh() for compatibility with its ~8 call sites; it is
# cluster-aware internally. Tunables follow the active cluster: CHPC_SSH_* or RIS_SSH_*,
# same defaults. Operator helpers come in pairs (chpc_ssh_reset / ris_ssh_reset, etc.).
#
# Contract:
#   * Halt (OPEN) after >= CHPC_SSH_MAX_FAILURES consecutive failed CHPC ssh
#     attempts, OR after a continuous failure streak whose first failure was
#     more than CHPC_SSH_FAIL_WINDOW_SEC seconds ago.
#   * A successful ssh RESETS the streak (closes the breaker). "Success" here
#     follows ssh's own convention: rc 255 == ssh/transport failure (the node is
#     unreachable) → a breaker FAILURE; rc in 1..254 == connected but the remote
#     command exited non-zero (the node IS reachable) → a breaker SUCCESS. The
#     real rc is always returned to the caller.
#   * While OPEN, further CHPC ssh attempts are refused immediately (no ssh
#     spawned, return 3) until CHPC_SSH_COOLDOWN_SEC elapses, at which point a
#     SINGLE half-open probe is allowed; if that one probe fails the breaker
#     RE-OPENS immediately (it does not restart a fresh MAX_FAILURES streak).
#     A manual reset (chpc_ssh_reset / CHPC_SSH_RESET=1) also clears OPEN.
#   * NON-CLUSTER hosts (GitHub, localhost, anything not matching a CHPC or RIS
#     pattern) BYPASS the breaker entirely — no state is read or written and no
#     attempt is ever refused. RIS was in this category until 2026-08-21; it is not
#     any more.
#   * DEGRADED MODE stays CHPC-only. It is a routing concept whose whole purpose is to
#     push work TO RIS, so a RIS call never consults the CHPC sentinel — otherwise
#     flipping the switch would refuse the cluster the switch exists to route to.
#
# SYNTHETIC REFUSAL RETURN CODES — distinct from any real ssh/command exit so a
# caller can tell "the breaker/limiter declined to spawn ssh" from "ssh ran and
# something failed". No ssh is spawned for either; the reason is on stderr:
#   * rc 3  — refused: breaker OPEN (recent CHPC unreachability) OR degraded mode
#             active (and not a healthcheck).
#   * rc 4  — refused: rolling-window volume cap hit (too many recent attempts).
# Use chpc_ssh_is_refusal_rc "$rc" to classify. rc 255 is a genuine transport
# failure (ssh's own code); rc 1..254 is a genuine remote-command failure.
#
# State persists to a small key=value file so the streak is shared across the
# separate processes of a poll loop (each status.sh invocation is its own
# process) as well as across separate script runs.
#
# Sourced by hpc-toolkit/bin/config.sh; ssh_breaker.sh sits alongside config.sh
# in both the toolkit (bin/) and installed (hpc/) layouts.
################################################################################

# Double-source guard. Use the if-form (not `[ … ] && return`) so a false test
# does not return non-zero at file scope and abort a sourcing script running
# under `set -e` (e.g. status.sh).
if [ -n "${_CHPC_SSH_BREAKER_SOURCED:-}" ]; then
  return 0
fi
_CHPC_SSH_BREAKER_SOURCED=1

# ── Injectable clock ──────────────────────────────────────────────────────────
# Echoes epoch seconds. Tests drive time via CHPC_SSH_NOW.
_chpc_ssh_now() {
  if [ -n "${CHPC_SSH_NOW:-}" ]; then
    printf '%s\n' "$CHPC_SSH_NOW"
  else
    date +%s
  fi
}

# ── Knob validation ───────────────────────────────────────────────────────────
# Echo $1 when it is a non-negative integer, else the default $2. Guards every
# CHPC_SSH_* numeric knob BEFORE any arithmetic / `[ -lt ]`, so a fat-fingered
# value like "10m" cannot make a comparison throw (which, under `[ ]`, silently
# evaluates false and would e.g. drop an OPEN breaker into a reset).
_chpc_ssh_int() {
  case "$1" in
    ''|*[!0-9]*) printf '%s\n' "$2" ;;
    *)           printf '%s\n' "$1" ;;
  esac
}

# Classify a chpc_ssh / chpc_ssh_guard return code: 0 iff it is a SYNTHETIC
# refusal (rc 3 breaker-open/degraded, rc 4 rate-limited) — i.e. no ssh was
# spawned and the caller should treat it as a protective skip, NOT a failure.
chpc_ssh_is_refusal_rc() {
  case "$1" in
    3|4) return 0 ;;
    *)   return 1 ;;
  esac
}

# Single source of truth (DRY) for the fail-fast ssh option string used as
# GIT_SSH_COMMAND on CHPC git transport (git push / git ls-remote): a wedged
# CHPC login node dies at ConnectTimeout instead of hanging in D-state. Echoes a
# value suitable for `GIT_SSH_COMMAND="$(chpc_git_ssh_command)" git …`. Reused by
# push.sh, fanout_main.sh, and stage_slurm_src.sh so the fail-fast policy is
# changed in exactly one place. Honors CHPC_SSH_CONNECT_TIMEOUT (default 10).
chpc_git_ssh_command() {
  printf 'ssh -o ConnectTimeout=%s -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o BatchMode=yes\n' \
    "${CHPC_SSH_CONNECT_TIMEOUT:-10}"
}

# ── Portable mkdir-based lock (macOS has no flock) ────────────────────────────
# Serialises a read-modify-write critical section on a shared state file across
# concurrent processes. `mkdir` is atomic on POSIX filesystems, so exactly one
# racer creates the lockdir; the rest spin with a short bounded backoff. A
# stale-lock breaker removes a lockdir older than CHPC_SSH_LOCK_STALE_SEC so a
# crashed holder cannot wedge the lock forever, and an absolute timeout steals
# the lock rather than ever hanging. The critical section runs in a subshell
# whose EXIT/INT/TERM trap rmdir's the lock (so a signal mid-section still
# releases it); its exit status is propagated to the caller.
_chpc_ssh_lock_acquire() {
  local lockdir="$1" waited=0 mtime now age stolen
  local timeout_ms="${CHPC_SSH_LOCK_TIMEOUT_MS:-2000}"
  local stale="${CHPC_SSH_LOCK_STALE_SEC:-30}"
  while ! mkdir "$lockdir" 2>/dev/null; do
    # Stale-lock breaker — fires ONLY on a VALID, genuinely-old mtime. A failed
    # stat (empty result) means the dir just vanished under us; we must NOT treat
    # that as "infinitely old" and steal, or we would yank a lock a different
    # racer just re-acquired (the bug that lost updates in the hot path). When
    # stat fails we simply retry — the next mkdir will win it cleanly.
    # Portable dir mtime: BSD/macOS `stat -f %m`, GNU `stat -c %Y`.
    mtime="$(stat -f %m "$lockdir" 2>/dev/null || stat -c %Y "$lockdir" 2>/dev/null || echo '')"
    if [ -n "$mtime" ] && [ "$mtime" -gt 0 ] 2>/dev/null; then
      now="$(date +%s 2>/dev/null || echo 0)"
      age=$(( now - mtime ))
      if [ "$age" -ge "$stale" ]; then
        # Atomic steal: rename the SPECIFIC stale dir aside. `mv` (rename) is
        # atomic, so only one racer wins; a racer that already re-acquired a
        # fresh lock is untouched (its dir has a different identity).
        stolen="${lockdir}.stale.$$"
        if mv "$lockdir" "$stolen" 2>/dev/null; then
          rmdir "$stolen" 2>/dev/null || rm -rf "$stolen" 2>/dev/null || true
        fi
        continue
      fi
    fi
    sleep 0.02
    waited=$(( waited + 20 ))
    if [ "$waited" -ge "$timeout_ms" ]; then
      # Bounded wait exceeded — steal via atomic rename rather than hang, so a
      # concurrent racer never simply drops its state update. (With the mtime
      # fix above the hot path never reaches this; it is a pure anti-wedge.)
      stolen="${lockdir}.stale.$$"
      mv "$lockdir" "$stolen" 2>/dev/null && { rmdir "$stolen" 2>/dev/null || rm -rf "$stolen" 2>/dev/null || true; }
      mkdir "$lockdir" 2>/dev/null || true
      return 0
    fi
  done
  return 0
}

_chpc_ssh_with_lock() {
  local lockdir="$1"; shift
  _chpc_ssh_lock_acquire "$lockdir"
  local rc=0
  (
    trap 'rmdir "'"$lockdir"'" 2>/dev/null || true' EXIT INT TERM
    "$@"
  )
  rc=$?
  return "$rc"
}

# ── Injectable transport ──────────────────────────────────────────────────────
# Default body is a real ssh. Tests override this to script an rc without a
# network round-trip. Both the CHPC path and the non-CHPC bypass route through
# it, so its default (`command ssh`) is the production behaviour in every case.
_chpc_ssh_transport() {
  command ssh "$@"
}

# ── State-file helpers ────────────────────────────────────────────────────────
# Resolved per-call (not at source time) so env overrides set between calls —
# which is how the tests isolate state — take effect.
_chpc_ssh_state_file() {
  # Per-cluster state. A SHARED file would be the worst possible outcome of this
  # change: a CHPC outage would halt every RIS submission too, turning a one-cluster
  # incident into a two-cluster one — strictly worse than the unthrottled behaviour it
  # replaces. Pinned in both directions by tests/test_ssh_breaker_ris.py.
  if [ "${_BREAKER_CLUSTER:-chpc}" = "ris" ]; then
    printf '%s\n' "${RIS_SSH_BREAKER_STATE:-${XDG_STATE_HOME:-$HOME/.claude-infra/state}/ris_ssh_breaker}"
    return 0
  fi
  printf '%s\n' "${CHPC_SSH_BREAKER_STATE:-${XDG_STATE_HOME:-$HOME/.claude-infra/state}/chpc_ssh_breaker}"
}

# Echo the value of one key=value line (last wins), or empty if absent.
_chpc_ssh_state_get() {
  local key="$1" file val
  file="$(_chpc_ssh_state_file)"
  [ -f "$file" ] || return 0
  val="$(grep -E "^${key}=" "$file" 2>/dev/null | tail -1 || true)"
  printf '%s\n' "${val#*=}"
}

# Atomically write the four state fields (temp file + mv).
_chpc_ssh_state_write() {
  local count="$1" first_fail="$2" open="$3" trip_at="$4" file dir tmp
  file="$(_chpc_ssh_state_file)"
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.chpc_ssh_breaker.XXXXXX")" || return 1
  {
    printf 'count=%s\n'      "$count"
    printf 'first_fail=%s\n' "$first_fail"
    printf 'open=%s\n'       "$open"
    printf 'trip_at=%s\n'    "$trip_at"
  } > "$tmp"
  mv -f "$tmp" "$file"
}

# Reset to a clean, closed state (count=0, no streak, closed).
_chpc_ssh_state_reset() {
  _chpc_ssh_state_write 0 0 0 0
}

# ── Halt message (to stderr) ──────────────────────────────────────────────────
_chpc_ssh_halt_msg() {
  local count="$1" cooldown="$2" tripped="$3" file
  file="$(_chpc_ssh_state_file)"
  echo "[chpc-ssh-breaker] REFUSING ssh to CHPC login nodes: circuit breaker OPEN" \
       "after ${count} consecutive failed attempt(s) (tripped at epoch ${tripped};" \
       "cooldown ${cooldown}s). CHPC networking may be degraded — not retrying so" \
       "the login nodes are not overloaded. To clear: run 'chpc_ssh_reset', set" \
       "CHPC_SSH_RESET=1, or wait for the cooldown. State: ${file}" >&2
}

# ── Host classification ───────────────────────────────────────────────────────
# Extract the target host from ssh args: the first non-flag, non-`-o`-argument
# token that looks like a host ([user@]host — i.e. it contains a letter, '@',
# or '.'). Bare option arguments such as a port after `-p` are skipped. Falls
# back to $REMOTE when no host-shaped token is present.
_chpc_ssh_target_host() {
  local skip_next=0 tok
  for tok in "$@"; do
    if [ "$skip_next" = "1" ]; then skip_next=0; continue; fi
    case "$tok" in
      # Every ssh flag that TAKES AN ARGUMENT — skip its value so a keyfile /
      # port / bind-addr is never mistaken for the host (e.g. `-i keyfile host`).
      -b|-c|-D|-E|-e|-F|-I|-i|-J|-L|-l|-m|-O|-o|-p|-Q|-R|-S|-W|-w)
           skip_next=1; continue ;;
      -*)  continue ;;                # any other (valueless) flag
    esac
    case "$tok" in
      *[A-Za-z@.]*) printf '%s\n' "$tok"; return 0 ;;  # host-shaped token
      *)            continue ;;                          # e.g. bare port number
    esac
  done
  printf '%s\n' "${REMOTE:-}"
}

# Return 0 iff the host is a CHPC login node.
_chpc_ssh_is_chpc() {
  [ "$(_chpc_ssh_cluster "$1")" = "chpc" ]
}

# Classify a host into a CLUSTER FAMILY: "chpc", "ris", or "" (not a cluster).
#
# Added 2026-08-21 to extend the breaker to RIS. The original design protected CHPC
# only — its header said "NON-CHPC hosts (RIS, GitHub, anything else) BYPASS the breaker
# entirely" — because CHPC's admin was the one who reported the 2026-08-07 overload. But
# the fanout launchd agent polls BOTH clusters every 600s with no backoff ("Will retry on
# next fanout tick"), so a RIS degradation drew the same unthrottled retry storm CHPC was
# protected from. The asymmetry was an accident of which cluster complained first.
#
# ⚠️ Host patterns are tested BEFORE the HPC_TARGET fallback, and the fallback keeps its
# original meaning exactly: an unrecognised host under HPC_TARGET=chpc still classifies
# as chpc, as it always did. Widening this to a second family must not reclassify
# anything that used to be chpc — every host that matched before still matches.
#
# The host families are site values (site file: CHPC_SSH_HOST_GLOBS and RIS_SSH_HOST_GLOBS,
# space-separated globs; each falls back to the cluster's FQDN globs). Unset, only the
# HPC_TARGET fallback classifies.
_chpc_ssh_cluster() {
  local host="$1" glob
  for glob in ${CHPC_SSH_HOST_GLOBS:-${CHPC_FQDN_GLOBS:-}}; do
    # shellcheck disable=SC2254  # the glob is the point
    case "$host" in $glob) printf 'chpc\n'; return 0 ;; esac
  done
  for glob in ${RIS_SSH_HOST_GLOBS:-${RIS_FQDN_GLOBS:-}}; do
    # shellcheck disable=SC2254
    case "$host" in $glob) printf 'ris\n'; return 0 ;; esac
  done
  case "${HPC_TARGET:-}" in
    chpc) printf 'chpc\n'; return 0 ;;
    ris)  printf 'ris\n';  return 0 ;;
  esac
  printf '\n'
  return 1
}

# Env-var prefix for the ACTIVE cluster's tunables. Defaults to CHPC so that the
# operator helpers (chpc_ssh_reset / chpc_ssh_status) and any direct caller of a state
# helper behave EXACTLY as before when no cluster is in scope.
_chpc_ssh_prefix() {
  case "${_BREAKER_CLUSTER:-chpc}" in
    ris) printf 'RIS\n' ;;
    *)   printf 'CHPC\n' ;;
  esac
}

# Read a per-cluster tunable: ${PREFIX}_SSH_<suffix>, else the shared default.
_chpc_ssh_tunable() {
  local suffix="$1" default="$2" pfx name
  pfx="$(_chpc_ssh_prefix)"
  name="${pfx}_SSH_${suffix}"
  printf '%s\n' "${!name:-$default}"
}

# ── Operator helpers ──────────────────────────────────────────────────────────
# Clear breaker state (close the breaker).
chpc_ssh_reset() {
  local file
  file="$(_chpc_ssh_state_file)"
  rm -f "$file"
  echo "[chpc-ssh-breaker] state cleared (${file})" >&2
  return 0
}

# RIS operator helpers. Thin delegations — the breaker logic is shared and there is
# exactly one implementation to keep correct; only the cluster scope differs.
ris_ssh_reset()      { local _BREAKER_CLUSTER=ris; chpc_ssh_reset; }
ris_ssh_status()     { local _BREAKER_CLUSTER=ris; chpc_ssh_status; }
ris_ssh_rate_reset() { local _BREAKER_CLUSTER=ris; chpc_ssh_rate_reset; }

# Print the current breaker state.
chpc_ssh_status() {
  local file count first_fail open trip_at label rate_count rate_limit rate_window
  file="$(_chpc_ssh_state_file)"
  rate_count="$(_chpc_ssh_rate_count)"
  rate_limit="${CHPC_SSH_RATE_LIMIT:-30}"
  rate_window="${CHPC_SSH_RATE_WINDOW_SEC:-60}"
  if [ ! -f "$file" ]; then
    echo "chpc-ssh-breaker: closed  count=0  rate: ${rate_count}/${rate_limit} in last ${rate_window}s" \
         "(no state file: ${file})"
    return 0
  fi
  count="$(_chpc_ssh_state_get count)";           count="${count:-0}"
  first_fail="$(_chpc_ssh_state_get first_fail)"; first_fail="${first_fail:-0}"
  open="$(_chpc_ssh_state_get open)";             open="${open:-0}"
  trip_at="$(_chpc_ssh_state_get trip_at)";       trip_at="${trip_at:-0}"
  label="closed"; [ "$open" = "1" ] && label="OPEN"
  echo "chpc-ssh-breaker: ${label}  count=${count}  first_fail=${first_fail}" \
       "trip_at=${trip_at}  rate: ${rate_count}/${rate_limit} in last ${rate_window}s" \
       "state_file=${file}"
  return 0
}

# ── Degraded mode ─────────────────────────────────────────────────────────────
# A second, coarser gate on top of the failure-streak breaker: when CHPC is
# known-degraded (a scheduled ceph maintenance window, or admins asking us to
# stay off), the operator flips a switch that ROUTES WORK AWAY from CHPC —
# fanout skips the chpc remote, ci_pr forces RIS — instead of waiting for a
# failure streak to accumulate. Active when env CHPC_DEGRADED=1 OR the sentinel
# file exists. Only the operator flips it (env var or `chpc_degraded on`); the
# scripts merely honour it.
_chpc_degraded_sentinel() {
  printf '%s\n' "${CHPC_DEGRADED_SENTINEL:-$HOME/.claude-infra/chpc_degraded}"
}

# Return 0 iff degraded mode is active.
chpc_is_degraded() {
  [ "${CHPC_DEGRADED:-0}" = "1" ] && return 0
  [ -e "$(_chpc_degraded_sentinel)" ] && return 0
  return 1
}

# Refusal message emitted when a CHPC ssh is declined because of degraded mode.
_chpc_ssh_degraded_msg() {
  local sentinel; sentinel="$(_chpc_degraded_sentinel)"
  echo "[chpc-ssh-breaker] REFUSING ssh to CHPC: DEGRADED mode is active" \
       "(ceph maintenance / operator directive). Route work to RIS — hpc-ci is" \
       "disabled on CHPC. Health checks may still run with CHPC_SSH_HEALTHCHECK=1." \
       "To clear: 'chpc_degraded off' (or remove ${sentinel})." >&2
}

# Operator command: chpc_degraded {on|off|status}. `on` touches the sentinel,
# `off` removes it, `status` prints the current state. Env CHPC_DEGRADED=1 is an
# independent activation the operator may prefer for a single shell.
chpc_degraded() {
  local sub="${1:-status}" sentinel
  sentinel="$(_chpc_degraded_sentinel)"
  case "$sub" in
    on)
      mkdir -p "$(dirname "$sentinel")"
      : > "$sentinel"
      echo "[chpc-degraded] ON — CHPC routing disabled; work goes to RIS (sentinel: ${sentinel})" >&2
      ;;
    off)
      rm -f "$sentinel"
      echo "[chpc-degraded] OFF — CHPC routing re-enabled (sentinel removed: ${sentinel})" >&2
      ;;
    status)
      if chpc_is_degraded; then
        echo "chpc-degraded: ON  (env CHPC_DEGRADED=${CHPC_DEGRADED:-0}, sentinel: ${sentinel})"
      else
        echo "chpc-degraded: off  (sentinel: ${sentinel})"
      fi
      ;;
    *)
      echo "Usage: chpc_degraded {on|off|status}" >&2
      return 2
      ;;
  esac
  return 0
}

# ── Rolling-window rate limiter ───────────────────────────────────────────────
# The failure-streak breaker above only reacts to FAILURES. But CHPC admins'
# primary complaint was the sheer VOLUME of ssh *attempts* — including
# successful ones (an unmultiplexed fanout poller firing every ~10 min and
# retrying = an effective DoS). This is an independent, coarser cap on attempt
# volume regardless of success/failure: at most CHPC_SSH_RATE_LIMIT CHPC ssh
# attempts per rolling CHPC_SSH_RATE_WINDOW_SEC window. It applies to ALL CHPC
# attempts, INCLUDING health checks (a flood is a flood); normal monitoring (a
# few/min) sits well under the default 30/60s, so it never interferes, but a
# runaway monitor is still capped. CHPC_SSH_RATE_LIMIT=0 disables it. Non-CHPC
# hosts are never tracked (the callers bypass before reaching the limiter).
#
# State: a file of recent attempt epoch timestamps (one per line). Each check
# prunes entries older than now-window, counts the rest, and (when allowed)
# appends `now`, rewriting the pruned list so the file cannot grow unbounded.

# Resolved per-call (env overrides between calls take effect). Defaults next to
# the breaker state file so both share the same isolation in tests.
_chpc_ssh_rate_state_file() {
  if [ "${_BREAKER_CLUSTER:-chpc}" = "ris" ]; then
    if [ -n "${RIS_SSH_RATE_STATE:-}" ]; then printf '%s\n' "$RIS_SSH_RATE_STATE"; return 0; fi
    local rbase; rbase="$(_chpc_ssh_state_file)"
    printf '%s\n' "$(dirname "$rbase")/ris_ssh_rate"
    return 0
  fi
  if [ -n "${CHPC_SSH_RATE_STATE:-}" ]; then
    printf '%s\n' "$CHPC_SSH_RATE_STATE"
    return 0
  fi
  local base; base="$(_chpc_ssh_state_file)"
  printf '%s\n' "$(dirname "$base")/chpc_ssh_rate"
}

# Atomically persist the newline-delimited timestamp list (may be empty).
_chpc_ssh_rate_persist() {
  local content="$1" file dir tmp
  file="$(_chpc_ssh_rate_state_file)"
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.chpc_ssh_rate.XXXXXX")" || return 1
  printf '%s' "$content" > "$tmp"
  mv -f "$tmp" "$file"
}

# Count attempts still inside the rolling window (does not mutate state).
_chpc_ssh_rate_count() {
  local window now file cutoff count=0 line
  window="${CHPC_SSH_RATE_WINDOW_SEC:-60}"
  now="$(_chpc_ssh_now)"
  file="$(_chpc_ssh_rate_state_file)"
  cutoff="$(( now - window ))"
  if [ -f "$file" ]; then
    while IFS= read -r line; do
      case "$line" in ''|*[!0-9]*) continue ;; esac
      [ "$line" -gt "$cutoff" ] && count=$(( count + 1 ))
    done < "$file"
  fi
  printf '%s\n' "$count"
}

# Prune the window; refuse (non-zero) WITHOUT recording when the window is
# saturated, else append `now` and return 0. LIMIT=0 disables (always allow).
#
# The prune→count→append is a read-modify-write of the shared rate file, so it
# runs under a mkdir-based lock (`${file}.lock`): without it, two concurrent
# processes both read count<limit and both append, quietly overshooting the cap.
_chpc_ssh_rate_check_and_record() {
  local limit file lock dir
  limit="$(_chpc_ssh_int "${CHPC_SSH_RATE_LIMIT:-30}" 30)"
  [ "$limit" -eq 0 ] && return 0                 # limiter disabled
  file="$(_chpc_ssh_rate_state_file)"
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  lock="${file}.lock"
  _chpc_ssh_with_lock "$lock" _chpc_ssh_rate_check_and_record_crit "$limit"
}

# Critical section for _chpc_ssh_rate_check_and_record — MUST run under the lock.
_chpc_ssh_rate_check_and_record_crit() {
  local limit="$1" window now file cutoff count=0 line kept=""
  window="${CHPC_SSH_RATE_WINDOW_SEC:-60}"
  now="$(_chpc_ssh_now)"
  file="$(_chpc_ssh_rate_state_file)"
  cutoff="$(( now - window ))"
  if [ -f "$file" ]; then
    while IFS= read -r line; do
      case "$line" in ''|*[!0-9]*) continue ;; esac
      if [ "$line" -gt "$cutoff" ]; then
        kept="${kept}${line}"$'\n'
        count=$(( count + 1 ))
      fi
    done < "$file"
  fi
  if [ "$count" -ge "$limit" ]; then
    _chpc_ssh_rate_persist "$kept"                # bound growth, but do NOT record
    return 1
  fi
  kept="${kept}${now}"$'\n'
  _chpc_ssh_rate_persist "$kept"
  return 0
}

# Refusal message emitted when the rolling-window volume cap is hit.
_chpc_ssh_rate_msg() {
  local limit window
  limit="${CHPC_SSH_RATE_LIMIT:-30}"
  window="${CHPC_SSH_RATE_WINDOW_SEC:-60}"
  echo "[chpc-ssh-breaker] rate limit: >${limit} CHPC ssh attempts in ${window}s" \
       "— refusing to add load. Reduce polling frequency (multiplex / back off);" \
       "to clear the counter run 'chpc_ssh_rate_reset'." >&2
}

# Operator command: clear the rolling-window rate state.
chpc_ssh_rate_reset() {
  local file; file="$(_chpc_ssh_rate_state_file)"
  rm -f "$file"
  echo "[chpc-ssh-breaker] rate-limit state cleared (${file})" >&2
  return 0
}

# ── Internal state transitions (shared by chpc_ssh + the record/guard helpers) ─
# So a `git push` (not an ssh call) can participate in the SAME breaker as
# chpc_ssh, the failure-streak logic is factored out of the wrapper into these
# two helpers, which chpc_ssh, chpc_ssh_record_failure, and chpc_ssh_guard all
# call. They assume the caller has already classified the host as CHPC and that
# the breaker is enabled.

# Consult the OPEN/closed state WITHOUT mutating it. Return codes:
#   0 — allowed (breaker closed, open=0).
#   2 — allowed AS A SINGLE HALF-OPEN PROBE (was open=1, now past cooldown). The
#       caller must _chpc_ssh_mark_halfopen (open=2) just before it probes, so a
#       failed probe re-opens immediately instead of restarting a fresh streak.
#   3 — refused (emits halt msg): open=1 within cooldown, OR open=2 meaning a
#       half-open probe is already outstanding (only ONE probe at a time).
_chpc_ssh_open_check() {
  local now="$1" cooldown="$2" open trip_at count
  open="$(_chpc_ssh_state_get open)"; open="${open:-0}"
  [ "$open" = "0" ] && return 0
  trip_at="$(_chpc_ssh_state_get trip_at)"; trip_at="${trip_at:-0}"
  count="$(_chpc_ssh_state_get count)";     count="${count:-0}"
  if [ "$open" = "2" ]; then
    _chpc_ssh_halt_msg "$count" "$cooldown" "$trip_at"   # probe already in flight
    return 3
  fi
  if [ "$(( now - trip_at ))" -lt "$cooldown" ]; then
    _chpc_ssh_halt_msg "$count" "$cooldown" "$trip_at"
    return 3
  fi
  return 2          # past cooldown → caller marks half-open and probes exactly one
}

# Transition the breaker to half-open (open=2), preserving count/trip_at, under
# the state lock. Called by chpc_ssh / chpc_ssh_guard right before the single
# probe when _chpc_ssh_open_check returned 2.
_chpc_ssh_mark_halfopen() {
  local file lock; file="$(_chpc_ssh_state_file)"; lock="${file}.lock"
  mkdir -p "$(dirname "$file")"
  _chpc_ssh_with_lock "$lock" _chpc_ssh_mark_halfopen_crit "$1"
}
_chpc_ssh_mark_halfopen_crit() {
  local now="$1" count trip_at
  count="$(_chpc_ssh_state_get count)";     count="${count:-0}"
  trip_at="$(_chpc_ssh_state_get trip_at)"; trip_at="${trip_at:-0}"
  _chpc_ssh_state_write "$count" "$trip_at" 2 "$trip_at"
}

# Extend the failure streak by one, tripping the breaker OPEN once the count or
# the window threshold is crossed. The read-count → increment → write is a
# read-modify-write of the shared state file, so it runs under the state lock
# (`${state}.lock`): without it, concurrent failures both read the same count
# and one increment is lost, delaying the trip.
_chpc_ssh_note_failure() {
  local now="$1" max="$2" window="$3" cooldown="$4" file lock
  file="$(_chpc_ssh_state_file)"
  mkdir -p "$(dirname "$file")"
  lock="${file}.lock"
  _chpc_ssh_with_lock "$lock" _chpc_ssh_note_failure_crit "$now" "$max" "$window" "$cooldown"
}

# Critical section for _chpc_ssh_note_failure — MUST run under the lock.
_chpc_ssh_note_failure_crit() {
  local now="$1" max="$2" window="$3" cooldown="$4" count first_fail open should_open=0
  open="$(_chpc_ssh_state_get open)"; open="${open:-0}"
  if [ "$open" = "2" ]; then
    # The single half-open probe just FAILED → re-open immediately, WITHOUT
    # restarting a fresh MAX_FAILURES streak (the node is still unreachable).
    count="$(_chpc_ssh_state_get count)"; count="${count:-0}"
    _chpc_ssh_state_write "$count" "$now" 1 "$now"
    _chpc_ssh_halt_msg "$count" "$cooldown" "$now"
    return 0
  fi
  count="$(_chpc_ssh_state_get count)";           count="${count:-0}"
  first_fail="$(_chpc_ssh_state_get first_fail)"; first_fail="${first_fail:-0}"
  count="$(( count + 1 ))"
  [ "$count" -eq 1 ] && first_fail="$now"
  [ "$count" -ge "$max" ] && should_open=1
  [ "$(( now - first_fail ))" -ge "$window" ] && should_open=1
  if [ "$should_open" = "1" ]; then
    _chpc_ssh_state_write "$count" "$first_fail" 1 "$now"
    _chpc_ssh_halt_msg "$count" "$cooldown" "$now"
  else
    _chpc_ssh_state_write "$count" "$first_fail" 0 0
  fi
}

# ── git-push participation helpers ────────────────────────────────────────────
# `git push` to a CHPC bare repo is NOT an ssh call, so it cannot route through
# chpc_ssh. These three let a push participate in the same breaker: guard BEFORE
# the push, then record the outcome. All THREE no-op (return 0 / bypass) for a
# non-CHPC host, so RIS pushes are unaffected. The host argument classifies;
# the persistent state is not host-keyed, so any CHPC-shaped token works.

# Return 0 if a CHPC attempt is currently allowed; non-zero (3) if it must be
# halted (breaker OPEN within cooldown, or degraded mode without a healthcheck).
# Spawns NO ssh.
chpc_ssh_guard() {
  local host="${1:-${REMOTE:-}}"
  local _BREAKER_CLUSTER
  _BREAKER_CLUSTER="$(_chpc_ssh_cluster "$host")"
  # Guard and wrapper must agree on scope, or a caller could pass a pre-flight the
  # actual call then refuses.
  [ -n "$_BREAKER_CLUSTER" ] || return 0                # not a cluster → always allowed
  [ "${CHPC_SSH_DISABLE:-0}" = "1" ] && return 0        # breaker disabled → allowed
  if chpc_is_degraded && [ "${CHPC_SSH_HEALTHCHECK:-0}" != "1" ]; then
    _chpc_ssh_degraded_msg
    return 3
  fi
  [ "${CHPC_SSH_RESET:-0}" = "1" ] && _chpc_ssh_state_reset
  local now cooldown oc
  now="$(_chpc_ssh_now)"
  cooldown="$(_chpc_ssh_int "${CHPC_SSH_COOLDOWN_SEC:-600}" 600)"
  _chpc_ssh_open_check "$now" "$cooldown"; oc=$?
  [ "$oc" -eq 3 ] && return 3
  # A git push is an intended CHPC attempt: count it toward the volume cap so a
  # burst of pushes is throttled just like a burst of ssh. Check the cap BEFORE
  # marking half-open so a rate refusal cannot strand the breaker at open=2.
  if ! _chpc_ssh_rate_check_and_record; then
    _chpc_ssh_rate_msg
    return 4
  fi
  # oc==2 → this guarded push IS the single half-open probe; the caller records
  # its outcome via chpc_ssh_record_{success,failure} (a failure re-opens).
  [ "$oc" -eq 2 ] && _chpc_ssh_mark_halfopen "$now"
  return 0
}

# Record a failed CHPC attempt (increment/trip the breaker). No-op for non-CHPC.
chpc_ssh_record_failure() {
  local host="${1:-${REMOTE:-}}"
  _chpc_ssh_is_chpc "$host" || return 0
  [ "${CHPC_SSH_DISABLE:-0}" = "1" ] && return 0
  local now max window cooldown
  now="$(_chpc_ssh_now)"
  max="$(_chpc_ssh_int "${CHPC_SSH_MAX_FAILURES:-10}" 10)"
  window="$(_chpc_ssh_int "${CHPC_SSH_FAIL_WINDOW_SEC:-180}" 180)"
  cooldown="$(_chpc_ssh_int "${CHPC_SSH_COOLDOWN_SEC:-600}" 600)"
  _chpc_ssh_note_failure "$now" "$max" "$window" "$cooldown"
  return 0
}

# Record a successful CHPC attempt (reset/close the breaker). No-op for non-CHPC.
chpc_ssh_record_success() {
  local host="${1:-${REMOTE:-}}"
  _chpc_ssh_is_chpc "$host" || return 0
  [ "${CHPC_SSH_DISABLE:-0}" = "1" ] && return 0
  _chpc_ssh_state_reset
  return 0
}

# ── The wrapper ───────────────────────────────────────────────────────────────
# Usage: chpc_ssh <ssh args…>
#   Returns the ssh exit code, or 3 when refused by an OPEN breaker / degraded.
# NOTE: every transport invocation is guarded with `|| rc=$?` so a failing ssh
# never trips an ambient `set -e` in the calling script (status.sh) before the
# breaker logic can record the failure.
chpc_ssh() {
  local host rc=0 _BREAKER_CLUSTER
  host="$(_chpc_ssh_target_host "$@")"
  # `local` above scopes the cluster to THIS call, so sequential calls to different
  # clusters cannot leak state selection into one another.
  _BREAKER_CLUSTER="$(_chpc_ssh_cluster "$host")"

  # Not a cluster host (GitHub, localhost, …) → bypass entirely: no state read or
  # write, never refused, and NO injected options. RIS is NO LONGER in this category
  # (2026-08-21); see _chpc_ssh_cluster for why.
  if [ -z "$_BREAKER_CLUSTER" ]; then
    _chpc_ssh_transport "$@" || rc=$?
    return "$rc"
  fi

  # CHPC path: inject fail-fast options as the LEADING args so EVERY CHPC caller
  # — especially status.sh, which passes none — times out fast instead of
  # blocking in D-state on a wedged login node. ssh honours the FIRST occurrence
  # of a duplicated -o, so callers that already pass ConnectTimeout are fine.
  local ct
  ct="$(_chpc_ssh_int "$(_chpc_ssh_tunable CONNECT_TIMEOUT 10)" 10)"
  set -- -o ConnectTimeout="$ct" -o ServerAliveInterval=15 -o ServerAliveCountMax=3 "$@"

  # Breaker globally disabled → run ssh, but never consult or write state.
  if [ "${CHPC_SSH_DISABLE:-0}" = "1" ]; then
    _chpc_ssh_transport "$@" || rc=$?
    return "$rc"
  fi

  # Degraded mode → refuse CHPC ssh immediately UNLESS this is a monitoring
  # health check (CHPC_SSH_HEALTHCHECK=1), which is still allowed but still
  # counted by the breaker (it falls through to the normal path below).
  #
  # Degraded mode is a CHPC-only ROUTING concept — it exists to push work TO RIS — so a
  # RIS call must never consult the CHPC sentinel. Otherwise flipping CHPC to degraded
  # would refuse the very cluster the flip is meant to route work to.
  if [ "$_BREAKER_CLUSTER" = "chpc" ] && chpc_is_degraded \
       && [ "${CHPC_SSH_HEALTHCHECK:-0}" != "1" ]; then
    _chpc_ssh_degraded_msg
    return 3
  fi

  # Operator-forced reset on this call.
  if [ "${CHPC_SSH_RESET:-0}" = "1" ]; then
    _chpc_ssh_state_reset
  fi

  local max window cooldown now oc
  max="$(_chpc_ssh_int "$(_chpc_ssh_tunable MAX_FAILURES 10)" 10)"
  window="$(_chpc_ssh_int "$(_chpc_ssh_tunable FAIL_WINDOW_SEC 180)" 180)"
  cooldown="$(_chpc_ssh_int "$(_chpc_ssh_tunable COOLDOWN_SEC 600)" 600)"
  now="$(_chpc_ssh_now)"

  # If OPEN: refuse within the cooldown (rc 3). Past cooldown → oc==2 (allow ONE
  # half-open probe, marked below just before the transport).
  _chpc_ssh_open_check "$now" "$cooldown"; oc=$?
  [ "$oc" -eq 3 ] && return 3

  # Volume cap: refuse (return 4, distinct from the breaker's 3) once too many
  # CHPC attempts land in the rolling window — regardless of success/failure,
  # and including health checks. No ssh is spawned when refused. Checked BEFORE
  # marking half-open so a rate refusal cannot strand the breaker at open=2.
  if ! _chpc_ssh_rate_check_and_record; then
    _chpc_ssh_rate_msg
    return 4
  fi

  # Mark the single half-open probe (if past cooldown) right before attempting.
  [ "$oc" -eq 2 ] && _chpc_ssh_mark_halfopen "$now"

  # Attempt the ssh via the injectable transport.
  _chpc_ssh_transport "$@" || rc=$?

  # ssh convention: rc 255 == transport/ssh failure (node UNREACHABLE) → a
  # breaker FAILURE. rc 0 (success) or rc 1..254 (connected, remote command
  # exited non-zero → node IS reachable) → a breaker SUCCESS. Return the real rc.
  if [ "$rc" -eq 255 ]; then
    _chpc_ssh_note_failure "$now" "$max" "$window" "$cooldown"
    return "$rc"
  fi
  _chpc_ssh_state_reset            # reachable → close the breaker
  return "$rc"
}
