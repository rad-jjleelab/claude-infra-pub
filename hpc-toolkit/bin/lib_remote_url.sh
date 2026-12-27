#!/usr/bin/env bash
# hpc/lib_remote_url.sh — resolve a git remote's URL to a HEALTH-PROBED login node.
#
# WHY THIS EXISTS
# ---------------
# An HPC git remote is normally configured against a site load balancer:
#
#   chpc -> <user>@<login alias>:${HPC_PROJECTS}/<proj>.git
#
# The alias has TWO A records, and the nodes behind them are interchangeable only while BOTH
# mount the shared filesystem. Measured 2026-08-26 ~07:40Z while landing #915:
#
#   node 01  /scratch = the shared parallel filesystem (SHARED)
#   node 02  /scratch = a 221G node-local disk          (LOCAL disk)
#
# The shared ${HPC_SCRATCH} tree did not exist on login02 at all, so roughly half of every
# fanout died with `rc=128 does not appear to be a git repository`. Two consecutive misses
# then tripped the 600 s ssh circuit breaker, whose message blamed CHPC networking — sending
# the reader looking in the wrong place on a cluster that was entirely healthy.
#
# ⚠️ TRANSIENT, not structural. Re-measured ~08:30Z the same day: both nodes show
# `beegfs_nodev 1.6P` with the ${HPC_SCRATCH} tree present. login02's shared mount had been
# down and recovered; the `/dev/md126` was the node-local disk showing through an empty
# mountpoint — the same "unmounted stub" shape `lib_chpc_login.sh` already records for
# the second node and ceph. An outage that can strike either node at any time is precisely what a
# health-probed resolver is for; an alias picks by coin flip and cannot react at all.
#
# The cure already existed and was simply never applied to this leg:
# `resolve_chpc_login_host` / `resolve_ris_login_host` health-probe their candidates in
# order. `hpc/config.sh` has resolved `REMOTE_HOST` this way since the 2026-06 node-01
# outage, and `hpc/fanout_main.sh` already called the resolvers to SCOPE THE FANOUT GUARD
# — but reached each remote by its configured alias regardless.
#
# CONSERVATIVE BY CONSTRUCTION
# ----------------------------
# Every unknown returns the configured URL UNCHANGED: no resolver defined, resolver empty,
# resolver non-zero, remote we have no resolver for, or a URL that is not scp-style. This
# may only ever redirect a remote onto a node the health probe vouched for; it must never
# invent a target. Guessing would be strictly worse than the alias, which at least reaches
# a real node half the time.
#
# Pinned by analytic_signal_sst tests/test_fanout_login_host_routing.py and, in the toolkit,
# by claude-infra tests/test_chpc_login_resolver.sh.

# resolve_remote_push_url <remote> <configured-url>
#
# Echo the URL to use for git/ssh operations against <remote>. Takes the URL as an
# argument rather than calling `git remote get-url` itself, which keeps it a pure function
# — testable with no repo, no network, and no live login node.
resolve_remote_push_url() {
  local remote="${1:-}" url="${2:-}" host="" userpart="" hostpart="" path

  [ -n "$url" ] || return 1

  # Only `[user@]host:path` is rewritable. `scheme://…` carries its own host grammar and
  # a bare path is a local remote (the `sandbox` mirror) with no host at all.
  case "$url" in
    *://*) printf '%s\n' "$url"; return 0 ;;
    *:*)   : ;;
    *)     printf '%s\n' "$url"; return 0 ;;
  esac

  # Per-cluster resolver, guarded on being DEFINED — this library is sourced by callers
  # that may not have sourced hpc/config.sh, and an undefined resolver must degrade to the
  # configured URL rather than erroring under `set -u`/`set -e`.
  case "$remote" in
    chpc)
      declare -f resolve_chpc_login_host >/dev/null 2>&1 &&
        host="$(resolve_chpc_login_host 2>/dev/null || true)"
      ;;
    ris)
      declare -f resolve_ris_login_host >/dev/null 2>&1 &&
        host="$(resolve_ris_login_host 2>/dev/null || true)"
      ;;
  esac

  # No healthy candidate, or a remote with no resolver: keep today's behaviour exactly.
  [ -n "$host" ] || { printf '%s\n' "$url"; return 0; }

  hostpart="${url%%:*}"
  path="${url#*:}"
  case "$hostpart" in
    *@*) userpart="${hostpart%%@*}@" ;;
  esac

  printf '%s\n' "${userpart}${host}:${path}"
}

# with_resolved_remote <remote> <command...>
#
# Run <command> (a git command, or a shell function that runs git) with <remote>'s
# configured URL rewritten to the health-probed one for every git leg inside it
# (ls-remote, the lease probe, the transfer itself). Uses a one-command
# `url.<resolved>.insteadOf=<configured>` through GIT_CONFIG_COUNT in a subshell, so
# .git/config is never edited and the remote NAME (remote-tracking refs,
# --force-with-lease) keeps working. When nothing resolves, <command> runs unchanged.
# Returns <command>'s exit status.
with_resolved_remote() {
  local remote="$1" url resolved n
  shift
  url="$(git remote get-url "$remote" 2>/dev/null)" || { "$@"; return; }
  resolved="$(resolve_remote_push_url "$remote" "$url" 2>/dev/null)" || resolved="$url"
  if [ -z "$resolved" ] || [ "$resolved" = "$url" ]; then
    "$@"
    return
  fi
  n="${GIT_CONFIG_COUNT:-0}"
  (
    export GIT_CONFIG_COUNT="$((n + 1))"
    export "GIT_CONFIG_KEY_${n}=url.${resolved}.insteadOf"
    export "GIT_CONFIG_VALUE_${n}=${url}"
    "$@"
  )
}
