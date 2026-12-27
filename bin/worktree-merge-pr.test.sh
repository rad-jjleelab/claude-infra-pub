#!/usr/bin/env bash
# worktree-merge-pr.test.sh — pin the load-bearing invariants of the most
# failure-prone substrate script (SPEC_worktree_ci_substrate.md §5).
#
# Two layers:
#   • STRUCTURAL (grep-assertable, AC-WT-1/2/3/4/6): assert the source obeys
#     the §2.4 subprocess/poll-hygiene + §2.3 fast-path + §2.2 in-use gating
#     invariants. These alone would have caught every 2026-06-24 regression
#     (§3.1 attached-ci_pr.sh hang, §3.2 unbounded poll, §3.5 fast-path evasion).
#   • BEHAVIORAL (cheap, no gh mock): drive the early refusal/vantage ladder
#     (R1/R2) — the cases reachable before any gh/network call — and assert the
#     documented exit codes. A full mocked-gh classification driver (exercising
#     the §2.3 gate end-to-end) is a deliberate follow-up; the structural layer
#     pins the same R10 invariant statically in the meantime.
#
# Run:  bash ~/.claude/bin/worktree-merge-pr.test.sh
# Exit: 0 on all-pass, 1 on any failure.

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-merge-pr.sh"
MERGE_SCRIPT="$SCRIPT"          # alias used by the structural assertions
WORK_ROOT="$(mktemp -d -t worktree-merge-pr-test.XXXXXX)"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty WORK_ROOT reach `cd`/`rm -rf`
PASS=0
FAIL=0
SKIP=0
FAILED_CASES=()

cleanup() { rm -rf "$WORK_ROOT"; }
trap cleanup EXIT

# ─── assertion helpers (same vocabulary as the sibling harnesses) ───────────
assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS+1)); printf '  ✓ %s\n' "$label"
    else
        FAIL=$((FAIL+1)); FAILED_CASES+=("$label: expected '$expected', got '$actual'")
        printf '  ✗ %s — expected %q, got %q\n' "$label" "$expected" "$actual"
    fi
}

assert_ge() {  # label, floor, actual   (actual >= floor)
    local label="$1" floor="$2" actual="$3"
    if [ "$actual" -ge "$floor" ] 2>/dev/null; then
        PASS=$((PASS+1)); printf '  ✓ %s\n' "$label"
    else
        FAIL=$((FAIL+1)); FAILED_CASES+=("$label: expected >= $floor, got '$actual'")
        printf '  ✗ %s — expected >= %s, got %q\n' "$label" "$floor" "$actual"
    fi
}

# assert_grep LABEL PATTERN — the script source MUST contain a line matching.
assert_grep() {
    local label="$1" pat="$2"
    if grep -qE "$pat" "$MERGE_SCRIPT"; then
        PASS=$((PASS+1)); printf '  ✓ %s\n' "$label"
    else
        FAIL=$((FAIL+1)); FAILED_CASES+=("$label: source lacks /$pat/")
        printf '  ✗ %s — source lacks /%s/\n' "$label" "$pat"
    fi
}

# assert_no_grep LABEL PATTERN — the script source MUST NOT match (anti-pattern).
assert_no_grep() {
    local label="$1" pat="$2"
    if grep -qE "$pat" "$MERGE_SCRIPT"; then
        FAIL=$((FAIL+1)); FAILED_CASES+=("$label: source matches forbidden /$pat/")
        printf '  ✗ %s — source matches forbidden /%s/\n' "$label" "$pat"
    else
        PASS=$((PASS+1)); printf '  ✓ %s\n' "$label"
    fi
}

# count_grep PATTERN — emit the number of matching lines in the source.
count_grep() { grep -cE "$1" "$MERGE_SCRIPT"; }

# first_lineno PATTERN — 1-based line number of the first match (empty if none).
first_lineno() { grep -nE "$1" "$MERGE_SCRIPT" | head -1 | cut -d: -f1; }

# extract_fn NAME — print the `NAME() { … }` definition from the source so a
# pure (global-free at the relevant call) helper can be sourced + exercised
# directly, without driving the whole script through gh/network.
extract_fn() {
    awk -v fn="$1" '
        $0 ~ "^"fn"\\(\\) \\{" {grab=1}
        grab {print}
        grab && /^\}/ {exit}
    ' "$MERGE_SCRIPT"
}

