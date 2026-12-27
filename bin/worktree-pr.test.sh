#!/usr/bin/env bash
# worktree-pr.test.sh — pin the invariants of the PR-open + hpc-ci-fire helper.
#
# Two layers (same shape as worktree-merge-pr.test.sh):
#   • STRUCTURAL (grep-assertable): the source obeys the deterministic-fire
#     contract — SKIP_HPC_CI=1 on the push, an idempotent hpc-ci status probe
#     before firing, an explicit hpc/ci_pr.sh fire, and the Pattern A′ /
#     branch-prefix / default-branch refusal ladder.
#   • BEHAVIORAL (cheap, no gh / no network): drive the local refusal ladder
#     (repo → pattern-A → default-branch → prefix → no-commits) and assert the
#     documented exit codes.
#   • BEHAVIORAL, MOCKED (M1–M16): a local bare origin, stub gh / hpc/ci_pr.sh /
#     hpc/post_pr_status.py and a hand-written session lock drive the full path:
#     --worktree seat resolution + refusals, the CI-fire bound (job id ⇒
#     submitted + pending ensured), and the docs-only policy (fire by default;
#     post success on project opt-in). No network; ~20 s (two bounded stubs).
#
# Run:  bash ~/.claude/bin/worktree-pr.test.sh
# Exit: 0 on all-pass, 1 on any failure.

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-pr.sh"
PR_SCRIPT="$SCRIPT"
WORK_ROOT="$(mktemp -d -t worktree-pr-test.XXXXXX)"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty WORK_ROOT reach `cd`/`rm -rf`
PASS=0; FAIL=0; SKIP=0
FAILED_CASES=()

cleanup() { rm -rf "$WORK_ROOT"; }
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

# assert_grep LABEL PATTERN — the script source MUST contain a matching line.
assert_grep() {
    local label="$1" pat="$2"
    if grep -qE "$pat" "$PR_SCRIPT"; then
        PASS=$((PASS+1)); printf '  ✓ %s\n' "$label"
    else
        FAIL=$((FAIL+1)); FAILED_CASES+=("$label: source lacks /$pat/")
        printf '  ✗ %s — source lacks /%s/\n' "$label" "$pat"
    fi
}

get_key() { printf '%s\n' "$2" | grep -E "^$1=" | tail -1 | sed "s/^$1=//"; }

# mk_repo <dir> <plain|pattern_a> [branch] — build a throwaway repo. When a
# branch is given, check it out (with one extra commit unless branch == main).
mk_repo() {
    local dir="$1" kind="$2" branch="${3:-}"
    mkdir -p "$dir"
    (
        cd "$dir"
        git init -q -b main
        git config user.name t; git config user.email t@t.test
        echo base > base.txt
        if [ "$kind" = "pattern_a" ]; then
            mkdir -p .github specs/infrastructure
            echo 'template' > .github/PULL_REQUEST_TEMPLATE.md
            echo 'spec'     > specs/infrastructure/SPEC_development_workflow.md
        fi
        git add -A; git commit -q -m base
        if [ -n "$branch" ] && [ "$branch" != "main" ]; then
            git checkout -q -b "$branch"
            echo more >> base.txt
            git add -A; git commit -q -m "work on $branch"
        fi
    ) >/dev/null 2>&1
}

echo "═══ STRUCTURAL: deterministic-fire + refusal-ladder invariants ═════════"

echo "S1: Pattern A′ doctrine gate"
assert_grep "S1 PR-template marker checked"      'PULL_REQUEST_TEMPLATE\.md'
assert_grep "S1 dev-workflow spec marker checked" 'SPEC_development_workflow\.md'
assert_grep "S1 REFUSE=not_pattern_a"            'REFUSE=not_pattern_a'

echo "S2: gh availability gate"
assert_grep "S2 gh presence probed"   'command -v gh'
assert_grep "S2 REFUSE=gh_unavailable" 'REFUSE=gh_unavailable'

echo "S3: never PR the trunk"
assert_grep "S3 default-branch refusal" 'REFUSE=on_default_branch'

