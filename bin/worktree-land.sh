#!/usr/bin/env bash
# worktree-land.sh — land the CURRENT secondary worktree's PR from *inside* that
# worktree, cleanly managing every squash-merge side-effect, then leave the
# worktree ready for the next increment.
#
# This is the secondary-vantage complement to worktree-merge-pr.sh (which runs
# from the PRIMARY and, on the full path, rebases + pops the secondary). Landing
# from the secondary is the natural home for the one side-effect the primary
# cannot handle: a squash-merge *orphans* the source branch, and that branch is
# checked out HERE — only a command running inside this worktree can switch it
# onto a fresh branch off the new main. So this script:
#
#   1. merges the PR server-side (gh pr merge --squash --delete-branch) — works
#      from any worktree; the required hpc-ci already gates the head SHA;
#   2. fans out via the project's hpc/fanout_main.sh, which is worktree-aware and
#      advances the shared `main` ref WITHOUT clobbering the primary's working
#      tree (fetch-only from this vantage) — see fanout_main.sh step 3;
#   3. deletes the now-stale branch tip on the HPC bare repos (chpc/ris) so a
#      reused name never trips ci_pr.sh's non-fast-forward rejection;
#   4. switches THIS worktree to a fresh branch off the new origin/<default> and
#      force-deletes the orphaned merged branch — ready to keep iterating;
#   5. optionally gates the fan-out on a project-provided hpc/fanout_guard.sh
#      (e.g. "no live SLURM arrays") so pushing to the HPC bares can't reset the
#      shared checkout under an in-flight job.
#
# It never touches the primary's working tree, never pops the worktree
# (/worktree-pop from the primary is the eventual teardown), and never rebases
# (nothing to clobber — so a live session in this worktree is safe).
#
# Exit codes:
#   0   RESULT=success | dry-run plan
#   1   not inside a git repository
#   2   usage / arg error (detached HEAD, unknown flag)
#   10  REFUSE=is_primary          (run from a secondary; from primary use /worktree-merge-pr)
#   11  REFUSE=not_pattern_a
#   12  REFUSE=on_default_branch
#   13  REFUSE=no_commits
#   14  REFUSE=dirty               (uncommitted changes; commit/stash first)
#   15  REFUSE=gh_unavailable
#   16  REFUSE=bad_branch_prefix
#   17  REFUSE=no_pr
#   18  REFUSE=ci_not_green        (hpc-ci not success on head SHA)
#   19  REFUSE=next_branch_exists  (derived/-requested next branch already exists)
#   20  HANDOFF=merge_failed
#   22  HANDOFF=switch_failed      (merged + fanned out, but couldn't switch branch)
#   23  REFUSE=secret_detected     (docs-only self-contained secret scan found a credential)
#   24  REFUSE=primary_off_default (the primary clone is off its default branch; Pattern A′)

set -uo pipefail

# Mac-to-cluster code-push deprecation (operator ruling 2026-12-18; removal 2027-01-08):
# warn on stderr before running a deprecated hpc/ script. Wording: hpc-toolkit/bin/lib_deprecation.sh.
# shellcheck source=../hpc-toolkit/bin/lib_deprecation.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../hpc-toolkit/bin/lib_deprecation.sh" 2>/dev/null \
  || hpc_code_push_deprecation_warn() { echo "⚠️  DEPRECATED: hpc/$1 pushes code from the Mac to a cluster; ${2:-it} is about to run it (lib_deprecation.sh not found)." >&2; }

DRY_RUN=0
SHOW_HELP=0
FORCE_FANOUT=0
NO_SWITCH=0
KEEP_REMOTE_BRANCH=0
NO_ADMIN_DOCS=0
NO_ADMIN_STALE_BASE=0
NEXT_BRANCH=""
# Empty = discover every HPC bare remote configured locally (chpc, ris). Set via
# --hpc-remotes=<list> to pin the fanout + stale-tip cleanup to a subset — e.g.
# --hpc-remotes=ris while CHPC is in a maintenance window. Also exported as
# FANOUT_REMOTES so hpc/fanout_main.sh honours the same restriction.
HPC_REMOTES_OVERRIDE=""

usage() {
    cat <<'EOF'
worktree-land.sh — land the current secondary worktree's PR from inside it (Pattern A′).

Usage (run from the SECONDARY worktree whose branch is the PR head):
  worktree-land.sh [next-branch]      # merge PR, fanout, cleanup, switch to next-branch
  worktree-land.sh --next <branch>    # explicit next-branch name (same as positional)
  worktree-land.sh --no-switch        # leave HEAD on the orphaned merged branch (report recipe)
  worktree-land.sh --force-fanout     # fan out even if hpc/fanout_guard.sh reports unsafe
  worktree-land.sh --keep-remote-branch  # do not delete the stale branch tip on chpc/ris bares
  worktree-land.sh --hpc-remotes=ris  # restrict fanout AND stale-tip cleanup to these remotes
                                      # (space- or comma-separated; also exported as
                                      #  FANOUT_REMOTES so fanout_main.sh agrees)
  worktree-land.sh --no-admin-docs    # disable the docs-only admin-merge fast-path (force hpc-ci gate)
  worktree-land.sh --no-admin-stale-base  # disable the stale-docs-base fast-path (force a rebase)
  worktree-land.sh --dry-run          # print the plan; mutate nothing
  worktree-land.sh --help             # this text

Default next-branch is "<merged-branch>-cont{n}" off the new origin/<default>, n = the
number of continuations so far (a legacy "-cont-cont-…" tail collapses into the count).

Docs-only fast-path (Pattern A′ docs policy): when the net delta vs the merge
target is documentation-only AND a self-contained secret scan of that delta is
clean, the PR is admin-merged (--squash --admin), bypassing the hpc-ci-green and
branch-up-to-date gates (docs need only the secret gate, which pre-commit already
ran). Disable with --no-admin-docs. Any uncertainty (not docs-only / scanner
unavailable) falls back to the standard hpc-ci-green path; a found secret refuses.

Stale-docs-base fast-path (the SYMMETRIC case): when this PR is NOT docs-only but
hpc-ci is already GREEN on its head and the only thing that put it behind the merge
target is a documentation-only delta on the base, the branch-up-to-date rule alone is
bypassed (--admin) — a docs landing cannot invalidate a code PR's green CI, so a
rebase would only buy an identical re-run. The hpc-ci-green gate is NOT bypassed here
(that is the whole difference from --admin-docs). Disqualified when either side of the
delta touches a GENERATED lookup table (specs/README.md, docs/README.md), since those
aggregate both sides and can genuinely disagree after a merge. Disable with
--no-admin-stale-base.

Emits KEY=VALUE lines: RESULT=success on the happy path, REFUSE=/HANDOFF= else.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --help|-h)            SHOW_HELP=1; shift ;;
        --dry-run)            DRY_RUN=1;   shift ;;
        --force-fanout)       FORCE_FANOUT=1; shift ;;
        --no-switch)          NO_SWITCH=1; shift ;;
        --keep-remote-branch) KEEP_REMOTE_BRANCH=1; shift ;;
        --hpc-remotes=*)      HPC_REMOTES_OVERRIDE="$(printf '%s' "${1#*=}" | tr ',' ' ')"; shift ;;
        --hpc-remotes)        shift; HPC_REMOTES_OVERRIDE="$(printf '%s' "${1:?--hpc-remotes requires a remote list}" | tr ',' ' ')"; shift ;;
        --no-admin-docs)      NO_ADMIN_DOCS=1; shift ;;
        --no-admin-stale-base) NO_ADMIN_STALE_BASE=1; shift ;;
        --next)               NEXT_BRANCH="${2:-}"; shift 2 ;;
        --) shift; break ;;
        --*) echo "ERROR: unknown flag: $1" >&2; usage >&2; exit 2 ;;
        *)
            if [ -z "$NEXT_BRANCH" ]; then NEXT_BRANCH="$1"; shift
            else echo "ERROR: unexpected extra positional arg: $1" >&2; exit 2; fi ;;
    esac