# Build a fresh primary repo at $1 on branch `main`. $2 (optional) = "pattern_a"
# to drop the two doctrine sentinels so the script accepts it as Pattern A′.
mk_repo() {
    local dir="$1" mode="${2:-plain}"
    mkdir -p "$dir"
    (
        cd "$dir"
        git init -q -b main
        git -c user.name=test -c user.email=t@t.test commit --allow-empty -q -m init
        if [ "$mode" = "pattern_a" ]; then
            mkdir -p .github specs/infrastructure
            : > .github/PULL_REQUEST_TEMPLATE.md
            : > specs/infrastructure/SPEC_development_workflow.md
            git -c user.name=test -c user.email=t@t.test add -A
            git -c user.name=test -c user.email=t@t.test commit -q -m doctrine
        fi
    )
}

get_key() { printf '%s\n' "$2" | grep -E "^$1=" | tail -1 | sed "s/^$1=//"; }

echo "worktree-merge-pr.test.sh"
echo
echo "── structural invariants (grep-assertable) ───────────────────────────"

# ═══ AC-WT-1 — every explicit ci_pr.sh fire is detached (R13, §3.1) ═════════
# Each invocation must be `nohup bash …/ci_pr.sh "$BRANCH" … &` with a disown.
# The exact-string match excludes the `[ -x …/ci_pr.sh ]` guards and the
# prose comments that also mention ci_pr.sh.
echo "AC-WT-1: ci_pr.sh fires are nohup-detached (the §3.1 SSH-ControlMaster hang)"
N_FIRES=$(count_grep 'bash +"\$PRIMARY/hpc/ci_pr\.sh" +"\$BRANCH"')
N_DETACHED=$(count_grep 'nohup +bash +"\$PRIMARY/hpc/ci_pr\.sh" +"\$BRANCH".*&[[:space:]]*$')
assert_ge "AC-WT-1 at least one ci_pr.sh fire exists"          1 "$N_FIRES"
assert_eq "AC-WT-1 every ci_pr.sh fire is nohup-detached & bg" "$N_FIRES" "$N_DETACHED"
# No fire may be attached (any invocation line lacking nohup is the regression).
N_ATTACHED=$( { grep -E 'bash +"\$PRIMARY/hpc/ci_pr\.sh" +"\$BRANCH"' "$MERGE_SCRIPT" \
                | grep -cvE 'nohup'; } || true )
assert_eq "AC-WT-1 no attached ci_pr.sh invocation"           "0" "$N_ATTACHED"
assert_ge "AC-WT-1 a disown follows each fire"                 "$N_FIRES" "$(count_grep '^[[:space:]]*disown')"

# ═══ AC-WT-2 — every status poll is bounded (R14, §3.2) ═════════════════════
echo "AC-WT-2: every gh status poll is wrapped in the bounded-time helper"
assert_grep   "AC-WT-2 _bounded helper is defined"            '^_bounded\(\) \{'
assert_grep   "AC-WT-2 _bounded prefers timeout/gtimeout"     'timeout "\$_secs" "\$@"'
N_SLUG_POLLS=$(count_grep 'gh -R "\$REMOTE_SLUG" api')
N_BOUNDED=$(count_grep '_bounded [0-9]+ gh -R "\$REMOTE_SLUG" api')
assert_ge "AC-WT-2 at least the 3 looping polls present"      3 "$N_SLUG_POLLS"
assert_eq "AC-WT-2 every -R slug status poll is _bounded"     "$N_SLUG_POLLS" "$N_BOUNDED"