echo "S4: branch-prefix taxonomy enforced (feature|fix|experiment|chore)"
assert_grep "S4 4-prefix regex present" 'feature\|fix\|experiment\|chore'
assert_grep "S4 REFUSE=bad_branch_prefix" 'REFUSE=bad_branch_prefix'

echo "S5: refuse a branch with no commits beyond base"
assert_grep "S5 REFUSE=no_commits"      'REFUSE=no_commits'
assert_grep "S5 counts commits vs base" 'rev-list'

echo "S6: DETERMINISTIC hpc-ci fire (the core contract)"
# The push MUST suppress the pre-push auto-fire (SKIP_HPC_CI=1) so the only
# hpc-ci submission is our explicit, idempotent one — this is exactly the
# ci_autofire_skipped... fix: don't depend on the push-hook's SHA-dedup.
assert_grep "S6 push suppresses auto-fire" 'SKIP_HPC_CI=1 git push'
assert_grep "S6 explicit ci_pr.sh fire"    'hpc/ci_pr\.sh'

echo "S7: idempotent — probe existing hpc-ci status before firing"
assert_grep "S7 queries the commit status" 'commits/.*status|/status'
assert_grep "S7 skips fire when already pending/success" 'already_pending|already_success'

echo "S8: idempotent PR creation with the template body"
assert_grep "S8 checks for an existing PR first" 'gh pr view'
assert_grep "S8 creates a DRAFT PR by default"   'gh pr create --draft'
assert_grep "S8 uses the PR template body"        '\-\-body-file'

echo "S9: flags — --ready, --gpu, --dry-run"
assert_grep "S9 --ready parsed"   '\-\-ready[|)]'
assert_grep "S9 --gpu parsed"     '\-\-gpu[|)]'
assert_grep "S9 --dry-run parsed" '\-\-dry-run[|)]'
assert_grep "S9 --gpu forwarded to ci_pr.sh" 'ci_pr\.sh.*gpu|GPU_ARG|--gpu'

echo "S10: bounded network calls (no unbounded gh/ssh hang)"
assert_grep "S10 _bounded helper defined" '_bounded\(\) \{'
assert_grep "S10 ci_pr.sh bound is configurable" 'WORKTREE_PR_CI_TIMEOUT'

echo "S11: --worktree reuses the shared seat-resolution + session-lock primitives"
assert_grep "S11 resolves seats via git worktree list --porcelain" 'worktree list --porcelain'
assert_grep "S11 reuses worktree-session-lock.sh check (not a re-derived lock)" 'worktree-session-lock\.sh'
assert_grep "S11 check is run against the seat gitdir" 'check --gitdir "\$SEAT_GD"'

echo "S12: absent is not passing — a docs-only diff never leaves hpc-ci unposted"
if grep -qE 'CI_RESULT=skipped_docs_only' "$PR_SCRIPT"; then
    FAIL=$((FAIL+1)); FAILED_CASES+=("S12 skipped_docs_only (no status) path removed")
    printf '  ✗ %s\n' "S12 skipped_docs_only (no status) path removed"
else
    PASS=$((PASS+1)); printf '  ✓ %s\n' "S12 skipped_docs_only (no status) path removed"
fi
assert_grep "S12 docs fast path is the project's hpc/docs_only.sh opt-in" '\[ -x "\$TOP/hpc/docs_only\.sh" \] && DOCS_FAST_PATH=1'

echo
echo "═══ BEHAVIORAL: local refusal ladder (no gh / no network) ══════════════"

echo "B1: --help → exit 0, prints usage"
OUT=$(bash "$SCRIPT" --help 2>/dev/null); RC=$?
assert_eq "B1 exit code"           "0" "$RC"
assert_eq "B1 prints usage banner" "yes" "$(printf '%s' "$OUT" | grep -qi 'worktree-pr' && echo yes || echo no)"

echo "B2: not inside a git repo → exit 1"
NONGIT="$WORK_ROOT/nongit"; mkdir -p "$NONGIT"
( cd "$NONGIT" && bash "$SCRIPT" >/dev/null 2>&1 ); assert_eq "B2 exit code" "1" "$?"

