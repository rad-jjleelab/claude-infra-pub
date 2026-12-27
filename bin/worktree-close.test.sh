#!/usr/bin/env bash
# worktree-close.test.sh — pin the --reap-shells safety rails
# (SPEC_worktree_ci_substrate.md §2.2 R7 / AC-WT-5).
#
# Drives the KILL path (`--reap-shells=<pids>`) from inside a real secondary
# worktree with a hand-picked PID set, and asserts the per-PID outcomes:
#   • own-session-ancestry  → refused   (never reap ourselves/our parents)
#   • a non-shell process    → refused   (never reap a job/python)
#   • a shell cwd-OUTSIDE wt → refused   (never reap a shell parked elsewhere)
#   • a non-numeric token    → skipped   (not-a-pid)
#   • a shell cwd-INSIDE wt  → terminated (the one legitimate reap)
# Only the last PID is actually signalled; every other is refused BEFORE any
# kill, so no real process is harmed. The helper shells are leak-safe (a TERM
# trap tears down their `sleep` child) and the EXIT trap reaps any survivors.
#
# Run:  bash ~/.claude/bin/worktree-close.test.sh
# Exit: 0 on all-pass, 1 on any failure.

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-close.sh"
WORK_ROOT="$(mktemp -d -t worktree-close-test.XXXXXX)"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty WORK_ROOT reach `cd`/`rm -rf`
PASS=0
FAIL=0
SKIP=0
FAILED_CASES=()
HELPER_PIDS=()

cleanup() {
    for _p in "${HELPER_PIDS[@]:-}"; do
        [ -n "${_p:-}" ] || continue
        kill -TERM "$_p" 2>/dev/null || true
    done
    rm -rf "$WORK_ROOT"
}
trap cleanup EXIT

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS+1)); printf '  ✓ %s\n' "$label"
    else
        FAIL=$((FAIL+1)); FAILED_CASES+=("$label: expected '$expected', got '$actual'")
        printf '  ✗ %s — expected %q, got %q\n' "$label" "$expected" "$actual"
    fi
}

# assert_prefix LABEL EXPECTED_PREFIX ACTUAL
assert_prefix() {
    local label="$1" pre="$2" act="$3"
    case "$act" in
        "$pre"*) PASS=$((PASS+1)); printf '  ✓ %s\n' "$label" ;;
        *) FAIL=$((FAIL+1)); FAILED_CASES+=("$label: expected prefix '$pre', got '$act'")
           printf '  ✗ %s — expected prefix %q, got %q\n' "$label" "$pre" "$act" ;;
    esac
}

echo "worktree-close.test.sh"

if ! command -v lsof >/dev/null 2>&1; then
    echo "  ⊘ skipped — lsof unavailable; the reaper degrades to a no-op here"
    echo "PASS=$PASS FAIL=$FAIL SKIP=1"
    exit 0
fi

# ── build a primary + a real secondary worktree ─────────────────────────────
PRIMARY="$WORK_ROOT/repo"
mkdir -p "$PRIMARY"
(
    cd "$PRIMARY"
    git init -q -b main
    git -c user.name=t -c user.email=t@t.test commit --allow-empty -q -m init
)
SEC="$WORK_ROOT/repo-feat"
( cd "$PRIMARY" && git worktree add -q -b feat "$SEC" main ) >/dev/null 2>&1

# ── spawn the candidate processes ───────────────────────────────────────────
# A bare `sleep` — a NON-shell (comm=sleep). Killing it in cleanup is clean
# (no child of its own).
sleep 600 & NONSHELL=$!; HELPER_PIDS+=("$NONSHELL")

# Leak-safe parked shell: cd <dir>, background a sleep, and on SIGTERM tear the
# sleep down before exiting — so reaping/cleaning the shell never orphans it.
mk_parked() {  # <dir> -> echoes the parked shell's PID
    local dir="$1" f="$WORK_ROOT/parked_$$_${RANDOM}.sh"
    cat > "$f" <<EOF
cd "$dir" || exit 1
sleep 600 & _c=\$!
trap 'kill "\$_c" 2>/dev/null' TERM
wait "\$_c"
EOF
    # Detach the bg shell's stdio from this command-substitution pipe, else the
    # parked child holds the pipe open and \$(...) blocks until it exits.
    bash "$f" >/dev/null 2>&1 & echo $!
}
OUTSIDE=$(mk_parked "/");   HELPER_PIDS+=("$OUTSIDE")   # shell, cwd OUTSIDE the wt
INSIDE=$(mk_parked "$SEC"); HELPER_PIDS+=("$INSIDE")    # shell, cwd INSIDE the wt
# Let the parked shells reach their `cd`/`wait` so cwd resolves deterministically.
for _i in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(lsof -a -p "$INSIDE" -d cwd -F n 2>/dev/null | awk '/^n/{print substr($0,2); exit}')" = "$SEC" ] && break
    sleep 0.2
