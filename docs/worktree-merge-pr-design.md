# `/worktree-merge-pr` — design sketch

Draft design for a new slash command in `~/.claude/bin/` that collapses
the multi-step "land a PR + clean up" cadence into a single invocation,
encoding the lessons learned during the 2026-05-28 substrate-fix arc.

**Status:** sketch (not implemented). Intended as the input to a future
build session.

**Related:** the [`/worktree-pop` enhancement][1] in the same session
already removed the `--force` requirement for squash-merged PRs by
teaching `worktree-status.sh` / `worktree-pop.sh` to recognize
`PR_STATE=MERGED` as equivalent to git-merged. This design extends the
ergonomic improvement upstream into the merge step itself.

[1]: ../bin/worktree-status.sh

---

## Goals

- Collapse the 12-step "land a PR + clean up" cadence into a single
  invocation.
- Encode the hard-won discoveries from the 2026-05-28 session:
  - CHANGELOG conflict shape (Keep-a-Changelog section interleaving)
  - SKIP_HPC_CI=1 + fresh-SUCCESS pattern for CHANGELOG-only rebases
  - post-pop pull + fanout sequence
- **Fail-safely:** any unanticipated state (non-CHANGELOG conflict,
  dirty worktree, CI red on real code change) results in clean
  operator handoff — never silently does the wrong thing.

## Non-goals

- Replace `gh pr merge`, `git rebase`, or `worktree-pop` (this is a
  thin orchestrator over them).
- Handle non-squash merge strategies (this project is squash-only;
  non-squash repos already pop without `--force` via the existing
  `MERGED_VERDICT=merged` path in `worktree-status.sh`).
- Auto-fix CI failures (any FAILURE → handoff).
- Project-agnostic. Assumes Pattern A′ structure (template file + spec
  file present) — same detection as `worktree-status.sh:108`.

## Surface

```bash
/worktree-merge-pr <N>           # by PR number (most common)
/worktree-merge-pr <basename>    # by worktree basename (PR# inferred from branch)
/worktree-merge-pr --dry-run …   # print plan, change nothing
```

Exit codes mirror `/worktree-pop`'s pattern:

| Exit | Reason | Operator action |
|---:|---|---|
| 0  | success | none (PR merged, worktree popped) |
| 10 | `REFUSE=not_primary` | `cd` into the primary clone first |
| 11 | `REFUSE=not_pattern_a` | this tool requires Pattern A′ semantics |
| 20 | `HANDOFF=rebase_conflict_unsupported` | CHANGELOG conflict shape not recognized, OR non-CHANGELOG file conflicts → resolve manually, then re-invoke |
| 21 | `HANDOFF=ci_red_after_rebase` | CHANGELOG-only rebase but CI somehow broke → investigate |
| 22 | `HANDOFF=ci_needs_real_rerun` | rebase touched code (not just CHANGELOG); wait for full CI cycle (or use `--background-poll`) |
| 30 | `HANDOFF=pr_not_mergeable` | PR has merge conflicts beyond CHANGELOG, branch protection refuses, etc. |

## Flow

