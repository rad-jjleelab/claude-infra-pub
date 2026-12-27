#!/usr/bin/env bash
# worktree-pr.sh — open (or update) a draft PR and fire hpc-ci for the CURRENT
# branch of a Pattern A′ repo, DETERMINISTICALLY.
#
# Why this exists: the pre-push hook auto-fires hpc/ci_pr.sh on push, but its
# SHA-dedup SILENTLY SKIPS the fire when a worktree branch is pushed from the
# primary clone (memory: ci_autofire_skipped_pushing_worktree_branch_from_primary)
# → an orphan-pending PR. This wrapper does not depend on that auto-fire: it
# pushes with SKIP_HPC_CI=1 (suppressing the hook's fire) and then fires
# hpc/ci_pr.sh itself exactly once, idempotently (skips when a live hpc-ci
# status already exists for the head SHA).
#
# Run from the SECONDARY worktree — its checked-out branch is the PR head — or
# from the PRIMARY clone with --worktree <basename|branch>, which resolves that
# seat via `git worktree list --porcelain`, refuses if another live Claude
# session holds it (worktree-session-lock.sh check, the same probe
# worktree-pop.sh / worktree-commit-scan.sh use), then cd's into it and behaves
# exactly as if run there (operator ruling 2026-11-04: extend this script rather
# than add a parallel primary-side skill).
# Idempotent: re-running detects an existing PR + live hpc-ci status and does
# not double-create or double-submit.
#
# Exit codes (a "could not run / could not verify" outcome never shares a code
# with "ran and failed" — SPEC_absent_vs_passing):
#   0   RESULT=success | dry-run plan
#   1   not inside a git repository
#   2   usage / arg error (incl. detached HEAD, unknown flag)
#   10  REFUSE=seat_lock_unverified  (--worktree: the session-lock check could not run)
#   11  REFUSE=not_pattern_a
#   12  REFUSE=on_default_branch   (refuse to PR the trunk; from a primary, use --worktree)
#   13  REFUSE=no_commits          (branch has nothing beyond base)
#   14  REFUSE=seat_session_locked (--worktree: another live Claude session holds the seat)
#   15  REFUSE=gh_unavailable
#   16  REFUSE=bad_branch_prefix
#   17  REFUSE=not_primary         (--worktree run from a secondary)
#   18  REFUSE=worktree_no_match   (--worktree names no seat)
#   19  REFUSE=worktree_ambiguous  (--worktree names more than one seat)
#   20  HANDOFF=push_failed
#   21  HANDOFF=ci_fire_failed | pr_create_failed  (ran, and failed: no job id,
#       or ci_pr.sh refused AFTER printing one — CI_RESULT=refused_after_submit,
#       e.g. idif2026 rc 8 attribution; its withheld pending is NOT posted here)
#   22  HANDOFF=ci_fire_could_not_run  (hpc/ci_pr.sh absent, its origin binding
#       could not be verified (rc 5/6), or the bound expired before a job id was
#       printed — whether anything was submitted is UNKNOWN)
#   23  HANDOFF=ci_pending_unposted | docs_only_status_unposted  (the gate ran /
#       the job was submitted, but the hpc-ci status could not be posted)

set -uo pipefail

# Mac-to-cluster code-push deprecation (operator ruling 2026-12-18; removal 2027-01-08):
# warn on stderr before running a deprecated hpc/ script. Wording: hpc-toolkit/bin/lib_deprecation.sh.
# shellcheck source=../hpc-toolkit/bin/lib_deprecation.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../hpc-toolkit/bin/lib_deprecation.sh" 2>/dev/null \
  || hpc_code_push_deprecation_warn() { echo "⚠️  DEPRECATED: hpc/$1 pushes code from the Mac to a cluster; ${2:-it} is about to run it (lib_deprecation.sh not found)." >&2; }

DRY_RUN=0
READY=0
GPU=0
FORCE_CI=0
SHOW_HELP=0
# Empty = let hpc/ci_pr.sh decide (its own SINGLE_CLUSTER default / load balancing).
# Set via --cluster=chpc|ris to pin the CI cluster explicitly rather than relying on
# ambient project.conf state or the CHPC degraded-mode breaker.
CLUSTER=""
# --worktree <basename|branch>: run against that seat from the primary clone.
SEAT_ARG=""
SEAT_ARG_GIVEN=0
# Bound on hpc/ci_pr.sh. It ssh-pushes to the cluster under a per-target lock
# whose wait is unbounded, and only then sbatch-es: RIS lock waits of several
# minutes were observed (idif2026 PRs #163/#165/#166/#167, 2026-11-03/04, all
# killed at the old 300 s bound after sbatch had already returned a job id).
CI_TIMEOUT="${WORKTREE_PR_CI_TIMEOUT:-900}"