done

# ── drive the reaper from inside the secondary ──────────────────────────────
# $$ (this test's PID) is an ancestor of the script → must be refused.
PIDSET="$$,$NONSHELL,$OUTSIDE,notapid,$INSIDE"
OUT=$( cd "$SEC" && bash "$SCRIPT" --skip-gate --reap-shells="$PIDSET" 2>/dev/null )

outcome() { printf '%s\n' "$OUT" | grep -E "^$1\|" | head -1 | cut -d'|' -f2; }
detail()  { printf '%s\n' "$OUT" | grep -E "^$1\|" | head -1 | cut -d'|' -f3; }

echo "AC-WT-5: --reap-shells refusal rails (R7)"
assert_eq     "own-ancestry refused"        "refused" "$(outcome "$$")"
assert_eq     "own-ancestry detail"         "own-session-ancestry" "$(detail "$$")"
assert_eq     "non-shell refused"           "refused" "$(outcome "$NONSHELL")"
assert_prefix "non-shell detail"            "not-a-shell" "$(detail "$NONSHELL")"
assert_eq     "cwd-outside refused"         "refused" "$(outcome "$OUTSIDE")"
assert_prefix "cwd-outside detail"          "cwd-outside-worktree" "$(detail "$OUTSIDE")"
assert_eq     "non-numeric token skipped"   "skipped" "$(outcome notapid)"
assert_eq     "non-numeric detail"          "not-a-pid" "$(detail notapid)"

echo "AC-WT-5: the one legitimate reap (shell, clean tree, cwd inside) IS killed"
INSIDE_OUTCOME="$(outcome "$INSIDE")"
case "$INSIDE_OUTCOME" in
    terminated|killed) PASS=$((PASS+1)); printf '  ✓ inside-wt shell reaped (%s)\n' "$INSIDE_OUTCOME" ;;
    *) FAIL=$((FAIL+1)); FAILED_CASES+=("inside-wt shell not reaped: outcome='$INSIDE_OUTCOME'")
       printf '  ✗ inside-wt shell not reaped — outcome=%q\n' "$INSIDE_OUTCOME" ;;
esac
# …and it is actually gone.
sleep 0.3
if kill -0 "$INSIDE" 2>/dev/null; then
    FAIL=$((FAIL+1)); FAILED_CASES+=("reaped INSIDE pid still alive")
    printf '  ✗ reaped INSIDE pid %s still alive\n' "$INSIDE"
else
    PASS=$((PASS+1)); printf '  ✓ reaped INSIDE pid is gone\n'
fi

# ── refused processes must still be ALIVE (the rails are non-destructive) ────
echo "AC-WT-5: refused candidates were NOT signalled"
for label_pid in "non-shell:$NONSHELL" "cwd-outside:$OUTSIDE"; do
    _lbl="${label_pid%%:*}"; _pid="${label_pid#*:}"
    if kill -0 "$_pid" 2>/dev/null; then
        PASS=$((PASS+1)); printf '  ✓ %s holder still alive (not reaped)\n' "$_lbl"
    else
        FAIL=$((FAIL+1)); FAILED_CASES+=("$_lbl holder ($_pid) was killed despite refusal")
        printf '  ✗ %s holder %s was killed despite refusal\n' "$_lbl" "$_pid"
    fi
done

# ── refusing from the PRIMARY worktree (vantage guard, exit 10) ──────────────
echo "AC-WT-5: --reap-shells from the primary is refused (exit 10)"
( cd "$PRIMARY" && bash "$SCRIPT" --reap-shells >/dev/null 2>&1 ); assert_eq "primary vantage exit" "10" "$?"

echo
echo "─── summary ───────────────────────────────────────"
echo "  pass: $PASS"
echo "  fail: $FAIL"
echo "  skip: $SKIP"
if [ "$FAIL" -gt 0 ]; then
    echo "Failed cases:"
    for c in "${FAILED_CASES[@]}"; do echo "  - $c"; done
    exit 1
fi
exit 0