# ═══ AC-WT-3 — fast-path gates on the CI-green REMOTE tip (R10, §3.5) ═══════
# CHANGELOG_ONLY=1 (the SKIP_HPC_CI fast-path trigger) may be set ONLY when:
#   (a) the net delta vs the remote tip — CHANGELOG.md excluded — is empty, AND
#   (b) that remote tip already carries hpc-ci=success.
# The base of the diff MUST be the pushed remote tip (ls-remote), never a local
# pre-rebase SHA (the wrong base was the §3.5 / PR #172 evasion).
echo "AC-WT-3: fast-path classification is gated on the CI-green remote tip"
assert_grep "AC-WT-3 base is the pushed remote tip (ls-remote)" 'REMOTE_TIP=\$\(git -C "\$WT_PATH" ls-remote origin "\$BRANCH"'
assert_grep "AC-WT-3 diff spans remote-tip..post-rebase"       '"\$REMOTE_TIP" "\$POST_REBASE_SHA"'
assert_grep "AC-WT-3 diff excludes CHANGELOG.md"               ':!CHANGELOG\.md'
assert_grep "AC-WT-3 remote tip must be hpc-ci=success"        'if \[ "\$REMOTE_TIP_CI" = "success" \]; then'
# Two legitimate fast-path lanes set CHANGELOG_ONLY=1: the R10 remote-tip lane
# and the §3.8 docs-only-vs-main lane (AC-WT-3b below).
assert_eq   "AC-WT-3 CHANGELOG_ONLY=1 set in exactly 2 fast-path lanes" "2" "$(count_grep '^[[:space:]]*CHANGELOG_ONLY=1')"
# R10-lane nesting: empty-diff guard < success guard < first CHANGELOG_ONLY=1.
LN_DIFF=$(first_lineno 'if \[ -z "\$NON_CHANGELOG_DIFF" \]; then')
LN_SUCC=$(first_lineno 'if \[ "\$REMOTE_TIP_CI" = "success" \]; then')
LN_SET=$(first_lineno '^[[:space:]]*CHANGELOG_ONLY=1')
if [ -n "$LN_DIFF" ] && [ -n "$LN_SUCC" ] && [ -n "$LN_SET" ] \
   && [ "$LN_DIFF" -lt "$LN_SUCC" ] && [ "$LN_SUCC" -lt "$LN_SET" ]; then
    PASS=$((PASS+1)); printf '  ✓ %s\n' "AC-WT-3 CHANGELOG_ONLY=1 nested inside empty-diff AND success guards"
else
    FAIL=$((FAIL+1))
    FAILED_CASES+=("AC-WT-3 nesting: diff=$LN_DIFF succ=$LN_SUCC set=$LN_SET (want diff<succ<set)")
    printf '  ✗ %s — diff=%s succ=%s set=%s\n' "AC-WT-3 nesting" "$LN_DIFF" "$LN_SUCC" "$LN_SET"
fi

# ═══ AC-WT-3b — §3.8 docs-only-vs-MERGE-TARGET fast-path lane ═══════════════
# A docs-only PR that rebases pulls main's code into the remote-tip diff, so the
# R10 lane misclassifies it as real-code (PR #175 paid a needless Stage-3). The
# §3.8 lane reclassifies the net delta vs origin/$DEFAULT_BRANCH (green by branch
# protection) through a strict doc allowlist that cannot admit code.
echo "AC-WT-3b: docs-only-vs-merge-target fast-path lane (§3.8) is gated & project-agnostic"
assert_grep "AC-WT-3b _docs_only_vs_ref helper defined"        '^_docs_only_vs_ref\(\) \{'
assert_grep "AC-WT-3b lane compares vs origin/\$DEFAULT_BRANCH" '_docs_only_vs_ref "origin/\$DEFAULT_BRANCH" "\$POST_REBASE_SHA"'
assert_grep "AC-WT-3b lane only runs if R10 lane did not fire" '\[ "\$\{CHANGELOG_ONLY:-0\}" != "1" \]'
assert_grep "AC-WT-3b opportunistically delegates to hpc/docs_only.sh" '\[ -x "\$PRIMARY/hpc/docs_only\.sh" \]'
assert_grep "AC-WT-3b built-in allowlist mirrors the project hook" '\*\.md\|\*\.rst\|docs/\*\|specs/\*\|LICENSE\*\|AUTHORS\*\|CITATION\*'
# Second CHANGELOG_ONLY=1 (the §3.8 lane) sits after the _docs_only_vs_ref guard.
LN_LANE=$(first_lineno '_docs_only_vs_ref "origin/\$DEFAULT_BRANCH" "\$POST_REBASE_SHA"')
LN_SET2=$(grep -nE '^[[:space:]]*CHANGELOG_ONLY=1' "$MERGE_SCRIPT" | sed -n 2p | cut -d: -f1)
if [ -n "$LN_LANE" ] && [ -n "$LN_SET2" ] && [ "$LN_LANE" -lt "$LN_SET2" ]; then
    PASS=$((PASS+1)); printf '  ✓ %s\n' "AC-WT-3b §3.8 CHANGELOG_ONLY=1 is under the _docs_only_vs_ref guard"
