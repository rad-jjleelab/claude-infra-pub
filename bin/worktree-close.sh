#!/usr/bin/env bash
###############################################################################
# worktree-close.sh — read-only pre-flight + handoff for a SECONDARY git
# worktree. Run by the secondary's own session when its work is done, to
# verify the branch is ready for the PRIMARY to merge + pop.
#
# This tool NEVER merges, pops, pushes, commits, or mutates the index /
# working tree. Merging needs a quiescent primary + human conflict judgment;
# popping needs the secondary's session closed — neither can be done safely
# from a secondary-side command. What this DOES do is catch, BEFORE the
# merge, everything that otherwise surfaces only after it: a failing gate,
# the conflict surface, a non-quiescent primary.
#
# MUST run from inside a SECONDARY worktree. Refuses from the primary
# worktree (exit 10) — not a safety hazard there, but the report would be
# degenerate (empty conflict surface) and an empty surface misread as
# "no conflicts" is the one way this skill could mislead.
#
# stdout: KEY=VALUE lines + BEGIN/END blocks, parsed by
#         ~/.claude/commands/worktree-close.md.
# exit:   0  report emitted (see VERDICT)
#         1  not a git worktree / bad flag
#        10  refused — run from the primary
#
# Flags:
#   --skip-gate     skip the step-2 pre-push gate dry-run (it is slow —
#                   it runs the project's full pre-push hook).
#   --quiet-mins=N  primary "quiescent" commit-age threshold, minutes
#                   (default 10).
###############################################################################
set -uo pipefail

SKIP_GATE=0
QUIET_MINS=10
REAP=0          # 0=off, 1=list candidates only (dry), 2=kill the supplied PIDs
REAP_PIDS=""    # comma/space list supplied with --reap-shells=<pids>
for _a in "$@"; do
  case "$_a" in
    --skip-gate)      SKIP_GATE=1 ;;
    --quiet-mins=*)   QUIET_MINS="${_a#*=}" ;;
    --reap-shells)    REAP=1 ;;                       # dry: list leftover shells, kill nothing
    --reap-shells=*)  REAP=2; REAP_PIDS="${_a#*=}" ;; # kill exactly these (operator-approved)
    *) echo "ERROR=bad_flag"; echo "BAD_FLAG=$_a"; exit 1 ;;
  esac
done
case "$QUIET_MINS" in ''|*[!0-9]*) QUIET_MINS=10 ;; esac

# --- Must be inside a git work tree ---------------------------------------
if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "ERROR=not_a_worktree"
  exit 1
fi

CURRENT="$(git rev-parse --show-toplevel)"
# The primary worktree is always the first `worktree` entry of the list.
PRIMARY="$(git worktree list --porcelain 2>/dev/null | awk '$1=="worktree"{print $2; exit}')"

# --- Refuse from the primary (category error, not a hazard) ---------------
if [ "$CURRENT" = "$PRIMARY" ]; then
  echo "REFUSE=primary"
  echo "CURRENT=$CURRENT"
  echo "PRIMARY=$PRIMARY"
  exit 10
fi

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
TIP="$(git rev-parse HEAD)"

# Default branch resolved via the primary's origin/HEAD; fall back to main.
DEFAULT="$(git -C "$PRIMARY" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's@^origin/@@')"
[ -n "$DEFAULT" ] || DEFAULT="main"
MERGE_BASE="$(git merge-base "$TIP" "$DEFAULT" 2>/dev/null || true)"

# Pattern A / A′ detection — same probe used by worktree-push.md and
# worktree-status.sh. Under that doctrine, drains land via PR squash-merge,
# never via direct merge from the primary; the recipe at the end of this
# report changes accordingly.
PATTERN_A=0
if [ -f "$PRIMARY/.github/PULL_REQUEST_TEMPLATE.md" ] \
   && [ -f "$PRIMARY/specs/infrastructure/SPEC_development_workflow.md" ]; then
  PATTERN_A=1
fi

