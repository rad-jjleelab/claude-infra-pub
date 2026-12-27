Safely remove a secondary git worktree previously created by
`/worktree-push`, provided no uncommitted or unmerged work would be lost.
The heavy lifting lives in `~/.claude/bin/worktree-pop.sh`; this file is
the contract the assistant follows to invoke the script and format its
output for the user.

## Project-local Pattern A behavior (2026-05-24+)

If the current repo has `.github/PULL_REQUEST_TEMPLATE.md` AND a
`specs/infrastructure/SPEC_development_workflow.md`, the following
additional gate applies (Pattern A — every feature ships via PR):

**Refuse to pop when the worktree's branch has an open, unmerged PR.**
Before invoking the helper script, run:

```
gh pr view <branch> --json state,mergedAt 2>/dev/null
```

- If `state == "OPEN"` and `mergedAt == null`: REFUSE with a one-line
  diagnostic citing the PR URL and `SPEC_development_workflow.md` §3.
  The operator either marks the PR as ready and squash-merges (then
  pop) OR supplies `--abandon` (which closes the PR with a comment and
  proceeds to remove the worktree).
- If `state == "MERGED"` or the PR doesn't exist: proceed normally
  (the helper script's own dirty-tree / unpushed-commits checks remain
  the load-bearing safety net).
- If `gh` is unavailable / the repo has no GitHub remote: proceed
  normally and emit a one-line note that the Pattern A PR gate was
  skipped.

The `--abandon` flag's existing semantics ("skip unmerged/un-pushed
checks") gain a Pattern A side effect: if a PR is open, abandoning the
worktree ALSO closes the PR with a comment of the form "Closed via
`/worktree-pop --abandon` — work intentionally discarded."

Repos WITHOUT the SPEC and template get the original behavior unchanged.

## Invocation

**This command MUST be run from the primary worktree.** Running from
inside a secondary is refused by the helper script — removing a worktree
while it is this session's CWD would wedge the session. Close the
secondary Claude Code session first, then run pop from the primary.

- `/worktree-pop` — auto-picks the only secondary if exactly one exists.
- `/worktree-pop <name>` — target by directory basename OR by branch name.
- `/worktree-pop <name> --abandon` — skip unmerged/un-pushed checks (but
  dirty tree still blocks unless combined with `--force`).
- `/worktree-pop <name> --keep-branch` — remove directory, keep branch
  (useful if you intend to merge later).
- `/worktree-pop <name> --force` — overrides every blocker.

## What this command MUST do

1. **Run the helper script in a single Bash call.** Pass positional args
   and flags through verbatim:
   ```
   bash ~/.claude/bin/worktree-pop.sh [<name>] [--abandon|--keep-branch|--force]
   ```
   The script emits `KEY=VALUE` lines on stdout and distinguishes success
   from refusal via exit code. Do not issue any other git commands.

