#!/usr/bin/env bash
# worktree-push.test.sh — exercise the env-detection chain in worktree-push.sh.
#
# For each detection branch, build a throwaway primary repo, invoke the
# helper, and assert that ENV_NAME + ENV_DETECTION_SOURCE match expectations.
#
# Run:  bash ~/.claude/bin/worktree-push.test.sh
# Exit: 0 on all-pass, 1 on any failure.

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-push.sh"
WORK_ROOT="$(mktemp -d -t worktree-push-test.XXXXXX)"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty WORK_ROOT reach `cd`/`rm -rf`
PASS=0
FAIL=0
FAILED_CASES=()

cleanup() {
    rm -rf "$WORK_ROOT"
}
trap cleanup EXIT

# Helper: build a fresh primary repo at $1 with pyproject.toml (so
# EDITABLE_INSTALL=1) and an initial commit on branch `main`.
mk_repo() {
    local dir="$1"
    mkdir -p "$dir"
    (
        cd "$dir"
        git init -q -b main
        git -c user.name=test -c user.email=t@t.test commit \
            --allow-empty -q -m "init"
        echo '[project]' > pyproject.toml
        echo 'name = "test-pkg"' >> pyproject.toml
        git -c user.name=test -c user.email=t@t.test add pyproject.toml
        git -c user.name=test -c user.email=t@t.test commit -q -m "add pyproject"
    )
}

# Helper: parse a KEY from helper output (last line wins).
get_key() {
    local key="$1" output="$2"
    printf '%s\n' "$output" | grep -E "^${key}=" | tail -1 | sed "s/^${key}=//"
}

# Helper: assert two values equal; record pass/fail.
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

# Run the helper in a clean env (no CONDA_DEFAULT_ENV) from inside $repo.
# Echoes the helper's stdout.
run_helper_clean() {
    local repo="$1"; shift
    (
        cd "$repo"
        env -u CONDA_DEFAULT_ENV bash "$SCRIPT" "$@" 2>/dev/null
    )
}

# Run the helper with CONDA_DEFAULT_ENV set.
run_helper_with_conda_env() {
    local repo="$1" env_name="$2"; shift 2
    (
        cd "$repo"
        CONDA_DEFAULT_ENV="$env_name" bash "$SCRIPT" "$@" 2>/dev/null
    )
}

# ─── Case 1: --env flag (highest priority) ──────────────────────────────────
echo "Case 1: --env flag override (beats environment.yml AND CONDA_DEFAULT_ENV)"
REPO="$WORK_ROOT/case1"
mk_repo "$REPO"
echo "name: from-yml" > "$REPO/environment.yml"
OUT=$(
    cd "$REPO"
    CONDA_DEFAULT_ENV=from-shell bash "$SCRIPT" --env flagged-env c1-branch 2>/dev/null
)
assert_eq "case1 ENV_NAME"             "flagged-env"  "$(get_key ENV_NAME             "$OUT")"
assert_eq "case1 ENV_DETECTION_SOURCE" "flag"         "$(get_key ENV_DETECTION_SOURCE "$OUT")"
assert_eq "case1 ENV_MANAGER"          "conda"        "$(get_key ENV_MANAGER          "$OUT")"
assert_eq "case1 EDITABLE_INSTALL"     "1"            "$(get_key EDITABLE_INSTALL     "$OUT")"

# ─── Case 2: CONDA_DEFAULT_ENV active ───────────────────────────────────────
echo "Case 2: CONDA_DEFAULT_ENV active"
REPO="$WORK_ROOT/case2"
mk_repo "$REPO"
echo "name: from-yml" > "$REPO/environment.yml"
OUT=$(run_helper_with_conda_env "$REPO" "from-shell" c2-branch)
assert_eq "case2 ENV_NAME"             "from-shell"           "$(get_key ENV_NAME             "$OUT")"
assert_eq "case2 ENV_DETECTION_SOURCE" "conda_default_env"    "$(get_key ENV_DETECTION_SOURCE "$OUT")"

# ─── Case 3: CONDA_DEFAULT_ENV=base is ignored ──────────────────────────────
echo "Case 3: CONDA_DEFAULT_ENV=base falls through to environment.yml"
REPO="$WORK_ROOT/case3"
mk_repo "$REPO"
echo "name: from-yml" > "$REPO/environment.yml"
OUT=$(run_helper_with_conda_env "$REPO" "base" c3-branch)
assert_eq "case3 ENV_NAME"             "from-yml"          "$(get_key ENV_NAME             "$OUT")"
assert_eq "case3 ENV_DETECTION_SOURCE" "environment_yml"   "$(get_key ENV_DETECTION_SOURCE "$OUT")"

# ─── Case 4: environment.yml fallback ───────────────────────────────────────
echo "Case 4: environment.yml fallback"
REPO="$WORK_ROOT/case4"
mk_repo "$REPO"
echo "name: project-from-yml" > "$REPO/environment.yml"
OUT=$(run_helper_clean "$REPO" c4-branch)
assert_eq "case4 ENV_NAME"             "project-from-yml"   "$(get_key ENV_NAME             "$OUT")"
assert_eq "case4 ENV_DETECTION_SOURCE" "environment_yml"    "$(get_key ENV_DETECTION_SOURCE "$OUT")"

