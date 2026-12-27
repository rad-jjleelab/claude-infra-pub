Land a pull request and clean up its secondary git worktree in a single
invocation. Collapses the 12-step "rebase → push → wait for hpc-ci →
merge → pull → fanout → pop" cadence into one command, encoding the
hard-won discoveries from the 2026-05-28 substrate-fix arc. The heavy
lifting lives in `~/.claude/bin/worktree-merge-pr.sh` (with a Python
helper at `~/.claude/bin/worktree-merge-pr-changelog.py` for the
CHANGELOG auto-merge); this file is the contract the assistant follows
to invoke the script and format its output.

This command is **opinionated**: it assumes Pattern A′ doctrine (the
`.github/PULL_REQUEST_TEMPLATE.md` + `specs/infrastructure/SPEC_development_workflow.md`
probe) and bails on any repo that lacks it. Squash-merge is the only
supported merge strategy; non-squash repos already pop without `--force`
via the existing `MERGED_VERDICT=merged` path in `worktree-status.sh`,
so they have no need for this wrapper.

## Project-local Pattern A′ requirement

The wrapper REFUSES with exit 11 (`REFUSE=not_pattern_a`) unless the
current repo carries BOTH:

- `.github/PULL_REQUEST_TEMPLATE.md`
- `specs/infrastructure/SPEC_development_workflow.md`

Pattern A′ is the doctrine SPEC: PRs ship via HPC-driven CI
(`hpc/ci_pr.sh`) posting the aggregated `hpc-ci` commit status via
`hpc/post_pr_status.py`, with squash-merge as the only allowed merge
strategy on `main`. The wrapper's auto-resolve behaviors only make
sense under that doctrine.

## Invocation

**This command MUST be run from the primary worktree.** Running from
inside a secondary is refused by the helper script (exit 10).

- `/worktree-merge-pr <N>` — by PR number (most common shape).
- `/worktree-merge-pr <basename>` — by secondary-worktree basename; the
  helper derives the branch from the worktree and looks up the PR.
- `/worktree-merge-pr --dry-run <N|basename>` — prints the plan and
  exits without mutating state. Safe to invoke on any target.
- `/worktree-merge-pr --timeout-min N <target>` — override the CI-poll
  timeout for non-CHANGELOG rebases (default 20 minutes).
- `/worktree-merge-pr --no-pop <target>` (alias `--keep-worktree`) —
  **"hands off the worktree."** Lands the PR **without touching the
  secondary worktree at all**: it skips the pop *and* the in-tree
  rebase, merging as-is (GitHub does the squash-merge server-side; the
  required `hpc-ci` already gates the head), then still does the primary
  `pull` + fanout. This is a functional equivalent of
  `gh pr merge --squash` that is **safe to run while a LIVE session keeps
  working in that worktree** — the dirty / session-lock / in-use gate is
  skipped precisely because nothing in the flow rewrites or removes the
  worktree. Use it to land your own checkpoint from the primary while you
  keep iterating (and, e.g., use marimo) in the secondary. Reported as
  `POP_RESULT=skipped_keep_requested`. Pop later with
  `/worktree-pop <basename>` when done.

  Distinct from `--allow-editor`: that flag *bypasses* the gate while
  **still rebasing in-tree**, so it rightly **refuses** a live
  `session_lock` (a rebase could clobber a live writer). `--no-pop`
  removes the rebase, so there is nothing to clobber — it is the correct
  path for a live working session, not a synonym for `--allow-editor`.
  Because `--no-pop` merges as-is (no rebase-then-CI-recheck), a branch
  GitHub reports un-mergeable (`DIRTY`/`BLOCKED`) is handed off exactly as
  a raw `gh pr merge` would be.
- `/worktree-merge-pr --allow-editor <target>` — proceed past the SOFT
  `IN_USE` gate when the only worktree holders are **editors** (VS Code /
  Jedi / Pylance / JetBrains) **and** the tree is clean **and** no live
  Claude session-lock is held. Use this instead of quitting the editor
  (⌘Q) when an editor merely has the worktree open read-only. It does
  NOT bypass a dirty tree, a live session-lock, or a non-editor holder
  (a shell/job) — those remain hard blocks. The operator asserts the
  editor has no unsaved buffers (the rebase rewrites those files).
- `/worktree-merge-pr --help` — short usage block.

## From the primary: land only a PR the operator named

From a primary clone, `/worktree-pr <seat>` opens the PR and fires `hpc-ci`;
landing it is a **separate** step, taken only when the operator names the PR
explicitly — `/worktree-merge-pr <N>` or "land #N". Never land on inference
(a green `hpc-ci`, a "looks done" seat, or the PR you just opened is not an
instruction to merge): the auto-mode classifier refuses merges the operator did
not name, and an inferred landing would be refused or, worse, wrong.

