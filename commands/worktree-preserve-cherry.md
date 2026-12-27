Rescue **orphaned post-merge commits** on a secondary worktree's branch
*before* you `/worktree-pop`, by pushing them to a dedicated preservation ref
and emitting a paste-ready cherry-pick recipe. The heavy lifting lives in
`~/.claude/bin/worktree-preserve-cherry.sh`; this file is the contract the
assistant follows to invoke it and format its output.

`/worktree-preserve-cherry` is **safe/additive** — it only *pushes* a backup
ref. It never pops, merges, rebases, or deletes anything.

## Why this exists (read this — it's the whole point)

When a PR **squash-merges**, GitHub writes the branch's combined diff to `main`
as **one new commit that is NOT an ancestor of your branch**. Your secondary
worktree's branch still points at the *pre-squash* tip, so its history has
**diverged** from `main`.

Two consequences bite, in order:

1. **Any commit you add to the branch after the merge is an ORPHAN.** Its
   content is *not* in `main` (the squash captured only what existed at merge
   time). Examples: a follow-up doc fix, a "log these gaps" note, a quick
   addendum you made while wrapping up.
2. **`/worktree-pop` can delete the branch — and with it, the orphan.** The
   orphan lives *only* on that local branch ref; popping/deleting it loses the
   commit (recoverable from reflog only briefly, and never if the clone is
   removed).

And the trap that makes people lose the work: you **cannot** just merge or PR
the branch to land the orphan — because the branch squash-diverged, a PR would
**re-propose the entire already-merged PR**. The orphan must be **cherry-picked**
onto a *fresh `main`-based branch*. (See `/worktree-pick-cherry`.)

So the discipline is: **after a squash-merge, before a pop — preserve, then
cherry-pick.** This command is the "preserve" half.

## When to run it

In the secondary worktree, **after** its PR has merged and **before** you
`/worktree-pop`, *if* you committed anything on the branch after the merge.
(If you committed nothing post-merge, it reports `no-orphans` and you can pop
freely.) A good habit: run it unconditionally before every pop of a
merged-PR worktree — it's a no-op when there's nothing to rescue.

## Invocation

- `/worktree-preserve-cherry` — auto-detect the merged PR for the current
  branch (via `gh`), treat its merged head as the boundary, preserve commits
  after it.
- `/worktree-preserve-cherry --boundary <sha>` — when there's no PR or `gh`
  isn't available: commits *after* `<sha>` are the orphans.
- `/worktree-preserve-cherry --pr <N>` — force a specific PR as the boundary.
- `/worktree-preserve-cherry --dry-run` — detect + print the recipe, push
  nothing.

## What this command MUST do

1. **Run the helper in a single Bash call**, passing flags verbatim:
   ```
   bash ~/.claude/bin/worktree-preserve-cherry.sh [--pr N] [--boundary <sha>] [--dest <branch>] [--dry-run]
   ```
   It emits `KEY=VALUE` lines plus `ORPHANS_BEGIN/END` and
   `CHERRY_RECIPE_BEGIN/END` blocks. Do not issue other git commands.

2. **Format the report** from stdout:
   - `RESULT=no-orphans` → tell the user there's nothing after the merge
     boundary; **safe to `/worktree-pop`**. Stop.
   - `RESULT=preserved` → report `ORPHAN_COUNT`, the `ORPHANS` list (sha +
     subject), and `DEST_BRANCH` (where they're now backed up on the remote).
     Surface `PUSHED` (`yes` / `dry-run`). Then print the `CHERRY_RECIPE`
     block **verbatim** in a fenced code block — that's the user's copy-paste
     path to land the orphans after popping.
   - On exit 3 (`push failed`), relay the error and stop — nothing is
     preserved yet.

3. **Tell the user the next two steps explicitly:** (a) they may now
   `/worktree-pop`; (b) after popping, land the orphans with
   `/worktree-pick-cherry` (or the printed cherry-pick recipe).

## Output keys

`RESULT` (`preserved`/`no-orphans`), `BRANCH`, `HEAD`, `REMOTE`,
`DEST_BRANCH`, `PR`, `BOUNDARY`, `BOUNDARY_SOURCE`, `ORPHAN_COUNT`, `PUSHED`,
the `ORPHANS_BEGIN/END` list, and the `CHERRY_RECIPE_BEGIN/END` block.

## What this command MUST NOT do

- MUST NOT pop, merge, rebase, or delete anything (it only pushes a backup ref).
- MUST NOT open a PR from the preservation branch — it carries the diverged
  history and a PR would re-propose the whole merged PR. It exists only so the
  orphan commits survive a pop; landing them is a **cherry-pick**.
- MUST NOT suppress the cherry-pick recipe — that recipe is the deliverable.

## Relationship to other worktree commands

`push → commit → close → merge(PR) → **preserve-cherry** (if post-merge
commits exist) → pop → pick-cherry`. `/worktree-close` and
`/worktree-merge-pr` handle the *pre-merge* lifecycle; this pair handles the
*post-merge orphan* that neither covers.