usage() {
    cat <<'EOF'
worktree-pr.sh — open a draft PR + fire hpc-ci for the current branch (Pattern A′).

Usage (run from the secondary worktree, or from the primary with --worktree):
  worktree-pr.sh                 # push (SKIP_HPC_CI) + draft PR + fire hpc-ci
  worktree-pr.sh --worktree <basename|branch>
                                 # from the PRIMARY: act on that seat as if run inside it
  worktree-pr.sh --ready         # open a non-draft PR (or mark an existing one ready)
  worktree-pr.sh --gpu           # also request the RIS general-gpu shard
  worktree-pr.sh --cluster=ris   # force the CI cluster (chpc|ris); no load-balancing
  worktree-pr.sh --force-ci      # fire full hpc-ci even where the docs-only fast path applies
  worktree-pr.sh --dry-run       # print the plan; mutate nothing
  worktree-pr.sh --help          # this text

Deterministic-fire contract: the push uses SKIP_HPC_CI=1 to suppress the
pre-push auto-fire, then hpc/ci_pr.sh is fired exactly once (skipped when a
live hpc-ci status already exists for the head SHA). Emits KEY=VALUE lines
with RESULT=success on the happy path, REFUSE=<reason>/HANDOFF=<reason> else.

Docs-only diffs FIRE hpc-ci by default (many test suites read specs/ and docs/).
A project opts in to the fast path by shipping an executable hpc/docs_only.sh
(the same signal hooks/pre-push uses); then a docs-only net delta POSTS
hpc-ci=success with a 'docs-only fast-path' description instead of firing SLURM
(CI_RESULT=docs_only_success_posted). The required check is never left absent.
--force-ci fires the full suite regardless.

Env: WORKTREE_PR_CI_TIMEOUT=<seconds> bounds hpc/ci_pr.sh (default 900). A
CPU JOB_ID printed before the bound expires counts as submitted, and the
pending hpc-ci status is then ensured (ci_pr.sh's own post, else posted here).
Only rc 0 or a bound expiry (124/137) counts: any other ci_pr.sh rc after a
JOB_ID line is ci_pr.sh's own refusal (exit 21, no pending posted).
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --help|-h)   SHOW_HELP=1; shift ;;
        --dry-run)   DRY_RUN=1;   shift ;;
        --ready)     READY=1;     shift ;;
        --gpu)       GPU=1;       shift ;;
        --force-ci)  FORCE_CI=1;  shift ;;
        --worktree=*) SEAT_ARG="${1#*=}"; SEAT_ARG_GIVEN=1; shift ;;
        --worktree)  shift; SEAT_ARG="${1:-}"; SEAT_ARG_GIVEN=1; shift || true ;;
        --cluster=*) CLUSTER="${1#*=}"; shift ;;
        --cluster)   shift; CLUSTER="${1:?--cluster requires chpc|ris}"; shift ;;
        --) shift; break ;;
        --*) echo "ERROR: unknown flag: $1" >&2; usage >&2; exit 2 ;;
        *)  echo "ERROR: unexpected positional arg: $1 (worktree-pr operates on the current branch; from a primary use --worktree <seat>)" >&2; exit 2 ;;
    esac
done

if [ "$SHOW_HELP" = "1" ]; then usage; exit 0; fi
case "$CI_TIMEOUT" in ''|*[!0-9]*)
    echo "ERROR: WORKTREE_PR_CI_TIMEOUT must be a whole number of seconds, got '$CI_TIMEOUT'" >&2
    exit 2 ;;
esac

