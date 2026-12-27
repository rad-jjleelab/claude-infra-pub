#!/usr/bin/env bash
# worktree-pop.test.sh — exercise the cloned-env detection in worktree-pop.sh.
#
# For each input shape (clean-form clone, doubled-form clone, both, neither,
# canonical-env-only), build a throwaway primary + secondary worktree, stub
# `conda env list` via a PATH-prepended shim, invoke the helper, and assert
# the emitted CLONED_ENV / CLONED_ENVS lines.
#
# Run:  bash ~/.claude/bin/worktree-pop.test.sh
# Exit: 0 on all-pass, 1 on any failure.

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-pop.sh"
WORK_ROOT="$(mktemp -d -t worktree-pop-test.XXXXXX)"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty WORK_ROOT reach `cd`/`rm -rf`
PASS=0
FAIL=0
FAILED_CASES=()

cleanup() {
    rm -rf "$WORK_ROOT"
}
trap cleanup EXIT

# Build a primary repo at $1 with one commit on `main`, and add a secondary
# worktree at the sibling path `$1-<branch_suffix>` (which mirrors what
# /worktree-push emits).  The secondary's branch is `<branch_suffix>` so
# the test does not need to think about slash-replacement.
mk_primary_with_secondary() {
    local primary="$1" branch_suffix="$2"
    local parent secondary
    parent="$(dirname "$primary")"
    secondary="$parent/$(basename "$primary")-$branch_suffix"
    mkdir -p "$primary"
    (
        cd "$primary"
        git init -q -b main
        git -c user.name=test -c user.email=t@t.test commit \
            --allow-empty -q -m "init"
        git worktree add -q -b "$branch_suffix" "$secondary" main
    )
}

# Build a PATH-shadowed `conda` stub at $1/conda. Remaining args are env
# names to include in its `conda env list` output. The stub honors only
# `conda env list`; other invocations are no-ops.
mk_conda_stub() {
    local stub_dir="$1"; shift
    mkdir -p "$stub_dir"
    {
        printf '%s\n' "#!/usr/bin/env bash"
        printf '%s\n' 'if [ "$1" = "env" ] && [ "$2" = "list" ]; then'
        printf '%s\n' '    echo "# conda environments:"'
        printf '%s\n' '    echo "#"'
        printf '%s\n' '    echo "base                  *  /opt/conda"'
        for name in "$@"; do
            # Sanitize: env names contain no whitespace in practice.
            printf '    echo "%s                     /opt/conda/envs/%s"\n' \
                "$name" "$name"
        done
        printf '%s\n' '    exit 0'
        printf '%s\n' 'fi'
        printf '%s\n' 'exit 0'
    } > "$stub_dir/conda"
    chmod +x "$stub_dir/conda"
}

# Parse a KEY=value line from helper output (last occurrence wins).
get_key() {
    local key="$1" output="$2"
    printf '%s\n' "$output" | grep -E "^${key}=" | tail -1 | sed "s/^${key}=//"
}

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS+1))
        printf '  ✓ %s\n' "$label"
    else
        FAIL=$((FAIL+1))
        FAILED_CASES+=("$label: expected '$expected', got '$actual'")
        printf '  ✗ %s — expected %q, got %q\n' "$label" "$expected" "$actual"
    fi
}

assert_contains() {
    local label="$1" needle="$2" haystack="$3"
    case "$haystack" in
        *"$needle"*)
            PASS=$((PASS+1))
            printf '  ✓ %s\n' "$label"
            ;;
        *)
            FAIL=$((FAIL+1))
            FAILED_CASES+=("$label: expected to contain '$needle', got '$haystack'")
            printf '  ✗ %s — expected to contain %q, got %q\n' "$label" "$needle" "$haystack"
            ;;
    esac
}

# Drive pop.sh against a freshly-built primary + secondary, with a conda
# stub that returns the given env list.  Repo name is the fixed string
# "analytic_signal_sst" so the test mirrors the project's actual shape.
# $1: case id (used for the subdir)
# $2: branch_suffix (= the secondary's branch + WT_BASENAME's tail)
# $@: env names to list in the conda stub
run_case() {
    local case_id="$1" branch_suffix="$2"; shift 2
    local case_root="$WORK_ROOT/$case_id"
    local primary="$case_root/analytic_signal_sst"
    local stub_dir="$case_root/stub"
    local wt_basename="analytic_signal_sst-$branch_suffix"
    mk_primary_with_secondary "$primary" "$branch_suffix"
    mk_conda_stub "$stub_dir" "$@"
    (
        cd "$primary"
        PATH="$stub_dir:$PATH" bash "$SCRIPT" "$wt_basename" --force 2>/dev/null
    )
}