## What this command MUST do

1. **Run the helper script in a single Bash call**, passing positional
   args and flags through verbatim:
   ```
   bash ~/.claude/bin/worktree-merge-pr.sh [--dry-run] [--timeout-min N] [--allow-editor] <target>
   ```
   The script emits `KEY=VALUE` lines on stdout, with `RESULT=success`
   on the happy path and `REFUSE=<reason>` / `HANDOFF=<reason>` blocks
   on failure (matching the convention of `/worktree-pop` and
   `/worktree-status`). git/gh chatter goes to stderr.

   **Tell the user the command may take 10-20 minutes** when the
   rebase touches real code (the wrapper polls hpc-ci every 60s until
   SUCCESS or FAILURE). CHANGELOG-only rebases complete in under a
   minute because they post a fresh SUCCESS status directly.

2. **Format the user-facing report** by parsing the script's stdout.

   ### Exit 0 — success

   Keys: `RESULT=success`, `PR`, `BRANCH`, `PR_URL`, `PHASE_AT_ENTRY`
   (either `pre_flight` or `resume_after_merge`), `WT_BASENAME`,
   `WT_PATH`, `PRIMARY`, `DEFAULT_BRANCH`, `FANOUT_RESULT`
   (`success`/`warned`/`skipped`/`skipped_not_executable`),
   `POP_RESULT` (`success`/`failed`/`skipped_no_worktree`/`skipped_worktree_gone`/`skipped_keep_requested`).

   Report:
   - "Merged PR #`<PR>` (`<PR_URL>`) — `<BRANCH>` squash-landed on `<DEFAULT_BRANCH>`"
   - "Worktree: `<WT_BASENAME>` popped" (or note the skip reason).
     When `POP_RESULT=skipped_keep_requested`, report "Worktree
     `<WT_BASENAME>` kept (`--no-pop`); pop later with
     `/worktree-pop <WT_BASENAME>`."
   - "Fanout: `<FANOUT_RESULT>`" — if `warned`, note the launchd retry
     will catch up; the operator does not need to intervene.
   - If `PHASE_AT_ENTRY=resume_after_merge`, mention "PR was already
     MERGED at invocation; resumed at pull+fanout+pop."

   ### Exit 0 — dry-run

   Keys: `PLAN=full_flow` (or `PLAN=resume_after_merge` /
   `PLAN=refuse`), `DRY_RUN=1`, then a `PLAN_STEPS_BEGIN` …
   `PLAN_STEPS_END` (or `NEXT_STEPS_BEGIN` … `NEXT_STEPS_END`) block.

   Report the parsed PR / branch / worktree summary, then render the
   plan steps verbatim inside a fenced block.

   ### Exit 10 — `REFUSE=not_primary`

   Keys: `CURRENT_CWD`, `PRIMARY`, and a `RECIPE:` line.

   Report one line: "Run `/worktree-merge-pr` from the primary
   worktree at `<PRIMARY>`. Close this session first if you launched
   it from a secondary."

   ### Exit 11 — `REFUSE=not_pattern_a`

   Keys: `PRIMARY`, `DETAIL`.

   Report: "This repo does not carry Pattern A′ doctrine markers
   (missing `.github/PULL_REQUEST_TEMPLATE.md` and/or
   `specs/infrastructure/SPEC_development_workflow.md`). `/worktree-merge-pr`
   is Pattern A′-only — use `gh pr merge` and `/worktree-pop`
   directly."

   ### Exit 12 — `REFUSE=no_match`

   Keys: `TARGET`, `DETAIL`, optionally `BRANCH`.

   Report the `DETAIL` line. If the wrapper resolved a branch but
   found no PR, suggest `gh pr create --base <DEFAULT_BRANCH>
   --head <BRANCH>` to open one.

   ### Exit 13 — `REFUSE=worktree_missing`

   Keys: `PR`, `BRANCH`, `WT_PATH`, `DETAIL`, `RECIPE`.

   Report: "Secondary worktree for branch `<BRANCH>` is gone but PR
   #`<PR>` isn't merged yet. Recreate it before retrying:" then the
   `RECIPE` block.

   ### Exit 14 — `REFUSE=dirty_or_in_use`

   Keys: `PR`, `BRANCH`, `WT_PATH`, `DIRTY_COUNT`, `IN_USE`,
   `SESSION_LOCKED`, `NONEDITOR_HOLDERS`, `REFUSE_REASON`, optional
   `SESSION_LOCK_INFO`, an `IN_USE_PROCS_BEGIN…END` block (named
   holders), and `RECIPE`.

   Report based on `REFUSE_REASON` (a `+`-joined set):
   - `dirty` — uncommitted work in the secondary; commit or stash it.
   - `session_lock` — a **live Claude session** owns the worktree
     (`SESSION_LOCK_INFO`). Close THAT session first; **never** bypass
     (it's an active writer).
   - `non_editor_holder` — a shell/job holds the worktree (see
     `IN_USE_PROCS`). `--allow-editor` will NOT bypass it; stop it (e.g.
     `/worktree-close --reap-shells` from the secondary) or let it finish.
   - `editor_only` — the ONLY holders are editors on a clean tree with no
     live session-lock. **Do not tell the operator to ⌘Q.** Tell them to
     re-invoke `/worktree-merge-pr <target> --allow-editor` to rebase in
     place (it asserts the editor has no unsaved buffers). Offer to run it.

   Always surface the `IN_USE_PROCS` holder names and the
   `/worktree-status` recipe for a full diagnostic.

   ### Exit 15 — `REFUSE=gh_unavailable`

   Report: "`gh` CLI not installed — required for Pattern A′ PR
   landing. Install via `brew install gh` and authenticate via
   `gh auth login`."

   ### Exit 20 — `HANDOFF=rebase_conflict_unsupported`

   Keys: `PR`, `BRANCH`, `WT_PATH`, optionally
   `CONFLICTING_FILES_BEGIN` … `CONFLICTING_FILES_END`, `DETAIL`,
   `RECIPE`.

   Report: surface the conflict file list and the recipe verbatim.
   The wrapper has already run `git rebase --abort`, so the worktree
   is back to the pre-rebase state; the operator can `cd` in, redo
   the rebase by hand, resolve, and re-invoke.

   ### Exit 21 — `HANDOFF=ci_red_after_rebase`

   Keys: `PR`, `BRANCH`, `SHA`, `PR_URL`, `DETAIL`, `RECIPE`.

   Report: "hpc-ci returned RED on the rebased SHA. The push landed
   but the merge did not." Surface the `PR_URL` (it links to the
   checks tab) and the recipe.

   ### Exit 22 — `HANDOFF=ci_needs_real_rerun`

   Two sub-cases:
   - `MERGE_STATE=BLOCKED` (CI hasn't run / required check missing) —
     report the recipe pointing at `hpc/ci_pr.sh <branch>`.
   - CI polling timeout — report that the state is preserved in
     `~/.claude/state/worktree-merge-pr/<PR>.json` and re-invoking
     `/worktree-merge-pr <PR>` is idempotent (it picks back up).

   ### Exit 30 — `HANDOFF=pr_not_mergeable`

   Keys: `PR`, `BRANCH`, `MERGE_STATE`, `PR_URL`, `DETAIL`,
   `RECIPE`.

   Report: GitHub reports unresolvable merge conflicts beyond what
   auto-resolve can handle. Surface the recipe for manual rebase.

   ### Exit 40 — `HANDOFF=merge_failed_retry_exhausted`

   Report: `gh pr merge` failed twice (second attempt after a fresh
   rebase). Open the PR URL to diagnose — usually a required check is
   still red or a new commit landed on `main` between the rebase and
   the merge attempt.

   ### Exit 50 — `HANDOFF=post_merge_pop_failed`

   The PR is already merged; the wrapper failed during one of the
   post-merge steps (pull, fanout, or pop). Surface the recipe — it
   walks the operator through completing the cleanup by hand.

3. **State files for resume.** The wrapper writes
   `~/.claude/state/worktree-merge-pr/<PR>.json` at each phase
   transition. On `RESULT=success` it deletes the file; on every
   non-zero exit the file persists. A second invocation of the same
   PR number reads the state and skips already-completed phases
   (this is how `PHASE_AT_ENTRY=resume_after_merge` arises). The
   operator does not need to manage these files — they are
   self-cleaning on success and informational on failure.

## What this command MUST NOT do

- MUST NOT issue git, gh, or python commands outside
  `~/.claude/bin/worktree-merge-pr.sh` (one Bash call total).
- MUST NOT `cd` anywhere.
- MUST NOT push, merge, or pop "in parallel" with the wrapper — the
  wrapper sequences these operations carefully and any concurrent
  mutation will race.
- MUST NOT bypass the Pattern A′ check. Non-Pattern-A′ repos legitimately
  cannot use this tool; tell the operator to use `gh pr merge` +
  `/worktree-pop` directly.
- MUST NOT auto-fix CI failures. Any RED CI → handoff. The operator
  decides whether to push a fix, mark the failure as flake, or abandon
  the PR.
- MUST NOT touch `~/.gitconfig` or the operator's git identity (see
  `~/.claude/CLAUDE.md` § Git Identity / Privacy).