# --- --worktree: resolve the seat from the primary, then act inside it -----
SEAT_PATH=""
SEAT_LOCK=""
if [ "$SEAT_ARG_GIVEN" = 1 ]; then
    if [ -z "$SEAT_ARG" ]; then
        echo "ERROR: --worktree requires a seat basename or branch" >&2
        exit 2
    fi
    CALLER_TOP=$(git rev-parse --show-toplevel 2>/dev/null) || {
        echo "ERROR: not inside a git repository" >&2
        exit 1
    }
    # One entry per worktree; the first is the primary (git's guarantee). The
    # branch array is indexed per entry, so a detached or bare entry cannot skew it.
    WT_PATHS=(); WT_BRANCHES=()
    while IFS= read -r line; do
        case "$line" in
            "worktree "*)          WT_PATHS+=("${line#worktree }"); WT_BRANCHES+=("") ;;
            "branch refs/heads/"*) WT_BRANCHES[$((${#WT_PATHS[@]} - 1))]="${line#branch refs/heads/}" ;;
        esac
    done < <(git -C "$CALLER_TOP" worktree list --porcelain 2>/dev/null)
    _realdir() { (cd "$1" 2>/dev/null && pwd -P); }
    if [ "${#WT_PATHS[@]}" -eq 0 ] \
       || [ "$(_realdir "$CALLER_TOP")" != "$(_realdir "${WT_PATHS[0]}")" ]; then
        cat <<EOF
REFUSE=not_primary
CURRENT=$CALLER_TOP
PRIMARY=${WT_PATHS[0]:-unknown}
DETAIL=--worktree acts on a seat from the PRIMARY clone; inside a seat, run worktree-pr.sh without it
EOF
        exit 17
    fi
    MATCHES=()
    for ((i = 1; i < ${#WT_PATHS[@]}; i++)); do
        if [ "$(basename "${WT_PATHS[$i]}")" = "$SEAT_ARG" ] || [ "${WT_BRANCHES[$i]}" = "$SEAT_ARG" ]; then
            MATCHES+=("$i")
        fi
    done
    _seat_table() {
        local j
        echo "TABLE_BEGIN"
        for ((j = 1; j < ${#WT_PATHS[@]}; j++)); do
            echo "$(basename "${WT_PATHS[$j]}")|${WT_BRANCHES[$j]:-(detached)}|${WT_PATHS[$j]}"
        done
        echo "TABLE_END"
    }
    if [ "${#MATCHES[@]}" -eq 0 ]; then
        echo "REFUSE=worktree_no_match"
        echo "REQUESTED=$SEAT_ARG"
        echo "DETAIL=no secondary worktree has basename or branch '$SEAT_ARG'"
        _seat_table
        exit 18
    fi
    if [ "${#MATCHES[@]}" -gt 1 ]; then
        echo "REFUSE=worktree_ambiguous"
        echo "REQUESTED=$SEAT_ARG"
        echo "DETAIL=${#MATCHES[@]} secondaries match '$SEAT_ARG'; name the seat by its branch or a unique basename"
        _seat_table
        exit 19
    fi
    SEAT_PATH="${WT_PATHS[${MATCHES[0]}]}"
    if [ ! -d "$SEAT_PATH" ]; then
        cat <<EOF
REFUSE=worktree_no_match
REQUESTED=$SEAT_ARG
SEAT_PATH=$SEAT_PATH
DETAIL=the seat is registered but missing on disk (git worktree prune?)
EOF
        exit 18
    fi
    # Session-lock guard — the same check worktree-pop.sh runs on its target:
    # `check` exits 3 only when a DIFFERENT live session holds the seat (a lock
    # this caller owns reads STATE=self and passes). Any other non-zero means the
    # check could not run, which is not "free" (absent is not passing).
    LOCK_SCRIPT="$(cd "$(dirname "$0")" && pwd)/worktree-session-lock.sh"
    if [ ! -x "$LOCK_SCRIPT" ]; then
        SEAT_LOCK=unchecked   # as worktree-commit-scan.sh: no lock helper installed
    else
        SEAT_GD=$(git -C "$SEAT_PATH" rev-parse --absolute-git-dir 2>/dev/null || true)
        LOCK_OUT=""; LOCK_RC=4
        if [ -n "$SEAT_GD" ]; then
            LOCK_OUT=$(bash "$LOCK_SCRIPT" check --gitdir "$SEAT_GD" --quiet 2>/dev/null); LOCK_RC=$?
        fi
        case "$LOCK_RC" in
            0)  SEAT_LOCK=$(printf '%s\n' "$LOCK_OUT" | sed -n 's/^STATE=//p' | head -1) ;;
            3)  echo "REFUSE=seat_session_locked"
                echo "SEAT_PATH=$SEAT_PATH"
                printf '%s\n' "$LOCK_OUT" | grep -E '^(OWNER|PID|SESSION_ID|HEARTBEAT_AT)=' | sed 's/^/LOCK_/'
                echo "DETAIL=another live Claude session owns this seat; run /worktree-pr inside it, or close that session first"
                exit 14 ;;
            *)  cat <<EOF
REFUSE=seat_lock_unverified
SEAT_PATH=$SEAT_PATH
LOCK_RC=$LOCK_RC
DETAIL=the seat's session lock could not be checked, so a live session cannot be ruled out
EOF
                exit 10 ;;
        esac
    fi
    # cd semantics: from here on every git/gh/ci call targets the seat.
    cd "$SEAT_PATH" || { echo "ERROR: cannot cd into $SEAT_PATH" >&2; exit 1; }
fi

# --- context ------------------------------------------------------------
TOP=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "ERROR: not inside a git repository" >&2
    exit 1
}

# Pattern A′ doctrine markers (mirrors worktree-merge-pr.sh).
if ! { [ -f "$TOP/.github/PULL_REQUEST_TEMPLATE.md" ] \
       && [ -f "$TOP/specs/infrastructure/SPEC_development_workflow.md" ]; }; then
    cat <<EOF
REFUSE=not_pattern_a
TOP=$TOP
DETAIL=missing .github/PULL_REQUEST_TEMPLATE.md and/or specs/infrastructure/SPEC_development_workflow.md
EOF
    exit 11
fi

BRANCH=$(git -C "$TOP" branch --show-current 2>/dev/null)
if [ -z "$BRANCH" ]; then
    echo "ERROR: detached HEAD — check out a feature/fix/experiment/chore branch first" >&2
    exit 2
fi

# Default branch resolution (mirrors worktree-status.sh / merge-pr).
DEFAULT_BRANCH=""
if DB=$(git -C "$TOP" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null); then
    DEFAULT_BRANCH="${DB##*/}"
elif git -C "$TOP" rev-parse --verify --quiet refs/heads/main >/dev/null 2>&1; then
    DEFAULT_BRANCH="main"
elif git -C "$TOP" rev-parse --verify --quiet refs/heads/master >/dev/null 2>&1; then
    DEFAULT_BRANCH="master"
fi

# Never PR the trunk.
if [ "$BRANCH" = "$DEFAULT_BRANCH" ]; then
    cat <<EOF
REFUSE=on_default_branch
BRANCH=$BRANCH
DEFAULT_BRANCH=$DEFAULT_BRANCH
DETAIL=the current branch is the trunk; from the primary clone, target a seat with --worktree <basename|branch> (or check out a feature/fix/experiment/chore branch)
HINT=worktree-pr.sh --worktree <basename|branch>   (skill form: /worktree-pr <seat>)
EOF
    exit 12
fi

# Branch-prefix taxonomy (SPEC_development_workflow.md §2).
if ! printf '%s' "$BRANCH" | grep -qE '^(feature|fix|experiment|chore)/'; then
    cat <<EOF
REFUSE=bad_branch_prefix
BRANCH=$BRANCH
DETAIL=branch must start with feature/, fix/, experiment/, or chore/ (SPEC_development_workflow.md §2)
EOF
    exit 16
fi

# Require at least one commit beyond the base (origin/<default> if fetched,
# else local <default>).
BASE_REF="$DEFAULT_BRANCH"
if git -C "$TOP" rev-parse --verify --quiet "refs/remotes/origin/$DEFAULT_BRANCH" >/dev/null 2>&1; then
    BASE_REF="origin/$DEFAULT_BRANCH"
fi
N_COMMITS=$(git -C "$TOP" rev-list --count "$BASE_REF..HEAD" 2>/dev/null || echo 0)
if [ "${N_COMMITS:-0}" -eq 0 ] 2>/dev/null; then
    cat <<EOF
REFUSE=no_commits
BRANCH=$BRANCH
BASE_REF=$BASE_REF
DETAIL=no commits on $BRANCH beyond $BASE_REF; nothing to open a PR for
EOF
    exit 13
fi

HEAD_SHA=$(git -C "$TOP" rev-parse HEAD)
HEAD_SHORT=${HEAD_SHA:0:8}
SUBJECT=$(git -C "$TOP" log -1 --pretty=%s)
SLUG=$(git -C "$TOP" remote get-url origin 2>/dev/null | sed -E 's#.*github\.com[:/]##; s#\.git$##')

# Docs-only verdict for the net delta BASE_REF...HEAD. Delegates to the project's
# hpc/docs_only.sh when present+executable (authoritative allowlist); otherwise a
# built-in allowlist kept in lock-step with worktree-merge-pr.sh / worktree-land.sh
# (DRY). Risk direction is "skip CI", so any git error or unexpected path → non-zero
# → "not docs-only" → full CI fires as before. exit 0 = docs-only.
_docs_only_vs_ref() {
    local ref="$1" sha="$2" files f
    if [ -x "$TOP/hpc/docs_only.sh" ]; then
        ( cd "$TOP" && bash "$TOP/hpc/docs_only.sh" "$ref" "$sha" ) >/dev/null 2>&1
        return $?
    fi
    files=$(git -C "$TOP" diff --name-only "${ref}...${sha}" 2>/dev/null) || return 1
    [ -n "$files" ] || return 1
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        case "$f" in
            *.md|*.rst|docs/*|specs/*|LICENSE*|AUTHORS*|CITATION*) : ;;
            *) return 1 ;;
        esac
    done <<EOF
$files
EOF
    return 0
}

# Classify once (reported as DOCS_ONLY). Whether a docs-only delta may skip the
# test suite is a PROJECT decision, read exactly as hooks/pre-push reads it: an
# executable hpc/docs_only.sh opts in. Without it, a docs-only diff fires hpc-ci
# like any other (idif2026 audit: ~100 tests read specs/). With it, the fast path
# POSTS hpc-ci=success; it never leaves the required check absent (idif2026 #163).
DOCS_ONLY=0
if _docs_only_vs_ref "$BASE_REF" "$HEAD_SHA"; then
    DOCS_ONLY=1
fi
DOCS_FAST_PATH=0
[ -x "$TOP/hpc/docs_only.sh" ] && DOCS_FAST_PATH=1
USE_DOCS_FAST_PATH=0
if [ "$DOCS_ONLY" = 1 ] && [ "$DOCS_FAST_PATH" = 1 ] && [ "$FORCE_CI" = 0 ]; then
    USE_DOCS_FAST_PATH=1
fi

# --- dry-run: emit plan and stop ----------------------------------------
if [ "$DRY_RUN" = "1" ]; then
    cat <<EOF
PLAN=open_pr_and_fire_ci
BRANCH=$BRANCH
DEFAULT_BRANCH=$DEFAULT_BRANCH
HEAD_SHA=$HEAD_SHA
N_COMMITS=$N_COMMITS
READY=$READY
GPU=$GPU
CLUSTER=${CLUSTER:-auto}
DOCS_ONLY=$DOCS_ONLY
DOCS_FAST_PATH=$DOCS_FAST_PATH
SEAT_PATH=$SEAT_PATH
SEAT_LOCK=$SEAT_LOCK
CI_TIMEOUT=$CI_TIMEOUT
DRY_RUN=1
PLAN_STEPS_BEGIN
1. SKIP_HPC_CI=1 git push -u origin $BRANCH   (skip if origin tip == $HEAD_SHORT)
2. gh pr view $BRANCH || gh pr create $([ "$READY" = 1 ] || echo --draft) --base $DEFAULT_BRANCH --head $BRANCH --body-file .github/PULL_REQUEST_TEMPLATE.md
2.5 probe PR body for the unfilled rationale placeholder → emit BODY_UNFILLED=1 (skill authors the rationale)
3. probe hpc-ci status on $HEAD_SHORT; if pending/success → reuse it (no fire, no post)
$( [ "$USE_DOCS_FAST_PATH" = 1 ] \
   && echo "4. else: docs-only net delta + project opt-in (hpc/docs_only.sh) → POST hpc-ci=success 'docs-only fast-path' (no SLURM)" \
   || echo "4. else bash hpc/ci_pr.sh $BRANCH $([ "$GPU" = 1 ] && echo --gpu) $([ -n "$CLUSTER" ] && echo "--cluster=$CLUSTER")   (single fire, bound ${CI_TIMEOUT}s; a printed CPU JOB_ID = submitted; pending ensured)" )
PLAN_STEPS_END
EOF
    exit 0
fi

# gh is required from here on.
if ! command -v gh >/dev/null 2>&1; then
    cat <<EOF
REFUSE=gh_unavailable
DETAIL=gh CLI is required to open a PR and post the hpc-ci status (brew install gh && gh auth login)
EOF
    exit 15
fi

# Bounded-time wrapper: a hung gh/ssh (network / auth refresh) must not freeze
# this command. Prefer timeout/gtimeout; run bare if neither exists.
_bounded() {
    local _secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then timeout "$_secs" "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$_secs" "$@"
    else "$@"; fi
}

# --- step 1: push (suppress the auto-fire; we fire deterministically) ----
REMOTE_SHA=$(_bounded 30 git -C "$TOP" ls-remote origin "refs/heads/$BRANCH" 2>/dev/null | awk '{print $1}')
if [ "$REMOTE_SHA" = "$HEAD_SHA" ]; then
    PUSH_RESULT=up_to_date
    echo "INFO: origin/$BRANCH already at $HEAD_SHORT; skipping push" >&2
else
    echo "INFO: SKIP_HPC_CI=1 git push -u origin $BRANCH" >&2
    if SKIP_HPC_CI=1 git -C "$TOP" push -u origin "$BRANCH" >&2; then
        PUSH_RESULT=pushed
    else
        cat <<EOF
HANDOFF=push_failed
BRANCH=$BRANCH
DETAIL=git push -u origin $BRANCH failed (pre-push gate red, or non-fast-forward)
RECIPE:
  cd $TOP
  git push -u origin $BRANCH      # inspect the pre-push output
EOF
        exit 20
    fi
fi

# --- step 2: ensure a PR exists (idempotent) ----------------------------
PR_JSON=$(_bounded 30 gh pr view "$BRANCH" --json number,url,state,isDraft 2>/dev/null || true)
if [ -n "$PR_JSON" ]; then
    PR_NUMBER=$(printf '%s' "$PR_JSON" | sed -nE 's/.*"number":([0-9]+).*/\1/p')
    PR_URL=$(printf '%s' "$PR_JSON" | sed -nE 's/.*"url":"([^"]+)".*/\1/p')
    PR_IS_DRAFT=$(printf '%s' "$PR_JSON" | grep -q '"isDraft":true' && echo 1 || echo 0)
    PR_RESULT=existed
    if [ "$READY" = "1" ] && [ "$PR_IS_DRAFT" = "1" ]; then
        _bounded 30 gh pr ready "$PR_NUMBER" >&2 && PR_RESULT=readied
    fi
else
    TITLE="$BRANCH: $SUBJECT"
    if [ "$READY" = "1" ]; then
        PR_URL=$(_bounded 60 gh pr create --base "$DEFAULT_BRANCH" --head "$BRANCH" \
                     --title "$TITLE" --body-file "$TOP/.github/PULL_REQUEST_TEMPLATE.md" 2>/dev/null)
    else
        PR_URL=$(_bounded 60 gh pr create --draft --base "$DEFAULT_BRANCH" --head "$BRANCH" \
                     --title "$TITLE" --body-file "$TOP/.github/PULL_REQUEST_TEMPLATE.md" 2>/dev/null)
    fi
    if [ -z "$PR_URL" ]; then
        cat <<EOF
HANDOFF=pr_create_failed
BRANCH=$BRANCH
DETAIL=gh pr create returned no URL (no GitHub remote, auth, or a race created it)
RECIPE:
  gh pr create $([ "$READY" = 1 ] || echo --draft) --base $DEFAULT_BRANCH --head $BRANCH --body-file .github/PULL_REQUEST_TEMPLATE.md
EOF
        exit 21
    fi
    PR_NUMBER=$(printf '%s' "$PR_URL" | sed -nE 's#.*/pull/([0-9]+).*#\1#p')
    PR_RESULT=created
fi

# --- step 2.5: advisory unfilled-template-body signal --------------------
# gh seeds new PRs with the raw PULL_REQUEST_TEMPLATE.md, whose "Scientific
# rationale" section is an empty HTML-comment placeholder. Detect whether that
# guidance comment survives in the current body; the skill acts on the flag by
# authoring the rationale + spec-refs from session context and `gh pr edit`-ing
# it in. Advisory only (the skill reads the body and makes the final call), so a
# slightly over-eager flag is safe — over-flag beats shipping an empty rationale.
BODY_UNFILLED=0
PR_BODY=$(_bounded 30 gh pr view "$PR_NUMBER" --json body --jq '.body' 2>/dev/null || true)
if printf '%s' "$PR_BODY" | grep -qF 'advances the science'; then
    BODY_UNFILLED=1
fi

# --- hpc-ci status helpers ------------------------------------------------
# The repository the hpc-ci status lives on: the same one hpc/ci_pr.sh posts to
# (GH_REPO from the env or hpc/project.conf, read in a subshell so nothing else
# leaks in), else the owner/repo slug parsed from origin.
_status_repo() {
    local r=""
    if [ -f "$TOP/hpc/project.conf" ]; then
        r=$( set +u; . "$TOP/hpc/project.conf" >/dev/null 2>&1; printf '%s' "${GH_REPO:-}" )
    fi
    [ -n "$r" ] || r="${GH_REPO:-$SLUG}"
    printf '%s' "$r"
}

# Current hpc-ci state on HEAD_SHA ('' when none, or when gh could not answer).
_hpc_ci_state() {
    _bounded 30 gh api "repos/$SLUG/commits/$HEAD_SHA/status" \
        --jq '[.statuses[]|select(.context=="hpc-ci")|.state]|last' 2>/dev/null || true
}

# _post_hpc_ci <state> <description> — post hpc-ci on HEAD_SHA through the
# project's hpc/post_pr_status.py (the toolkit's single posting path; DRY), or
# the Statuses API directly when a project lacks it. Returns its exit status;
# 0 is the only evidence that the status was posted.
_post_hpc_ci() {
    local state="$1" desc="$2" repo
    repo=$(_status_repo)
    if [ -z "$repo" ]; then
        echo "WARNING: no GitHub repository (GH_REPO / origin slug); hpc-ci NOT posted" >&2
        return 2
    fi
    if [ -f "$TOP/hpc/post_pr_status.py" ]; then
        _bounded 60 python3 "$TOP/hpc/post_pr_status.py" --sha "$HEAD_SHA" --repo "$repo" \
            --state "$state" --context hpc-ci --description "$desc" >&2
    else
        _bounded 60 gh api -X POST "repos/$repo/statuses/$HEAD_SHA" -f state="$state" \
            -f context=hpc-ci -f description="$desc" >/dev/null
    fi
}

# --- step 3: idempotent hpc-ci status probe -----------------------------
CI_JOB_ID=""
CI_RC=""
CI_PENDING=n/a
CI_LOG_FILE=""
CI_STATE=$(_hpc_ci_state)

GPU_ARG=""
[ "$GPU" = "1" ] && GPU_ARG="--gpu"
CLUSTER_ARG=""
[ -n "$CLUSTER" ] && CLUSTER_ARG="--cluster=$CLUSTER"
RECIPE_FIRE="cd $TOP && bash hpc/ci_pr.sh $BRANCH $GPU_ARG $CLUSTER_ARG"

case "$CI_STATE" in
    pending)  CI_RESULT=already_pending ;;
    success)  CI_RESULT=already_success ;;
    *)
    if [ "$USE_DOCS_FAST_PATH" = 1 ]; then
        # --- step 4a: docs-only fast path (project opt-in) ---
        # Post the required check rather than leave it absent. The push above
        # succeeded or found origin already at HEAD_SHA, so the sha is on origin.
        echo "INFO: docs-only net delta + hpc/docs_only.sh opt-in → posting hpc-ci=success (no SLURM)" >&2
        if _post_hpc_ci success "docs-only fast-path (worktree-pr): only doc paths vs ${BASE_REF}; tests not run"; then
            CI_RESULT=docs_only_success_posted
        else
            cat <<EOF
HANDOFF=docs_only_status_unposted
BRANCH=$BRANCH
PR=$PR_NUMBER
HEAD_SHA=$HEAD_SHA
DETAIL=the docs-only fast path applies but hpc-ci=success could not be posted; the required check is ABSENT
RECIPE:
  $RECIPE_FIRE      # or re-run /worktree-pr once gh/GitHub is reachable
EOF
            exit 23
        fi
    else
        # --- step 4b: deterministic single fire ---
        if [ ! -x "$TOP/hpc/ci_pr.sh" ]; then
            cat <<EOF
HANDOFF=ci_fire_could_not_run
BRANCH=$BRANCH
PR=$PR_NUMBER
DETAIL=hpc/ci_pr.sh not found or not executable in $TOP; nothing was submitted
EOF
            exit 22
        fi
        # Output goes to a FILE, not a $(…) pipe: the file holds every line
        # printed before the bound expires, and nothing waits on an ssh grandchild
        # that kept the pipe open after ci_pr.sh itself was killed.
        CI_LOG_FILE=$(mktemp "${TMPDIR:-/tmp}/worktree-pr-ci.XXXXXX")
        echo "INFO: bash hpc/ci_pr.sh $BRANCH $GPU_ARG $CLUSTER_ARG   (bound ${CI_TIMEOUT}s; log $CI_LOG_FILE)" >&2
        hpc_code_push_deprecation_warn ci_pr.sh worktree-pr.sh
        _bounded "$CI_TIMEOUT" bash "$TOP/hpc/ci_pr.sh" "$BRANCH" $GPU_ARG $CLUSTER_ARG \
            >"$CI_LOG_FILE" 2>&1 </dev/null
        CI_RC=$?
        cat "$CI_LOG_FILE" >&2
        # ci_pr.sh prints "CPU JOB_ID=<id>" only after sbatch returned: the line is
        # the evidence of submission, whatever happened afterwards.
        JOB_LINE=$(grep -E 'CPU JOB_ID=' "$CI_LOG_FILE" | head -1)
        if [ -n "$JOB_LINE" ]; then
            CI_JOB_ID=$(printf '%s' "$JOB_LINE" | sed -nE 's/.*CPU JOB_ID=([0-9]+).*/\1/p')
            [ -n "$CI_JOB_ID" ] || CI_JOB_ID=unknown
        else
            CI_JOB_ID=$(grep -oE 'JOB_ID=[0-9]+' "$CI_LOG_FILE" | head -1 | cut -d= -f2)
        fi

        if [ -z "$JOB_LINE" ] && [ "$CI_RC" -ne 0 ]; then
            # No evidence of submission. rc 5/6 (origin binding unverifiable / not
            # observed) and an expired bound mean "could not run / unknown"; any
            # other non-zero is ci_pr.sh's own failure verdict.
            case "$CI_RC" in
                5|6|124|137)
                    cat <<EOF
HANDOFF=ci_fire_could_not_run
BRANCH=$BRANCH
PR=$PR_NUMBER
CI_RC=$CI_RC
CI_LOG=$CI_LOG_FILE
DETAIL=hpc/ci_pr.sh $( [ "$CI_RC" -ge 124 ] && echo "hit the ${CI_TIMEOUT}s bound before printing a CPU JOB_ID — whether a job was submitted is UNKNOWN; check squeue before re-firing" || echo "could not verify the origin binding (rc $CI_RC); nothing was submitted" ). No hpc-ci status was posted.
RECIPE:
  $RECIPE_FIRE
EOF
                    exit 22 ;;
                *)
                    cat <<EOF
HANDOFF=ci_fire_failed
BRANCH=$BRANCH
PR=$PR_NUMBER
CI_RC=$CI_RC
CI_LOG=$CI_LOG_FILE
DETAIL=hpc/ci_pr.sh exited $CI_RC without submitting a job; no hpc-ci status was posted
RECIPE:
  $RECIPE_FIRE
EOF
                    exit 21 ;;
            esac
        fi

        if [ -n "$JOB_LINE" ]; then
            case "$CI_RC" in
                0|124|137) ;;
                *)
                    # ci_pr.sh RAN past sbatch and then refused on its own verdict
                    # (idif2026 rc 8: the cluster reported a different snapshot sha;
                    # a GPU pin/log-root refusal is 5/6/7/9). It withholds pending on
                    # purpose — the job's prolog refuses or reports the run — so a
                    # refusal is neither "submitted" nor ours to paper over.
                    cat <<EOF
