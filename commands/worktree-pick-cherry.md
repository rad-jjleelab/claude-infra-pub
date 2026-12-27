Land **preserved orphan commits** onto a fresh `main`-based branch by
cherry-picking them — the safe completion of `/worktree-preserve-cherry` after
a `/worktree-pop`. The heavy lifting lives in
`~/.claude/bin/worktree-pick-cherry.sh`; this file is the contract the
assistant follows to invoke it and format its output.

## Why a dedicated command (not just `git cherry-pick`)

After a squash-merge the orphan's branch **diverged** from `main`, so the
orphan must be replayed onto a branch freshly based on `main` — never merged
(a merge/PR would re-propose the whole already-merged PR). The mechanics are
simple but **error-prone**: pick onto the wrong base and you re-propose merged
work; and because `main` may have moved under the orphan, the cherry-pick can
**conflict**. This command fixes the base correctly and **fails safe on
conflict** — it records which commit and files clashed, **aborts to a clean
tree** (no half-applied state, no stray branch), and emits manual-resolution
guidance, rather than leaving you stranded mid-pick.

## When to run it

From the **primary clone on `main`** (or any clean clone), **after**
`/worktree-pop`, to land the commits that `/worktree-preserve-cherry` parked on
a preservation ref. Use the orphan SHAs / `DEST_BRANCH` it printed.

## Invocation

- `/worktree-pick-cherry --orphans "<sha> [<sha> ...]"` — cherry-pick those
  commits onto `origin/main` (the common case; SHAs come from
  `/worktree-preserve-cherry`'s `ORPHANS` output).
- `/worktree-pick-cherry --from <preservation-branch> --boundary <sha>` —
  compute the orphans as `<boundary>..<preservation-branch>` and pick them.
- Options: `--onto <base>` (default `origin/main`), `--new-branch <name>`
  (default derived), `--remote <name>` (default `origin`).

## What this command MUST do

1. **Run the helper in a single Bash call**, flags verbatim:
   ```
   bash ~/.claude/bin/worktree-pick-cherry.sh --orphans "<sha> ..." [--onto <base>] [--new-branch <name>]
   ```
   It fetches the base, creates a fresh branch off it, and cherry-picks. It
   emits `KEY=VALUE` plus a `NEXT_STEPS_BEGIN/END` (success) or
   `MANUAL_RECIPE_BEGIN/END` (conflict) block.

2. **Format by exit code:**
   - **exit 0 / `RESULT=picked`** → report `NEW_BRANCH`, `ONTO`, `PICKED`
     count. Print the `NEXT_STEPS` block (push + `gh pr create`) verbatim — the
     orphans are now a normal PR-able branch off `main`.
   - **exit 5 / `RESULT=conflict`** → the cherry-pick conflicted and was
     **aborted to a clean state** (no branch left behind). Relay
     `CONFLICT_SHA`, `CONFLICT_FILES`, and the `MANUAL_RECIPE` verbatim so the
     user can resolve by hand. Do **not** retry blindly.
   - **exit 3** (`working tree not clean`) → tell the user to commit/stash
     first; this command needs a clean tree.
   - **exit 4** (`branch exists`) → ask for a different `--new-branch`.
   - **exit 2** (usage) → relay (needs `--orphans`, or `--from` + `--boundary`).

3. After a clean pick, remind the user to delete the preservation ref once the
   new PR lands (`git push <remote> --delete <preservation-branch>`).

## Output keys

Success: `RESULT=picked`, `NEW_BRANCH`, `ONTO`, `PICKED`, `NEXT_STEPS_*`.
Conflict: `RESULT=conflict`, `NEW_BRANCH`, `ONTO`, `PICKED_BEFORE_CONFLICT`,
`CONFLICT_SHA`, `CONFLICT_FILES`, `MANUAL_RECIPE_*`.

## What this command MUST NOT do

- MUST NOT merge or rebase the diverged source branch — only cherry-pick the
  named commits onto a fresh base.
- MUST NOT leave a half-applied cherry-pick or a stray branch on conflict —
  the helper aborts to a clean state; honor that and surface the manual recipe.
- MUST NOT run on a dirty tree (the helper refuses with exit 3).

## Relationship to other worktree commands

The completion of `/worktree-preserve-cherry`. Full post-merge flow:
`merge(PR) → /worktree-preserve-cherry (in the secondary) → /worktree-pop →
/worktree-pick-cherry (in the primary)`.