## CHANGELOG auto-merge behavior

When `git rebase` returns conflict and the **only** conflicting file is
`CHANGELOG.md`, the wrapper invokes
`~/.claude/bin/worktree-merge-pr-changelog.py` to auto-resolve.

The auto-resolver recognizes the standard Keep-a-Changelog conflict
shape: each side is a contiguous run of `### Added` / `### Changed` /
`### Deprecated` / `### Removed` / `### Fixed` / `### Security`
subsections under an `[Unreleased]` header. It:

- Concatenates both sides' entries per-section.
- De-duplicates on whitespace-normalized exact text match.
- Emits sections in the canonical order
  Added → Changed → Deprecated → Removed → Fixed → Security.

If both sides parse cleanly, the resolved file is written in place,
`git add CHANGELOG.md` runs, then `git rebase --continue`. The wrapper
records this as a CHANGELOG-only rebase and skips the long hpc-ci poll
(see next section).

If **either** side fails to parse (non-`### ` headings inside the
conflict, content before the first `### ` header, an unrecognized
section name, or a bullet continuation without a preceding bullet),
the wrapper aborts the rebase and exits 20 with the parse error in
the helper's stderr.

## SKIP_HPC_CI + fresh-SUCCESS pattern (CHANGELOG-only rebases)

A CHANGELOG-only rebase produces a new SHA whose code tree is
byte-identical to the pre-rebase tree (modulo `CHANGELOG.md`). The
hpc-ci that already passed on the pre-rebase SHA is therefore still
valid evidence; re-running it would burn 5-15 minutes of HPC time for
no information.