# ─── Case 5: specs/spec_config.yaml fallback ────────────────────────────────
echo "Case 5: specs/spec_config.yaml conda_env: fallback"
REPO="$WORK_ROOT/case5"
mk_repo "$REPO"
mkdir -p "$REPO/specs"
cat > "$REPO/specs/spec_config.yaml" <<'YAML'
conda_env: project-from-spec
recursive: true
YAML
OUT=$(run_helper_clean "$REPO" c5-branch)
assert_eq "case5 ENV_NAME"             "project-from-spec"  "$(get_key ENV_NAME             "$OUT")"
assert_eq "case5 ENV_DETECTION_SOURCE" "spec_config_yaml"   "$(get_key ENV_DETECTION_SOURCE "$OUT")"

# ─── Case 6: nothing detected ──────────────────────────────────────────────
echo "Case 6: no detection sources present"
REPO="$WORK_ROOT/case6"
mk_repo "$REPO"
OUT=$(run_helper_clean "$REPO" c6-branch)
assert_eq "case6 ENV_NAME"             ""   "$(get_key ENV_NAME             "$OUT")"
assert_eq "case6 ENV_DETECTION_SOURCE" ""   "$(get_key ENV_DETECTION_SOURCE "$OUT")"
assert_eq "case6 ENV_MANAGER"          ""   "$(get_key ENV_MANAGER          "$OUT")"
# Editable install still detected (pyproject.toml present):
assert_eq "case6 EDITABLE_INSTALL"     "1"  "$(get_key EDITABLE_INSTALL     "$OUT")"

# ─── Case 7: quoted name: field in environment.yml (defensive) ─────────────
echo "Case 7: quoted name: field in environment.yml"
REPO="$WORK_ROOT/case7"
mk_repo "$REPO"
echo 'name: "quoted-env"' > "$REPO/environment.yml"
OUT=$(run_helper_clean "$REPO" c7-branch)
assert_eq "case7 ENV_NAME"             "quoted-env"        "$(get_key ENV_NAME             "$OUT")"
assert_eq "case7 ENV_DETECTION_SOURCE" "environment_yml"   "$(get_key ENV_DETECTION_SOURCE "$OUT")"

# ─── Case 8: --env=<name> equals form ──────────────────────────────────────
echo "Case 8: --env=<name> equals form"
REPO="$WORK_ROOT/case8"
mk_repo "$REPO"
OUT=$(run_helper_clean "$REPO" --env=equals-form c8-branch)
assert_eq "case8 ENV_NAME"             "equals-form"  "$(get_key ENV_NAME             "$OUT")"
assert_eq "case8 ENV_DETECTION_SOURCE" "flag"         "$(get_key ENV_DETECTION_SOURCE "$OUT")"

# ─── Case 8b: WT_ENV_SETUP_SCRIPT absent by default ────────────────────────
echo "Case 8b: no scripts/setup_worktree_env.sh → WT_ENV_SETUP_SCRIPT empty"
REPO="$WORK_ROOT/case8b"
mk_repo "$REPO"
OUT=$(run_helper_clean "$REPO" c8b-branch)
assert_eq "case8b WT_ENV_SETUP_SCRIPT" "" "$(get_key WT_ENV_SETUP_SCRIPT "$OUT")"

# ─── Case 8c: WT_ENV_SETUP_SCRIPT detected when the project hook exists ─────
echo "Case 8c: scripts/setup_worktree_env.sh present → WT_ENV_SETUP_SCRIPT set"
REPO="$WORK_ROOT/case8c"
mk_repo "$REPO"
mkdir -p "$REPO/scripts"
echo '#!/bin/bash' > "$REPO/scripts/setup_worktree_env.sh"
OUT=$(run_helper_clean "$REPO" c8c-branch)
assert_eq "case8c WT_ENV_SETUP_SCRIPT" "scripts/setup_worktree_env.sh" "$(get_key WT_ENV_SETUP_SCRIPT "$OUT")"

# ─── Case 9: clean primary → PRIMARY_DIRTY=0, no block ─────────────────────
echo "Case 9: clean primary → no dirty advisory"
REPO="$WORK_ROOT/case9"
mk_repo "$REPO"
OUT=$(run_helper_clean "$REPO" c9-branch)
assert_eq "case9 PRIMARY_DIRTY"            "0"   "$(get_key PRIMARY_DIRTY            "$OUT")"
assert_eq "case9 PRIMARY_DIRTY_TRUNCATED"  "0"   "$(get_key PRIMARY_DIRTY_TRUNCATED  "$OUT")"
# Block markers should be absent on clean tree
if printf '%s\n' "$OUT" | grep -q "PRIMARY_DIRTY_FILES_BEGIN"; then
    FAIL=$((FAIL+1))
    FAILED_CASES+=("case9 should not emit PRIMARY_DIRTY_FILES_BEGIN on clean tree")
    echo "  ✗ case9 unexpected PRIMARY_DIRTY_FILES_BEGIN block on clean primary"