else
    FAIL=$((FAIL+1))
    FAILED_CASES+=("AC-WT-3b §3.8 lane ordering: guard=$LN_LANE set2=$LN_SET2 (want guard<set2)")
    printf '  ✗ %s — guard=%s set2=%s\n' "AC-WT-3b §3.8 lane ordering" "$LN_LANE" "$LN_SET2"
fi

# ═══ AC-WT-4 — IN_USE gating: named holders; --allow-editor is editor-only ══
# (R5/R6, §3.7). Session-lock and non-editor holders are HARD blocks set
# unconditionally; only the editor_only branch is loosenable by --allow-editor.
echo "AC-WT-4: IN_USE refusal names holders; --allow-editor bypasses editor-only only"
assert_grep "AC-WT-4 holders printed as PID|command"          'PID \$\{_pid\}: \$\{_cmd\}'
assert_grep "AC-WT-4 session-lock is an unconditional hard block" '\[ "\$SESSION_LOCKED" -eq 1 \].*REFUSE_REASON=.*session_lock'
assert_grep "AC-WT-4 non-editor holder is an unconditional hard block" '\[ "\$NONEDITOR_HOLDERS" -gt 0 \].*REFUSE_REASON=.*non_editor_holder'
assert_grep "AC-WT-4 editor_only is the loosenable branch"    'REFUSE_REASON="editor_only"'
# --allow-editor must NOT appear on the session_lock / non_editor lines.
assert_no_grep "AC-WT-4 --allow-editor never gates session_lock" 'ALLOW_EDITOR.*session_lock|session_lock.*ALLOW_EDITOR'
assert_no_grep "AC-WT-4 --allow-editor never gates non_editor"   'ALLOW_EDITOR.*non_editor_holder|non_editor_holder.*ALLOW_EDITOR'
# Ordering: the ALLOW_EDITOR check precedes (guards) the editor_only assignment.
LN_ALLOW=$(first_lineno 'if \[ "\$ALLOW_EDITOR" -eq 1 \]; then')
LN_EONLY=$(first_lineno 'REFUSE_REASON="editor_only"')
if [ -n "$LN_ALLOW" ] && [ -n "$LN_EONLY" ] && [ "$LN_ALLOW" -lt "$LN_EONLY" ]; then
    PASS=$((PASS+1)); printf '  ✓ %s\n' "AC-WT-4 editor_only assignment is under the --allow-editor guard"
else
    FAIL=$((FAIL+1))
    FAILED_CASES+=("AC-WT-4 editor_only ordering: allow=$LN_ALLOW eonly=$LN_EONLY (want allow<eonly)")
    printf '  ✗ %s — allow=%s eonly=%s\n' "AC-WT-4 editor_only ordering" "$LN_ALLOW" "$LN_EONLY"
fi

# ═══ AC-WT-6 — removal is delegated to worktree-pop.sh (rescue ref) ═════════
# merge-pr MUST NOT `git worktree remove` directly; popping via worktree-pop.sh
# inherits its rescue-ref + dirty/in-use guards (R3).
echo "AC-WT-6: worktree removal is delegated to worktree-pop.sh (rescue-ref inherited)"
assert_grep   "AC-WT-6 delegates pop to worktree-pop.sh"      'bash "\$HOME/.claude/bin/worktree-pop\.sh" "\$WT_BASENAME"'
assert_eq     "AC-WT-6 no direct 'git worktree remove'"       "0" "$(count_grep 'git +worktree +remove')"
# Resumable state file (R9) — the per-PR journal exists and is cleared on done.
assert_grep   "AC-WT-6/R9 per-PR state file path"             'STATE_FILE="\$STATE_DIR/\$\{PR_NUMBER\}\.json"'
assert_grep   "AC-WT-6/R9 state cleared on done"              'rm -f "\$STATE_FILE"'