# ─── Case A: clean-form clone env (post-2026-05-22) ─────────────────────
# /worktree-push since 2026-05-22 emits CLONE_ENV="${ENV_NAME}-${SUFFIX}";
# when ENV_NAME == REPONAME (this project's typical shape), that equals
# WT_BASENAME exactly. Pop must recognize that single env as the clone.
echo "Case A: clean-form clone env (post-2026-05-22)"
OUT=$(run_case "A" "test-branch-a" "analytic_signal_sst-test-branch-a")
assert_eq "case A CLONED_ENV"  "analytic_signal_sst-test-branch-a" \
    "$(get_key CLONED_ENV  "$OUT")"
assert_eq "case A CLONED_ENVS" ""                                  \
    "$(get_key CLONED_ENVS "$OUT")"

# ─── Case B: doubled-form clone env (pre-2026-05-22 lingering) ──────────
# The pre-fix /worktree-push emitted CLONE_ENV="${ENV_NAME}-${WT_BASENAME}"
# = "analytic_signal_sst-analytic_signal_sst-<branch-suffix>". A few of
# these envs still exist on operator machines and should be detected.
echo "Case B: doubled-form clone env (pre-2026-05-22)"
OUT=$(run_case "B" "test-branch-b" \
    "analytic_signal_sst-analytic_signal_sst-test-branch-b")
assert_eq "case B CLONED_ENV" \
    "analytic_signal_sst-analytic_signal_sst-test-branch-b" \
    "$(get_key CLONED_ENV  "$OUT")"
assert_eq "case B CLONED_ENVS" "" "$(get_key CLONED_ENVS "$OUT")"

# ─── Case C: both forms coexist ─────────────────────────────────────────
# If the operator has lingering doubled envs AND fresh clean envs that
# share a branch suffix, pop should emit BOTH on CLONED_ENVS so the
# template asks the operator to pick.
echo "Case C: both clean and doubled forms present"
OUT=$(run_case "C" "test-branch-c" \
    "analytic_signal_sst-test-branch-c" \
    "analytic_signal_sst-analytic_signal_sst-test-branch-c")
CLONED_ENVS_VAL="$(get_key CLONED_ENVS "$OUT")"
assert_eq "case C CLONED_ENV"   "" "$(get_key CLONED_ENV  "$OUT")"
assert_contains "case C CLONED_ENVS has clean form" \
    "analytic_signal_sst-test-branch-c" "$CLONED_ENVS_VAL"
assert_contains "case C CLONED_ENVS has doubled form" \
    "analytic_signal_sst-analytic_signal_sst-test-branch-c" "$CLONED_ENVS_VAL"

# ─── Case D: no matching clone env ──────────────────────────────────────
# Only unrelated envs present — emit nothing.
echo "Case D: no matching clone env"
OUT=$(run_case "D" "test-branch-d" "some-unrelated-env" "analytic_signal_sst")
assert_eq "case D CLONED_ENV"  "" "$(get_key CLONED_ENV  "$OUT")"
assert_eq "case D CLONED_ENVS" "" "$(get_key CLONED_ENVS "$OUT")"

# ─── Case E: canonical env not falsely matched ──────────────────────────
# The canonical env name (REPONAME without any suffix) must not be
# offered as a candidate to remove — it belongs to the primary clone.
echo "Case E: canonical env not falsely matched"
OUT=$(run_case "E" "test-branch-e" "analytic_signal_sst")
assert_eq "case E CLONED_ENV"  "" "$(get_key CLONED_ENV  "$OUT")"
assert_eq "case E CLONED_ENVS" "" "$(get_key CLONED_ENVS "$OUT")"

# ─── Report ─────────────────────────────────────────────────────────────
echo
echo "PASS: $PASS"
echo "FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
    echo "Failed cases:"
    for c in "${FAILED_CASES[@]}"; do
        echo "  - $c"
    done
    exit 1
fi