else
    PASS=$((PASS+1))
    echo "  ✓ case9 no PRIMARY_DIRTY_FILES block on clean primary"
fi

# ─── Case 10: untracked file in primary → PRIMARY_DIRTY=1, block present ──
echo "Case 10: untracked file → dirty advisory"
REPO="$WORK_ROOT/case10"
mk_repo "$REPO"
echo "scratch" > "$REPO/scratch_note.md"
OUT=$(run_helper_clean "$REPO" c10-branch)
assert_eq "case10 PRIMARY_DIRTY"  "1"  "$(get_key PRIMARY_DIRTY "$OUT")"
if printf '%s\n' "$OUT" | grep -q "scratch_note.md"; then
    PASS=$((PASS+1))
    echo "  ✓ case10 PRIMARY_DIRTY_FILES lists scratch_note.md"
else
    FAIL=$((FAIL+1))
    FAILED_CASES+=("case10 PRIMARY_DIRTY_FILES did not list scratch_note.md")
    echo "  ✗ case10 PRIMARY_DIRTY_FILES did not list scratch_note.md"
fi

# ─── Case 11: modified tracked file → PRIMARY_DIRTY=1 ──────────────────────
echo "Case 11: modified tracked file → dirty advisory"
REPO="$WORK_ROOT/case11"
mk_repo "$REPO"
# Modify the existing pyproject.toml that mk_repo committed
echo "# scratch edit" >> "$REPO/pyproject.toml"
OUT=$(run_helper_clean "$REPO" c11-branch)
assert_eq "case11 PRIMARY_DIRTY"  "1"  "$(get_key PRIMARY_DIRTY "$OUT")"
if printf '%s\n' "$OUT" | grep -q "pyproject.toml"; then
    PASS=$((PASS+1))
    echo "  ✓ case11 PRIMARY_DIRTY_FILES lists pyproject.toml"
else
    FAIL=$((FAIL+1))
    FAILED_CASES+=("case11 PRIMARY_DIRTY_FILES did not list pyproject.toml")
    echo "  ✗ case11 PRIMARY_DIRTY_FILES did not list pyproject.toml"
fi

# ─── Case 12: gitignored file → NOT dirty ──────────────────────────────────
echo "Case 12: gitignored file does not trigger advisory"
REPO="$WORK_ROOT/case12"
mk_repo "$REPO"
echo "ignored_dir/" > "$REPO/.gitignore"
(cd "$REPO" && git -c user.name=t -c user.email=t@t.test add .gitignore && git -c user.name=t -c user.email=t@t.test commit -q -m gi)
mkdir -p "$REPO/ignored_dir"
echo "junk" > "$REPO/ignored_dir/junk.txt"
OUT=$(run_helper_clean "$REPO" c12-branch)
assert_eq "case12 PRIMARY_DIRTY (gitignored should not count)" "0" "$(get_key PRIMARY_DIRTY "$OUT")"

# ─── Case 13: refuse to run from inside a secondary worktree (exit 7) ───────
echo "Case 13: refuse from secondary worktree"
REPO="$WORK_ROOT/case13"
mk_repo "$REPO"
WT13="$WORK_ROOT/case13-wt"
(cd "$REPO" && git worktree add -q -b c13-wtbranch "$WT13" HEAD) >/dev/null 2>&1
if (cd "$WT13" && bash "$SCRIPT" c13-new) >/dev/null 2>&1; then rc=0; else rc=$?; fi
assert_eq "case13 exit code (from secondary)" "7" "$rc"

# ─── Case 14: target worktree held by a live session (exit 6, not 2) ───────
echo "Case 14: refuse reuse of a live-locked worktree"
LOCK="$(cd "$(dirname "$SCRIPT")" && pwd)/worktree-session-lock.sh"
REPO="$WORK_ROOT/case14"
mk_repo "$REPO"
OUT=$(run_helper_clean "$REPO" c14-branch)        # first push creates the worktree
WT14="$(get_key WT_PATH "$OUT")"
GD14="$(git -C "$WT14" rev-parse --absolute-git-dir 2>/dev/null)"
# A DIFFERENT session acquires a live lock in that worktree.
bash "$LOCK" acquire --gitdir "$GD14" --session-id other-live-sess --quiet >/dev/null 2>&1
# Re-push of the same branch must refuse with exit 6 (live-held), not 2.
if (cd "$REPO" && bash "$SCRIPT" c14-branch) >/dev/null 2>&1; then rc=0; else rc=$?; fi
assert_eq "case14 exit code (live-locked target)" "6" "$rc"

# ─── Summary ───────────────────────────────────────────────────────────────
echo
echo "─── summary ───────────────────────────────────────"
echo "  pass: $PASS"
echo "  fail: $FAIL"
if [ "$FAIL" -gt 0 ]; then
    echo
    echo "Failed cases:"
    for c in "${FAILED_CASES[@]}"; do
        echo "  - $c"
    done
    exit 1
fi
exit 0