# ═══ AC-WT-7 — --no-pop / --keep-worktree = "hands off the worktree" ════════
# --no-pop (alias --keep-worktree) makes the wrapper a `gh pr merge --squash`
# equivalent runnable under a LIVE session: it neither pops nor rebases in-tree,
# so the dirty/session-lock/in-use gate (which only protects the rebase+pop) is
# skipped, and REBASE_NEEDED is forced to 0. The kept verdict is reported as
# POP_RESULT=skipped_keep_requested.
echo "AC-WT-7: --no-pop leaves the worktree untouched (gate + rebase skipped)"
assert_grep "AC-WT-7 --no-pop flag parsed"             '\-\-no-pop[|)]'
assert_grep "AC-WT-7 --keep-worktree alias parsed"     '\-\-keep-worktree[|)]'
assert_grep "AC-WT-7 NO_POP initialized"               '^NO_POP=0'
assert_grep "AC-WT-7 NO_POP gates the pop block"       '\[ "\$NO_POP" (-eq 1|= "1")'
assert_grep "AC-WT-7 keep verdict value"               'POP_RESULT="skipped_keep_requested"'
# The pop delegation MUST remain reachable only when keep was NOT requested.
assert_grep "AC-WT-7 pop still delegates to worktree-pop.sh" 'bash "\$HOME/.claude/bin/worktree-pop\.sh" "\$WT_BASENAME"'
# The worktree gate MUST be cleared under --no-pop (a live session must not block).
assert_grep "AC-WT-7 gate skipped under --no-pop" '\[ -n "\$REFUSE_REASON" \] && \[ "\$NO_POP" = "1" \]'
assert_grep "AC-WT-7 REFUSE_REASON cleared under --no-pop" 'REFUSE_REASON=""'
# The in-tree rebase MUST be forced off under --no-pop (never touch the worktree).
assert_grep "AC-WT-7 rebase forced off under --no-pop" '\[ "\$NO_POP" = "1" \] && \[ "\$\{REBASE_NEEDED:-0\}" = "1" \]'
# The hard gate MUST still fire when --no-pop is NOT set (pop/rebase path intact).
assert_grep "AC-WT-7 gate still emits REFUSE when popping" 'REFUSE=dirty_or_in_use'

echo

# ═══ AC-WT-8 — the post-merge fanout is GATED on hpc/fanout_guard.sh (WS2) ═══
# This is the THIRD fanout trigger (worktree-land.sh + hpc/push.sh are the others).
# It was UN-GATED: fanout_main.sh --now pushes to the HPC bares, whose post-receive
# `git reset --hard`s the shared checkout an in-flight SLURM array reads live
# (analytic_signal_sst array 7134277). It MUST consult hpc/fanout_guard.sh and DEFER
# the fanout (not the merge) when a campaign is live, mirroring worktree-land.sh.
echo "AC-WT-8: post-merge fanout consults hpc/fanout_guard.sh and can defer (WS2)"
assert_grep "AC-WT-8 --force-fanout flag parsed"         '\-\-force-fanout[|)]'
assert_grep "AC-WT-8 FORCE_FANOUT initialized"           '^FORCE_FANOUT=0'
assert_grep "AC-WT-8 guard is consulted"                 'fanout_guard\.sh'
assert_grep "AC-WT-8 guard run is time-bounded"          '_bounded [0-9]+ bash "\$PRIMARY/hpc/fanout_guard\.sh"'
assert_grep "AC-WT-8 deferred verdict value"             'FANOUT_RESULT="deferred_arrays_live"'
# The guard MUST sit BEFORE the actual fanout push (defer, not clean up after).
GUARD_LN=$(first_lineno 'bash "\$PRIMARY/hpc/fanout_guard\.sh"')
FIRE_LN=$(first_lineno 'bash "\$PRIMARY/hpc/fanout_main\.sh" --now')
assert_eq "AC-WT-8 guard precedes the fanout fire" "yes" \
    "$( [ -n "$GUARD_LN" ] && [ -n "$FIRE_LN" ] && [ "$GUARD_LN" -lt "$FIRE_LN" ] && echo yes || echo no )"
# --force-fanout MUST be able to bypass the guard (operator override).
assert_grep "AC-WT-8 --force-fanout bypasses the guard" '\[ "\$FORCE_FANOUT" = "1" \]'

echo
echo "── behavioral: early refusal / vantage ladder (R1/R2, no gh needed) ───"

# Case B1: --help → exit 0, prints the usage banner.
echo "B1: --help short-circuits to usage (exit 0)"
OUT=$(bash "$SCRIPT" --help 2>/dev/null); RC=$?
assert_eq "B1 exit code"            "0" "$RC"
assert_eq "B1 prints usage banner"  "yes" "$(printf '%s' "$OUT" | grep -q 'land a PR' && echo yes || echo no)"