echo "RESULT=report"
echo "WT_PATH=$CURRENT"
echo "PRIMARY=$PRIMARY"
echo "BRANCH=$BRANCH"
echo "TIP=$TIP"
echo "DEFAULT_BRANCH=$DEFAULT"
echo "MERGE_BASE=${MERGE_BASE:-unknown}"
echo "PATTERN_A=$PATTERN_A"

# === Shell reaper (opt-in: --reap-shells) ================================
# Leftover shell processes whose CWD is this worktree keep an lsof handle that
# trips the IN_USE guard in /worktree-pop and /worktree-merge-pr. Two phases:
#   --reap-shells          → list candidate leftover shells (DRY; kills nothing)
#   --reap-shells=<pids>   → SIGTERM→SIGKILL exactly those operator-approved PIDs
# Hard safety rails: never touches this session's own process ancestry, never a
# non-shell, never a process whose cwd is outside the worktree. Editor/LSP
# holders ('Code Helper'/Jedi) are NOT shells → never reaped here; quitting VS
# Code (⌘Q) is the only release for those (see docs/known_issues.md).
if [ "$REAP" -ne 0 ] && command -v lsof >/dev/null 2>&1; then
  # Ancestor PIDs of this script — never reap ourselves or our parents
  # (the claude session / terminal / editor that launched us).
  _self_anc=" $$ "
  _p=$$
  while :; do
    _p=$(ps -o ppid= -p "$_p" 2>/dev/null | tr -d ' ')
    { [ -z "$_p" ] || [ "$_p" = "0" ] || [ "$_p" = "1" ]; } && break
    _self_anc="$_self_anc$_p "
  done
  _is_shell() { case "$(ps -o comm= -p "$1" 2>/dev/null | sed 's@.*/@@')" in \
      bash|-bash|zsh|-zsh|sh|-sh|dash|-dash|fish|-fish) return 0;; *) return 1;; esac; }
  _cwd_of()   { lsof -a -p "$1" -d cwd -F n 2>/dev/null | awk '/^n/{print substr($0,2); exit}'; }
  _in_wt()    { case "$1" in "$CURRENT"|"$CURRENT"/*) return 0;; *) return 1;; esac; }

  if [ "$REAP" -eq 1 ]; then
    echo "REAP_CANDIDATES_BEGIN"   # PID|comm|state|etime|cwd
    _n=0
    for _pid in $(lsof +D "$CURRENT" -F p 2>/dev/null | awk '/^p/{print substr($0,2)}' | sort -un); do
      case "$_self_anc" in *" $_pid "*) continue;; esac
      _is_shell "$_pid" || continue
      _cwd=$(_cwd_of "$_pid"); _in_wt "$_cwd" || continue
      echo "$_pid|$(ps -o comm= -p "$_pid" | tr -d ' ')|$(ps -o stat= -p "$_pid" | tr -d ' ')|$(ps -o etime= -p "$_pid" | tr -d ' ')|$_cwd"
      _n=$((_n + 1))
    done
    echo "REAP_CANDIDATES_END"
    echo "REAP_CANDIDATE_COUNT=$_n"
    echo "REAP_NOTE=editor/LSP holders (e.g. 'Code Helper'/Jedi) are not shells and are not listed; quit VS Code (⌘Q) to release those."
  else
    echo "REAP_RESULT_BEGIN"       # PID|outcome|detail
    for _pid in $(printf '%s' "$REAP_PIDS" | tr ',' ' '); do
      case "$_pid" in ''|*[!0-9]*) echo "$_pid|skipped|not-a-pid"; continue;; esac
      case "$_self_anc" in *" $_pid "*) echo "$_pid|refused|own-session-ancestry"; continue;; esac
      kill -0 "$_pid" 2>/dev/null || { echo "$_pid|gone|already-exited"; continue; }
      _is_shell "$_pid" || { echo "$_pid|refused|not-a-shell($(ps -o comm= -p "$_pid" | tr -d ' '))"; continue; }
      _cwd=$(_cwd_of "$_pid"); _in_wt "$_cwd" || { echo "$_pid|refused|cwd-outside-worktree($_cwd)"; continue; }
      kill -TERM "$_pid" 2>/dev/null
      _gone=0
      for _t in 1 2 3 4; do kill -0 "$_pid" 2>/dev/null || { _gone=1; break; }; sleep 0.5; done
      if [ "$_gone" -eq 1 ]; then
        echo "$_pid|terminated|SIGTERM"
      else
        kill -KILL "$_pid" 2>/dev/null
        if kill -0 "$_pid" 2>/dev/null; then echo "$_pid|failed|alive-after-SIGKILL"; else echo "$_pid|killed|SIGKILL"; fi
      fi
    done
    echo "REAP_RESULT_END"
  fi
elif [ "$REAP" -ne 0 ]; then
  echo "REAP_CANDIDATE_COUNT=0"
  echo "REAP_NOTE=lsof not available — cannot enumerate worktree holders."
fi

BLOCKERS=""

# === Step 1 — working tree clean =========================================
DIRTY="$(git status --porcelain 2>/dev/null || true)"
if [ -z "$DIRTY" ]; then
  echo "CLEAN=1"
  echo "DIRTY_COUNT=0"
else
  echo "CLEAN=0"
  echo "DIRTY_COUNT=$(printf '%s\n' "$DIRTY" | grep -c . || true)"
  echo "DIRTY_FILES_BEGIN"
  printf '%s\n' "$DIRTY"
  echo "DIRTY_FILES_END"
  BLOCKERS="$BLOCKERS dirty"
fi

# === Step 2 — pre-push gate dry-run ======================================
# Runs the project's pre-push hook (its real SPEC-SEC / sensitive-path /
# security-test gate) against the branch tip, side-effect-free. A worktree's
# own pre-COMMIT never runs the pre-PUSH checks — that gap is exactly how a
# sensitive-path leak reaches the push. Slow; --skip-gate bypasses.
GATE_RESULT="skipped"
GATE_LOG=""
if [ "$SKIP_GATE" = "0" ]; then
  HOOKS_DIR="$(git config core.hooksPath 2>/dev/null || true)"
  if [ -z "$HOOKS_DIR" ]; then
    HOOKS_DIR="$(git rev-parse --git-common-dir 2>/dev/null)/hooks"
  elif [ "${HOOKS_DIR#/}" = "$HOOKS_DIR" ]; then
    HOOKS_DIR="$CURRENT/$HOOKS_DIR"   # relative hooksPath → relative to worktree top
  fi
  HOOK="$HOOKS_DIR/pre-push"
  if [ -f "$HOOK" ]; then
    GATE_LOG="$(mktemp -t wtclose_gate.XXXXXX)"
    _url="$(git remote get-url origin 2>/dev/null || echo 'origin')"
    if printf 'refs/heads/%s %s refs/heads/%s %s\n' \
         "$BRANCH" "$TIP" "$BRANCH" "0000000000000000000000000000000000000000" \
         | ( cd "$CURRENT" && bash "$HOOK" origin "$_url" ) >"$GATE_LOG" 2>&1; then
      GATE_RESULT="pass"
    else
      GATE_RESULT="fail"
      BLOCKERS="$BLOCKERS gate_fail"
    fi
  else
    GATE_RESULT="no_project_gate"
  fi
fi
echo "GATE_RESULT=$GATE_RESULT"
[ -n "$GATE_LOG" ] && echo "GATE_LOG=$GATE_LOG"

# === Step 3 — conflict surface ===========================================
# Files changed on BOTH this branch and the default branch since the merge
# base. A SURFACE, not a prediction: non-overlapping edits to a both-sides
# file still auto-merge cleanly. Over-listing is the safe direction.
if [ -n "${MERGE_BASE:-}" ]; then
  _bf="$(mktemp -t wtclose_bf.XXXXXX)"; _df="$(mktemp -t wtclose_df.XXXXXX)"
  git diff --name-only "$MERGE_BASE" "$TIP"     2>/dev/null | sort -u >"$_bf"
  git diff --name-only "$MERGE_BASE" "$DEFAULT" 2>/dev/null | sort -u >"$_df"
  SURFACE="$(comm -12 "$_bf" "$_df" || true)"
  rm -f "$_bf" "$_df"
  SCOUNT="$(printf '%s\n' "$SURFACE" | grep -c . || true)"
  echo "CONFLICT_SURFACE_COUNT=$SCOUNT"
  if [ "${SCOUNT:-0}" -gt 0 ]; then
    echo "CONFLICT_SURFACE_BEGIN"
    printf '%s\n' "$SURFACE"
    echo "CONFLICT_SURFACE_END"
  fi
else
  echo "CONFLICT_SURFACE_COUNT=unknown"
fi

# === Step 4 — primary concurrency check ==================================
# Read-only inspection of the primary. ahead/behind are vs the LAST-FETCHED
# origin (this tool does no network I/O), so they can be stale.
P_BRANCH="$(git -C "$PRIMARY" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
P_DIRTY_N="$(git -C "$PRIMARY" status --porcelain 2>/dev/null | grep -c . || true)"
P_AHEAD="$(git -C "$PRIMARY" rev-list --count "origin/$DEFAULT..$DEFAULT" 2>/dev/null || echo '?')"
P_BEHIND="$(git -C "$PRIMARY" rev-list --count "$DEFAULT..origin/$DEFAULT" 2>/dev/null || echo '?')"
_lastct="$(git -C "$PRIMARY" log -1 --format=%ct "$DEFAULT" 2>/dev/null || echo 0)"
P_LAST_COMMIT_AGE_MIN=$(( ( $(date +%s) - _lastct ) / 60 ))
echo "PRIMARY_BRANCH=$P_BRANCH"
echo "PRIMARY_DIRTY_COUNT=${P_DIRTY_N:-0}"
echo "PRIMARY_AHEAD_ORIGIN=$P_AHEAD"
echo "PRIMARY_BEHIND_ORIGIN=$P_BEHIND"
echo "PRIMARY_LAST_COMMIT_AGE_MIN=$P_LAST_COMMIT_AGE_MIN"
echo "QUIET_MINS=$QUIET_MINS"

# Quiescence = "is the primary settled, with no other session actively
# mutating it?"  The genuine signals: on the integration branch, no
# uncommitted changes, last commit older than the threshold.  Ahead/behind
# vs origin is a SYNC-STATE, not a quiescence property — a worktree handoff
# (merge + pop) is purely local, so gating it on the primary being pushed /
# up-to-date over-couples local worktree lifecycle to remote-publish cadence.
# PRIMARY_AHEAD_ORIGIN / PRIMARY_BEHIND_ORIGIN are still reported above as
# informational (and they are vs the last-fetched origin, hence possibly
# stale — a second reason not to gate a blocker on them).
PRIMARY_QUIESCENT=1
[ "$P_BRANCH" = "$DEFAULT" ]        || PRIMARY_QUIESCENT=0
[ "${P_DIRTY_N:-0}" = "0" ]         || PRIMARY_QUIESCENT=0
{ [ "$P_LAST_COMMIT_AGE_MIN" -ge "$QUIET_MINS" ]; } 2>/dev/null || PRIMARY_QUIESCENT=0
echo "PRIMARY_QUIESCENT=$PRIMARY_QUIESCENT"
[ "$PRIMARY_QUIESCENT" = "1" ] || BLOCKERS="$BLOCKERS primary_not_quiescent"

# === Step 5 — commits to be merged =======================================
echo "UNMERGED_COUNT=$(git rev-list --count "$DEFAULT..$TIP" 2>/dev/null || echo 0)"
echo "UNMERGED_COMMITS_BEGIN"
git log --format='%h %s' "$DEFAULT..$TIP" 2>/dev/null || true
echo "UNMERGED_COMMITS_END"

# === Step 6 — Pattern A PR + hpc-ci pre-flight (read-only) ===============
# Under Pattern A / A′ the drain step is `gh pr merge --squash`, which
# requires the PR to exist AND its required-status-check (`hpc-ci`) to be
# green. Read both via `gh` (read-only; the command is idempotent).
PR_NUMBER=""
PR_STATE="n/a"
PR_URL=""
HPC_CI_STATE="n/a"
if [ "$PATTERN_A" = 1 ] && command -v gh >/dev/null 2>&1; then
  # gh resolves origin automatically when invoked inside the worktree; no
  # need to derive the slug ourselves.
  _pr_json="$(gh pr list --head "$BRANCH" --state all \
              --json number,state,url,statusCheckRollup --limit 1 2>/dev/null || true)"
  if [ -n "$_pr_json" ] && [ "$_pr_json" != "[]" ]; then
    PR_NUMBER="$(printf '%s' "$_pr_json" | grep -oE '"number":[0-9]+' | head -1 | sed 's/^"number"://')"
    PR_STATE="$(printf '%s' "$_pr_json" | grep -oE '"state":"[A-Z]+"' | head -1 | sed -E 's/.*"([A-Z]+)"$/\1/')"
    PR_URL="$(printf '%s' "$_pr_json" | grep -oE '"url":"[^"]+"' | head -1 | sed -E 's/.*"([^"]+)"$/\1/')"
    HPC_CI_STATE="$(printf '%s' "$_pr_json" \
      | grep -oE '"context":"hpc-ci"[^}]*"state":"[A-Z]+"' \
      | head -1 \
      | sed -E 's/.*"state":"([A-Z]+)".*/\1/' \
      || echo "n/a")"
    [ -z "$HPC_CI_STATE" ] && HPC_CI_STATE="n/a"
  fi
fi
echo "PR_NUMBER=$PR_NUMBER"
echo "PR_STATE=$PR_STATE"
echo "PR_URL=$PR_URL"
echo "HPC_CI_STATE=$HPC_CI_STATE"

# Compose the recipe the operator should follow once blockers clear.
if [ "$PATTERN_A" = 1 ]; then
  if [ -z "$PR_NUMBER" ]; then
    NEXT_STEPS="git push origin $BRANCH && gh pr create --draft --base $DEFAULT --head $BRANCH ..."
  elif [ "$PR_STATE" = "MERGED" ]; then
    NEXT_STEPS="PR #$PR_NUMBER already merged — run /worktree-pop $(basename "$CURRENT") from the primary"
  elif [ "$HPC_CI_STATE" = "SUCCESS" ]; then
    NEXT_STEPS="bash scripts/merge_pr.sh $PR_NUMBER   # hpc-ci green; squash + fan-out"
  elif [ "$HPC_CI_STATE" = "PENDING" ]; then
    NEXT_STEPS="wait for hpc-ci on PR #$PR_NUMBER (currently PENDING), then bash scripts/merge_pr.sh $PR_NUMBER"
  elif [ "$HPC_CI_STATE" = "FAILURE" ]; then
    NEXT_STEPS="fix hpc-ci failure on PR #$PR_NUMBER (currently FAILURE), then re-run bash hpc/ci_pr.sh $BRANCH"
  else
    NEXT_STEPS="run bash hpc/ci_pr.sh $BRANCH (no hpc-ci status yet), then bash scripts/merge_pr.sh $PR_NUMBER"
  fi
else
  # Non-Pattern-A repo: legacy direct-merge workflow.
  NEXT_STEPS="git merge --no-ff $BRANCH    # from primary, then /worktree-pop $(basename "$CURRENT")"
fi
echo "NEXT_STEPS=$NEXT_STEPS"

# === Verdict =============================================================
BLOCKERS="${BLOCKERS# }"
if [ -z "$BLOCKERS" ]; then
  echo "VERDICT=ready_for_handoff"
else
  echo "VERDICT=blocked"
  echo "BLOCKERS=$BLOCKERS"
fi
exit 0
