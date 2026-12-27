Pre-flight a **secondary** git worktree for handoff to the primary — verify
it is clean, gate-clean, and that the primary is quiescent — then emit a
paste-ready close → merge → pop recipe. The heavy lifting lives in
`~/.claude/bin/worktree-close.sh`; this file is the contract the assistant
follows to invoke the script and format its output.

`/worktree-close` is **read-only**. It never merges, pops, pushes, commits,
or mutates the index/working tree. The honest constraint it is built around:
a secondary-side command *cannot* finish the job — merging needs a quiescent
primary plus human conflict judgment, and popping needs the secondary's
session closed. So this command's value is catching, *before* the merge,
everything that otherwise surfaces only after it.

## Invocation

**Run from inside the SECONDARY worktree being closed.** The helper refuses
when run from the primary worktree (exit 10) — not because it is dangerous
there, but because the report would be degenerate (an empty conflict surface
that could be misread as "no conflicts").

- `/worktree-close` — pre-flight the current secondary worktree.
- `/worktree-close --skip-gate` — skip the step-2 pre-push gate dry-run
  (it runs the project's full pre-push hook and can take minutes).
- `/worktree-close --quiet-mins=N` — set the primary "quiescent" commit-age
  threshold (default 10 minutes).
- `/worktree-close --reap-shells` — **list** leftover shell processes whose
  cwd is this worktree (these hold `lsof` handles that later trip the `IN_USE`
  guard in `/worktree-pop` and `/worktree-merge-pr`). DRY — kills nothing.
- `/worktree-close --reap-shells=<pid,pid>` — **stop** exactly those PIDs
  (SIGTERM→grace→SIGKILL). Only ever pass PIDs the operator approved from a
  prior `--reap-shells` listing.

### `--reap-shells` two-phase contract (operator-confirmed; never auto-kill)

Killing processes is destructive, so this is a **mutating** opt-in (the default
`/worktree-close` stays read-only). The flow you MUST follow:

1. Run `--reap-shells` (DRY). Parse the `REAP_CANDIDATES_BEGIN … END` block
   (`PID|comm|state|etime|cwd` per line) and `REAP_CANDIDATE_COUNT`.
2. If count is 0, report that (and surface `REAP_NOTE` — typically the only
   holder is the editor/LSP, which is **not** a shell and needs `⌘Q`, not a
   reap). Stop.
3. If count > 0, **show the candidates to the operator and ask which to stop**
   (use AskUserQuestion or an explicit confirm). A long-idle shell may still be
   a deliberate background job — never assume "idle" means "safe to kill."
4. Only after approval, re-invoke `--reap-shells=<approved-pids>` and report the
   `REAP_RESULT_BEGIN … END` block (`PID|outcome|detail`; outcomes:
   `terminated`/`killed`/`gone`/`refused`/`failed`).

The helper independently re-validates every PID before signalling: it refuses
any PID in this session's own process ancestry (`refused|own-session-ancestry`),
any non-shell (`refused|not-a-shell(...)` — this is why an editor `Code Helper`
is never reaped), and any shell whose cwd left the worktree. So a stale/incorrect
PID list cannot cause collateral damage. **Reaping shells does NOT release the
VS Code LSP/file-watcher handle** — that still needs `⌘Q` (see
`docs/known_issues.md`).

## What this command MUST do

1. **Run the helper script in a single Bash call**, passing flags verbatim:
   ```
   bash ~/.claude/bin/worktree-close.sh [--skip-gate] [--quiet-mins=N] [--reap-shells[=<pids>]]
   ```
   The script emits `KEY=VALUE` lines and `…_BEGIN`/`…_END` blocks on stdout,
   and signals refusal/failure via exit code. Do not issue any other git
   commands. Note step 2 may run for minutes (it runs the project's pre-push
   gate) unless `--skip-gate` is passed — tell the user it is working.

2. **Format the user-facing report** by parsing stdout.

   ### Exit 10 — refused (run from primary)
   Keys: `REFUSE=primary`, `CURRENT`, `PRIMARY`. Report exactly one line:
   > `/worktree-close` runs inside a secondary worktree; you are in the
   > primary (`<PRIMARY>`). There is nothing to close here.
   Do nothing else.

   ### Exit 1 — cannot run
   `ERROR=not_a_worktree` → report "not inside a git worktree." `ERROR=bad_flag`
   (+ `BAD_FLAG`) → report the rejected flag and the valid flag list.

   ### Exit 0 — report emitted
   Top-level keys: `WT_PATH`, `PRIMARY`, `BRANCH`, `TIP`, `DEFAULT_BRANCH`,
   `MERGE_BASE`, `VERDICT` (`ready_for_handoff` | `blocked`), and `BLOCKERS`
   (space-separated tokens, only when blocked).

   Render five sections, each with a status glyph (✅ pass / ⚠️ attention /
   ❌ blocker):

   - **1 — Clean.** `CLEAN`, `DIRTY_COUNT`, `DIRTY_FILES_BEGIN…END`. If dirty,
     this is a `dirty` blocker → tell the user to commit via `/worktree-commit`
     (or `git restore`/`git stash`). A common *benign* dirty case is a single
     hook-generated auto-bump artifact (e.g. a one-line `SPEC_*security*.md`
     count change left staged) — if the dirty list looks like only that,
     surface it as "likely the auto-bump orphan; clear with
     `git restore --staged <file>`" rather than as real lost work. **Never
     un-stage or discard anything yourself** — report the command, let the
     operator run it.

   - **2 — Pre-push gate.** `GATE_RESULT` ∈ {`pass`, `fail`, `skipped`,
     `no_project_gate`}. On `fail` it is a `gate_fail` blocker — point the
     user at `GATE_LOG` (the captured hook output). **Attribute the failure
     before assigning the fix:** a `gate_fail` does not by itself mean the
     branch introduced it. The branch is built on the default branch, so a
     failure already present there is *inherited*, not branch-introduced.
     Have the user check whether the failing items reproduce on the default
     branch (or pre-date the branch's merge base) — if so the fix belongs on
     the **default branch**, independently of this handoff; only a
     branch-introduced failure must be fixed **on the branch, before the
     merge**. `skipped` → note the gate was not run (`--skip-gate`).
     `no_project_gate` → the repo has no pre-push hook; step 2 could not
     verify anything.

   - **3 — Conflict surface.** `CONFLICT_SURFACE_COUNT` +
     `CONFLICT_SURFACE_BEGIN…END`. Present these as **"files that *may*
     conflict"** — they are files changed on both the branch and the default
     branch since the merge base; non-overlapping edits to such a file still
     auto-merge cleanly. This is a heads-up for the human merger, never a
     blocker.

   - **4 — Primary quiescence.** `PRIMARY_BRANCH`, `PRIMARY_DIRTY_COUNT`,
     `PRIMARY_AHEAD_ORIGIN`, `PRIMARY_BEHIND_ORIGIN`,
     `PRIMARY_LAST_COMMIT_AGE_MIN`, `PRIMARY_QUIESCENT`. Quiescence gates
     **only on active-session signals**: if `PRIMARY_QUIESCENT=0` it is a
     `primary_not_quiescent` blocker — name the specific reason(s): not on
     the default branch, uncommitted changes, or a commit newer than the
     threshold (each indicates another session may be live in the primary
     clone). `PRIMARY_AHEAD_ORIGIN` / `PRIMARY_BEHIND_ORIGIN` are reported
     as **informational sync-state, never a blocker** — a worktree handoff
     (merge + pop) is purely local and does not require the primary to be
     pushed or up-to-date with origin; pushing is an orthogonal decision.
     State that ahead/behind are relative to the *last-fetched* origin and
     may be stale.

   - **5 — Commits to merge.** `UNMERGED_COUNT` + `UNMERGED_COMMITS_BEGIN…END`.

   - **6 — Pattern A PR + hpc-ci pre-flight.** Present only when the script
     emits `PATTERN_A=1`. Keys: `PR_NUMBER`, `PR_STATE` (`OPEN`/`CLOSED`/
     `MERGED`), `PR_URL`, `HPC_CI_STATE` (`SUCCESS`/`PENDING`/`FAILURE`/
     `n/a`). Surface the PR URL + hpc-ci state inline; they drive the
     handoff block's recipe below.

   ### The handoff block

   After the five (or six) sections, emit a fenced, paste-ready recipe. The
   script's `NEXT_STEPS` value carries the exact command(s) for the current
   doctrine; surface that verbatim. **Phrase it as a pre-flight result,
   never as clearance to auto-merge** — conflict resolution stays a human
   judgment call.

   - When `VERDICT=ready_for_handoff` AND `PATTERN_A=1`:
     The recipe varies by `HPC_CI_STATE`. The script's `NEXT_STEPS` line
     already encodes the right form; render it inside a fenced block:
     ```
     <NEXT_STEPS value>
     /worktree-pop <basename>             # after the merge lands on main
     ```
     Examples of what `NEXT_STEPS` may carry:
     - `bash scripts/merge_pr.sh <PR>` — when `HPC_CI_STATE=SUCCESS`.
     - "wait for hpc-ci on PR #<N>, then bash scripts/merge_pr.sh <PR>"
       — when `HPC_CI_STATE=PENDING`.
     - "fix hpc-ci failure on PR #<N>, then re-run bash hpc/ci_pr.sh <BRANCH>"
       — when `HPC_CI_STATE=FAILURE`.
     - "run bash hpc/ci_pr.sh <BRANCH>, then bash scripts/merge_pr.sh <PR>"
       — when `HPC_CI_STATE=n/a` (PR open but no hpc-ci status yet).
     - "git push origin <BRANCH> && gh pr create --draft …" — when no PR
       exists.

     If the conflict surface (section 3) was non-empty, add: "Section 3
     listed N file(s) that may conflict — `gh pr view <PR>` shows mergeability."

   - When `VERDICT=ready_for_handoff` AND `PATTERN_A=0` (legacy / non-PR repos):
     ```
     /worktree-status <basename>          # confirm drain-readiness
     git merge --no-ff <BRANCH>           # resolve conflicts by hand if any
     /worktree-pop <basename>
     ```

   - When `VERDICT=blocked`: list each blocker from `BLOCKERS` with its
     remediation (per sections 1/2/4 above) and state plainly that the
     handoff is **not** ready. Do not print the merge recipe as actionable.

## What this command MUST NOT do

- MUST NOT issue git commands outside `~/.claude/bin/worktree-close.sh`
  (one Bash call total).
- MUST NOT `cd` anywhere.
- MUST NOT merge, pop, push, fetch, commit, or stage/un-stage anything —
  the helper is read-only and the assistant must not "finish the job" by
  hand. Conflict resolution and the pop are deliberately left to a human on
  a quiescent primary.
- MUST NOT present an all-green pre-flight as "safe to merge." It means
  "ready to hand off"; the merge itself still needs human conflict judgment.

## Relationship to other worktree commands

- `/worktree-push` creates a secondary worktree.
- `/worktree-commit` commits work-in-progress inside a secondary.
- `/worktree-close` (this command) pre-flights a secondary for handoff —
  run it in the secondary when its work is done.
- `/worktree-status` reports drain-readiness from the primary.
- `/worktree-pop` removes a drained secondary from the primary.

Typical lifecycle: `push` → … work … → `commit` → **`close`** → (close the
secondary session) → `status` → `merge` → `pop`.