# Case B2: no positional target → exit 2.
echo "B2: missing positional target → exit 2"
( cd "$WORK_ROOT" && bash "$SCRIPT" >/dev/null 2>&1 ); assert_eq "B2 exit code" "2" "$?"

# Case B3: outside any git repository → exit 1 (target given so B2 doesn't fire).
echo "B3: not inside a git repo → exit 1"
NONGIT="$WORK_ROOT/nongit"; mkdir -p "$NONGIT"
( cd "$NONGIT" && bash "$SCRIPT" 1 >/dev/null 2>&1 ); assert_eq "B3 exit code" "1" "$?"

# Case B4: invoked from a SECONDARY worktree → exit 10, REFUSE=not_primary (R2).
echo "B4: refuse from a secondary worktree (exit 10)"
PRI="$WORK_ROOT/b4/repo"; mk_repo "$PRI" pattern_a
SEC="$WORK_ROOT/b4/repo-feat"
( cd "$PRI" && git worktree add -q -b feature/b4 "$SEC" main ) >/dev/null 2>&1
OUT=$( cd "$SEC" && bash "$SCRIPT" 1 2>/dev/null ); RC=$?
assert_eq "B4 exit code (from secondary)" "10" "$RC"
assert_eq "B4 REFUSE=not_primary"         "not_primary" "$(get_key REFUSE "$OUT")"

# Case B5: primary of a non-Pattern-A repo → exit 11, REFUSE=not_pattern_a (R1).
echo "B5: refuse a non-Pattern-A primary (exit 11)"
PLAIN="$WORK_ROOT/b5/repo"; mk_repo "$PLAIN" plain
OUT=$( cd "$PLAIN" && bash "$SCRIPT" 1 2>/dev/null ); RC=$?
assert_eq "B5 exit code (not pattern A′)"  "11" "$RC"
assert_eq "B5 REFUSE=not_pattern_a"        "not_pattern_a" "$(get_key REFUSE "$OUT")"

# Case B6: Pattern-A primary but gh unavailable → exit 15, REFUSE=gh_unavailable.
# Build a gh-free PATH that still resolves git + coreutils; self-skip if that
# can't be done cleanly on this host (e.g. git and gh share one bindir).
echo "B6: refuse when gh CLI is unavailable (exit 15)"
PA="$WORK_ROOT/b6/repo"; mk_repo "$PA" pattern_a
GH_PATH="$(command -v gh 2>/dev/null || true)"
GIT_DIR_BIN="$(dirname "$(command -v git)")"
GH_DIR_BIN="${GH_PATH:+$(dirname "$GH_PATH")}"
if [ -z "$GH_PATH" ]; then
    # gh already absent — the ambient PATH suffices.
    OUT=$( cd "$PA" && bash "$SCRIPT" 1 2>/dev/null ); RC=$?
    assert_eq "B6 exit code (gh absent)"  "15" "$RC"
    assert_eq "B6 REFUSE=gh_unavailable"  "gh_unavailable" "$(get_key REFUSE "$OUT")"
elif [ "$GH_DIR_BIN" = "$GIT_DIR_BIN" ]; then
    SKIP=$((SKIP+1)); printf '  ⊘ B6 skipped — gh and git share %s; cannot strip gh without git\n' "$GIT_DIR_BIN"
else
    # Standard system dirs (git+coreutils live here on macOS/Linux); gh does not.
    SAFE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
    if PATH="$SAFE_PATH" command -v git >/dev/null 2>&1 \
       && ! PATH="$SAFE_PATH" command -v gh >/dev/null 2>&1; then
        OUT=$( cd "$PA" && PATH="$SAFE_PATH" bash "$SCRIPT" 1 2>/dev/null ); RC=$?
        assert_eq "B6 exit code (gh stripped)"  "15" "$RC"
        assert_eq "B6 REFUSE=gh_unavailable"    "gh_unavailable" "$(get_key REFUSE "$OUT")"
    else
        SKIP=$((SKIP+1)); printf '  ⊘ B6 skipped — %s does not resolve git-without-gh on this host\n' "$SAFE_PATH"
    fi
fi