echo "B3: non-Pattern-A repo → exit 11"
PLAIN="$WORK_ROOT/b3"; mk_repo "$PLAIN" plain feature/x
OUT=$( cd "$PLAIN" && bash "$SCRIPT" 2>/dev/null ); RC=$?
assert_eq "B3 exit code"            "11" "$RC"
assert_eq "B3 REFUSE=not_pattern_a" "not_pattern_a" "$(get_key REFUSE "$OUT")"

echo "B4: on the default branch (trunk) → exit 12"
PA4="$WORK_ROOT/b4"; mk_repo "$PA4" pattern_a            # stays on main
OUT=$( cd "$PA4" && bash "$SCRIPT" 2>/dev/null ); RC=$?
assert_eq "B4 exit code"               "12" "$RC"
assert_eq "B4 REFUSE=on_default_branch" "on_default_branch" "$(get_key REFUSE "$OUT")"

echo "B5: ineligible branch prefix → exit 16"
PA5="$WORK_ROOT/b5"; mk_repo "$PA5" pattern_a bogus/x
OUT=$( cd "$PA5" && bash "$SCRIPT" 2>/dev/null ); RC=$?
assert_eq "B5 exit code"                "16" "$RC"
assert_eq "B5 REFUSE=bad_branch_prefix" "bad_branch_prefix" "$(get_key REFUSE "$OUT")"

echo "B6: unknown flag → exit 2"
PA6="$WORK_ROOT/b6"; mk_repo "$PA6" pattern_a chore/y
( cd "$PA6" && bash "$SCRIPT" --bogus-flag >/dev/null 2>&1 ); assert_eq "B6 exit code" "2" "$?"

echo "B7: good branch with no commits beyond base → exit 13"
PA7="$WORK_ROOT/b7"; mk_repo "$PA7" pattern_a
( cd "$PA7" && git checkout -q -b chore/empty ) >/dev/null 2>&1   # no extra commit
OUT=$( cd "$PA7" && bash "$SCRIPT" 2>/dev/null ); RC=$?
assert_eq "B7 exit code"         "13" "$RC"
assert_eq "B7 REFUSE=no_commits" "no_commits" "$(get_key REFUSE "$OUT")"

echo
echo "═══ BEHAVIORAL (mocked gh / ci_pr.sh / post_pr_status / session lock) ═"
# Fixture: a local bare "origin", a Pattern A′ primary on main whose base commit
# carries stub hpc/ci_pr.sh + hpc/post_pr_status.py (so every branch and seat
# has them), and a stub `gh` first on PATH. Every call is logged; nothing leaves
# the machine. Hooks are pointed at an empty dir so the operator's global
# core.hooksPath never runs inside the fixture.

STUB_BIN="$WORK_ROOT/stubbin"; mkdir -p "$STUB_BIN" "$WORK_ROOT/nohooks"
cat > "$STUB_BIN/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
case "$1 $2" in
    "pr view")
        case " $* " in *" body "*) echo "authored body"; exit 0 ;; esac
        echo '{"isDraft":true,"number":7,"state":"OPEN","url":"https://github.com/t/r/pull/7"}'
        exit 0 ;;
    "pr create") echo "https://github.com/t/r/pull/7"; exit 0 ;;
    "pr ready")  exit 0 ;;