done

if [ "$SHOW_HELP" = "1" ]; then usage; exit 0; fi

# --- context ------------------------------------------------------------
TOP=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "ERROR: not inside a git repository" >&2
    exit 1
}

# Pattern A′ doctrine markers (mirrors worktree-pr.sh / worktree-merge-pr.sh).
if ! { [ -f "$TOP/.github/PULL_REQUEST_TEMPLATE.md" ] \
       && [ -f "$TOP/specs/infrastructure/SPEC_development_workflow.md" ]; }; then
    cat <<EOF
REFUSE=not_pattern_a
TOP=$TOP
DETAIL=missing .github/PULL_REQUEST_TEMPLATE.md and/or specs/infrastructure/SPEC_development_workflow.md
EOF
    exit 11
fi

# Primary = first entry of `git worktree list` (the main clone sits on <default>).
PRIMARY=$(git -C "$TOP" worktree list --porcelain 2>/dev/null \
              | awk '/^worktree /{print $2; exit}')
if [ -z "$PRIMARY" ]; then PRIMARY="$TOP"; fi

if [ "$TOP" = "$PRIMARY" ]; then
    cat <<EOF
REFUSE=is_primary
TOP=$TOP
PRIMARY=$PRIMARY
DETAIL=worktree-land runs from a SECONDARY worktree; from the primary use /worktree-merge-pr
RECIPE: run this from the secondary worktree that holds the PR branch
EOF
    exit 10
fi

# Landing runs helpers out of $PRIMARY/hpc and fans out from the primary's main;
# a primary parked on another branch would run that branch's logic (Pattern A′).
PB_GUARD="$(cd "$(dirname "$0")" && pwd)/../hpc-toolkit/bin/primary_branch_guard.sh"
if [ -f "$PB_GUARD" ]; then
    PB_STATUS=$(bash "$PB_GUARD" --status -C "$PRIMARY")
    if printf '%s\n' "$PB_STATUS" | grep -qx 'PRIMARY_ON_DEFAULT=0'; then
        cat <<EOF
REFUSE=primary_off_default
PRIMARY=$PRIMARY
$(printf '%s\n' "$PB_STATUS" | grep -E '^(PRIMARY_BRANCH|DEFAULT_BRANCH)=')
DETAIL=the primary clone must stay on the default branch; landing runs \$PRIMARY/hpc helpers and fans out from its main
RECIPE: in the primary, git switch <default> && git pull --ff-only origin <default>; give the stray branch its own worktree
EOF
        exit 24
    fi
fi

BRANCH=$(git -C "$TOP" branch --show-current 2>/dev/null)
if [ -z "$BRANCH" ]; then
    echo "ERROR: detached HEAD — check out the PR's feature/fix/experiment/chore branch first" >&2
    exit 2
fi

# Default branch resolution (mirrors worktree-pr.sh).
DEFAULT_BRANCH=""
if DB=$(git -C "$TOP" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null); then
    DEFAULT_BRANCH="${DB##*/}"
elif git -C "$TOP" rev-parse --verify --quiet refs/heads/main >/dev/null 2>&1; then
    DEFAULT_BRANCH="main"
elif git -C "$TOP" rev-parse --verify --quiet refs/heads/master >/dev/null 2>&1; then
    DEFAULT_BRANCH="master"
fi

if [ "$BRANCH" = "$DEFAULT_BRANCH" ]; then
    cat <<EOF
REFUSE=on_default_branch
BRANCH=$BRANCH
DEFAULT_BRANCH=$DEFAULT_BRANCH
DETAIL=the current branch is the trunk; nothing to land
EOF
    exit 12
fi

if ! printf '%s' "$BRANCH" | grep -qE '^(feature|fix|experiment|chore)/'; then
    cat <<EOF
REFUSE=bad_branch_prefix
BRANCH=$BRANCH
DETAIL=branch must start with feature/, fix/, experiment/, or chore/ (SPEC_development_workflow.md §2)
EOF
    exit 16
fi

BASE_REF="$DEFAULT_BRANCH"
if git -C "$TOP" rev-parse --verify --quiet "refs/remotes/origin/$DEFAULT_BRANCH" >/dev/null 2>&1; then
    BASE_REF="origin/$DEFAULT_BRANCH"
fi
N_COMMITS=$(git -C "$TOP" rev-list --count "$BASE_REF..HEAD" 2>/dev/null || echo 0)

HEAD_SHA=$(git -C "$TOP" rev-parse HEAD)
HEAD_SHORT=${HEAD_SHA:0:8}
SLUG=$(git -C "$TOP" remote get-url origin 2>/dev/null | sed -E 's#.*github\.com[:/]##; s#\.git$##')

# Next-branch default: "<merged-branch>-cont{n}" off the new main — n counts the
# continuations, so a seat that lands 18 times reads "-cont18", not "-cont" ×18
# (operator ruling 2026-10-01; the rule and its cases: bin/lib_next_branch.sh).
# shellcheck source=lib_next_branch.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib_next_branch.sh"
if [ -z "$NEXT_BRANCH" ]; then NEXT_BRANCH="$(next_branch_name "$BRANCH")"; fi

# gh required from here.
if ! command -v gh >/dev/null 2>&1; then
    cat <<EOF
REFUSE=gh_unavailable
DETAIL=gh CLI is required to resolve + merge the PR (brew install gh && gh auth login)
EOF
    exit 15
fi

_bounded() {
    local _secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then timeout "$_secs" "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$_secs" "$@"
    else "$@"; fi
}

