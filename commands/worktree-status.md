Report the drain-readiness of one or all secondary git worktrees without
mutating state. Read-only pre-flight for `/worktree-pop`: tells you
whether a worktree is safe to pop, or exactly what still needs to be
done (commit / merge / push). The heavy lifting lives in
`~/.claude/bin/worktree-status.sh`; this file is the contract the
assistant follows to invoke the script and format its output.

## Invocation

- `/worktree-status` — report all secondaries.
- `/worktree-status <name>` — report one secondary (match by directory
  basename OR branch name).

Run from the primary worktree. The helper script reads state only; it
makes no commits, no merges, no pushes, no fetches.

## What this command MUST do

1. **Run the helper script in a single Bash call:**
   ```
   bash ~/.claude/bin/worktree-status.sh [<name>]
   ```
   The script emits `KEY=VALUE` lines on stdout and one or more
   `WT_BEGIN` … `WT_END` blocks — one per reported secondary. Do not
   issue additional git commands.

2. **Format the user-facing report** by parsing the script's stdout.

   ### Top-level keys

   - `PRIMARY` — primary worktree path
   - `DEFAULT_BRANCH` — main/master, resolved via `origin/HEAD`
   - `PATTERN_A` — `1` if the repo carries `.github/PULL_REQUEST_TEMPLATE.md`
     AND `specs/infrastructure/SPEC_development_workflow.md` (the doctrine
     probe shared with `/worktree-push`). `0` otherwise. When `1`,
     drain-required `NEXT_CMD` recommendations point at
     `scripts/merge_pr.sh <PR>` instead of `git merge --no-ff`
     (Pattern A / A′ forbids direct merges to main).
   - `NUM_SECONDARIES` — count of secondary worktrees
   - `RESULT=no_secondaries` (only when count is 0) — report one
     sentence and stop.
   - `ERROR=no_match` (exit 2) — the named worktree does not exist;
     report the `REQUESTED` name and suggest `/worktree-status` (no
     arg) to list what does exist.

   ### Per-secondary block (`WT_BEGIN` … `WT_END`)

   Keys:
   - `BASENAME`, `WT_PATH`, `BRANCH`
   - `ON_DISK` — 1 if the directory still exists, 0 if orphaned
   - `DIRTY_COUNT` — total entries from `git status --porcelain`
   - `TRACKED_MODS` — modified/added/deleted tracked files (subset of
     `DIRTY_COUNT`)
   - `UNTRACKED_COUNT` — untracked non-ignored files
   - `IN_USE` — count of unique processes with open FDs inside the
     worktree (IDE, shell, Claude session, etc.). Source of truth is
     `lsof +D`. Absent on systems without `lsof`; treat as 0.
   - `UNMERGED` — commits on branch not yet in default branch
   - `BEHIND` — commits on default branch not yet in this branch
   - `UPSTREAM` — remote tracking ref or `none`
   - `UNPUSHED` — commits ahead of upstream (when upstream is set)
   - `MERGED_VERDICT` — `merged` / `unmerged` / `empty` / `n/a`
   - `PR_NUMBER`, `PR_STATE`, `PR_URL` — present only when `PATTERN_A=1`
     AND `gh` is available AND a PR exists for the branch. `PR_STATE`
     is one of `OPEN` / `CLOSED` / `MERGED` (the GitHub-side state).
   - `HPC_CI_STATE` — present only when `PATTERN_A=1` AND a PR exists.
     One of `SUCCESS` / `PENDING` / `FAILURE` / `n/a`. Drives the
     drain-required `NEXT_CMD` wording (e.g., suggests waiting when
     PENDING, points at `hpc/ci_pr.sh` re-run when FAILURE).
   - `VERDICT` — one of:
     - `ready_to_pop` — safe; next step is the suggested command
     - `in_use` — live process(es) attached; user must close them.
       Outranks every git-state blocker because it signals a live
       human/session rather than a recoverable git artifact.
     - `drain_required_dirty` — must commit/stash first
     - `drain_required_unmerged` — must merge into default first
     - `drain_required_unpushed` — branch has unpushed commits (only
       surfaces when upstream is set; purely-local wip branches don't
       trip this)
     - `stale_metadata` — directory is gone but git still tracks it
   - `NEXT_CMD` — single-line paste-ready next command for the user

3. **Present as a compact table or one-block-per-secondary summary.**
   For each secondary, the minimum to surface:
   - `BASENAME` → `BRANCH`
   - VERDICT (with a visual weight proportional to severity)
   - Counts that are non-zero: dirty, unmerged, unpushed
   - The `NEXT_CMD` on its own line, formatted as a code fence so the
     user can copy it directly.

   When reporting all secondaries, sort rows so the most-blocking
   verdicts appear first (`drain_required_*` before `ready_to_pop`).

## What this command MUST NOT do

- MUST NOT `cd` anywhere.
- MUST NOT issue git commands outside the helper script (one Bash call).
- MUST NOT push, fetch, merge, or modify refs.
- MUST NOT auto-run `/worktree-pop` even if every secondary reports
  `ready_to_pop` — the user decides when to pop.

## Relationship to other worktree commands

- `/worktree-push` creates a secondary.
- `/worktree-status` reports its state (this command).
- `/worktree-pop` removes a drained secondary. If `/worktree-pop`
  blocks, `/worktree-status <name>` gives the full picture of why.