The wrapper handles this by:

1. `SKIP_HPC_CI=1 git push --force-with-lease origin <branch>` — the
   project's pre-push hook honors this env var and skips the
   auto-fire.
2. `python hpc/post_pr_status.py --sha <new-sha> --state success
   --context hpc-ci --description "CHANGELOG-only rebase auto-resolved
   via /worktree-merge-pr"` — posts the SUCCESS status for the new
   SHA so `gh pr merge` can find the required `hpc-ci` context green.

If the project lacks `hpc/post_pr_status.py`, the wrapper warns and
continues; the operator may need to post the status by hand or
trigger a fresh CI run. This was the case 4× in the 2026-05-28
session and proved completely safe.

## hpc-ci poll behavior (real-code rebases)

When the rebase touches non-CHANGELOG files, the wrapper:

1. `git push --force-with-lease origin <branch>` (auto-fires hpc-ci
   per the project's pre-push hook).
2. Polls `gh api repos/<slug>/commits/<sha>/status` every 60 seconds
   for the `hpc-ci` context's state.
3. SUCCESS → continue to merge. FAILURE/error → exit 21. PENDING
   beyond `--timeout-min` → exit 22 (state preserved for resume).

The poll runs in the foreground; the operator can ^C and re-invoke
later. State file at `~/.claude/state/worktree-merge-pr/<PR>.json`
makes the re-invocation idempotent.

## Relationship to other worktree commands

- `/worktree-push` creates a secondary worktree (and an optional
  draft PR under Pattern A′).
- `/worktree-commit` commits work-in-progress inside the secondary.
- `/worktree-close` pre-flights a secondary for handoff (read-only;
  catches conflicts before merge).
- `/worktree-status` reports drain-readiness from the primary.
- **`/worktree-merge-pr` (this command)** orchestrates the entire
  post-`/worktree-close` cadence: rebase → push → hpc-ci → merge →
  pull → fanout → `/worktree-pop`. It is the "do everything from
  here to clean" command, and is the recommended path whenever the
  PR is ready and the secondary worktree is clean.
- `/worktree-pop` removes a drained secondary. `/worktree-merge-pr`
  invokes it internally at the end; you do not need to call it
  separately after a successful merge.

Typical lifecycle:
`push` → … work … → `commit` → `close` → **`merge-pr`** (replaces the
historical `merge_pr.sh + fanout + worktree-pop` triplet).

## Error recovery

- **Wrapper crashed mid-flow** (Ctrl-C, terminal closed, OOM): the
  state file persists. Re-invoke `/worktree-merge-pr <PR>` from the
  primary and it picks back up.
- **Operator pushed to the branch while the wrapper was running**:
  the next `git push --force-with-lease` will reject; the wrapper
  exits 40 with the diagnostic and recipe.
- **`hpc/post_pr_status.py` not authenticated on this host**: the
  helper warns and continues; the operator may need to post the
  status from a different host or trigger a manual CI run.
- **Worktree popped before the wrapper finished**: re-invoking with
  the PR number works — the early-out detects the merged PR and runs
  pull + fanout only.