# Docs-only verdict for the net delta ref...sha (THREE-DOT / merge-base
# semantics). Delegates to the project's hpc/docs_only.sh when present+executable
# (its allowlist is authoritative); otherwise applies a built-in allowlist kept
# in lock-step with worktree-merge-pr.sh (DRY). Risk direction is "skip the test
# gate", so any git error or any unexpected path yields non-zero → "not
# docs-only" → the caller keeps the full hpc-ci gate. exit 0 = docs-only.
_docs_only_vs_ref() {
    local ref="$1" sha="$2" files f
    if [ -x "$PRIMARY/hpc/docs_only.sh" ]; then
        ( cd "$TOP" && bash "$PRIMARY/hpc/docs_only.sh" "$ref" "$sha" ) >/dev/null 2>&1
        return $?
    fi
    files=$(git -C "$TOP" diff --name-only "${ref}...${sha}" 2>/dev/null) || return 1
    [ -n "$files" ] || return 1   # empty delta is not a docs-only candidate
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        case "$f" in
            *.md|*.rst|docs/*|specs/*|LICENSE*|AUTHORS*|CITATION*) : ;;  # documentation
            *) return 1 ;;                                               # any non-doc path
        esac
    done <<EOF
$files
EOF
    return 0
}

# Does either side of the delta ref...sha touch a GENERATED lookup table? Those
# files (specs/README.md, docs/README.md) are regenerated FROM the whole tree, so
# they aggregate both sides of a merge and can be mutually stale afterwards even
# when neither side conflicts textually. That is the one way a documentation-only
# base delta can genuinely interact with a code PR, so it disqualifies the
# stale-docs-base bypass. exit 0 = touches one (disqualify).
# Would merging <head> onto <base> leave a GENERATED lookup table stale?
#
# specs/README.md and docs/README.md are regenerated FROM the tree — including each
# indexed file's frontmatter title/description — so any change under specs/ or docs/
# can alter them. They are therefore the one way a documentation-only BASE delta can
# genuinely interact with a code PR that skips a rebase: the merge takes one side's
# committed table and the other side's files, and the table no longer describes them.
#
# The precise condition is NARROW: one side changed the TABLE while the other changed
# something that table indexes (or both changed the table, where git may auto-merge
# into a table matching neither tree). If the PR touches nothing under specs/, a
# regenerated specs/README.md on the base cannot be stale with respect to it.
#
# The first implementation declined whenever EITHER side touched a table. That was
# safe but over-broad, and it cost needless rebase+re-CI cycles on 2026-07-28 for PRs
# that added no specs or docs at all. An over-broad gate is not free: it trains the
# operator to reach for the override, which is how a real gate gets bypassed later.
#
# exit 0 = conflict (decline the fast path); 1 = no interaction.
_lookup_table_conflict() {
    local base="$1" head="$2" base_files head_files pair table dir
    base_files="$(git -C "$TOP" diff --name-only "${head}...${base}" 2>/dev/null)" || return 0
    head_files="$(git -C "$TOP" diff --name-only "${base}...${head}" 2>/dev/null)" || return 0
    for pair in "specs/README.md:specs" "docs/README.md:docs"; do
        table="${pair%%:*}"; dir="${pair##*:}"
        local b_tab=0 h_tab=0 b_oth=0 h_oth=0
        printf '%s\n' "$base_files" | grep -qxF "$table" && b_tab=1
        printf '%s\n' "$head_files" | grep -qxF "$table" && h_tab=1
        printf '%s\n' "$base_files" | grep -E "^${dir}/" | grep -qvxF "$table" && b_oth=1
        printf '%s\n' "$head_files" | grep -E "^${dir}/" | grep -qvxF "$table" && h_oth=1
        # Both regenerated it, or one regenerated it while the other moved what it indexes.
        { [ "$b_tab" = 1 ] && [ "$h_tab" = 1 ]; } && return 0
        { [ "$b_tab" = 1 ] && [ "$h_oth" = 1 ]; } && return 0
        { [ "$h_tab" = 1 ] && [ "$b_oth" = 1 ]; } && return 0
    done
    return 1
}

# Self-contained secret scan of the delta ref...sha. Land must NOT trust that a
# push-time scan ran: worktree-pr pushes with SKIP_HPC_CI=1, which skips the
# pre-push docs secret scan (the authoritative content gate is pre-commit, which
# land cannot verify after the fact). Prefers a project hook, else generic
# gitleaks. Returns: 0 = scanned clean, 2 = a secret was found, 1 = no scanner
# available (cannot verify).
_docs_secret_scan_clean() {
    local ref="$1" sha="$2" base
    if [ -x "$PRIMARY/hpc/docs_secret_scan.sh" ]; then
        ( cd "$TOP" && bash "$PRIMARY/hpc/docs_secret_scan.sh" "$ref" "$sha" ) >&2 2>&1
        case $? in 0) return 0 ;; 2) return 2 ;; *) return 1 ;; esac
    fi
    if command -v gitleaks >/dev/null 2>&1; then
        base=$(git -C "$TOP" merge-base "$ref" "$sha" 2>/dev/null) || return 1
        if _bounded 90 gitleaks detect --source "$TOP" --no-banner --redact \
               --log-opts="${base}..${sha}" >&2 2>&1; then
            return 0
        fi
        return 2   # gitleaks non-zero → treat as a finding (safe direction)
    fi
    return 1       # no scanner available → caller declines the admin bypass
}

# Resolve the PR for this branch (needed to plan; a hard structural refuse).
PR_JSON=$(_bounded 30 gh pr view "$BRANCH" --json number,url,state,isDraft 2>/dev/null || true)
if [ -z "$PR_JSON" ]; then
    cat <<EOF
REFUSE=no_pr
BRANCH=$BRANCH
DETAIL=no PR found for $BRANCH; open one first with /worktree-pr
EOF
    exit 17
fi
PR_NUMBER=$(printf '%s' "$PR_JSON" | sed -nE 's/.*"number":([0-9]+).*/\1/p')
PR_URL=$(printf '%s' "$PR_JSON" | sed -nE 's/.*"url":"([^"]+)".*/\1/p')
PR_STATE=$(printf '%s' "$PR_JSON" | sed -nE 's/.*"state":"([^"]+)".*/\1/p')
PR_IS_DRAFT=$(printf '%s' "$PR_JSON" | grep -q '"isDraft":true' && echo 1 || echo 0)

PR_ALREADY_MERGED=0
[ "$PR_STATE" = "MERGED" ] && PR_ALREADY_MERGED=1

# --- compute runtime-gate status (surfaced in dry-run; enforced only for real) ---

# Dirty tree: the branch-switch would be blocked and leave a merged-but-unswitched
# half state.
DIRTY_COUNT=$(git -C "$TOP" status --porcelain 2>/dev/null | grep -c . || true)

# hpc-ci must be green on the head SHA before merge (branch protection enforces it
# too; we pre-check for a clean message). N/A once already merged.
CI_STATE="n/a_merged"
if [ "$PR_ALREADY_MERGED" = "0" ]; then
    CI_STATE=$(_bounded 30 gh api "repos/$SLUG/commits/$HEAD_SHA/status" \
                   --jq '[.statuses[]|select(.context=="hpc-ci")|.state]|last' 2>/dev/null || true)
    [ -z "$CI_STATE" ] && CI_STATE="none"
fi

# Would we have commits to land? (only meaningful pre-merge)
NO_COMMITS=0
[ "$PR_ALREADY_MERGED" = "0" ] && [ "${N_COMMITS:-0}" -eq 0 ] 2>/dev/null && NO_COMMITS=1

# --- docs-only admin-merge classification (Pattern A′ docs policy) ---------
# When the net delta vs the merge target is documentation-only AND a
# self-contained secret scan of that delta is clean, land admin-merges
# (--squash --admin), bypassing the hpc-ci-green and branch-up-to-date gates —
# docs need only the secret gate. Opt out with --no-admin-docs. Only meaningful
# pre-merge; skipped once already merged (resume path).
DOCS_ONLY=0
MERGE_MODE=standard
SECRET_SCAN=n/a
LOOKUP_CONFLICT=0
if [ "$PR_ALREADY_MERGED" = "0" ] && [ "$NO_ADMIN_DOCS" = "0" ] && [ "$NO_COMMITS" = "0" ]; then
    if _docs_only_vs_ref "$BASE_REF" "$HEAD_SHA"; then
        DOCS_ONLY=1
        # KI-32 (closed 2026-08-15): a docs-only delta is NOT self-contained when it
        # regenerates a generated lookup table. specs/README.md and docs/README.md
        # aggregate the WHOLE tree, so a docs PR that regenerated one can be admin-
        # merged past a base that meanwhile edited an indexed spec — and the merged
        # table then silently describes a tree that no longer exists, deleting the
        # other session's entries. This is the one way a docs-only delta genuinely
        # interacts with other content, which is exactly why the SYMMETRIC
        # admin_stale_base block below already guards on it (see its call at the
        # `! _lookup_table_conflict` line). The guard was missing here only because
        # this path predates it; the asymmetry was a gap, not a decision.
        #
        # Risk direction is "skip a gate", so a conflict falls through to `standard`
        # (hpc-ci-green + branch-up-to-date), never to a bypass.
        if _lookup_table_conflict "$BASE_REF" "$HEAD_SHA"; then
            LOOKUP_CONFLICT=1
            SECRET_SCAN=n/a                                # standard path; not consulted
        else
            _docs_secret_scan_clean "$BASE_REF" "$HEAD_SHA"; _SC=$?
            if [ "$_SC" = "0" ]; then SECRET_SCAN=clean; MERGE_MODE=admin_docs
            elif [ "$_SC" = "2" ]; then SECRET_SCAN=dirty  # found → hard refuse below
            else SECRET_SCAN=unavailable; fi               # no scanner → standard path
        fi
    fi
fi

# --- stale-docs-base admin-merge classification (the SYMMETRIC case) -------
# The block above handles "MY delta is docs" → skip the test gate. This one handles
# the mirror image: my delta is CODE, hpc-ci is already GREEN on it, and the only
# thing that put me behind the merge target is a DOCUMENTATION-ONLY delta on the
# base. Branch protection's strict rule exists because a green CI on the head SHA
# says nothing about head-combined-with-a-moved-base — but documentation cannot
# change code behaviour, so here it does say exactly that, and a rebase would buy
# only a byte-identical re-run of a suite that already passed.
#
# ONLY the branch-up-to-date rule is bypassed. hpc-ci must still be green (note the
# CI_STATE precondition below) — that is the whole difference from admin_docs, and
# it is why this cannot be used to skip a red or pending suite.
#
# Disqualified when either side touches a generated lookup table (see
# _touches_lookup_table): those aggregate the whole tree, so a docs landing that
# regenerated one can genuinely conflict in meaning with a PR that adds a spec.
# Risk direction is "skip a gate", so every uncertainty falls through to standard.
BASE_DOCS_ONLY=0
if [ "$PR_ALREADY_MERGED" = "0" ] && [ "$NO_ADMIN_STALE_BASE" = "0" ] \
   && [ "$NO_COMMITS" = "0" ] && [ "$MERGE_MODE" = "standard" ] \
   && [ "$CI_STATE" = "success" ]; then
    # Reuse the shared classifier with the arguments SWAPPED: "$A...$B" diffs
    # merge-base(A,B)..B, so (HEAD_SHA, BASE_REF) is precisely the base-side delta.
    if _docs_only_vs_ref "$HEAD_SHA" "$BASE_REF" \
       && ! _lookup_table_conflict "$BASE_REF" "$HEAD_SHA"; then
        BASE_DOCS_ONLY=1
        MERGE_MODE=admin_stale_base
    fi
fi

# Next-branch collision.
NEXT_EXISTS=0
if git -C "$TOP" rev-parse --verify --quiet "refs/heads/$NEXT_BRANCH" >/dev/null 2>&1 \
   || git -C "$TOP" rev-parse --verify --quiet "refs/remotes/origin/$NEXT_BRANCH" >/dev/null 2>&1; then
    NEXT_EXISTS=1
fi

# HPC bare remotes present (for stale-ref cleanup). --hpc-remotes=<list> narrows the
# candidate set BEFORE the configured-remote check, so a remote the operator excluded
# is never contacted — e.g. --hpc-remotes=ris during a CHPC maintenance window.
HPC_REMOTES=""
for r in ${HPC_REMOTES_OVERRIDE:-chpc ris}; do
    git -C "$TOP" remote | grep -qx "$r" && HPC_REMOTES="${HPC_REMOTES:+$HPC_REMOTES }$r"
done
# fanout_main.sh reads FANOUT_REMOTES (hpc/project.conf honours an env override), so
# export the same restriction rather than letting the two disagree: the stale-tip loop
# below and the fanout must target one set, not two.
if [ -n "$HPC_REMOTES_OVERRIDE" ]; then
    export FANOUT_REMOTES="$HPC_REMOTES_OVERRIDE"
fi

# Fanout guard: project-provided, host-aware (e.g. "no live SLURM arrays").
#
# 2026-07-14 — A MISSING GUARD IS NOW LOUD, NOT OPEN.
#
# The previous logic keyed solely on `[ -x "$TOP/hpc/fanout_guard.sh" ]`, so a repo with
# HPC remotes but NO guard file silently skipped the check and fanned out unconditionally —
# while still reporting `FANOUT_GATE=open`. That conflates two very different states:
#
#     "the guard ran and cleared us"      vs.  "there was no guard to ask"
#
# and reports the second as the first. THE ABSENCE OF A SAFETY CHECK WAS REPORTED AS A
# PASSED CHECK. A fanout pushes to the HPC bares, whose post-receive runs `git reset --hard`
# on the shared working checkout — the code an in-flight, non-snapshot-pinned SLURM array
# reads LIVE. (analytic_signal_sst, 2026-07-14: a 1,848-task cohort rebuild was in flight
# and the repo had no guard; `--dry-run` said FANOUT_GATE=open.)
#
# Now:
#   * guard present  → run it. exit 0 = open, non-zero = blocked. (unchanged)
#   * guard ABSENT **and the repo has HPC remotes** → BLOCKED, with an explanation.
#     Opt out explicitly and visibly with FANOUT_GUARD=none (recorded in the output),
#     or bypass everything with --force-fanout.
#   * guard absent and NO HPC remotes → open. There is nothing to fan out to, hence no
#     hazard; repos without an hpc/ setup are unaffected by this change.
#
# FANOUT_GUARD_STATE records WHICH of these happened, so "open" can never again be
# ambiguous between "checked" and "unchecked".
FANOUT_GATE=open
FANOUT_GUARD_STATE=not_applicable
if [ "$FORCE_FANOUT" = "1" ]; then
    FANOUT_GUARD_STATE=forced
elif [ -x "$TOP/hpc/fanout_guard.sh" ]; then
    hpc_code_push_deprecation_warn fanout_guard.sh worktree-land.sh
    if _bounded 60 bash "$TOP/hpc/fanout_guard.sh" >&2; then
        FANOUT_GUARD_STATE=ran_clear
    else
        FANOUT_GATE=blocked
        FANOUT_GUARD_STATE=ran_blocked
    fi
elif [ -n "$HPC_REMOTES" ]; then
    if [ "${FANOUT_GUARD:-}" = "none" ]; then
        FANOUT_GUARD_STATE=missing_opted_out
        echo "WARNING: no hpc/fanout_guard.sh, and FANOUT_GUARD=none was set." >&2
        echo "WARNING: fanning out UNCHECKED to: $HPC_REMOTES" >&2
        echo "WARNING: if a SLURM job is reading the shared checkout, its code is about" >&2
        echo "WARNING: to be reset --hard out from under it." >&2
    else
        FANOUT_GATE=blocked
        FANOUT_GUARD_STATE=missing_blocked
        echo "REFUSING to fan out: this repo has HPC remotes ($HPC_REMOTES) but NO" >&2
        echo "  hpc/fanout_guard.sh, so nothing can confirm that a live SLURM job is not" >&2
        echo "  reading the shared working checkout that post-receive will 'git reset --hard'." >&2
        echo "" >&2
        echo "  A missing check is NOT a passed check. Choose one:" >&2
        echo "    - add hpc/fanout_guard.sh   (exit 0 = safe to fan out, non-zero = defer)" >&2
        echo "    - FANOUT_GUARD=none ...     (explicit, logged opt-out)" >&2
        echo "    - --force-fanout            (bypass everything; operator's call)" >&2
        echo "" >&2
        echo "  The GitHub merge is UNAFFECTED — only the HPC push is gated. Re-run" >&2
        echo "  'bash hpc/fanout_main.sh --now' once you have confirmed it is safe." >&2
    fi
fi

# --- nightly-health probe (ADVISORY ONLY — never blocks) --------------------
# WHY THIS EXISTS: `hpc-ci-nightly` is posted on a bare `main` commit, where GitHub
# surfaces it in no Checks panel, no notification and no digest. Measured 2026-08-21:
# nothing in the tree consumed that context — four grep hits, all definitions — so the
# nightly ran red for three consecutive days and reached nobody. Landing is the one
# routine moment an operator is already reading CI output, so the signal is delivered
# HERE.
#
# ⚠️ ADVISORY, deliberately. A red nightly is frequently a data-quarantine issue
# (a test pointed at a superseded store) with no bearing on the PR being landed, so
# refusing here would train the operator to reach for an override on every land — and
# an override reached for by habit protects nothing. It warns; it never gates.
#
# Risk direction is "stay silent rather than cry wolf": every failure mode below
# (no gh, no network, no status found, malformed reply) yields NIGHTLY_STATE=unknown
# and prints nothing.
NIGHTLY_STATE=unknown
NIGHTLY_SHA=
NIGHTLY_DESC=
if [ "${SKIP_NIGHTLY_PROBE:-0}" != "1" ] && command -v gh >/dev/null 2>&1; then
    # Resolve the nightly-bearing commit.
    #
    # ⚠️ The first cut walked back a fixed 10 commits from the tip and called that "a
    # generous bound". It is not: the nightly runs at most once a day, but `main` can
    # take a dozen commits in an afternoon, so on a busy day the bearing commit falls
    # off the end and the probe reports `unknown`. Measured 2026-08-21 — it went blind
    # at depth 12, on the very land that needed it, which is the failure mode where a
    # silent probe is worst: the repo is most active exactly when it stops reporting.
    #
    # So: ask the nightly trigger where it last ran. It records the SHA locally, which
    # costs no API call and has no depth limit. The walk survives only as a fallback for
    # a machine that has never run the trigger, and is now deep enough to cover a busy
    # day rather than a quiet one.
    _NIGHTLY_STATE_FILE="${HOME}/.analytic_signal_sst/last_nightly_sha"
    _nightly_status_of() {
        _bounded 5 gh api "repos/{owner}/{repo}/commits/$1/statuses" \
            --jq '[.[] | select(.context=="hpc-ci-nightly")][0]
                  | select(.state != null) | "\(.state)|\(.description)"' 2>/dev/null
    }
    _nightly_probe() {
        local _sha _row
        if [ -r "$_NIGHTLY_STATE_FILE" ]; then
            _sha=$(tr -d '[:space:]' < "$_NIGHTLY_STATE_FILE")
            if [ -n "$_sha" ]; then
                _row=$(_nightly_status_of "$_sha")
                if [ -n "$_row" ]; then
                    NIGHTLY_STATE=${_row%%|*}; NIGHTLY_DESC=${_row#*|}; NIGHTLY_SHA=${_sha:0:8}
                    return 0
                fi
            fi
        fi
        for _sha in $(git rev-list --max-count=40 "origin/${DEFAULT_BRANCH}" 2>/dev/null); do
            _row=$(_nightly_status_of "$_sha") || continue
            [ -n "$_row" ] || continue
            NIGHTLY_STATE=${_row%%|*}
            NIGHTLY_DESC=${_row#*|}
            NIGHTLY_SHA=${_sha:0:8}
            return 0
        done
        return 1
    }
    _nightly_probe || true
fi
if [ "$NIGHTLY_STATE" = "failure" ] || [ "$NIGHTLY_STATE" = "error" ]; then
    echo "" >&2
    echo "⚠️  NIGHTLY IS RED on ${DEFAULT_BRANCH} (${NIGHTLY_SHA}): ${NIGHTLY_DESC}" >&2
    echo "    This does NOT block the landing and is usually unrelated to your PR." >&2
    echo "    Details:  bash hpc/ci_review.sh nightly" >&2
    echo "    Silence:  SKIP_NIGHTLY_PROBE=1" >&2
    echo "" >&2
fi

# --- dry-run: emit plan and stop (mutates nothing, always shows the plan) ----
if [ "$DRY_RUN" = "1" ]; then
    cat <<EOF
PLAN=land_from_secondary
DRY_RUN=1
TOP=$TOP
PRIMARY=$PRIMARY
BRANCH=$BRANCH
DEFAULT_BRANCH=$DEFAULT_BRANCH
HEAD_SHA=$HEAD_SHA
PR=$PR_NUMBER
PR_URL=$PR_URL
PR_ALREADY_MERGED=$PR_ALREADY_MERGED
HPC_CI_STATE=$CI_STATE
NIGHTLY_STATE=$NIGHTLY_STATE
NIGHTLY_SHA=$NIGHTLY_SHA
DIRTY_COUNT=$DIRTY_COUNT
DOCS_ONLY=$DOCS_ONLY
BASE_DOCS_ONLY=$BASE_DOCS_ONLY
MERGE_MODE=$MERGE_MODE
SECRET_SCAN=$SECRET_SCAN
NEXT_BRANCH=$NEXT_BRANCH
NEXT_BRANCH_EXISTS=$NEXT_EXISTS
NO_SWITCH=$NO_SWITCH
HPC_REMOTES=${HPC_REMOTES:-none}
FANOUT_GATE=$FANOUT_GATE
FANOUT_GUARD_STATE=$FANOUT_GUARD_STATE
WOULD_BLOCK=$( { [ "$DIRTY_COUNT" -gt 0 ] && echo -n "dirty "; }; \
              [ "$NO_COMMITS" = 1 ] && echo -n "no_commits "; \
              { [ "$SECRET_SCAN" = dirty ] && echo -n "secret_detected "; }; \
              { [ "$PR_ALREADY_MERGED" = 0 ] && [ "$MERGE_MODE" != admin_docs ] && [ "$CI_STATE" != success ] && echo -n "ci_not_green "; }; \
              { [ "$NO_SWITCH" = 0 ] && [ "$NEXT_EXISTS" = 1 ] && echo -n "next_branch_exists "; } )
PLAN_STEPS_BEGIN
$( [ "$PR_ALREADY_MERGED" = 1 ] && echo "0. PR already MERGED — skip ready+merge, resume at fanout+cleanup+switch" )
$( [ "$MERGE_MODE" = admin_docs ] && echo "   [docs-only: net delta is documentation + secret scan $SECRET_SCAN → admin-merge, hpc-ci/up-to-date gates bypassed]" )
$( [ "$LOOKUP_CONFLICT" = 1 ] && echo "   [docs-only, but a GENERATED LOOKUP TABLE conflicts with the base (KI-32) → admin_docs REFUSED, falling through to the standard hpc-ci + up-to-date path]" )
$( [ "$MERGE_MODE" = admin_stale_base ] && echo "   [stale-docs-base: hpc-ci GREEN on head and the base moved by documentation ONLY → admin-merge, up-to-date gate bypassed (hpc-ci gate NOT bypassed)]" )
1. [ draft ] gh pr ready $PR_NUMBER
2. gh pr merge $PR_NUMBER --squash$( [ "$MERGE_MODE" = admin_docs ] || [ "$MERGE_MODE" = admin_stale_base ] && echo " --admin" )    (one retry on transient)
3. git -C $TOP fetch origin $DEFAULT_BRANCH
4a. $( [ -x "$TOP/hpc/post_merge_regen.sh" ] && echo "bash $TOP/hpc/post_merge_regen.sh    (regenerate lookup tables on $DEFAULT_BRANCH; non-fatal warn)" || echo "no hpc/post_merge_regen.sh — skip lookup-table regeneration" )
4b. $( [ "$FANOUT_GATE" = blocked ] && echo "SKIP fanout (hpc/fanout_guard.sh reported unsafe; rerun with --force-fanout)" || echo "bash $TOP/hpc/fanout_main.sh --now    (non-fatal warn; runs AFTER 4a so the regen commit is mirrored)" )
5. $( [ "$KEEP_REMOTE_BRANCH" = 1 ] && echo "keep merged branch tips" || echo "for r in origin${HPC_REMOTES:+ $HPC_REMOTES}: git push \$r :$BRANCH   (best-effort merged-tip delete)" )
6. $( [ "$NO_SWITCH" = 1 ] && echo "leave HEAD on orphaned $BRANCH (--no-switch)" || echo "git -C $TOP switch -c $NEXT_BRANCH origin/$DEFAULT_BRANCH && git -C $TOP branch -D $BRANCH" )
PLAN_STEPS_END
EOF
    exit 0
fi

# --- real-mode enforcement of the runtime gates -------------------------
if [ "${DIRTY_COUNT:-0}" -gt 0 ] 2>/dev/null; then
    cat <<EOF
REFUSE=dirty
BRANCH=$BRANCH
DIRTY_COUNT=$DIRTY_COUNT
DETAIL=uncommitted changes in the worktree; commit (/worktree-commit) or stash before landing
EOF
    exit 14
fi

if [ "$NO_COMMITS" = "1" ]; then
    cat <<EOF
REFUSE=no_commits
BRANCH=$BRANCH
BASE_REF=$BASE_REF
DETAIL=no commits on $BRANCH beyond $BASE_REF; nothing to land
EOF
    exit 13
fi

if [ "$SECRET_SCAN" = "dirty" ]; then
    cat <<EOF
REFUSE=secret_detected
BRANCH=$BRANCH
PR=$PR_NUMBER
HEAD_SHA=$HEAD_SHA
DETAIL=the docs-only self-contained secret scan reported a finding on $BASE_REF..$HEAD_SHORT; inspect the gitleaks output above, remove the credential, and re-push (pre-commit should also have caught it). Nothing was merged.
EOF
    exit 23
fi

if [ "$PR_ALREADY_MERGED" = "0" ] && [ "$MERGE_MODE" != "admin_docs" ] && [ "$CI_STATE" != "success" ]; then
    cat <<EOF
REFUSE=ci_not_green
BRANCH=$BRANCH
PR=$PR_NUMBER
HEAD_SHA=$HEAD_SHA
HPC_CI_STATE=$CI_STATE
DOCS_ONLY=$DOCS_ONLY
BASE_DOCS_ONLY=$BASE_DOCS_ONLY
SECRET_SCAN=$SECRET_SCAN
DETAIL=hpc-ci is not 'success' on $HEAD_SHORT (state=$CI_STATE); wait for green or fire /worktree-pr.$( [ "$DOCS_ONLY" = 1 ] && [ "$SECRET_SCAN" = unavailable ] && echo " (Net delta IS docs-only but no secret scanner was available, so the admin-docs fast-path was declined — install gitleaks to enable it.)" )
EOF
    exit 18
fi

if [ "$NO_SWITCH" = "0" ] && [ "$NEXT_EXISTS" = "1" ]; then
    cat <<EOF
REFUSE=next_branch_exists
BRANCH=$BRANCH
NEXT_BRANCH=$NEXT_BRANCH
DETAIL=next branch '$NEXT_BRANCH' already exists; pass a different name (worktree-land <name>) or --no-switch
EOF
    exit 19
fi

# --- step 1+2: merge (unless already merged) ----------------------------
# IMPORTANT: no `--delete-branch`. From a secondary worktree the current branch
# IS the one being merged, so gh's post-merge local-branch deletion would try to
# check out the default branch — which is checked out in the PRIMARY worktree —
# and fail with "'<default>' is already used by worktree", exiting non-zero even
# though the server-side squash-merge SUCCEEDED. We therefore (a) omit
# --delete-branch, (b) treat the PR's post-call STATE (not gh's exit code) as
# authoritative, and (c) delete the origin/HPC branch tips ourselves in step 5.
_pr_state() {
    _bounded 30 gh pr view "$PR_NUMBER" --json state --jq '.state' 2>/dev/null || echo ""
}
# For the docs-only fast-path, --admin bypasses the required hpc-ci check and the
# branch-up-to-date rule (the secret gate already ran above). The self-contained
# secret scan is the load-bearing precondition; MERGE_MODE=admin_docs is set only
# when that scan returned clean.
_ADMIN_ARG=""
[ "$MERGE_MODE" = "admin_docs" ] && _ADMIN_ARG="--admin"
# admin_stale_base also needs --admin (branch protection's strict rule blocks the
# merge outright), but it was reached only WITH hpc-ci green — see its classifier.
[ "$MERGE_MODE" = "admin_stale_base" ] && _ADMIN_ARG="--admin"
MERGE_RESULT=skipped_already_merged
LAND_READY_POSTED=0
if [ "$PR_ALREADY_MERGED" = "0" ]; then
    [ "$PR_IS_DRAFT" = "1" ] && _bounded 30 gh pr ready "$PR_NUMBER" >&2

    # --- `land-ready`: the status ONLY this script posts ------------------------
    # Tier 1 of the L-1 enforcement plan. `land-ready` is a REQUIRED context on the
    # default branch, and nothing else ever posts it — so a merge attempted from the
    # GitHub web UI, from a plain `gh pr merge`, or from a sibling session finds it
    # "Expected — waiting for status" and is refused. Posting it here, immediately
    # before merging, is what makes "land via worktree-land.sh" a gate rather than a
    # convention.
    #
    # Written because the convention was broken: PRs #750 and #757 were landed on
    # 2026-08-14 with a plain `gh pr merge --squash` — NO `--admin`. A required
    # context that only this script posts would have refused both, without touching
    # enforce_admins. The realistic failure mode is forgetting, not overriding.
    #
    # ⚠️ Deliberately NOT a defence against `--admin`, which remains a deliberate,
    # visible override. Closing that needs enforce_admins=true, which costs the two
    # --admin fast paths above (a separate decision).
    #
    # Posted with `gh api` rather than the project's post_pr_status.py: this script is
    # cross-project and must not require a particular helper to exist.
    if _bounded 30 gh api -X POST "repos/$SLUG/statuses/$HEAD_SHA" \
            -f state=success \
            -f context=land-ready \
            -f description="landed via worktree-land.sh; if Expected, you are merging by hand" \
            >/dev/null 2>&1; then
        LAND_READY_POSTED=1
        echo "INFO: posted land-ready=success on $HEAD_SHA" >&2
    else
        echo "WARNING: could not post land-ready on $HEAD_SHA — if it is a required" >&2
        echo "         context the merge below will be refused. Check gh auth." >&2
    fi

    echo "INFO: gh pr merge $PR_NUMBER --squash $_ADMIN_ARG" >&2
    _bounded 120 gh pr merge "$PR_NUMBER" --squash $_ADMIN_ARG >&2 || true
    _ST=$(_pr_state)
    if [ "$_ST" != "MERGED" ]; then
        echo "INFO: merge not yet confirmed (state=${_ST:-unknown}); refetch + retry once" >&2
        _bounded 30 git -C "$TOP" fetch origin "$DEFAULT_BRANCH" >&2 || true
        _bounded 120 gh pr merge "$PR_NUMBER" --squash $_ADMIN_ARG >&2 || true
        _ST=$(_pr_state)
    fi
    if [ "$_ST" = "MERGED" ]; then
        MERGE_RESULT=merged
    else
        cat <<EOF
HANDOFF=merge_failed
PR=$PR_NUMBER
BRANCH=$BRANCH
PR_URL=$PR_URL
PR_STATE=${_ST:-unknown}
MERGE_MODE=$MERGE_MODE
DETAIL=PR is not MERGED after two attempts (required check red, a new commit landed on $DEFAULT_BRANCH, or approval was denied)$( [ "$MERGE_MODE" = admin_docs ] && echo " — note: admin-merge was attempted; if it was blocked, an admin-approval classifier may have vetoed the agent-run merge, so merge by hand." )
RECIPE:
  gh pr merge $PR_NUMBER --squash $_ADMIN_ARG
EOF
        exit 20
    fi
fi

# --- step 3: fetch the new main -----------------------------------------
_bounded 30 git -C "$TOP" fetch origin "$DEFAULT_BRANCH" >&2 || true

# --- step 4a: OPTIONAL project hook — regenerate generated lookup tables on main -
# ORDER IS LOAD-BEARING: this runs BEFORE the fanout below. The hook pushes its
# `chore(lookup): regenerate …` commit straight to $DEFAULT_BRANCH, so a fanout that
# ran first would mirror the tree WITHOUT it and leave every HPC checkout one commit
# stale — on precisely the generated tables CLAUDE.md tells sessions to grep.
# (Observed 2026-08-17 landing #787: main carried the regenerated specs/README.md
# while both clusters still served the pre-regeneration text. The lag cleared only
# on the NEXT landing's fanout, so the stale window is one landing wide.)
# hpc/fanout_main.sh re-fetches origin/$DEFAULT_BRANCH itself, so it picks the new
# commit up without any extra fetch here.
# A project whose lookup tables are generated from the whole tree may keep them OFF
# PR branches (they otherwise make every spec/doc PR contend on the same files) and
# regenerate them here, once, from the merged tree. Same delegation pattern as
# hpc/fanout_guard.sh and hpc/docs_secret_scan.sh: the toolkit calls, the project
# decides. Absent hook => nothing happens, which is the pre-existing behaviour.
#
# NON-FATAL by design: a landing that already merged must not be reported as failed
# because bookkeeping lagged. But the result IS surfaced, because a silently skipped
# regeneration is precisely how the tables rot.
REGEN_RESULT=skipped_no_hook
if [ -x "$TOP/hpc/post_merge_regen.sh" ]; then
    echo "INFO: bash hpc/post_merge_regen.sh" >&2
    if _bounded 300 env DEFAULT_BRANCH="$DEFAULT_BRANCH" \
            bash "$TOP/hpc/post_merge_regen.sh" >&2; then
        REGEN_RESULT=success
    else
        REGEN_RESULT=warned
        echo "WARNING: lookup-table regeneration did not complete — $DEFAULT_BRANCH may" >&2
        echo "         now carry stale generated tables. Regenerate from a workstation." >&2
    fi
fi

# --- step 4b: fanout (worktree-aware; advances main without clobbering primary) --
# Runs AFTER step 4a so the regeneration commit is included in what is mirrored.
FANOUT_RESULT=skipped_no_script
FANOUT_PUSH_RESULT=skipped_no_script
FANOUT_CHECKOUT_RESULT=not_checked
CHECKOUT_STALE=
RIS_CHECKOUT_SHA=
CHPC_CHECKOUT_SHA=
if [ "$FANOUT_GATE" = "blocked" ]; then
    if [ "$FANOUT_GUARD_STATE" = "missing_blocked" ]; then
        FANOUT_RESULT=deferred_no_guard
    else
        FANOUT_RESULT=deferred_arrays_live
    fi
    # Do NOT leave FANOUT_PUSH_RESULT at its initial `skipped_no_script`: nothing was
    # skipped for want of a script here, and reporting a cause that is not the real one
    # sends the reader hunting for a missing file. Observed 2026-08-17 on #794 and #791,
    # both of which reported `skipped_no_script` while hpc/fanout_main.sh was present
    # and executable; the true cause was this deferral.
    FANOUT_PUSH_RESULT="$FANOUT_RESULT"
    FANOUT_CHECKOUT_RESULT=not_checked
    # A deferred fanout exits 0, which reads as "landed and fanned out". It is not:
    # `main` advanced but the HPC checkouts did NOT, and per SPEC §5.2 the next job
    # submitted there RUNS STALE CODE. Leave a visible obligation rather than a status
    # field nobody re-reads. (2026-08-17: two consecutive landings deferred, and both
    # clusters sat three commits stale behind two zero exits until fanout was run by
    # hand.)
    cat <<EOF
NEXT_ACTION: bash hpc/fanout_main.sh --now   # run from the PRIMARY once live jobs drain
WARNING: main landed, but the HPC checkouts are STALE until NEXT_ACTION runs.
         Verify by CONTENT afterwards (grep the checkout for a file this PR adds),
         never by this script's status fields.
EOF
elif [ -x "$TOP/hpc/fanout_main.sh" ]; then
    echo "INFO: bash hpc/fanout_main.sh --now" >&2
    # R-A/R-B/R-C/R-D. `FANOUT_RESULT` alone conflated two outcomes with OPPOSITE
    # consequences, and the dangerous one was invisible in the log text:
    #
    #   (a) a branch-tip delete failed with "remote ref does not exist" — the ref was
    #       already gone. Cleanup noise. Harmless.
    #   (b) an HPC CHECKOUT did not advance — the shared working tree is still on an
    #       old commit, so THE NEXT JOB SUBMITTED THERE RUNS STALE CODE.
    #
    # Both surfaced as FANOUT_RESULT=warned. Observed twice on 2026-08-16; each time
    # the stale checkout was found only by grepping the checkout for an expected file,
    # never from this script's output. Once, a classifier was nearly run against stale
    # code — it would have reproduced an earlier null with no way to tell why.
    _fan_log="$(mktemp)"
    hpc_code_push_deprecation_warn fanout_main.sh worktree-land.sh
    if _bounded 180 bash "$TOP/hpc/fanout_main.sh" --now 2>&1 | tee "$_fan_log" >&2; then
        FANOUT_PUSH_RESULT=success
    else
        FANOUT_PUSH_RESULT=warned
    fi
    # R-C: a delete of an already-absent ref is SUCCESS, not a failure. Strip those
    # before judging, so cleanup noise cannot colour the result.
    # NB: `grep -c` PRINTS "0" and ALSO exits 1 when there are no matches, so the
    # obvious `|| echo 0` appends a SECOND zero and the variable becomes "0\n0" --
    # which then hits the numeric test below as `[: 0\n0: integer expected` on every
    # clean landing (i.e. exactly when there is nothing wrong). `|| true` keeps grep's
    # own "0" and only swallows the exit status; the `${x:-0}` guards below still cover
    # the rc=2 / missing-file case, where grep prints nothing at all.
    _real_err=$(grep -c '^error:' "$_fan_log" 2>/dev/null || true)
    _benign=$(grep -c 'remote ref does not exist' "$_fan_log" 2>/dev/null || true)
    if [ "${_real_err:-0}" -gt 0 ] && [ "${_real_err:-0}" -le "${_benign:-0}" ]; then
        FANOUT_PUSH_RESULT=success   # every error was a benign already-deleted ref
    fi
    # R-B: a stale checkout is its OWN state, never "warned". fanout_main.sh already
    # distinguishes it ("✓ '<r>' checkout verified" vs "✗ '<r>' checkout ... not <sha>").
    CHECKOUT_STALE=$(grep -oE "✗ '[a-z]+' checkout" "$_fan_log" 2>/dev/null \
                       | sed -E "s/.*'([a-z]+)'.*/\1/" | sort -u | tr '\n' ',' | sed 's/,$//')
    # R-D: surface each remote's checkout SHA so a reader need not ssh to compare.
    RIS_CHECKOUT_SHA=$(grep -oE "'ris' checkout[^,]*at [0-9a-f]{7,}" "$_fan_log" 2>/dev/null \
                        | grep -oE '[0-9a-f]{7,}$' | tail -1)
    CHPC_CHECKOUT_SHA=$(grep -oE "'chpc' checkout[^,]*at [0-9a-f]{7,}" "$_fan_log" 2>/dev/null \
                         | grep -oE '[0-9a-f]{7,}$' | tail -1)
    if [ -n "$CHECKOUT_STALE" ]; then
        FANOUT_CHECKOUT_RESULT=stale
        echo "" >&2
        echo "✗ CHECKOUT DID NOT ADVANCE: ${CHECKOUT_STALE}" >&2
        echo "  The bare repo moved but the shared working tree did NOT. Any job you" >&2
        echo "  submit there now RUNS STALE CODE, and its output will look plausible." >&2
        echo "  Re-run 'bash hpc/fanout_main.sh --now' once live jobs drain, then VERIFY" >&2
        echo "  the checkout itself — not this script's exit status." >&2
    else
        FANOUT_CHECKOUT_RESULT=verified
    fi
    rm -f "$_fan_log"
    # Back-compat: keep FANOUT_RESULT, but let a stale checkout dominate it so an
    # existing reader of the old key is not told "warned" for the serious case.
    if [ "$FANOUT_CHECKOUT_RESULT" = "stale" ]; then
        FANOUT_RESULT=checkout_stale
    else
        FANOUT_RESULT="$FANOUT_PUSH_RESULT"
    fi
fi

# --- step 4c: pin the merged tip as refs/archive/pr/<N> BEFORE any deletion ------
# Step 5 and step 6 delete the branch tip everywhere, which orphans the pre-squash
# commits that docs / result JSON may cite (lost at the next `git gc`). Pin first.
# Non-fatal. The pinned SHA is the head GitHub actually merged (headRefOid), not
# merely our local HEAD: no --match-head-commit is passed to `gh pr merge`, so a push
# to the PR from elsewhere between our read and the merge would otherwise be missed.
# shellcheck source=lib_archive_pin.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib_archive_pin.sh"
_MERGED_HEAD=$(_bounded 30 gh pr view "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null || echo "")
# shellcheck disable=SC2086  # HPC_REMOTES is a space-separated list by construction
ARCHIVE_PIN=$(archive_pin_tip "$TOP" "$PR_NUMBER" "${_MERGED_HEAD:-$HEAD_SHA}" $HPC_REMOTES 2>/dev/null) \
    || ARCHIVE_PIN="failed"
[ -n "$ARCHIVE_PIN" ] || ARCHIVE_PIN="failed"
echo "INFO: ARCHIVE_PIN=$ARCHIVE_PIN" >&2

# --- step 5: delete the now-merged branch tip on origin + the HPC bare repos ----
# Since we dropped gh's --delete-branch, we delete the merged branch tips
# ourselves: on origin (GitHub) so the PR's head branch doesn't linger, and on
# the chpc/ris bares so a reused name never trips ci_pr.sh's non-ff rejection.
#
# IMPORTANT: deleting a branch on an HPC bare fires its post-receive hook, which
# `reset`s the shared working checkout — the SAME mutation the fanout guard
# protects. So the HPC-bare deletion is gated behind FANOUT_GATE exactly like the
# fanout push. origin has no working checkout, so its deletion is always safe.
_delete_tip() {  # echoes deleted|absent|failed for remote $1
    local _r="$1" _out _rc
    _out=$(_bounded 45 git -C "$TOP" push "$_r" ":$BRANCH" 2>&1); _rc=$?
    printf '%s\n' "$_out" >&2
    if [ "$_rc" -eq 0 ]; then echo deleted
    elif printf '%s' "$_out" | grep -qiE "remote ref does not exist|couldn't find remote ref|does not exist"; then echo absent
    else echo failed; fi
}
BARE_CLEANUP=skipped
if [ "$KEEP_REMOTE_BRANCH" = "0" ]; then
    BARE_CLEANUP="origin:$(_delete_tip origin)"
    if [ "$FANOUT_GATE" = "blocked" ]; then
        for r in $HPC_REMOTES; do
            BARE_CLEANUP="$BARE_CLEANUP $r:deferred_arrays_live"
        done
    else
        for r in $HPC_REMOTES; do
            BARE_CLEANUP="$BARE_CLEANUP $r:$(_delete_tip "$r")"
        done
    fi
fi

# --- step 6: switch this worktree to a fresh branch off the new main ----
SWITCH_RESULT=skipped_no_switch
if [ "$NO_SWITCH" = "0" ]; then
    if _bounded 30 git -C "$TOP" switch -c "$NEXT_BRANCH" "origin/$DEFAULT_BRANCH" >&2; then
        # Orphaned merged branch is now unreferenced here; force-delete it
        # (its content is preserved in the squashed commit on $DEFAULT_BRANCH).
        _bounded 15 git -C "$TOP" branch -D "$BRANCH" >&2 || true
        SWITCH_RESULT=switched
    else
        cat <<EOF
HANDOFF=switch_failed
PR=$PR_NUMBER
BRANCH=$BRANCH
NEXT_BRANCH=$NEXT_BRANCH
MERGE_RESULT=$MERGE_RESULT
FANOUT_RESULT=$FANOUT_RESULT
FANOUT_PUSH_RESULT=$FANOUT_PUSH_RESULT
FANOUT_CHECKOUT_RESULT=$FANOUT_CHECKOUT_RESULT
CHECKOUT_STALE=$CHECKOUT_STALE
RIS_CHECKOUT_SHA=$RIS_CHECKOUT_SHA
CHPC_CHECKOUT_SHA=$CHPC_CHECKOUT_SHA
REGEN_RESULT=$REGEN_RESULT
LAND_READY_POSTED=$LAND_READY_POSTED
FANOUT_GUARD_STATE=$FANOUT_GUARD_STATE
ARCHIVE_PIN=${ARCHIVE_PIN:-skipped}
DETAIL=PR merged + fanned out, but 'git switch -c $NEXT_BRANCH origin/$DEFAULT_BRANCH' failed
RECIPE:
  cd $TOP
  git fetch origin $DEFAULT_BRANCH
  git switch -c $NEXT_BRANCH origin/$DEFAULT_BRANCH
  git branch -D $BRANCH
EOF
        exit 22
    fi
fi

# --- success report -----------------------------------------------------
cat <<EOF
RESULT=success
PR=$PR_NUMBER
PR_URL=$PR_URL
BRANCH=$BRANCH
DEFAULT_BRANCH=$DEFAULT_BRANCH
TOP=$TOP
PRIMARY=$PRIMARY
MERGE_RESULT=$MERGE_RESULT
MERGE_MODE=$MERGE_MODE
DOCS_ONLY=$DOCS_ONLY
BASE_DOCS_ONLY=$BASE_DOCS_ONLY
SECRET_SCAN=$SECRET_SCAN
FANOUT_RESULT=$FANOUT_RESULT
FANOUT_PUSH_RESULT=$FANOUT_PUSH_RESULT
FANOUT_CHECKOUT_RESULT=$FANOUT_CHECKOUT_RESULT
CHECKOUT_STALE=$CHECKOUT_STALE
RIS_CHECKOUT_SHA=$RIS_CHECKOUT_SHA
CHPC_CHECKOUT_SHA=$CHPC_CHECKOUT_SHA
REGEN_RESULT=$REGEN_RESULT
LAND_READY_POSTED=$LAND_READY_POSTED
NIGHTLY_STATE=$NIGHTLY_STATE
NIGHTLY_SHA=$NIGHTLY_SHA
BARE_CLEANUP=${BARE_CLEANUP:-skipped}
ARCHIVE_PIN=${ARCHIVE_PIN:-skipped}
NEXT_BRANCH=$NEXT_BRANCH
SWITCH_RESULT=$SWITCH_RESULT
EOF
exit 0