esac
if [ "$1" = "api" ]; then
    case "$*" in
        */statuses/*) echo "gh-status $*" >> "$POST_LOG"; exit "${STUB_GH_POST_RC:-0}" ;;
        */commits/*)  [ -f "${GH_STATE_FILE:-/nonexistent}" ] && cat "$GH_STATE_FILE"; exit 0 ;;
    esac
fi
exit 0
GH
chmod +x "$STUB_BIN/gh"

# mk_fixture <dir> [docs_fast] — primary at <dir>/primary, origin at <dir>/origin.git.
mk_fixture() {
    local d="$1" docs_fast="${2:-}"
    mkdir -p "$d"
    git init -q --bare "$d/origin.git"
    (
        cd "$d" && git init -q -b main primary && cd primary || exit 1
        git config user.name t; git config user.email t@t.test
        git config core.hooksPath "$WORK_ROOT/nohooks"
        mkdir -p .github specs/infrastructure hpc
        echo template > .github/PULL_REQUEST_TEMPLATE.md
        echo spec     > specs/infrastructure/SPEC_development_workflow.md
        echo base     > code.py
        cat > hpc/ci_pr.sh <<'CI'
#!/usr/bin/env bash
echo "CI_PR_CALLED $* cwd=$(pwd -P)" >> "$CI_CALLS"
sha=$(git rev-parse HEAD)
echo "[ci_pr] branch=$1 sha=${sha:0:8} gpu=false dry-run=false"
case "${STUB_CI_MODE:-ok}" in
    ok)              echo "[ci_pr] CPU JOB_ID=4242"
                     echo "[post_pr_status] OK — context=hpc-ci state=pending sha=${sha:0:8} id=1"
                     exit 0 ;;
    ok_nopending)    echo "[ci_pr] CPU JOB_ID=4244"
                     echo "[ci_pr] WARNING: failed to post pending status" >&2
                     exit 0 ;;
    hang_after_job)  echo "[ci_pr] CPU JOB_ID=4243"; sleep 20; exit 0 ;;
    hang_before_job) sleep 20; exit 0 ;;
    refuse_after_job) echo "[ci_pr] CPU JOB_ID=4250"
                     echo "ERROR: attribution — cpu job 4250 was submitted from a snapshot the cluster reports as 'deadbeef'" >&2
                     exit "${STUB_CI_REFUSE_RC:-8}" ;;
    fail)            echo "ERROR: sbatch submission failed" >&2; exit 3 ;;
    unverified)      echo "COULD NOT VERIFY: origin could not be queried" >&2; exit 5 ;;
esac
CI
        cat > hpc/post_pr_status.py <<'PY'
#!/usr/bin/env python3
import os, sys
with open(os.environ["POST_LOG"], "a") as f:
    f.write("post_pr_status " + " ".join(sys.argv[1:]) + "\n")
rc = int(os.environ.get("STUB_POST_RC", "0"))
if rc == 0:
    print("[post_pr_status] OK — stub")
sys.exit(rc)
PY
        echo 'GH_REPO="${GH_REPO:-t/r}"' > hpc/project.conf
        chmod +x hpc/ci_pr.sh hpc/post_pr_status.py
        if [ "$docs_fast" = "docs_fast" ]; then
            cp "$(dirname "$SCRIPT")/../hpc-toolkit/bin/docs_only.sh" hpc/docs_only.sh
            chmod +x hpc/docs_only.sh
        fi
        git add -A; git commit -q -m base
        git remote add origin "$d/origin.git"
        git push -q origin main
        git fetch -q origin
    ) >/dev/null 2>&1
}

# add_seat <primary> <seat-path> <branch> <code|docs> — a /worktree-push-shaped seat.
add_seat() {
    local p="$1" seat="$2" br="$3" kind="$4"
    mkdir -p "$(dirname "$seat")"
    (
        git -C "$p" worktree add -q -b "$br" "$seat" main
        cd "$seat" || exit 1
        if [ "$kind" = docs ]; then echo doc > NOTES.md; else echo change >> code.py; fi
        git add -A; git commit -q -m "work on $br"
    ) >/dev/null 2>&1
}

# run_pr <dir> [args…] — run the script from <dir> with all stubs wired; sets OUT/RC.
run_pr() {
    local dir="$1"; shift
    OUT=$( cd "$dir" && PATH="$STUB_BIN:$PATH" GH_LOG="$FX/gh.log" POST_LOG="$FX/post.log" \
           CI_CALLS="$FX/ci_calls.log" GH_STATE_FILE="$FX/gh_state" \
           CLAUDE_CODE_SESSION_ID="caller-session" CLAUDE_WT_LOCK_CLAUDE_PID=none \
           WORKTREE_PR_CI_TIMEOUT="${WORKTREE_PR_CI_TIMEOUT:-3}" \
           bash "$SCRIPT" "$@" 2>"$FX/stderr.log" ); RC=$?
}
# n_lines <file> [pattern] — count matching lines; 0 when the file is absent.
n_lines() { local n=0; [ -f "$1" ] && n=$(grep -c -e "${2:-.}" "$1"); echo "${n:-0}"; }
realp() { (cd "$1" && pwd -P); }

echo "M1: in-seat run, code change → unchanged behaviour (fired, ci_pr's own pending)"
FX="$WORK_ROOT/m1"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-a" chore/a code
STUB_CI_MODE=ok run_pr "$FX/primary-chore-a"
assert_eq "M1 exit 0"               "0"       "$RC"
assert_eq "M1 RESULT=success"       "success" "$(get_key RESULT "$OUT")"
assert_eq "M1 BRANCH"               "chore/a" "$(get_key BRANCH "$OUT")"
assert_eq "M1 CI_RESULT=fired"      "fired"   "$(get_key CI_RESULT "$OUT")"
assert_eq "M1 CI_JOB_ID=4242"       "4242"    "$(get_key CI_JOB_ID "$OUT")"
assert_eq "M1 PUSH_RESULT=pushed"   "pushed"  "$(get_key PUSH_RESULT "$OUT")"
assert_eq "M1 ci_pr.sh fired once"  "1"       "$(n_lines "$FX/ci_calls.log")"
assert_eq "M1 no extra status post" "0"       "$(n_lines "$FX/post.log")"
assert_eq "M1 origin holds the seat tip" "$(git -C "$FX/primary-chore-a" rev-parse HEAD)" \
          "$(git -C "$FX/origin.git" rev-parse refs/heads/chore/a 2>/dev/null)"

echo "M2: primary --worktree <basename> → behaves as if run inside the seat"
FX="$WORK_ROOT/m2"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-b" chore/b code
STUB_CI_MODE=ok run_pr "$FX/primary" --worktree primary-chore-b
assert_eq "M2 exit 0"           "0"       "$RC"
assert_eq "M2 BRANCH=chore/b"   "chore/b" "$(get_key BRANCH "$OUT")"
assert_eq "M2 SEAT_PATH"        "$(realp "$FX/primary-chore-b")" "$(realp "$(get_key SEAT_PATH "$OUT")")"
assert_eq "M2 CI_RESULT=fired"  "fired"   "$(get_key CI_RESULT "$OUT")"
assert_eq "M2 ci_pr.sh ran IN the seat" "1" \
    "$(n_lines "$FX/ci_calls.log" "cwd=$(realp "$FX/primary-chore-b")\$")"
assert_eq "M2 origin holds the seat tip" "$(git -C "$FX/primary-chore-b" rev-parse HEAD)" \
          "$(git -C "$FX/origin.git" rev-parse refs/heads/chore/b 2>/dev/null)"
assert_eq "M2 primary still on main" "main" "$(git -C "$FX/primary" branch --show-current)"

echo "M3: primary --worktree <branch> (dry-run) resolves by branch name"
run_pr "$FX/primary" --worktree=chore/b --dry-run
assert_eq "M3 exit 0"          "0"       "$RC"
assert_eq "M3 BRANCH=chore/b"  "chore/b" "$(get_key BRANCH "$OUT")"
assert_eq "M3 SEAT_PATH"       "$(realp "$FX/primary-chore-b")" "$(realp "$(get_key SEAT_PATH "$OUT")")"
assert_eq "M3 SEAT_LOCK=free"  "free"    "$(get_key SEAT_LOCK "$OUT")"

echo "M4: --worktree with no matching seat → exit 18 REFUSE=worktree_no_match"
run_pr "$FX/primary" --worktree nope --dry-run
assert_eq "M4 exit 18"   "18"                "$RC"
assert_eq "M4 REFUSE"    "worktree_no_match" "$(get_key REFUSE "$OUT")"

echo "M5: --worktree matching two seats → exit 19 REFUSE=worktree_ambiguous"
FX="$WORK_ROOT/m5"; mk_fixture "$FX"
add_seat "$FX/primary" "$FX/p1/dup" chore/d1 code
add_seat "$FX/primary" "$FX/p2/dup" chore/d2 code
run_pr "$FX/primary" --worktree dup --dry-run
assert_eq "M5 exit 19"   "19"                 "$RC"
assert_eq "M5 REFUSE"    "worktree_ambiguous" "$(get_key REFUSE "$OUT")"

echo "M6: seat held by ANOTHER live session → exit 14 REFUSE=seat_session_locked"
FX="$WORK_ROOT/m6"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-c" chore/c code
SEAT_GD=$(git -C "$FX/primary-chore-c" rev-parse --absolute-git-dir)
printf 'OWNER=other-session\nPID=\nSESSION_ID=other-session\nHOSTNAME=%s\nWORKTREE=%s\nHEARTBEAT_EPOCH=%s\n' \
    "$(hostname)" "$FX/primary-chore-c" "$(date +%s)" > "$SEAT_GD/claude-session.lock"
STUB_CI_MODE=ok run_pr "$FX/primary" --worktree primary-chore-c
assert_eq "M6 exit 14"            "14"                  "$RC"
assert_eq "M6 REFUSE"             "seat_session_locked" "$(get_key REFUSE "$OUT")"
assert_eq "M6 nothing pushed"     ""  "$(git -C "$FX/origin.git" rev-parse --verify -q refs/heads/chore/c)"
assert_eq "M6 ci_pr.sh not fired" "0" "$(n_lines "$FX/ci_calls.log")"

echo "M6b: seat lock owned by the CALLER itself → allowed"
printf 'OWNER=caller-session\nPID=\nSESSION_ID=caller-session\nHOSTNAME=%s\nWORKTREE=%s\nHEARTBEAT_EPOCH=%s\n' \
    "$(hostname)" "$FX/primary-chore-c" "$(date +%s)" > "$SEAT_GD/claude-session.lock"
run_pr "$FX/primary" --worktree primary-chore-c --dry-run
assert_eq "M6b exit 0"          "0"    "$RC"
assert_eq "M6b SEAT_LOCK=self"  "self" "$(get_key SEAT_LOCK "$OUT")"

echo "M6c: seat held via a LIVE PID (stale heartbeat) → exit 14 REFUSE=seat_session_locked"
sleep 60 & LIVE_PID=$!
printf 'OWNER=other-session\nPID=%s\nSESSION_ID=other-session\nHOSTNAME=%s\nWORKTREE=%s\nHEARTBEAT_EPOCH=1\n' \
    "$LIVE_PID" "$(hostname)" "$FX/primary-chore-c" > "$SEAT_GD/claude-session.lock"
CLAUDE_WT_LOCK_PROC_PATTERN=sleep run_pr "$FX/primary" --worktree primary-chore-c --dry-run
assert_eq "M6c exit 14"  "14"                  "$RC"
assert_eq "M6c REFUSE"   "seat_session_locked" "$(get_key REFUSE "$OUT")"
assert_eq "M6c LOCK_PID is the live pid" "$LIVE_PID" "$(get_key LOCK_PID "$OUT")"

echo "M6d: same lock once that PID is dead (heartbeat stale) → not locked"
kill "$LIVE_PID" 2>/dev/null; wait "$LIVE_PID" 2>/dev/null
CLAUDE_WT_LOCK_PROC_PATTERN=sleep run_pr "$FX/primary" --worktree primary-chore-c --dry-run
assert_eq "M6d exit 0"   "0" "$RC"
assert_eq "M6d no REFUSE" "" "$(get_key REFUSE "$OUT")"

echo "M7: --worktree from inside a seat → exit 17 REFUSE=not_primary"
run_pr "$FX/primary-chore-c" --worktree primary-chore-c --dry-run
assert_eq "M7 exit 17"  "17"          "$RC"
assert_eq "M7 REFUSE"   "not_primary" "$(get_key REFUSE "$OUT")"

echo "M8: primary on the default branch, no --worktree → exit 12, message suggests --worktree"
run_pr "$FX/primary"
assert_eq "M8 exit 12"   "12"                "$RC"
assert_eq "M8 REFUSE"    "on_default_branch" "$(get_key REFUSE "$OUT")"
assert_eq "M8 suggests --worktree" "yes" "$(printf '%s' "$OUT" | grep -q -e '--worktree' && echo yes || echo no)"

echo "M9: ci_pr.sh bound expires AFTER printing a CPU JOB_ID → submitted + pending posted"
FX="$WORK_ROOT/m9"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-e" chore/e code
STUB_CI_MODE=hang_after_job run_pr "$FX/primary-chore-e"
SEAT_SHA=$(git -C "$FX/primary-chore-e" rev-parse HEAD)
assert_eq "M9 exit 0"                 "0"         "$RC"
assert_eq "M9 RESULT=success"         "success"   "$(get_key RESULT "$OUT")"
assert_eq "M9 CI_RESULT=submitted"    "submitted" "$(get_key CI_RESULT "$OUT")"
assert_eq "M9 CI_JOB_ID=4243"         "4243"      "$(get_key CI_JOB_ID "$OUT")"
assert_eq "M9 CI_RC=124"              "124"       "$(get_key CI_RC "$OUT")"
assert_eq "M9 CI_PENDING=posted_by_worktree_pr" "posted_by_worktree_pr" "$(get_key CI_PENDING "$OUT")"
assert_eq "M9 posted to project.conf's GH_REPO" "1" "$(n_lines "$FX/post.log" '--repo t/r ')"
assert_eq "M9 pending posted for the head sha" "1" \
    "$(n_lines "$FX/post.log" "--sha $SEAT_SHA .*--state pending")"

# ci_pr.sh's own refusal AFTER printing a CPU JOB_ID (idif2026: rc 8 from
# _ci_pr_attribute when the cluster reports the wrong snapshot sha) withholds
# pending on purpose. Only a bound expiry (124/137) counts as "submitted despite rc".
for REF_RC in 8 5; do
echo "M9b(rc $REF_RC): ci_pr.sh REFUSES after printing a CPU JOB_ID → exit 21, no pending posted"
FX="$WORK_ROOT/m9b-$REF_RC"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-e2" chore/e2 code
STUB_CI_MODE=refuse_after_job STUB_CI_REFUSE_RC=$REF_RC run_pr "$FX/primary-chore-e2"
assert_eq "M9b($REF_RC) exit 21"             "21"             "$RC"
assert_eq "M9b($REF_RC) HANDOFF"             "ci_fire_failed" "$(get_key HANDOFF "$OUT")"
assert_eq "M9b($REF_RC) no RESULT=success"   ""               "$(get_key RESULT "$OUT")"
assert_eq "M9b($REF_RC) CI_RC"               "$REF_RC"        "$(get_key CI_RC "$OUT")"
assert_eq "M9b($REF_RC) CI_JOB_ID reported"  "4250"           "$(get_key CI_JOB_ID "$OUT")"
assert_eq "M9b($REF_RC) CI_RESULT"           "refused_after_submit" "$(get_key CI_RESULT "$OUT")"
assert_eq "M9b($REF_RC) no pending posted"   "0" "$(n_lines "$FX/post.log" 'pending')"
done

echo "M10: bound expires with NO job id → exit 22 HANDOFF=ci_fire_could_not_run"
FX="$WORK_ROOT/m10"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-f" chore/f code
STUB_CI_MODE=hang_before_job run_pr "$FX/primary-chore-f"
assert_eq "M10 exit 22"  "22"                    "$RC"
assert_eq "M10 HANDOFF"  "ci_fire_could_not_run" "$(get_key HANDOFF "$OUT")"
assert_eq "M10 no pending claimed" "0" "$(n_lines "$FX/post.log")"

echo "M10b: ci_pr.sh COULD NOT VERIFY (rc 5) → exit 22 (could not run, not failed)"
STUB_CI_MODE=unverified run_pr "$FX/primary-chore-f"
assert_eq "M10b exit 22" "22"                    "$RC"
assert_eq "M10b HANDOFF" "ci_fire_could_not_run" "$(get_key HANDOFF "$OUT")"

echo "M11: ci_pr.sh fails (rc 3, no job id) → exit 21 HANDOFF=ci_fire_failed"
STUB_CI_MODE=fail run_pr "$FX/primary-chore-f"
assert_eq "M11 exit 21"  "21"             "$RC"
assert_eq "M11 HANDOFF"  "ci_fire_failed" "$(get_key HANDOFF "$OUT")"
assert_eq "M11 CI_RC=3"  "3"              "$(get_key CI_RC "$OUT")"

echo "M12: job id known but the pending post fails → exit 23 HANDOFF=ci_pending_unposted"
FX="$WORK_ROOT/m12"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-g" chore/g code
STUB_CI_MODE=hang_after_job STUB_POST_RC=1 run_pr "$FX/primary-chore-g"
assert_eq "M12 exit 23"         "23"                  "$RC"
assert_eq "M12 HANDOFF"         "ci_pending_unposted" "$(get_key HANDOFF "$OUT")"
assert_eq "M12 CI_JOB_ID=4243"  "4243"                "$(get_key CI_JOB_ID "$OUT")"

echo "M12b: ci_pr.sh rc 0 but its pending post failed → worktree-pr posts pending"
FX="$WORK_ROOT/m12b"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-h" chore/h code
STUB_CI_MODE=ok_nopending run_pr "$FX/primary-chore-h"
assert_eq "M12b exit 0"           "0"     "$RC"
assert_eq "M12b CI_RESULT=fired"  "fired" "$(get_key CI_RESULT "$OUT")"
assert_eq "M12b CI_PENDING"       "posted_by_worktree_pr" "$(get_key CI_PENDING "$OUT")"
assert_eq "M12b one pending post" "1" "$(n_lines "$FX/post.log" '--state pending')"

echo "M13: docs-only diff, project has NO docs fast path (default) → hpc-ci FIRES"
FX="$WORK_ROOT/m13"; mk_fixture "$FX"; add_seat "$FX/primary" "$FX/primary-chore-i" chore/i docs
STUB_CI_MODE=ok run_pr "$FX/primary-chore-i"
assert_eq "M13 exit 0"          "0"     "$RC"
assert_eq "M13 DOCS_ONLY=1"     "1"     "$(get_key DOCS_ONLY "$OUT")"
assert_eq "M13 CI_RESULT=fired" "fired" "$(get_key CI_RESULT "$OUT")"
assert_eq "M13 ci_pr.sh fired"  "1"     "$(n_lines "$FX/ci_calls.log")"
assert_eq "M13 DOCS_FAST_PATH=0" "0"    "$(get_key DOCS_FAST_PATH "$OUT")"

echo "M14: docs-only diff, project OPTS IN (hpc/docs_only.sh) → success status POSTED, no SLURM"
FX="$WORK_ROOT/m14"; mk_fixture "$FX" docs_fast; add_seat "$FX/primary" "$FX/primary-chore-j" chore/j docs
SEAT_SHA=$(git -C "$FX/primary-chore-j" rev-parse HEAD)
STUB_CI_MODE=ok run_pr "$FX/primary-chore-j"
assert_eq "M14 exit 0"            "0" "$RC"
assert_eq "M14 DOCS_FAST_PATH=1"  "1" "$(get_key DOCS_FAST_PATH "$OUT")"
assert_eq "M14 CI_RESULT"         "docs_only_success_posted" "$(get_key CI_RESULT "$OUT")"
assert_eq "M14 ci_pr.sh NOT fired" "0" "$(n_lines "$FX/ci_calls.log")"
assert_eq "M14 success posted on head sha with a docs-only description" "1" \
    "$(n_lines "$FX/post.log" "--sha $SEAT_SHA .*--state success .*docs-only")"

echo "M15: docs-only opt-in but the success post fails → exit 23 (absent is not passing)"
FX="$WORK_ROOT/m15"; mk_fixture "$FX" docs_fast; add_seat "$FX/primary" "$FX/primary-chore-k" chore/k docs
STUB_POST_RC=1 run_pr "$FX/primary-chore-k"
assert_eq "M15 exit 23"  "23"                        "$RC"
assert_eq "M15 HANDOFF"  "docs_only_status_unposted" "$(get_key HANDOFF "$OUT")"

echo "M16: docs-only opt-in + --force-ci → full hpc-ci fires"
STUB_CI_MODE=ok run_pr "$FX/primary-chore-k" --force-ci
assert_eq "M16 exit 0"           "0"     "$RC"
assert_eq "M16 CI_RESULT=fired"  "fired" "$(get_key CI_RESULT "$OUT")"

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