2. **Format the user-facing report** by parsing the script's stdout.
   Exactly one `Bash()` call should appear in the TUI.

   ### Exit 0 — success

   Keys: `RESULT=success`, `REMOVE_MODE`, `TARGET_PATH`, `TARGET_BRANCH`,
   `BRANCH_STATUS`, `PRIMARY`, `FAST_PATH`, `RESCUE_REF`, `RESCUE_SHA`,
   `CLONED_ENV`, `CLONED_ENVS`.

   Report:
   - "Removed: `<TARGET_PATH>`" (or "Path was already missing — metadata
     pruned" when `REMOVE_MODE=path_missing_pruned`)
   - "Branch: deleted" / "retained" / "retained due to error" per
     `BRANCH_STATUS`
   - If `RESCUE_REF` is non-empty, report the rescue-ref safety net on
     its own line so the user knows recovery is possible:

     > Rescue ref: `<RESCUE_REF>` → `<RESCUE_SHA>`. Recover with
     > `git branch recovered-<basename> <RESCUE_REF>`. Delete later with
     > `git update-ref -d <RESCUE_REF>`.

     Rescue refs live outside the reflog namespace, so they survive
     `git gc`. Treat them as disposable but durable.
   - **If `CLONED_ENV` is non-empty**, render a cleanup-hint block. This
     is the symmetric counterpart of the env-clone block emitted by
     `/worktree-push`:
     ```
     # Cleanup also: a conda env matching the worktree basename was
     # detected. Remove it once you have no more sessions using it.
     conda env remove -n <CLONED_ENV>
     ```
   - **If `CLONED_ENVS` is non-empty** (comma-separated list of multiple
     candidates), render the list as ambiguous and ask the operator to
     pick which to remove:
     ```
     # Cleanup hint: multiple conda envs match the worktree basename
     # pattern (-<TARGET_BASENAME>). Pick the one you cloned for this
     # worktree and remove it:
     #   conda env remove -n <one of: env1, env2, ...>
     ```
   - **If both `CLONED_ENV` and `CLONED_ENVS` are empty**, omit the
     cleanup-hint block entirely. (Either no env was cloned, or `conda`
     is not installed on this machine — both are silent skips.)
   - One-line confirmation the primary CWD (`PRIMARY`) is unchanged.
   - If `FAST_PATH=1`, mention "zero-commit fast path fired" so the user
     knows nothing could have been lost.

   ### Exit 0 — nothing to pop

   Key: `RESULT=nothing_to_pop`. Report one sentence and stop.

   ### Exit 10 — not primary

   Keys: `REFUSE=not_primary`, `CURRENT_CWD`, `PRIMARY`.

   Report exactly one line, verbatim structure:

   > Run `/worktree-pop` from the primary worktree at `<PRIMARY>`.
   > Close this session first if you launched it from a secondary.

   Do nothing else.

   ### Exit 11 — ambiguous (multiple secondaries, no name)

   Keys: `REFUSE=ambiguous`, `DEFAULT_BRANCH`, and a `TABLE_BEGIN` …
   `TABLE_END` block. Each table row has the shape:
   `basename|branch|on_disk|dirty_count|unmerged_count|upstream`

   Report: refuse with a rendered markdown table that maps those columns
   to user-friendly labels, followed by a one-line prompt asking the user
   to re-invoke with a `<name>`.

   ### Exit 12 — no match

   Keys: `REFUSE=no_match`, `REQUESTED`, table of available secondaries.

   Report: "No secondary matches `<REQUESTED>`. Available:" then the table.

   ### Exit 13 — blockers

   Keys: `REFUSE=blockers`, `TARGET_PATH`, `TARGET_BRANCH`, `BLOCKERS`
   (space-separated tokens like `dirty in_use:2 session_lock unmerged:3
   unpushed:1`), and optionally `DIRTY_FILES_BEGIN`/`END`,
   `IN_USE_PROCS_BEGIN`/`END` blocks, and a `SESSION_LOCK=…` line. Each
   `IN_USE_PROCS` line has the shape `PID|COMMAND`.

   Report each blocker with its remediation:
   - `dirty` → "commit or stash files first, or pass `--force`"; list
     files if present.
   - `in_use:N` → "N process(es) still have the worktree directory
     open (likely an IDE, terminal, or Claude session). Close them and
     retry, or pass `--force`." List the attached PIDs/commands if the
     `IN_USE_PROCS` block is present. This blocker overrides the zero-
     commit fast path — `in_use` is a live-user signal that no git
     state can reveal, so we refuse even when git-tracked state is
     clean.
   - `session_lock` → "a live Claude session still owns this worktree
     (per `worktree-session-lock.sh`; see the `SESSION_LOCK=` line for its
     `session=`/`pid=`). Close that session first, then retry; `--force`
     overrides. Deterministic complement to `in_use` — it catches the owning
     session even when lsof can't see an open file under the path."
   - `unmerged:N` → "merge into default branch first, pass `--keep-branch`
     to retain, or `--force` to discard"
   - `unpushed:N` → same options.

   ### Exit 14 — git worktree remove failed

   The script's stderr carries git's message. Relay it and suggest
   `--force` if it mentions modified/untracked files.

## What this command MUST NOT do

- MUST NOT issue git commands outside `~/.claude/bin/worktree-pop.sh`
  (one Bash call total).
- MUST NOT `cd` into any worktree.
- MUST NOT push, fetch, or do any network I/O.
- MUST NOT `rm -rf` any worktree — the script uses `git worktree remove`
  exclusively.

## Error recovery

- If a lock file blocks the op, the script exits 14 with git's own
  message. Suggest `lsof +D "$TARGET_PATH"` to find the offending
  process.
- If the directory vanished mid-run, the script's path-missing shortcut
  already handles it via `git worktree prune`; no special recovery needed.