```
┌─────────────────────────────────────────────────────────────────────┐
│ Pre-flight                                                          │
├─────────────────────────────────────────────────────────────────────┤
│ 1. assert primary cwd, Pattern A′ detected, gh authenticated        │
│ 2. resolve <N> → SHA, branch name, worktree path                    │
│ 3. assert worktree exists, IN_USE=0, DIRTY=0                        │
│    (handoff with `/worktree-status <name>` recipe if not)           │
└─────────────────────────────────────────────────────────────────────┘
                              │
┌─────────────────────────────▼───────────────────────────────────────┐
│ Sync + rebase                                                       │
├─────────────────────────────────────────────────────────────────────┤
│ 4. git fetch origin main                                            │
│ 5. detect mergeStateStatus:                                         │
│    - CLEAN          → skip rebase (PR already up-to-date)           │
│    - BEHIND         → continue to rebase                            │
│    - DIRTY          → exit 30 (genuine merge conflict)              │
│    - BLOCKED on CI  → exit 22 (real failure, not flake)             │
│ 6. git -C <secondary> rebase main                                   │
│    - if CHANGELOG.md is the ONLY conflicting file AND               │
│      the conflict shape is recognized (Added/Changed/Fixed          │
│      interleaving) → apply auto-resolve merge driver                │
│    - otherwise → exit 20 with conflict surface for operator         │
└─────────────────────────────────────────────────────────────────────┘
                              │
┌─────────────────────────────▼───────────────────────────────────────┐
│ Re-CI decision                                                      │
├─────────────────────────────────────────────────────────────────────┤
│ 7. diff pre-rebase tree vs post-rebase tree (excluding CHANGELOG):  │
│    - empty → CHANGELOG-only rebase                                  │
│       → SKIP_HPC_CI=1 git push --force-with-lease origin <branch>   │
│       → post fresh hpc-ci SUCCESS via post_pr_status.py             │
│       → continue                                                    │
│    - non-empty → real code change in rebase                         │
│       → git push --force-with-lease origin <branch>                 │
│         (auto-fire fires hpc-ci)                                    │
│       → poll status every 60s until SUCCESS or FAILURE (timeout    │
│         configurable, default 20 min)                               │
│       → SUCCESS: continue                                           │
│       → FAILURE: exit 21 with link to failed run                    │
│       → TIMEOUT: exit 22 with link to in-flight run                 │
└─────────────────────────────────────────────────────────────────────┘
                              │
┌─────────────────────────────▼───────────────────────────────────────┐
│ Merge + finalize                                                    │
├─────────────────────────────────────────────────────────────────────┤
│ 8.  gh pr ready <N> (idempotent)                                    │
│ 9.  gh pr merge <N> --squash --delete-branch                        │
│ 10. git pull origin main (on primary)                               │
│ 11. if hpc/fanout_main.sh present → bash hpc/fanout_main.sh --now   │
│ 12. /worktree-pop <basename>                                        │
│     (no --force needed thanks to the 2026-05-28 enhancement)        │
└─────────────────────────────────────────────────────────────────────┘
```

## CHANGELOG auto-merge logic (load-bearing)

After `git rebase` returns conflict on `CHANGELOG.md` (and **only**
`CHANGELOG.md`):