# Case B7: --no-pop / --keep-worktree are RECOGNIZED flags (parsed, not treated
# as an unknown flag). With no positional target the parser must fall through to
# the "positional required" exit (2), NOT the "unknown flag" exit (2) — the exit
# code is the same, so distinguish on the stderr message.
echo "B7: --no-pop and --keep-worktree are recognized flags"
ERR=$( cd "$WORK_ROOT" && bash "$SCRIPT" --no-pop 2>&1 >/dev/null ); RC=$?
assert_eq "B7 --no-pop exit code"        "2" "$RC"
assert_eq "B7 --no-pop recognized"       "yes" "$(printf '%s' "$ERR" | grep -q 'positional' && echo yes || echo no)"
assert_eq "B7 --no-pop not unknown-flag" "no"  "$(printf '%s' "$ERR" | grep -q 'unknown flag' && echo yes || echo no)"
ERR=$( cd "$WORK_ROOT" && bash "$SCRIPT" --keep-worktree 2>&1 >/dev/null ); RC=$?
assert_eq "B7 --keep-worktree exit code"  "2" "$RC"
assert_eq "B7 --keep-worktree recognized" "yes" "$(printf '%s' "$ERR" | grep -q 'positional' && echo yes || echo no)"

# ─── summary ────────────────────────────────────────────────────────────────
echo
echo "── behavioral: _docs_only_vs_ref classifier (§3.8, built-in allowlist) ─"
# Extract the helper and exercise its built-in fallback (no hpc/docs_only.sh in
# PRIMARY) against a real temp repo. This pins the §3.8 lane's runtime verdict,
# not just its source shape.
FN_FILE="$WORK_ROOT/docs_fn.sh"
{ echo '#!/usr/bin/env bash'; extract_fn _docs_only_vs_ref; } > "$FN_FILE"
NO_HOOK="$WORK_ROOT/no_hook"; mkdir -p "$NO_HOOK"   # PRIMARY without hpc/docs_only.sh

DOCS_REPO="$WORK_ROOT/docsfix"
mkdir -p "$DOCS_REPO"
(
    cd "$DOCS_REPO"
    git init -q -b main
    mkdir -p src
    echo 'x = 1' > src/app.py
    echo '# Title' > README.md
    git -c user.name=t -c user.email=t@t.test add -A
    git -c user.name=t -c user.email=t@t.test commit -q -m base
    git checkout -q -b head-docs
    mkdir -p docs specs
    echo 'guide' > docs/guide.md
    echo 'spec'  > specs/x.rst
    echo '# more' >> README.md
    git -c user.name=t -c user.email=t@t.test add -A
    git -c user.name=t -c user.email=t@t.test commit -q -m docs-only
    git checkout -q main
    git checkout -q -b head-code
    echo 'y = 2' >> src/app.py
    echo 'd' > docs/d.md
    git -c user.name=t -c user.email=t@t.test add -A
    git -c user.name=t -c user.email=t@t.test commit -q -m mixed-code-and-docs
    git checkout -q main
) >/dev/null 2>&1

run_docs_only() {  # <ref> <sha>  → echoes the helper's rc
    (
        PRIMARY="$NO_HOOK" WT_PATH="$DOCS_REPO"
        source "$FN_FILE"
        _docs_only_vs_ref "$1" "$2"
    )
    return $?
}

echo "D1: docs-only delta (md/rst/docs/specs) → docs-only (rc 0)"
run_docs_only main head-docs; assert_eq "D1 rc" "0" "$?"
echo "D2: delta touching src/app.py → NOT docs-only (rc 1)"
run_docs_only main head-code; assert_eq "D2 rc" "1" "$?"
echo "D3: empty delta (main…main) → NOT a fast-path candidate (rc 1)"
run_docs_only main main; assert_eq "D3 rc" "1" "$?"

# D4: when PRIMARY ships hpc/docs_only.sh, the helper DELEGATES to it (and the
# verdict still matches). Uses the project's real hook if available; else a
# faithful stub with the same exit contract.
echo "D4: delegates to PRIMARY/hpc/docs_only.sh when present"
HOOK_PRIMARY="$WORK_ROOT/with_hook"; mkdir -p "$HOOK_PRIMARY/hpc"
REAL_HOOK="$(cd "$(dirname "$SCRIPT")/.." 2>/dev/null && pwd)/hpc/docs_only.sh"
ASST_HOOK="$HOME/PycharmProjects/analytic_signal_sst/hpc/docs_only.sh"
if   [ -x "$REAL_HOOK" ]; then cp "$REAL_HOOK" "$HOOK_PRIMARY/hpc/docs_only.sh"
elif [ -x "$ASST_HOOK" ]; then cp "$ASST_HOOK" "$HOOK_PRIMARY/hpc/docs_only.sh"
else
    cat > "$HOOK_PRIMARY/hpc/docs_only.sh" <<'HOOK'