HANDOFF=ci_fire_failed
BRANCH=$BRANCH
PR=$PR_NUMBER
HEAD_SHA=$HEAD_SHA
CI_RESULT=refused_after_submit
CI_JOB_ID=$CI_JOB_ID
CI_RC=$CI_RC
CI_LOG=$CI_LOG_FILE
DETAIL=hpc/ci_pr.sh printed CPU JOB_ID=${CI_JOB_ID} and then refused (rc $CI_RC); it withheld the pending hpc-ci status and worktree-pr does not post it. Read CI_LOG for the reason; check squeue / the job's own terminal status before re-firing.
RECIPE:
  $RECIPE_FIRE
EOF
                    exit 21 ;;
            esac
        fi

        if [ -n "$JOB_LINE" ] && [ "$CI_RC" -ne 0 ]; then
            CI_RESULT=submitted   # sbatch returned a job; the bound expired after it
        else
            CI_RESULT=fired
        fi

        # Ensure the pending status. Evidence, in order: ci_pr.sh's own successful
        # post in its log; a pending/success already on GitHub; else post it here —
        # but only for the sha ci_pr.sh actually bound (its "sha=" line).
        if [ -n "$JOB_LINE" ]; then
            CI_SHA_SHORT=$(grep -E '^\[ci_pr\] branch=' "$CI_LOG_FILE" | head -1 | sed -nE 's/.* sha=([0-9a-f]+).*/\1/p')
            if grep -qE '\[post_pr_status\] OK — context=hpc-ci state=pending' "$CI_LOG_FILE"; then
                CI_PENDING=posted_by_ci_pr
            else
                case "$(_hpc_ci_state)" in
                    pending|success) CI_PENDING=present ;;
                    *)
                        if [ -n "$CI_SHA_SHORT" ] && [ "${HEAD_SHA#"$CI_SHA_SHORT"}" = "$HEAD_SHA" ]; then
                            CI_PENDING=sha_mismatch
                        elif _post_hpc_ci pending "queued: cpu_job=${CI_JOB_ID} (pending posted by worktree-pr; ci_pr.sh rc=${CI_RC})"; then
                            CI_PENDING=posted_by_worktree_pr
                        else
                            CI_PENDING=post_failed
                        fi ;;
                esac
            fi
            case "$CI_PENDING" in
                sha_mismatch|post_failed)
                    cat <<EOF
