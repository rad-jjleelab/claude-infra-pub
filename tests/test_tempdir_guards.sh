#!/usr/bin/env bash
# Every test must stop when its temp dir cannot be created.
#
# WHY (2026-12-22): with `TMP="$(mktemp -d ...)"; trap 'rm -rf "$TMP"' EXIT` and then
# `TMP="$(cd "$TMP" && pwd -P)"`, a failed mktemp leaves TMP empty, `cd ""` stays in the
# current directory, TMP becomes that directory, and the EXIT trap deletes it. Run from a
# repository root (on a host whose mktemp fails, e.g. a sandbox that denies the default temp
# dir), test_claude_infra_gate.sh deleted the whole checkout. An empty WORK_ROOT in the
# bin/*.test.sh suites would likewise let `cd "$WORK_ROOT"` work inside the real repo.
#
#   1. static: every `VAR="$(mktemp ...)"` line in tests/*.sh and bin/*.test.sh is followed by
#      the guard `[ -n "$VAR" ] && [ -d "$VAR" ] || { ...; exit 1; }`;
#   2. behaviour: the two suites that turned the failure into `rm -rf` of their own directory,
#      run inside a throwaway copy with a mktemp that always fails, exit non-zero and leave the
#      copy in place.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }

echo "── static: every temp-dir assignment is guarded ──"
unguarded=""
for f in "$ROOT"/tests/*.sh "$ROOT"/bin/*.test.sh; do
    # Print "file:line VAR" for each assignment whose next line is not the guard for VAR.
    hits="$(awk -v F="${f#"$ROOT"/}" '
        prev != "" { if ($0 !~ "\\[ -n \"\\$" prev "\" \\] && \\[ -d \"\\$" prev "\" \\]") print F ":" n " " prev; prev = "" }
        match($0, /^[[:space:]]*[A-Z_]+="?\$\{?(KEEP_TMP:-)?\$?\(mktemp/) {
            v = $0; sub(/^[[:space:]]*/, "", v); sub(/=.*/, "", v); prev = v; n = NR }
        END { if (prev != "") print F ":" n " " prev }' "$f")"
    [ -n "$hits" ] && unguarded="${unguarded}${hits}"$'\n'
done
_check "no unguarded temp-dir assignment" "" "$(printf '%s' "$unguarded" | sed '/^$/d')"

echo "── behaviour: a failing mktemp deletes nothing ──"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/tempdir-guards.XXXXXX")"
[ -n "$SCRATCH" ] && [ -d "$SCRATCH" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty SCRATCH reach `cd`/`rm -rf`
trap 'rm -rf "$SCRATCH"' EXIT
mkdir -p "$SCRATCH/bin"
printf '#!/bin/sh\necho "mktemp: simulated failure" >&2\nexit 1\n' > "$SCRATCH/bin/mktemp"
chmod +x "$SCRATCH/bin/mktemp"
for t in tests/test_claude_infra_gate.sh tests/test_sync_sandbox.sh; do
    copy="$SCRATCH/copy-$(basename "$t" .sh)"
    mkdir -p "$copy/tests" && cp "$ROOT/$t" "$copy/$t" && echo keep > "$copy/sentinel"
    (cd "$copy" && PATH="$SCRATCH/bin:$PATH" bash "$t" >/dev/null 2>&1); rc=$?
    _check "$t with a failing mktemp exits non-zero" 1 "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
    _check "$t with a failing mktemp leaves its directory" keep "$(cat "$copy/sentinel" 2>/dev/null)"
done

[ "$fail" -eq 0 ] && echo "PASS" || echo "FAILED"
exit "$fail"