```python
# pseudo-code
read CHANGELOG.md
locate conflict markers <<<<<<< / ======= / >>>>>>>
parse HEAD block + branch block (text between markers)

# Recognized shape: each block is a contiguous span of ### sections
# (### Added | ### Changed | ### Fixed | ### Deprecated | ### Removed |
#  ### Security) with optional blank lines between sections.

if both blocks parse as `[(### Section, [entries])]`:
    merge entries:
      Added → Changed → Deprecated → Removed → Fixed → Security
    (entries within a section preserved in original order;
     both blocks' entries kept, dedup on exact-string match)
    write resolved file
    git add CHANGELOG.md
    git rebase --continue
else:
    bail with operator-handoff message + raw conflict markers
```

This handles 100% of the conflicts hit in the 2026-05-28 session's 5
rebases. Any other shape (e.g., both branches edited the same `### Fixed`
entry's body, or the conflict spans content outside any `### ` block)
bails to operator.

## Operator handoff messages

Each non-zero exit emits a parseable `HANDOFF=<reason>` line + a copy-
pasteable command for the operator's next step. Same convention as
`/worktree-pop`'s `REFUSE=<reason>` / `NEXT_CMD=...`.

Example for exit 20:

```
HANDOFF=rebase_conflict_unsupported
PR=55
BRANCH=feature/dual-arousal-representation
WORKTREE=~/PycharmProjects/analytic_signal_sst-feature-dual-arousal-representation
CONFLICTING_FILES_BEGIN
src/analytic_signal_sst/spinor_io.py
CONFLICTING_FILES_END
RECIPE:
  cd <WORKTREE>
  # resolve conflicts manually, then:
  git rebase --continue
  cd <PRIMARY>
  /worktree-merge-pr 55      # retry from sync+rebase step
```

Example for exit 21:

```
HANDOFF=ci_red_after_rebase
PR=55
SHA=<new-sha-after-rebase>
RUN_URL=https://github.com/<org>/<repo>/pull/55/checks?check_run_id=<id>
RECIPE:
  # Investigate the failed CI run:
  open <RUN_URL>
  # Fix the failure, push the fix, then:
  /worktree-merge-pr 55      # retry
```

## Open questions / risks

1. **CI poll loop blocking vs backgrounding.** In step 7's non-empty
   case, polling until CI completes can take 10-20 min. Should the
   wrapper block the operator's terminal or run in the background?
   **Recommendation:** background it; print a status URL + a recipe to
   reinvoke `/worktree-merge-pr <N>` later (idempotent — second
   invocation skips to step 8 if CI is now green).

2. **Race: main moves between rebase and `gh pr merge`.** Another PR
   could land in the seconds between our rebase and our merge attempt.
   GitHub will then refuse with mergeStateStatus=BEHIND again.
   **Recommendation:** retry the rebase+merge cycle once; bail on
   second failure with HANDOFF.

3. **`hpc/fanout_main.sh` itself fails.** Today's CHPC-rejected-push
   was a real bug at one point. Should fanout failure abort the pop?
   **Recommendation:** no — the launchd-driven retry will catch up.
   Log + warn but proceed to pop.

4. **`--dry-run` semantics.** Should it actually do the local rebase
   to detect conflicts? Yes — that's the main value. **Recommendation:**
   use a temporary worktree or test branch to avoid mutating the real
   secondary worktree.

5. **Idempotency.** Operator runs `/worktree-merge-pr <N>` twice
   (e.g., after a CI-poll background return). Second invocation should
   detect PR is already MERGED via GitHub state and skip to step 10
   (pull + fanout + pop). Easy to implement; just check `gh pr view`
   early.

6. **Multi-PR atomic landings.** Out of scope — one PR at a time.

7. **Worktree of the PR's secondary not present.** Edge case: operator
   ran `/worktree-pop` already, then realized PR isn't merged yet.
   **Recommendation:** REFUSE=worktree_missing with recipe to recreate
   via `/worktree-push`.

## Testing plan

Three test cases that mirror the 2026-05-28 session's patterns:

| # | Scenario | Setup | Expected outcome |
|---:|---|---|---|
| 1 | Happy path: CHANGELOG-only rebase | Rebase target where main has only added to CHANGELOG; branch's content untouched by main | Wrapper succeeds end-to-end. SKIP_HPC_CI=1, fresh SUCCESS posted, PR merged, worktree popped without --force. |
| 2 | Real code conflict | Rebase target where main and branch both edit `hpc/push.sh` | Wrapper exits 20 (HANDOFF=rebase_conflict_unsupported); the file isn't CHANGELOG.md. Operator resolves manually + reinvokes. |
| 3 | CI fails on rebased SHA | Rebase touches real code; CI fails on the new SHA | Wrapper exits 21 with link to failed run. |

Each can be tested against a real PR (next time one comes up) or
simulated by force-pushing a test branch with known state.

## Scope of change

Two files would be added to `~/.claude/`:

- `~/.claude/bin/worktree-merge-pr.sh` — the implementation
- `~/.claude/commands/worktree-merge-pr.md` — the slash-command
  contract (operator-facing docs + invocation rules), matching the
  format of `~/.claude/commands/worktree-{push,pop,status,commit,close}.md`

No project-side changes required. No interaction with
`.gitconfig`, `~/.ssh/config`, conda envs, or any per-project file
beyond reading state.

## Implementation notes for the future build session

- Reuse the PR-state probe pattern from `worktree-status.sh:107-130`
  verbatim (already-tested).
- Reuse the SKIP_HPC_CI=1 + post_pr_status.py invocation pattern
  established in the 2026-05-28 session (PRs #58/#57/#59/#55).
- Reuse the `bash hpc/fanout_main.sh --now` detection pattern (just
  check for the file's presence under `<primary>/hpc/`).
- The CHANGELOG auto-merge driver could be implemented in pure bash
  (sed/awk) or as a small Python helper. Python is probably cleaner
  given the parser logic. Tradeoff: bash keeps everything inline in
  the shell script; Python adds a sibling file (`worktree-merge-pr-changelog.py`).
- For backgrounded CI polling: use `nohup` + a state file under
  `~/.claude/state/worktree-merge-pr/<PR>.json` so re-invocation can
  pick up where it left off.

---

*Sketch authored 2026-05-28 (post-PR-#55 merge), as a follow-up to the
`/worktree-pop` `PR_STATE=MERGED` enhancement. Awaiting operator review
before implementation.*
