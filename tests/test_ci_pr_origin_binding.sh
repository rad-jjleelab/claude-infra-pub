#!/usr/bin/env bash
# Tests for hpc-toolkit/bin/ci_pr.sh's origin binding (--await-origin, the SHA-binding
# guard, no self-push to origin) and the hooks/pre-push flag that opts into it.
#
# WHY (operator ruling R1, 2026-11-02, "fork now, rejoin later"; audit 2026-11-02 §2
# item 1): the toolkit's ci_pr.sh
#   (a) had no --await-origin, so the pre-push auto-fire (which runs BEFORE the push
#       lands) built and greened a sha that a rejected push never delivered to origin;
#   (b) ran its own `git push origin <branch>` WITHOUT SKIP_HPC_CI, re-entering the
#       pre-push hook and publishing whatever the local branch held, then posting the
#       status against TARGET_SHA regardless of what that push produced;
#   (c) was fired by a hook that passed --sha but not --await-origin.
# And on the default path (no --sha) it resolved TARGET_SHA from origin/<branch> while
# push.sh pushes and the job builds the LOCAL branch: diverged → build one commit,
# green another (a FALSE GREEN that branch protection admits).
#
# Fix round 1 (2026-11-03, independent verifier): the cluster push is now PINNED to
# TARGET_SHA (push.sh --integration-sha → refspec <sha>:refs/heads/<br>), since a
# commit made while the gate waited for origin was built under the old sha's status
# (10b reproduces it end to end); every origin query is time-bounded (15); the sbatch
# HEAD != CI_SHA backstop posts state=error instead of warning (18); and the pre-push
# docs-only post is origin-bound, backgrounded and passes --repo (19).
#
# Fix round 2 (2026-11-03, independent verifier):
#   major  the sbatch's HEAD != CI_SHA backstop errored, and a re-run could never
#          recover (a same-sha push is a no-op, so no post-receive moves the shared
#          checkout): the job now builds CI_SHA in a per-job worktree (18);
#   minor  the could-not-run post ran before ~/.local/bin was on PATH, and a missing
#          gh crashed post_pr_status.py silently (18f, 21);
#   minor  no end-of-job identity recheck (18e);
#   minor  an exhausted await window was reported as "rejected" (5, 20);
#   minor  the hook / templates were missing from the coupling note, and a default
#          sync left an old pre-push behind silently (22).
#
# Fix round 3 (2026-11-03, independent verifier):
#   major  an isolated build re-sourced the tree's project.conf, which did nothing
#          (VAR="${VAR:-default}" keeps config.sh's shared-checkout values), so the
#          other branch's TEST_CMD ran and its verdict was posted on CI_SHA (18i);
#   minor  test 22 synced from the live toolkit dir (an ignored bin/__pycache__ made
#          it fail); it now syncs from a git-known copy, and the sync skips
#          non-regular files (test_hpc_toolkit_sync_marker.sh §9);
#   minor  `--only ci_pr.sh` split the toolkit's own coupled group (23);
#   minor  the COUPLING warning accepted a hook with --await-origin alone (22).
#
# Hermetic: the origin is a local bare repo; push.sh / submit.sh / post_pr_status.py /
# queue_depth.sh are replaced in the fixture's hpc/ by stubs that only log their argv.
# HPC_TARGET is pinned (config.sh never ssh-probes) and degraded mode is pointed at a
# temp sentinel. ci_pr.sh is run under /bin/bash to exercise macOS bash 3.2.
set -uo pipefail
# Site values come from a fixture with example values: the toolkit has no site defaults.
export CLAUDE_INFRA_SITE_CONF="$(cd "$(dirname "$0")" && pwd)/fixtures/site.conf"
# shellcheck source=fixtures/site.conf
set -a; . "$CLAUDE_INFRA_SITE_CONF"; set +a   # exported: tests run toolkit code in clean child shells

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="${KEEP_TMP:-$(mktemp -d -t tk-ci-pr-bind.XXXXXX)}"; [ -n "${KEEP_TMP:-}" ] || trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_has()   { if grep -qF -- "$1" "$2" 2>/dev/null; then echo yes; else echo no; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.test

BR="chore/example"
STUB_LOG="$TMP/stub.log"; HOOK_LOG="$TMP/hook.log"
export STUB_LOG HOOK_LOG
export HPC_TARGET=ris CHPC_DEGRADED=0 CHPC_DEGRADED_SENTINEL="$TMP/no-degraded-sentinel"
export CI_PR_AWAIT_ORIGIN_TRIES=2 CI_PR_AWAIT_ORIGIN_SLEEP=0
unset SKIP_HPC_CI GH_REPO SINGLE_CLUSTER || true

# ── fixture ───────────────────────────────────────────────────────────────────
mkfix() {
    rm -rf "$TMP/origin.git" "$TMP/proj" "$STUB_LOG" "$HOOK_LOG"
    git init -q --bare -b main "$TMP/origin.git"
    local p="$TMP/proj"; mkdir -p "$p"; git -C "$p" init -q -b main
    cp -R "$ROOT/hpc-toolkit/bin" "$p/hpc"
    cat > "$p/hpc/project.conf" <<EOF
PROJECT_NAME=proj
DEFAULT_BRANCH=main
GH_REPO=example/proj
DOTFOLDER=$TMP/dot
SINGLE_CLUSTER=ris
CONDA_ENV=proj
EOF
    printf '#!/bin/bash\necho "push.sh $* SKIP_HPC_CI=${SKIP_HPC_CI:-} HPC_TARGET=${HPC_TARGET:-}" >> "$STUB_LOG"\nexit ${STUB_PUSH_RC:-0}\n' > "$p/hpc/push.sh"
    printf '#!/bin/bash\necho "submit.sh $*" >> "$STUB_LOG"\necho "[banner] hello"\necho %s\n' "'{\"job_id\": \"4242\"}'" > "$p/hpc/submit.sh"
    printf '#!/bin/bash\necho 0\n' > "$p/hpc/queue_depth.sh"
    printf 'import os, sys\nopen(os.environ["STUB_LOG"], "a").write("post " + " ".join(sys.argv[1:]) + "\\n")\n' > "$p/hpc/post_pr_status.py"
    chmod +x "$p/hpc/"*.sh
    # Any `git push` the driver makes re-enters THIS hook — record it.
    printf '#!/bin/bash\necho "pre-push fired remote=$1" >> "$HOOK_LOG"\n' > "$p/.git/hooks/pre-push"
    chmod +x "$p/.git/hooks/pre-push"
    printf 'hpc/\n' > "$p/.git/info/exclude"
    echo seed > "$p/f.txt"; git -C "$p" add f.txt; git -C "$p" commit -q -m seed
    git -C "$p" remote add origin "$TMP/origin.git"
    git -C "$p" push -q --no-verify origin main
    git -C "$p" checkout -q -b "$BR"
    echo work > "$p/f.txt"; git -C "$p" commit -q -am work
    git -C "$p" push -q --no-verify origin "$BR"
    rm -f "$HOOK_LOG"
}
P="$TMP/proj"
tip()        { git -C "$P" rev-parse "$1"; }
origin_tip() { git --git-dir="$TMP/origin.git" rev-parse --verify -q "refs/heads/$BR" || echo ABSENT; }
advance()    { echo "$1" >> "$P/f.txt"; git -C "$P" commit -q -am "$1"; tip HEAD; }
run()        { rm -f "$STUB_LOG"; (cd "$P" && /bin/bash "$P/hpc/ci_pr.sh" "$BR" "$@") >"$TMP/out" 2>&1; echo $?; }

# ── 1. Converged default path: proceeds, binds to the tip, never pushes origin ──
mkfix; T=$(tip HEAD)
_check "converged: exit 0"                          0   "$(run)"
_check "converged: sbatch exports CI_SHA=tip"       yes "$(_has "CI_SHA=$T" "$STUB_LOG")"
_check "converged: pending posted against tip"      yes "$(_has "post --sha $T" "$STUB_LOG")"
_check "converged: cluster push keeps SKIP_HPC_CI"  yes "$(_has "SKIP_HPC_CI=1" "$STUB_LOG")"
_check "converged: no git push origin (hook quiet)" no  "$(_has "pre-push fired" "$HOOK_LOG")"

# ── 2. Local AHEAD of origin, default path: refuse BEFORE any push/submit/post ──
mkfix; O=$(tip HEAD); L=$(advance ahead)
_check "ahead: refuses exit 2"                      2   "$(run)"
_check "ahead: refusal names local tip"             yes "$(_has "$L" "$TMP/out")"
_check "ahead: refusal names origin tip"            yes "$(_has "$O" "$TMP/out")"
_check "ahead: refusal is actionable (push)"        yes "$(_has "git push origin $BR" "$TMP/out")"
_check "ahead: nothing pushed/submitted/posted"     no  "$( [ -s "$STUB_LOG" ] && echo yes || echo no)"
_check "ahead: driver ran and diagnosed (presence)" yes "$(_has "REFUSED" "$TMP/out")"
_check "ahead: origin untouched"                    "$O" "$(origin_tip)"

# ── 3. Local BEHIND origin: divergence is symmetric ───────────────────────────
mkfix; git -C "$P" reset -q --hard HEAD~1
_check "behind: refuses exit 2"                     2   "$(run)"

# ── 4. --sha + --await-origin, origin has it: proceeds, binds to that sha ──────
mkfix; T=$(tip HEAD)
_check "await ok: exit 0"                           0   "$(run --sha="$T" --await-origin)"
_check "await ok: CI_SHA bound"                     yes "$(_has "CI_SHA=$T" "$STUB_LOG")"
_check "await ok: posted against sha"               yes "$(_has "post --sha $T" "$STUB_LOG")"

# ── 5. --await-origin, sha never seen on origin ───────────────────────────────
# (fix round 2) With origin unchanged and nothing saying the push is over, the push
# may still be uploading: NOT OBSERVED (6), never "rejected" (2).
mkfix; O=$(tip HEAD); L=$(advance rejected)
_check "await never: NOT OBSERVED exit 6"           6   "$(run --sha="$L" --await-origin)"
_check "await never: names the sha"                 yes "$(_has "$L" "$TMP/out")"
_check "await never: says not observed"             yes "$(_has "NOT OBSERVED" "$TMP/out")"
_check "await never: does NOT claim rejection"      no  "$(_has "REFUSED" "$TMP/out")"
_check "await never: prints the re-run command"     yes "$(_has "--sha=$L --await-origin" "$TMP/out")"
_check "await never: nothing pushed/submitted/posted" no "$( [ -s "$STUB_LOG" ] && echo yes || echo no)"
_check "await never: origin untouched"              "$O" "$(origin_tip)"
# 5b. ...but once the pushing process is known to have EXITED, unchanged = rejected.
sleep 0 & _dead=$!; wait "$_dead"
_check "await, push exited, origin unchanged: REFUSED 2" 2 \
    "$(CI_PR_AWAIT_PUSH_PID=$_dead run --sha="$L" --await-origin --origin-was="$O")"
_check "await, push exited: says rejected"          yes "$(_has "push was" "$TMP/out")"
# 5c. origin moved to a THIRD commit: REFUSED 2 (definitive, no pid needed).
git -C "$P" push -q --no-verify origin "$(git -C "$P" commit-tree -p "$O" -m third "$(git -C "$P" rev-parse "$O^{tree}")"):refs/heads/$BR"
_check "await, origin moved elsewhere: REFUSED 2"   2   "$(run --sha="$L" --await-origin --origin-was="$O")"
_check "await, origin moved elsewhere: says different commit" yes "$(_has "DIFFERENT commit" "$TMP/out")"
# 5d. --origin-was argument hygiene
_check "--origin-was without --await-origin: exit 1" 1  "$(run --sha="$L" --origin-was="$O")"
_check "--origin-was not 40-hex: exit 1"            1   "$(run --sha="$L" --await-origin --origin-was=abc)"

# ── 6. Bare --sha keeps deliberate-intent semantics, and NEVER pushes origin ───
mkfix; O=$(tip HEAD); L=$(advance deliberate)
_check "bare sha: exit 0 (escape hatch kept)"       0   "$(run --sha="$L")"
_check "bare sha: posted against the stated sha"    yes "$(_has "post --sha $L" "$STUB_LOG")"
_check "bare sha: origin NOT advanced by the driver" "$O" "$(origin_tip)"
_check "bare sha: pre-push NOT re-entered"          no  "$(_has "pre-push fired" "$HOOK_LOG")"

# ── 7. --await-origin without --sha: argument error ───────────────────────────
mkfix
_check "await w/o sha: exit 1"                      1   "$(run --await-origin)"
_check "await w/o sha: nothing submitted"           no  "$( [ -s "$STUB_LOG" ] && echo yes || echo no)"

# ── 8. origin unreachable: COULD NOT VERIFY (exit 5), distinct from refusal (2) ─
mkfix; T=$(tip HEAD); git -C "$P" remote set-url origin "$TMP/does-not-exist.git"
_check "unreachable: exit 5 (could not verify)"     5   "$(run --sha="$T" --await-origin)"
_check "unreachable: says could not verify"         yes "$(_has "could not verify" "$TMP/out")"
_check "unreachable: nothing submitted"             no  "$( [ -s "$STUB_LOG" ] && echo yes || echo no)"

# ── 9. Short --sha is normalised to the full sha before binding ───────────────
mkfix; T=$(tip HEAD)
_check "short sha: exit 0"                          0   "$(run --sha="${T:0:12}" --await-origin)"
_check "short sha: posted against FULL sha"         yes "$(_has "post --sha $T" "$STUB_LOG")"

# ── 10. await ok but the local branch moved on: the cluster gets TARGET_SHA ────
# (fix round 1) The cluster push is pinned to the sha (push.sh --integration-sha),
# so a moved local branch can no longer be BUILT under TARGET_SHA's status. The
# gate proceeds and builds + greens exactly the sha origin holds.
mkfix; T=$(tip HEAD); M=$(advance moved-on)
_check "await, local moved: proceeds exit 0"        0   "$(run --sha="$T" --await-origin)"
_check "await, local moved: cluster push pinned to T" yes "$(_has "--integration-sha $T" "$STUB_LOG")"
_check "await, local moved: moved tip NOT delivered" no "$(_has "$M" "$STUB_LOG")"
_check "await, local moved: CI_SHA=T"               yes "$(_has "CI_SHA=$T" "$STUB_LOG")"

# ── 10b. The sha lands MID-WAIT and the branch moves DURING the wait ──────────
# Verifier repro (fix round 1): _LOCAL_TIP was read once before the wait, so a
# commit made while the push was uploading was what push.sh delivered (branch ref
# by name) while CI_SHA/pending pointed at the old sha — a false green.
mkfix; O=$(tip HEAD); T=$(advance pushed-late); rm -f "$STUB_LOG"
# This push.sh stub really DELIVERS, through the toolkit's own lib_push.sh refspec
# builder + pusher, to a local bare standing in for the cluster — so the check below
# is on what the cluster receives, not only on argv.
rm -rf "$TMP/cluster.git"; git init -q --bare "$TMP/cluster.git"; git -C "$P" remote add cluster "$TMP/cluster.git"
cat > "$P/hpc/push.sh" <<'EOF'
#!/bin/bash
echo "push.sh $* SKIP_HPC_CI=${SKIP_HPC_CI:-}" >> "$STUB_LOG"
. "$(dirname "$0")/lib_push.sh"
while [ $# -gt 0 ]; do case "$1" in --integration-test) b="$2"; shift;; --integration-sha) s="$2"; shift;; esac; shift; done
push_ref_with_lease cluster "$b" "$(build_push_refspec "$b" "$(git symbolic-ref --short HEAD)" "${s:-}")" main 1 0 >/dev/null 2>&1
EOF
( cd "$P" && CI_PR_AWAIT_ORIGIN_TRIES=12 CI_PR_AWAIT_ORIGIN_SLEEP=1 \
    /bin/bash "$P/hpc/ci_pr.sh" "$BR" --sha="$T" --await-origin ) >"$TMP/out" 2>&1 &
_bg=$!
sleep 1.5; M=$(advance mid-wait)
git -C "$P" push -q --no-verify origin "$T:refs/heads/$BR"
wait "$_bg"; _rc=$?
_check "mid-wait: exit 0 (sha landed)"              0   "$_rc"
_check "mid-wait: cluster push pinned to T"         yes "$(_has "--integration-sha $T" "$STUB_LOG")"
_check "mid-wait: moved tip NOT delivered"          no  "$(_has "$M" "$STUB_LOG")"
_check "mid-wait: the branch really moved (presence)" "$M" "$(tip "refs/heads/$BR")"
_check "mid-wait: CLUSTER bare received T, not M"   "$T" "$(git --git-dir="$TMP/cluster.git" rev-parse -q --verify "refs/heads/$BR" || echo ABSENT)"
_check "mid-wait: CI_SHA=T"                         yes "$(_has "CI_SHA=$T" "$STUB_LOG")"
_check "mid-wait: pending posted against T"         yes "$(_has "post --sha $T" "$STUB_LOG")"

# ── 11. origin branch ABSENT, default path: warns + proceeds, does NOT create it ─
mkfix; git --git-dir="$TMP/origin.git" update-ref -d "refs/heads/$BR"
git -C "$P" update-ref -d "refs/remotes/origin/$BR"; T=$(tip HEAD)
_check "absent: exit 0 (local tip is the only candidate)" 0 "$(run)"
_check "absent: warns not found"                    yes "$(_has "not found" "$TMP/out")"
_check "absent: bound to local tip"                 yes "$(_has "CI_SHA=$T" "$STUB_LOG")"
_check "absent: origin branch NOT created by driver" ABSENT "$(origin_tip)"

# ── 11b. bare --sha naming a sha that exists nowhere locally: cannot deliver ───
mkfix
_check "unknown sha: refuses exit 2"                2   "$(run --sha=0123456789abcdef0123456789abcdef01234567)"
_check "unknown sha: says it cannot be delivered"   yes "$(_has "cannot deliver" "$TMP/out")"
_check "unknown sha: nothing pushed/submitted"      no  "$( [ -s "$STUB_LOG" ] && echo yes || echo no)"

# ── 12. dry-run no longer plans an origin push ────────────────────────────────
mkfix
_check "dry-run: exit 0"                            0   "$(run --dry-run)"
_check "dry-run: no origin push planned"            no  "$(_has "to origin" "$TMP/out")"
_check "dry-run: still previews the cluster push"   yes "$(_has "Would push branch" "$TMP/out")"

# ── 13. Source: no `git push origin` left in the driver ───────────────────────
_check "source: ci_pr.sh has no git push origin"    0 \
    "$(grep -cE '^[[:space:]]*git push origin' "$ROOT/hpc-toolkit/bin/ci_pr.sh")"

# ── 14. hooks/pre-push fires ci_pr.sh with --sha=<local sha> --await-origin ────
H="$TMP/hookproj"; rm -rf "$H"; mkdir -p "$H/hpc" "$H/hooks" "$TMP/fakebin"
git -C "$H" init -q -b main; echo s > "$H/s.txt"; git -C "$H" add s.txt; git -C "$H" commit -q -m s
cp "$ROOT/hpc-toolkit/hooks/pre-push" "$H/hooks/pre-push"
printf 'PROJECT_NAME=hookproj\nDEFAULT_BRANCH=main\n' > "$H/hpc/project.conf"
printf '#!/bin/bash\necho "$* PID=${CI_PR_AWAIT_PUSH_PID:-}" > "%s"\n' "$TMP/ci_args" > "$H/hpc/ci_pr.sh"; chmod +x "$H/hpc/ci_pr.sh"
printf '#!/bin/bash\nexit 1\n' > "$TMP/fakebin/conda"; chmod +x "$TMP/fakebin/conda"   # no pytest here
HS=$(git -C "$H" rev-parse HEAD); rm -f "$TMP/ci_args"
(cd "$H" && printf 'refs/heads/chore/x %s refs/heads/chore/x %s\n' "$HS" 0000000000000000000000000000000000000000 \
    | PATH="$TMP/fakebin:$PATH" bash hooks/pre-push origin "$TMP/origin.git") >"$TMP/hook_out" 2>&1
_check "hook: exit 0" 0 "$?"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$TMP/ci_args" ] && break; sleep 0.25; done
_check "hook: ci_pr.sh fired (presence)"            yes "$( [ -s "$TMP/ci_args" ] && echo yes || echo no)"
_check "hook: passes --sha=<local sha>"             yes "$(_has "--sha=$HS" "$TMP/ci_args")"
_check "hook: passes --await-origin"                yes "$(_has "--await-origin" "$TMP/ci_args")"
_check "hook: passes --origin-was=<remote sha>"     yes "$(_has "--origin-was=0000000000000000000000000000000000000000" "$TMP/ci_args")"
_check "hook: exports CI_PR_AWAIT_PUSH_PID"         yes "$(grep -qE 'PID=[0-9]+' "$TMP/ci_args" && echo yes || echo no)"

# ── 15. A HUNG origin transport is bounded: exit 5 within the documented bound ─
# (fix round 1) `git ls-remote origin` had no time limit; a stalled ssh hung the
# nohup'd auto-fire indefinitely. Each query is now bounded by CI_PR_ORIGIN_TIMEOUT.
mkfix; T=$(tip HEAD); git -C "$P" remote set-url origin "ssh://git@example.invalid/x.git"
printf '#!/bin/bash\necho $$ >> "%s"\nexec sleep 30\n' "$TMP/hang.pids" > "$TMP/hang_ssh"; chmod +x "$TMP/hang_ssh"
_t0=$(date +%s)
_rc=$(GIT_SSH_COMMAND="$TMP/hang_ssh" CI_PR_ORIGIN_TIMEOUT=2 CI_PR_AWAIT_ORIGIN_TRIES=2 CI_PR_AWAIT_ORIGIN_SLEEP=0 \
      run --sha="$T" --await-origin)
_el=$(( $(date +%s) - _t0 ))
[ -f "$TMP/hang.pids" ] && kill $(cat "$TMP/hang.pids") 2>/dev/null
_check "hung origin: exit 5 (could not verify)"     5   "$_rc"
_check "hung origin: bounded (<= 2x2 s + slack 6 s)" yes "$( [ "$_el" -le 10 ] && echo yes || echo "no(${_el}s)")"
_check "hung origin: transport was really hit (presence)" yes "$( [ -s "$TMP/hang.pids" ] && echo yes || echo no)"
_check "hung origin: nothing submitted"             no  "$( [ -s "$STUB_LOG" ] && echo yes || echo no)"

# ── 16. push.sh --integration-sha delivers THAT sha, not the branch ref ────────
mkfix; T=$(tip HEAD); M=$(advance after-pin)
cp "$ROOT/hpc-toolkit/bin/push.sh" "$P/hpc/push.sh"   # the REAL push.sh (mkfix stubs it)
git init -q --bare "$TMP/ris.git"; git -C "$P" remote add ris "$TMP/ris.git"
printf 'git|%s|/remote/proj|auto\n' "$P" > "$P/hpc/sync_manifest.conf"
_push() { (cd "$P" && /bin/bash "$P/hpc/push.sh" "$@") >"$TMP/pout" 2>&1; echo $?; }
_check "push.sh pinned dry-run: exit 0" 0 "$(_push --dry-run --source-only --project proj --integration-test "$BR" --integration-sha "$T")"
_check "push.sh pinned: refspec is <T>:refs/heads/<br>" yes "$(_has "$T:refs/heads/$BR" "$TMP/pout")"
_check "push.sh pinned: moved tip not in refspec"   no  "$(_has "$M" "$TMP/pout")"
_check "push.sh unpinned: by-name refspec unchanged" 0 "$(_push --dry-run --source-only --project proj --integration-test "$BR")"
_check "push.sh unpinned: active-branch HEAD form unchanged" yes "$(_has " HEAD:$BR" "$TMP/pout")"
_check "push.sh: --integration-sha w/o --integration-test → exit 1" 1 "$(_push --dry-run --source-only --integration-sha "$T")"
_check "push.sh: short --integration-sha refused"   1   "$(_push --dry-run --source-only --project proj --integration-test "$BR" --integration-sha "${T:0:8}")"
_check "push.sh: sha absent locally refused (no push)" yes "$( [ "$(_push --dry-run --source-only --project proj --integration-test "$BR" --integration-sha 0123456789abcdef0123456789abcdef01234567)" != 0 ] && echo yes || echo no)"
_check "push.sh: absent-sha refusal names it"       yes "$(_has "not a commit" "$TMP/pout")"

# ── 17. lib_push: a real push of the pinned refspec lands T even after the move ─
(
  cd "$P"; . "$P/hpc/lib_push.sh"
  _rs="$(build_push_refspec "$BR" main "$T")"
  push_ref_with_lease ris "$BR" "$_rs" main 1 0 >/dev/null 2>&1
)
_check "lib_push real push: bare holds T"           "$T" "$(git --git-dir="$TMP/ris.git" rev-parse "refs/heads/$BR")"
_check "lib_push: refspec HEAD form (active)"       "HEAD:x" "$(. "$P/hpc/lib_push.sh"; build_push_refspec x x "")"
_check "lib_push: refspec by-name form"             "refs/heads/x:refs/heads/x" "$(. "$P/hpc/lib_push.sh"; build_push_refspec x main "")"

# ── 18. sbatch build identity, end to end (both templates) ────────────────────
# Fix round 1 made HEAD != CI_SHA post state=error. Fix round 2 (verifier, major):
# that wedged the gate — a re-run for the same sha is a no-op cluster push, fires no
# post-receive, and the shared checkout never comes back. The job now builds CI_SHA
# in a per-job worktree; only a sha the cluster cannot materialise is could-not-run.
# The run is real: real git worktrees, the real template, a stub conda/pip/config.
SB_BASH="$(type -P bash)"; [ -x /opt/homebrew/bin/bash ] && SB_BASH=/opt/homebrew/bin/bash
SB_OUT="$TMP/sbout.d"; SB_CONDA="$TMP/sbconda"; SB_BIN="$TMP/sbbin"; SB_HOME="$TMP/sbhome"
export SB_OUT
mkdir -p "$SB_CONDA/etc/profile.d" "$SB_BIN" "$SB_HOME/.local/bin"
printf 'conda() { echo "$*" >> "$SB_OUT/conda_args"; }\n' > "$SB_CONDA/etc/profile.d/conda.sh"
printf '#!/bin/sh\necho "pip $*" >> "$STUB_LOG"\n' > "$SB_BIN/pip"
printf '#!/bin/sh\necho "gh $*" >> "$STUB_LOG"\ncat >/dev/null\necho "{\\"id\\": 1}"\n' > "$SB_HOME/.local/bin/gh"
chmod +x "$SB_BIN/pip" "$SB_HOME/.local/bin/gh"
# Shared checkout P2 on branch chore/other (= Y); CI_SHA = chore/example (= X). Both
# commits carry hpc/ (tracked, as in a real project) with a stub config.sh.
mksb() {
    P2="$TMP/sbproj"; rm -rf "$P2" "$P2.git" "$TMP/ci_runs" "$SB_OUT" "$STUB_LOG"; mkdir -p "$P2/hpc" "$SB_OUT"
    git -C "$P2" init -q -b main
    printf 'HPC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"\n. "$HPC_DIR/project.conf"\nCONDA_PREFIX_HPC="%s"\n' "$SB_CONDA" > "$P2/hpc/config.sh"
    cat > "$P2/hpc/project.conf" <<'CONF'
PROJECT_NAME=sbproj
DEFAULT_BRANCH=main
CONDA_ENV=sbproj
TEST_CMD='git rev-parse HEAD > "$SB_OUT/tested_head"; cat f.txt > "$SB_OUT/tested_f"; eval "${SB_TEST_HOOK:-true}"'
TEST_CMD_GPU='git rev-parse HEAD > "$SB_OUT/tested_head"; cat f.txt > "$SB_OUT/tested_f"; eval "${SB_TEST_HOOK:-true}"'
CONF
    printf 'import os, sys\nopen(os.environ["STUB_LOG"], "a").write("post " + " ".join(sys.argv[1:]) + "\\n")\n' > "$P2/hpc/post_pr_status.py"
    printf 'logs/\n' > "$P2/.git/info/exclude"
    echo base > "$P2/f.txt"; git -C "$P2" add -A; git -C "$P2" commit -q -m base
    git -C "$P2" checkout -q -b "$BR"; echo X > "$P2/f.txt"; git -C "$P2" commit -q -am X; SBX=$(git -C "$P2" rev-parse HEAD)
    git -C "$P2" checkout -q main; git -C "$P2" checkout -q -b chore/other
    echo Y > "$P2/f.txt"; git -C "$P2" commit -q -am Y; SBY=$(git -C "$P2" rev-parse HEAD)
}
# _sbrun <template> <CI_SHA> [env…] → rc; console in $TMP/sbcon
_sbrun() {
    local _t="$1" _s="$2"; shift 2; rm -f "$STUB_LOG" "$SB_OUT"/*
    (cd "$P2" && env PATH="$SB_BIN:/usr/bin:/bin" HOME="$SB_HOME" SLURM_JOB_ID=77 \
        CI_BRANCH="$BR" CI_SHA="$_s" CI_GH_REPO=example/proj "$@" \
        "$SB_BASH" "$ROOT/hpc-toolkit/bin/${_t}.sbatch.template") >"$TMP/sbcon" 2>&1
    echo $?
}
for _tpl in ci_pr ci_pr_gpu; do
  # 18a. checkout at CI_SHA: built in place, success, no worktree
  mksb; git -C "$P2" checkout -q "$BR"
  _check "$_tpl a: HEAD==CI_SHA exit 0"               0     "$(_sbrun "$_tpl" "$SBX")"
  _check "$_tpl a: tested X"                          X     "$(cat "$SB_OUT/tested_f" 2>/dev/null)"
  _check "$_tpl a: success posted against X"          yes   "$(_has "post --sha $SBX --state success" "$STUB_LOG")"
  _check "$_tpl a: built in place (no ci_runs dir)"   no    "$( [ -d "$TMP/ci_runs" ] && ls "$TMP/ci_runs" | grep -q . && echo yes || echo no)"
  # 18b. the verifier's wedge: shared checkout at Y, CI_SHA = X → isolated build of X
  mksb
  _check "$_tpl b: HEAD!=CI_SHA (X present) exit 0"   0     "$(_sbrun "$_tpl" "$SBX")"
  _check "$_tpl b: tested X's tree, not Y's"          X     "$(cat "$SB_OUT/tested_f" 2>/dev/null)"
  _check "$_tpl b: tested HEAD == CI_SHA"             "$SBX" "$(cat "$SB_OUT/tested_head" 2>/dev/null)"
  _check "$_tpl b: success posted against X"          yes   "$(_has "post --sha $SBX --state success" "$STUB_LOG")"
  _check "$_tpl b: no error posted"                   no    "$(_has "--state error" "$STUB_LOG")"
  _check "$_tpl b: shared env NOT re-pointed (no pip -e)" no "$(_has "pip install" "$STUB_LOG")"
  _check "$_tpl b: shared checkout left at Y"         "$SBY" "$(git -C "$P2" rev-parse HEAD)"
  _check "$_tpl b: per-job worktree removed at exit"  1     "$(git -C "$P2" worktree list | wc -l | tr -d ' ')"
  _check "$_tpl b: said it isolated (presence)"       yes   "$(_has "per-job worktree" "$TMP/sbcon")"
  # 18c. liveness: the RE-RUN (same sha, checkout still at Y) also succeeds
  _check "$_tpl c: re-run of the same sha exit 0"     0     "$(_sbrun "$_tpl" "$SBX")"
  _check "$_tpl c: re-run posts success"              yes   "$(_has "post --sha $SBX --state success" "$STUB_LOG")"
  # 18d. CI_SHA the cluster cannot materialise → could-not-run (error, exit 2)
  mksb; _Z=0123456789abcdef0123456789abcdef01234567
  _check "$_tpl d: CI_SHA absent exit 2"              2     "$(_sbrun "$_tpl" "$_Z")"
  _check "$_tpl d: state=error against CI_SHA"        yes   "$(_has "post --sha $_Z --state error" "$STUB_LOG")"
  _check "$_tpl d: never success"                     no    "$(_has "--state success" "$STUB_LOG")"
  _check "$_tpl d: tests never ran"                   no    "$( [ -f "$SB_OUT/tested_f" ] && echo yes || echo no)"
  # 18d'. the absent sha is fetched from the cluster's bare repo when it is there
  mksb; git init -q --bare "$P2.git"; git -C "$P2" push -q "$P2.git" "$SBX:refs/heads/$BR"
  _W=$(git -C "$P2" commit-tree -p "$SBX" -m w "$(git -C "$P2" rev-parse "$SBX^{tree}")")
  git -C "$P2" push -q "$P2.git" "$_W:refs/heads/$BR"; git -C "$P2" update-ref -d "refs/heads/$BR"
  git -C "$P2" reflog expire --expire=now --all; git -C "$P2" prune --expire=now 2>/dev/null
  _check "$_tpl d': W absent locally (precondition)"  no    "$(git -C "$P2" cat-file -e "$_W^{commit}" 2>/dev/null && echo yes || echo no)"
  _check "$_tpl d': fetched from bare, exit 0"        0     "$(_sbrun "$_tpl" "$_W")"
  # 18e. the shared checkout moves DURING the tests (post-receive reset) → error
  mksb; git -C "$P2" checkout -q "$BR"
  _check "$_tpl e: moved mid-job exit 2"              2     "$(_sbrun "$_tpl" "$SBX" SB_TEST_HOOK="git -C '$P2' reset -q --hard $SBY")"
  _check "$_tpl e: the tests did run (presence)"      X     "$(cat "$SB_OUT/tested_f" 2>/dev/null)"
  _check "$_tpl e: state=error 'moved mid-job'"       yes   "$(grep -q -- "--state error .*moved mid-job" "$STUB_LOG" && echo yes || echo no)"
  _check "$_tpl e: never success/failure"             no    "$(grep -qE -- "--state (success|failure)" "$STUB_LOG" && echo yes || echo no)"
  # 18f. the could-not-run post reaches gh when gh lives only in ~/.local/bin
  mksb; cp "$ROOT/hpc-toolkit/bin/post_pr_status.py" "$P2/hpc/post_pr_status.py"
  _check "$_tpl f: absent sha exit 2 (real post_pr_status)" 2 "$(_sbrun "$_tpl" "$_Z")"
  _check "$_tpl f: gh in ~/.local/bin was called"     yes   "$(_has "gh api -X POST /repos/example/proj/statuses/$_Z" "$STUB_LOG")"
  _check "$_tpl f: no 'NOT posted' warning"           no    "$(_has "NOT posted" "$TMP/sbcon")"
done
# 18g. the two templates share the identity blocks byte for byte (DRY by test: the
# block is inlined, not sourced, because a sourced helper would be read from the very
# checkout whose identity is in doubt)
for _blk in env setup recheck; do
  _a=$(awk "/^# >>> ci-build-identity: ${_blk}/,/^# <<< ci-build-identity: ${_blk}/" "$ROOT/hpc-toolkit/bin/ci_pr.sbatch.template")
  _b=$(awk "/^# >>> ci-build-identity: ${_blk}/,/^# <<< ci-build-identity: ${_blk}/" "$ROOT/hpc-toolkit/bin/ci_pr_gpu.sbatch.template")
  _check "templates: $_blk block present (presence)" yes "$( [ -n "$_a" ] && echo yes || echo no)"
  _check "templates: $_blk block identical"          yes "$( [ "$_a" = "$_b" ] && echo yes || echo no)"
done
# 18i. (fix round 3, verifier MAJOR) an isolated build takes EVERY project.conf value
# from the tree under test. Real project.conf files assign ${VAR:-default}, and config.sh
# has already sourced the SHARED checkout's copy, so a bare re-source kept the shared
# (other branch's) TEST_CMD and posted its verdict on CI_SHA. Here X's and Y's confs use
# that form and differ in TEST_CMD, TEST_CMD_GPU, CONDA_ENV and the status context.
_mkconf() {   # _mkconf <tag> → a project.conf in the template's ${VAR:-default} form
  cat <<CONF
PROJECT_NAME="\${PROJECT_NAME:-sbproj}"
DEFAULT_BRANCH="\${DEFAULT_BRANCH:-main}"
CONDA_ENV="\${CONDA_ENV:-env-$1}"
BRANCH_PROTECTION_CONTEXT="\${BRANCH_PROTECTION_CONTEXT:-ctx-$1}"
TEST_CMD="\${TEST_CMD:-echo $1-cmd > \\"\\\$SB_OUT/which_cmd\\"}"
TEST_CMD_GPU="\${TEST_CMD_GPU:-echo $1-gpu > \\"\\\$SB_OUT/which_cmd\\"}"
CONF
}
# mksb_conf <X has conf: 1|0> — shared checkout at Y (conf Y); CI_SHA = X (conf X, or none)
mksb_conf() {
  mksb
  git -C "$P2" checkout -q "$BR"
  if [ "$1" = 1 ]; then _mkconf X > "$P2/hpc/project.conf"; else git -C "$P2" rm -q hpc/project.conf; fi
  git -C "$P2" add -A; git -C "$P2" commit -q -m Xconf; SBX=$(git -C "$P2" rev-parse HEAD)
  git -C "$P2" checkout -q chore/other
  _mkconf Y > "$P2/hpc/project.conf"; git -C "$P2" commit -q -am Yconf; SBY=$(git -C "$P2" rev-parse HEAD)
}
for _tpl in ci_pr ci_pr_gpu; do
  case "$_tpl" in ci_pr) _sfx=cmd; _ctx=ctx-X; _var=TEST_CMD ;; *) _sfx=gpu; _ctx=ctx-X-gpu; _var=TEST_CMD_GPU ;; esac
  mksb_conf 1
  _check "$_tpl i: X/Y confs really differ (presence)" yes "$(grep -q 'Y-cmd' "$P2/hpc/project.conf" && git -C "$P2" show "$SBX:hpc/project.conf" | grep -q 'X-cmd' && echo yes || echo no)"
  _check "$_tpl i: isolated, X's conf: exit 0"        0     "$(_sbrun "$_tpl" "$SBX")"
  _check "$_tpl i: isolated (presence)"               yes   "$(_has "per-job worktree" "$TMP/sbcon")"
  _check "$_tpl i: ran CI_SHA's $_var, not the checkout's" "X-$_sfx" "$(cat "$SB_OUT/which_cmd" 2>/dev/null)"
  _check "$_tpl i: activated CI_SHA's CONDA_ENV"      "activate env-X" "$(cat "$SB_OUT/conda_args" 2>/dev/null)"
  _check "$_tpl i: posted under CI_SHA's context"     yes   "$(_has "post --sha $SBX --state success --context $_ctx " "$STUB_LOG")"
  _check "$_tpl i: never under the checkout's context" no   "$(_has "ctx-Y" "$STUB_LOG")"
  # an EXPLICIT export into the job still outranks project.conf (the conf's documented contract)
  _check "$_tpl i: exported $_var still wins: exit 0" 0     "$(_sbrun "$_tpl" "$SBX" "$_var=echo env-$_sfx > \"\$SB_OUT/which_cmd\"")"
  _check "$_tpl i: exported $_var ran"                "env-$_sfx" "$(cat "$SB_OUT/which_cmd" 2>/dev/null)"
  # in place (HEAD == CI_SHA): the checkout's conf IS CI_SHA's
  git -C "$P2" checkout -q "$BR"; rm -f "$SB_OUT/conda_args"
  _check "$_tpl i: in place: exit 0"                  0     "$(_sbrun "$_tpl" "$SBX")"
  _check "$_tpl i: in place ran X's $_var"            "X-$_sfx" "$(cat "$SB_OUT/which_cmd" 2>/dev/null)"
  # CI_SHA carries no hpc/project.conf: the conf is not part of the commit, so the
  # checkout's (untracked-style) copy is the only one, and the job says so
  mksb_conf 0
  _check "$_tpl i: X has no conf: exit 0"             0     "$(_sbrun "$_tpl" "$SBX")"
  _check "$_tpl i: X has no conf: checkout's $_var ran" "Y-$_sfx" "$(cat "$SB_OUT/which_cmd" 2>/dev/null)"
  _check "$_tpl i: X has no conf: says so"            yes   "$(_has "carries no hpc/project.conf" "$TMP/sbcon")"
done
# 18h. PATH is set before the FIRST status post in each template
for _tpl in ci_pr ci_pr_gpu; do
  _f="$ROOT/hpc-toolkit/bin/${_tpl}.sbatch.template"
  _pl=$(grep -n 'export PATH="$HOME/.local/bin' "$_f" | head -1 | cut -d: -f1)
  _ql=$(grep -n 'post_pr_status.py' "$_f" | grep -v '^[0-9]*:#' | head -1 | cut -d: -f1)
  _check "$_tpl: PATH export precedes first post" yes "$( [ -n "$_pl" ] && [ -n "$_ql" ] && [ "$_pl" -lt "$_ql" ] && echo yes || echo no)"
done

# ── 19. pre-push docs-only post: background, origin-bound, --repo passed ──────
# (fix round 1; verifier minor #3) The docs-only fast path posted success
# synchronously, before the push landed, and without --repo (post_pr_status.py
# exits 2 without one) — the one auto-fire path left without origin binding.
_docs_fix() {
  D="$TMP/docsproj"; rm -rf "$D" "$TMP/dorigin.git"; mkdir -p "$D/hpc" "$D/hooks"
  git init -q --bare -b main "$TMP/dorigin.git"
  git -C "$D" init -q -b main; echo s > "$D/README.md"; git -C "$D" add README.md; git -C "$D" commit -q -m s
  git -C "$D" remote add origin "$TMP/dorigin.git"; git -C "$D" push -q --no-verify origin main
  git -C "$D" checkout -q -b chore/docs; echo more >> "$D/README.md"; git -C "$D" commit -q -am docs
  cp "$ROOT/hpc-toolkit/hooks/pre-push" "$D/hooks/pre-push"
  cp "$ROOT/hpc-toolkit/bin/lib_origin_bind.sh" "$D/hpc/"
  printf 'PROJECT_NAME=docsproj\nDEFAULT_BRANCH=main\nGH_REPO=example/docs\n' > "$D/hpc/project.conf"
  printf '#!/bin/bash\nexit 0\n' > "$D/hpc/docs_only.sh"
  printf '#!/bin/bash\necho fired >> "%s"\n' "$TMP/docs_ci_fired" > "$D/hpc/ci_pr.sh"
  chmod +x "$D/hpc/"*.sh
  printf 'import os, sys\nopen(os.environ["STUB_LOG"], "a").write("post " + " ".join(sys.argv[1:]) + "\\n")\n' > "$D/hpc/post_pr_status.py"
  printf 'logs/\n' >> "$D/.git/info/exclude"
  DS=$(git -C "$D" rev-parse HEAD); rm -f "$STUB_LOG" "$TMP/docs_ci_fired"
}
_docs_hook() {
  (cd "$D" && printf 'refs/heads/chore/docs %s refs/heads/chore/docs %s\n' "$DS" 0000000000000000000000000000000000000000 \
      | PATH="$TMP/fakebin:$PATH" bash hooks/pre-push origin "$TMP/dorigin.git") >"$TMP/dhook_out" 2>&1
  echo $?
}
_docs_wait() { for _ in $(seq 1 40); do ls "$D"/logs/docs_only_status_* >/dev/null 2>&1 \
  && grep -q "^\[docs-only\] done" "$D"/logs/docs_only_status_* 2>/dev/null && return 0; sleep 0.25; done; return 1; }
# 19a. the push lands → posts success with --repo against the landed sha
_docs_fix; git -C "$D" push -q --no-verify origin chore/docs
_check "docs landed: hook exit 0"                   0   "$(_docs_hook)"
_docs_wait
_check "docs landed: posted success against sha"    yes "$(_has "post --sha $DS" "$STUB_LOG")"
_check "docs landed: passes --repo from project.conf" yes "$(_has "--repo example/docs" "$STUB_LOG")"
_check "docs landed: full ci_pr.sh not fired"       no  "$( [ -s "$TMP/docs_ci_fired" ] && echo yes || echo no)"
# 19b. the push never lands (rejected) → NOTHING posted
_docs_fix
_check "docs rejected: hook exit 0"                 0   "$(_docs_hook)"
_docs_wait
_check "docs rejected: background job ran (presence)" yes "$(grep -l "never reached origin" "$D"/logs/docs_only_status_* >/dev/null 2>&1 && echo yes || echo no)"
_check "docs rejected: nothing posted"              no  "$( [ -s "$STUB_LOG" ] && echo yes || echo no)"

# ── 20. CI_PR_AWAIT_PUSH_PID: polling starts after the push exits ─────────────
# (fix round 2) The hook starts the gate before git uploads the pack, so a fixed
# window measured upload time. Here the "push" takes 3 s and the window is a single
# poll: only a gate that waits for the pushing process can see the sha land.
mkfix; T0=$(tip HEAD); L=$(advance slow-push)
( sleep 3; git -C "$P" push -q --no-verify origin "$L:refs/heads/$BR" ) & _push=$!
_check "push pid: slow push lands → exit 0"         0   "$(CI_PR_AWAIT_PUSH_PID=$_push CI_PR_AWAIT_ORIGIN_TRIES=1 run --sha="$L" --await-origin --origin-was="$T0")"
wait "$_push" 2>/dev/null
_check "push pid: bound to the pushed sha"          yes "$(_has "CI_SHA=$L" "$STUB_LOG")"
_check "push pid: origin really holds it (presence)" "$L" "$(origin_tip)"
# 20b. the same single-poll window WITHOUT the pid wait is NOT OBSERVED, not REFUSED
mkfix; T0=$(tip HEAD); L=$(advance slow-push-2)
( sleep 3; git -C "$P" push -q --no-verify origin "$L:refs/heads/$BR" ) & _push=$!
_check "no push pid: slow push → NOT OBSERVED 6"    6   "$(CI_PR_AWAIT_ORIGIN_TRIES=1 run --sha="$L" --await-origin --origin-was="$T0")"
wait "$_push" 2>/dev/null

# ── 21. post_pr_status.py: gh missing is a distinct, explained rc (3) ─────────
_check "post_pr_status: no gh on PATH → rc 3"       3 \
    "$(env -i PATH=/usr/bin:/bin /usr/bin/python3 "$ROOT/hpc-toolkit/bin/post_pr_status.py" \
        --sha 0123456789abcdef0123456789abcdef01234567 --state error --repo example/x >"$TMP/ppout" 2>&1; echo $?)"
_check "post_pr_status: says gh not found"          yes "$(_has "gh CLI not found" "$TMP/ppout")"

# ── 22. sync warns when the synced ci_pr.sh outruns the project's pre-push ────
# hooks/ are synced only with --force-hooks, so a default sync installs the new
# ci_pr.sh and keeps a pre-push that never passes --await-origin (verifier minor).
# Fix round 3: hermetic. The sync runs from a COPY of the toolkit holding exactly the
# files git knows about (tracked + untracked-not-ignored), so an ignored bin/__pycache__
# in the live tree can no longer decide the result.
TKC="$TMP/tkcopy"; rm -rf "$TKC"; mkdir -p "$TKC"
(cd "$ROOT" && git ls-files -co --exclude-standard -- hpc-toolkit) | while IFS= read -r _f; do
  [ -f "$ROOT/$_f" ] || continue; mkdir -p "$TKC/$(dirname "$_f")"; cp -p "$ROOT/$_f" "$TKC/$_f"; done
_check "sync copy: ci_pr.sh present, no ignored bin/ entries" "yes|no" \
  "$( [ -f "$TKC/hpc-toolkit/bin/ci_pr.sh" ] && echo yes || echo no)|$( [ -e "$TKC/hpc-toolkit/bin/__pycache__" ] && echo yes || echo no)"
_mksync() {
  Q="$TMP/syncproj"; rm -rf "$Q"; mkdir -p "$Q/hpc" "$Q/hooks"; git -C "$Q" init -q -b main
  echo 2026.06.09 > "$Q/hpc/.hpc_toolkit_version"
  printf '#!/bin/bash\n%s\n' "$1" > "$Q/hooks/pre-push"
  git -C "$Q" add -A; git -C "$Q" commit -q -m init
}
_sync() { bash "$TKC/hpc-toolkit/hpc-toolkit-sync.sh" "$Q" "$@" >"$TMP/syncout" 2>&1; echo $?; }
_HOOK_FULL='CI_PR_AWAIT_PUSH_PID=$PPID nohup bash hpc/ci_pr.sh "$b" --sha="$s" --await-origin --origin-was="$o" &'
_mksync 'nohup bash hpc/ci_pr.sh "$b" --sha="$s" &'
_check "sync, old hook: exit 0"                     0   "$(_sync)"
_check "sync, old hook: COUPLING warning"           yes "$(_has "COUPLING" "$TMP/syncout")"
_check "sync, old hook: ci_pr.sh really synced (presence)" yes "$(_has "--await-origin" "$Q/hpc/ci_pr.sh")"
_check "sync, old hook: hook left untouched"        no  "$(_has "--await-origin" "$Q/hooks/pre-push")"
_mksync "$_HOOK_FULL"
_check "sync, ported hook: exit 0"                  0   "$(_sync --dry-run)"
_check "sync, ported hook: no warning"              no  "$(_has "COUPLING" "$TMP/syncout")"
# (fix round 3) a hook passing --await-origin but not BOTH --origin-was and
# CI_PR_AWAIT_PUSH_PID polls while the pack uploads: a push slower than the window
# ends NOT OBSERVED (6) and no gate fires (20b). Warn, naming what is missing.
_mksync 'nohup bash hpc/ci_pr.sh "$b" --sha="$s" --await-origin &'          # idif2026's form
_check "sync, --await-origin only: exit 0"          0   "$(_sync --dry-run)"
_check "sync, --await-origin only: COUPLING warning" yes "$(_has "COUPLING" "$TMP/syncout")"
_check "  …names --origin-was"                      yes "$(grep -q "lacks.*--origin-was" "$TMP/syncout" && echo yes || echo no)"
_check "  …names CI_PR_AWAIT_PUSH_PID"              yes "$(grep -q "lacks.*CI_PR_AWAIT_PUSH_PID" "$TMP/syncout" && echo yes || echo no)"
_mksync 'nohup bash hpc/ci_pr.sh "$b" --sha="$s" --await-origin --origin-was="$o" &'
_check "sync, no push pid: COUPLING warning"        yes "$( _sync --dry-run >/dev/null; _has "COUPLING" "$TMP/syncout")"
_check "  …names CI_PR_AWAIT_PUSH_PID"              yes "$(grep -q "lacks.*CI_PR_AWAIT_PUSH_PID" "$TMP/syncout" && echo yes || echo no)"
_check "  …does not name --origin-was"              no  "$(grep -q "lacks.*--origin-was" "$TMP/syncout" && echo yes || echo no)"
_mksync 'CI_PR_AWAIT_PUSH_PID=$PPID nohup bash hpc/ci_pr.sh "$b" --sha="$s" --await-origin &'
_check "sync, no --origin-was: COUPLING warning"    yes "$( _sync --dry-run >/dev/null; _has "COUPLING" "$TMP/syncout")"
_check "  …names --origin-was"                      yes "$(grep -q "lacks.*--origin-was" "$TMP/syncout" && echo yes || echo no)"
_check "  …does not name CI_PR_AWAIT_PUSH_PID"      no  "$(grep -q "lacks.*CI_PR_AWAIT_PUSH_PID" "$TMP/syncout" && echo yes || echo no)"
_check "toolkit's own hook passes all three (presence)" "yes yes yes" \
  "$(for _t in --await-origin --origin-was CI_PR_AWAIT_PUSH_PID; do _has "$_t" "$ROOT/hpc-toolkit/hooks/pre-push"; done | tr '\n' ' ' | sed 's/ $//')"
_mksync 'nohup bash hpc/ci_pr.sh "$b" --sha="$s" &'
_GROUP=ci_pr.sh,lib_origin_bind.sh,push.sh,lib_push.sh
_check "sync --only <group>, old hook: warns"       yes "$( _sync --only "$_GROUP" --dry-run >/dev/null; _has "COUPLING" "$TMP/syncout")"
_check "sync --force-hooks: no warning (hook replaced)" no "$( _sync --force-hooks --dry-run >/dev/null; _has "COUPLING" "$TMP/syncout")"

# ── 23. The toolkit's intrinsic coupling: --only cannot split ci_pr.sh's group ─
# (fix round 3, verifier minor) On a toolkit-mode project (legacy marker: no coupled=
# lines) `--only ci_pr.sh` exited 0 and left hpc/ci_pr.sh sourcing an absent
# hpc/lib_origin_bind.sh and passing --integration-sha to a push.sh that rejects it.
_mksync "$_HOOK_FULL"
_check "--only ci_pr.sh alone: refused (2)"         2   "$(_sync --only ci_pr.sh)"
_check "  …names lib_origin_bind.sh"                yes "$(_has "coupled to hpc/lib_origin_bind.sh" "$TMP/syncout")"
_check "  …names push.sh"                           yes "$(_has "coupled to hpc/push.sh" "$TMP/syncout")"
_check "  …nothing copied"                          no  "$( [ -e "$Q/hpc/ci_pr.sh" ] && echo yes || echo no)"
_check "--only push.sh alone: refused (2)"          2   "$(_sync --only push.sh)"
_check "--only ci_pr.sh,lib_origin_bind.sh (no push.sh): refused (2)" 2 "$(_sync --only ci_pr.sh,lib_origin_bind.sh)"
_check "--only <group>: exit 0"                     0   "$(_sync --only "$_GROUP")"
_check "  …lib_origin_bind.sh installed"            yes "$( [ -f "$Q/hpc/lib_origin_bind.sh" ] && echo yes || echo no)"
_check "  …push.sh accepts --integration-sha"       yes "$(_has "--integration-sha)" "$Q/hpc/push.sh")"
_mksync "$_HOOK_FULL"
_check "--only ci_pr.sh --override-fork: exit 0"    0   "$(_sync --only ci_pr.sh --override-fork)"
_mksync "$_HOOK_FULL"
_check "--only an uncoupled file (docs_only.sh): exit 0" 0 "$(_sync --only docs_only.sh)"
# Derivation, enforced (the group is not a guess). (a) every lib_*.sh a member sources
# is a member; (b) ci_pr.sh passes push.sh --integration-sha, a flag push.sh parses only
# since 2026.11.03 (hence push.sh is a member), and push.sh parses every flag it is passed.
_IC="$ROOT/hpc-toolkit/lib/intrinsic_couplings.conf"
_members=$(sed -n 's/^coupled=//p' "$_IC" | tr ',' '\n' | sed '/^$/d' | sort -u)
_check "intrinsic: group declared (presence)"       "$(printf '%s\n' ci_pr.sh lib_origin_bind.sh lib_push.sh push.sh)" "$_members"
_open=""
for _m in $_members; do
  for _l in $(grep -E '^[[:space:]]*(\.|source)[[:space:]]' "$ROOT/hpc-toolkit/bin/$_m" | grep -oE 'lib_[a-z_]+\.sh' | sort -u); do
    printf '%s\n' "$_members" | grep -qx "$_l" || _open="$_open $_m→$_l"
  done
done
_check "intrinsic: closed under lib_*.sh sourcing"  "" "$_open"
_pflags=$(awk '/bash "\$\{HPC_DIR\}\/push.sh"/,/[^\\]$/' "$ROOT/hpc-toolkit/bin/ci_pr.sh" | grep -oE -- '--[a-z-]+' | sort -u)
_check "intrinsic: ci_pr.sh passes --integration-sha to push.sh (presence)" yes "$(printf '%s\n' "$_pflags" | grep -qx -- --integration-sha && echo yes || echo no)"
_unparsed=""; for _fl in $_pflags; do grep -qE -- "^[[:space:]]*${_fl}\)" "$ROOT/hpc-toolkit/bin/push.sh" || _unparsed="$_unparsed $_fl"; done
_check "intrinsic: push.sh parses every flag ci_pr.sh passes" "" "$_unparsed"

[ "$fail" = 0 ] && echo "PASS test_ci_pr_origin_binding" || { echo "FAIL test_ci_pr_origin_binding"; exit 1; }