#!/usr/bin/env bash
set -uo pipefail
base="${1:-}"; head="${2:-HEAD}"
[ -n "$base" ] || exit 2
files="$(git diff --name-only "${base}...${head}" 2>/dev/null)" || exit 2
[ -n "$files" ] || exit 1
while IFS= read -r f; do [ -n "$f" ] || continue
  case "$f" in *.md|*.rst|docs/*|specs/*|LICENSE*|AUTHORS*|CITATION*) : ;; *) exit 1 ;; esac
done <<EOF
$files
EOF
exit 0
HOOK
fi
chmod +x "$HOOK_PRIMARY/hpc/docs_only.sh"
run_docs_only_hook() {  # <ref> <sha>  → rc, via the PRIMARY-that-has-the-hook
    ( PRIMARY="$HOOK_PRIMARY" WT_PATH="$DOCS_REPO"; source "$FN_FILE"; _docs_only_vs_ref "$1" "$2" )
    return $?
}
run_docs_only_hook main head-docs; assert_eq "D4 docs-only via hook (rc 0)" "0" "$?"
run_docs_only_hook main head-code; assert_eq "D4 mixed via hook (rc 1)"     "1" "$?"

echo

# ═══ Case B5 — a REQUIRED context this tool cannot post is refused, not looped ═══
# The script posts no commit statuses. When the protected branch requires one that
# only another tool emits (land-ready ← worktree-land.sh), the missing context
# surfaces merely as mergeStateStatus=BLOCKED, which this script reads as "hpc-ci
# has not run" and answers by firing CI again — an unbounded loop against a shared
# cluster. Measured 2026-08-17 (#785): two invocations, ~25 min of HPC, zero progress.
echo "B5: REFUSE=requires_unsatisfiable_context when main requires land-ready (exit 16)"
PRI5="$WORK_ROOT/b5/repo"; mk_repo "$PRI5" pattern_a
( cd "$PRI5" && git remote add origin https://github.com/o/r.git ) >/dev/null 2>&1
STUB5="$WORK_ROOT/b5/bin"; mkdir -p "$STUB5"
cat > "$STUB5/gh" <<'STUB'
#!/bin/bash
# Minimal gh stub. NOTE: the script calls `gh api ... --jq '...contexts[]?'`, so the
# stub must emit the JQ-APPLIED lines (one context per line), not raw JSON.
case "$*" in
  *protection*) printf 'hpc-ci\nland-ready\n'; exit 0 ;;
  *"pr view"*)  echo '{"number":1,"state":"OPEN","headRefName":"feature/b5","mergeStateStatus":"BLOCKED","url":"https://x/1"}'; exit 0 ;;
  *"pr list"*)  echo '[{"number":1,"state":"OPEN","headRefName":"feature/b5","mergeStateStatus":"BLOCKED","url":"https://x/1"}]'; exit 0 ;;
esac
exit 0
STUB
chmod +x "$STUB5/gh"
SEC5="$WORK_ROOT/b5/repo-feat"
( cd "$PRI5" && git worktree add -q -b feature/b5 "$SEC5" main ) >/dev/null 2>&1
OUT=$( cd "$PRI5" && PATH="$STUB5:$PATH" bash "$SCRIPT" 1 2>/dev/null ); RC=$?
assert_eq "B5 exit code (unsatisfiable required context)" "16" "$RC"
assert_eq "B5 REFUSE key" "requires_unsatisfiable_context" "$(get_key REFUSE "$OUT")"
case "$OUT" in
  *worktree-land.sh*) assert_eq "B5 names the owning tool" "yes" "yes" ;;
  *)                  assert_eq "B5 names the owning tool" "yes" "no"  ;;
esac

echo
echo "─── summary ───────────────────────────────────────"
echo "  pass: $PASS"
echo "  fail: $FAIL"
echo "  skip: $SKIP"
if [ "$FAIL" -gt 0 ]; then
    echo
    echo "Failed cases:"
    for c in "${FAILED_CASES[@]}"; do echo "  - $c"; done
    exit 1
fi
exit 0
