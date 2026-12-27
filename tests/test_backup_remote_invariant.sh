#!/usr/bin/env bash
# Phase 1 of bin/backup-claude-infra.sh checks remotes against bin/claude_infra_remote.conf.
#
# WHY (operator rulings, 2026-11-03, verbatim): "Narrow the ban to a single allowlisted URL." /
# "You add the remote yourself with !". claude-infra is no longer "local-only": no remote, or
# exactly ALLOWED_REMOTE_NAME → ALLOWED_REMOTE_URL, is the invariant; anything else warns.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BACKUP="${ROOT}/bin/backup-claude-infra.sh"
TMP="$(mktemp -d -t backup-remote-test.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_has() { if printf '%s' "$3" | grep -q -- "$2"; then echo "  ok   $1"; else echo "  FAIL $1 (no '$2')"; fail=1; fi; }
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1; : > "$GIT_CONFIG_GLOBAL"
URL="$(sed -n 's/^ALLOWED_REMOTE_URL=//p' "$ROOT/bin/claude_infra_remote.conf")"

mk() { mkdir -p "$1"; git -C "$1" init -q -b main
       git -C "$1" -c user.name=t -c user.email=t@t.test commit -q --allow-empty -m i; }
run() { bash "$BACKUP" --repo "$1" --dry-run --bundle-dir "$TMP/bundles" 2>&1; }

R="$TMP/none"; mk "$R"
_has "no remote → ok"                 "REMOTE_STATE=none" "$(run "$R")"
R="$TMP/allowed"; mk "$R"; git -C "$R" remote add origin "$URL"
_has "allowlisted origin → ok"        "REMOTE_STATE=allowlisted" "$(run "$R")"
R="$TMP/other"; mk "$R"; git -C "$R" remote add gh git@github.com:x/y.git
_has "other remote → warn"            "REMOTE_STATE=unexpected" "$(run "$R")"
R="$TMP/extra"; mk "$R"; git -C "$R" remote add origin "$URL"; git -C "$R" remote add gh git@github.com:x/y.git
_has "allowlisted plus another → warn" "REMOTE_STATE=unexpected" "$(run "$R")"
R="$TMP/pushurl"; mk "$R"; git -C "$R" remote add origin "$URL"; git -C "$R" config remote.origin.pushurl git@evil.example:x/y.git
_has "origin with a different pushurl → warn" "REMOTE_STATE=unexpected" "$(run "$R")"

[ "$fail" -eq 0 ] && echo "PASS test_backup_remote_invariant" || { echo "FAIL test_backup_remote_invariant"; exit 1; }