HANDOFF=ci_pending_unposted
BRANCH=$BRANCH
PR=$PR_NUMBER
HEAD_SHA=$HEAD_SHA
CI_RESULT=$CI_RESULT
CI_JOB_ID=$CI_JOB_ID
CI_RC=$CI_RC
CI_PENDING=$CI_PENDING
CI_LOG=$CI_LOG_FILE
DETAIL=job ${CI_JOB_ID} was submitted, but no pending hpc-ci status is on ${HEAD_SHA:0:8}$( [ "$CI_PENDING" = sha_mismatch ] && echo " (ci_pr.sh bound ${CI_SHA_SHORT}, not HEAD; not posting on a sha it did not build)" ); the job posts the terminal state when it exits — do NOT re-fire (it would double-submit)
EOF
                    exit 23 ;;
            esac
        fi
    fi
    ;;
esac

# --- success report -----------------------------------------------------
cat <<EOF
RESULT=success
BRANCH=$BRANCH
DEFAULT_BRANCH=$DEFAULT_BRANCH
HEAD_SHA=$HEAD_SHA
SEAT_PATH=$SEAT_PATH
PUSH_RESULT=$PUSH_RESULT
PR=$PR_NUMBER
PR_URL=$PR_URL
PR_RESULT=$PR_RESULT
DOCS_ONLY=$DOCS_ONLY
DOCS_FAST_PATH=$DOCS_FAST_PATH
CI_RESULT=$CI_RESULT
CI_JOB_ID=$CI_JOB_ID
CI_RC=$CI_RC
CI_PENDING=$CI_PENDING
CI_LOG=$CI_LOG_FILE
BODY_UNFILLED=$BODY_UNFILLED
GPU=$GPU
EOF
exit 0
