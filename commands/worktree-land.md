Land the **current secondary worktree's** pull request from *inside* that
worktree — squash-merge it, fan out `main` to the HPC remotes, clean up the
squash-merge side-effects, and leave the worktree on a fresh branch ready for
the next increment. The heavy lifting lives in `~/.claude/bin/worktree-land.sh`;
this file is the contract the assistant follows to invoke the script and format
its output.

This is the **secondary-vantage** complement to `/worktree-merge-pr` (which runs
from the **primary**). Use `/worktree-land` when you are actively working in a
secondary worktree, have opened its PR with `/worktree-pr`, and want to land your
own checkpoint and keep iterating — without switching terminals to the primary.

## Why a secondary-run landing command exists

A squash-merge **orphans the source branch** (the squashed commit on `main` is
not an ancestor of the feature branch). That branch is checked out **in the
secondary** — so only a command running *inside* the secondary can switch it onto
a fresh branch off the new `main` and delete the orphan. `/worktree-merge-pr`,
running from the primary, cannot touch another worktree's checked-out branch.
`/worktree-land` closes that gap and, in one call, handles every side-effect that
otherwise has to be done by hand:

| Side-effect of a squash-merge | What `/worktree-land` does |
|---|---|
| Orphaned local feature branch | switches this worktree to `<branch>-cont{n}` (n = continuations so far; or a name you pass) off the new `origin/<default>`, then force-deletes the orphan |
| Stale branch tip on the HPC bare repos (`chpc`/`ris`) → future `ci_pr.sh` non-fast-forward rejection | best-effort `git push <remote> :<branch>` to delete it |
| Advancing `main` without clobbering the primary's working tree | delegates to the project's worktree-aware `hpc/fanout_main.sh` (fetch-only from this vantage) |
| Fanout `reset --hard` on the HPC checkout while a job runs | optional pre-gate on a project-provided `hpc/fanout_guard.sh` (defers fanout when unsafe) |

It never rebases (so a live session here is safe), never touches the primary's
working tree, and never pops the worktree — `/worktree-pop` from the primary
remains the eventual teardown.

## Project-local Pattern A′ requirement

The wrapper REFUSES (exit 11, `REFUSE=not_pattern_a`) unless the repo carries
BOTH `.github/PULL_REQUEST_TEMPLATE.md` and
`specs/infrastructure/SPEC_development_workflow.md`. Squash-merge is the only
supported strategy. Non-Pattern-A′ repos should use `gh pr merge` directly.

## Invocation

- `/worktree-land` — merge the current branch's PR, fanout, clean up, switch to
  `<branch>-cont{n}` (`-cont1`, `-cont2`, …; a legacy `-cont-cont-…` tail collapses into the count).
- `/worktree-land <next-branch>` — same, but name the fresh branch explicitly
  (must be a valid `feature/|fix/|experiment/|chore/` name and not already exist).
- `/worktree-land --no-switch` — leave HEAD on the (now-orphaned) merged branch
  and print the switch recipe instead of auto-switching.
- `/worktree-land --force-fanout` — fan out even if `hpc/fanout_guard.sh` reports
  unsafe (use only when you know no array job is reading the HPC checkout).
- `/worktree-land --keep-remote-branch` — do not delete the stale `chpc`/`ris`
  bare-repo branch tips.
- `/worktree-land --no-admin-docs` — disable the docs-only admin-merge fast-path
  (force the standard `hpc-ci`-green gate even for a docs-only PR).
- `/worktree-land --no-admin-stale-base` — disable the stale-docs-base fast-path
  (force a rebase + re-CI even when only documentation moved the base).
- `/worktree-land --dry-run` — print the plan and a `WOULD_BLOCK` summary; mutate
  nothing. Safe anywhere.
- `/worktree-land --help` — usage block.

Flags compose (e.g. `feature/next-thing --force-fanout`).

## Docs-only admin-merge fast-path (Pattern A′ docs policy)

When the net delta vs the merge target is **documentation only** AND a
**self-contained secret scan** of that delta is clean, the helper admin-merges
(`gh pr merge --squash --admin`), **bypassing the `hpc-ci`-green and
branch-up-to-date gates**. Docs need only the secret gate, not the test suite —
and admin-merge is immune to the "up-to-date vs an actively-advancing `main`"
race that repeatedly resets a docs PR. The helper reports this via
`DOCS_ONLY=1`, `MERGE_MODE=admin_docs`, `SECRET_SCAN=clean`.

The **secret scan is load-bearing** and self-contained (land does not trust a
push-time scan — `worktree-pr` pushes with `SKIP_HPC_CI=1`, which skips the
pre-push docs secret scan; the authoritative gate is `pre-commit`, which land
cannot verify after the fact). It delegates to `hpc/docs_secret_scan.sh` if
present, else runs `gitleaks` over the delta. Outcomes:
- clean → admin-merge proceeds (`SECRET_SCAN=clean`).
- a secret is found → **`REFUSE=secret_detected` (exit 23)**; nothing is merged.
- no scanner available → the admin bypass is declined (`SECRET_SCAN=unavailable`)
  and the standard `hpc-ci`-green gate applies.

Disable the whole fast-path with `--no-admin-docs`. Pair with `/worktree-pr`,
which for a docs-only diff skips the full CI fire (`CI_RESULT=skipped_docs_only`)
so no `hpc-ci` needs to post at all.

## Stale-docs-base fast-path (the symmetric case)

The path above answers "my delta is docs → skip the test gate". This one answers
the mirror image: **my delta is code, `hpc-ci` is already GREEN on it, and the only
thing that put me behind the merge target is a documentation-only delta on the
base.** The helper then admin-merges, **bypassing the branch-up-to-date rule ONLY**
(`BASE_DOCS_ONLY=1`, `MERGE_MODE=admin_stale_base`).

Why it is sound: branch protection's `strict` rule exists because a green CI on the
head SHA says nothing about head *combined with* a moved base. Documentation cannot
change code behavior, so in this one case it does say exactly that, and a rebase
buys only a byte-identical re-run of a suite that already passed — the churn the
`strict`-plus-per-theme-PR-splitting known issue tracks.

**`hpc-ci` green is a precondition, not a bypass** — that is the entire difference
from `admin_docs`, and it is why this can never launder a red or pending suite.

**Disqualifier:** a *generated* lookup table (`specs/README.md`, `docs/README.md`)
going stale across the merge. Those are regenerated from the whole tree — including
each indexed file's frontmatter — so they are the one way a docs-only base delta can
genuinely interact with a code PR. The test is narrow and symmetric: **one side
changed the TABLE while the other changed something that table indexes** (or both
changed the table). A PR that touches nothing under `specs/` cannot stale a
regenerated `specs/README.md`, so it is NOT disqualified — the earlier
either-side-touches rule was safe but over-broad, and an over-broad gate just trains
you to reach for the override. Any uncertainty (git error, unexpected path, CI not green) falls through to
the standard path. Disable with `--no-admin-stale-base`.

## What this command MUST do

1. **Run the helper in a single Bash call**, passing args/flags verbatim:
   ```
   bash ~/.claude/bin/worktree-land.sh [next-branch] [--no-switch] [--force-fanout] [--keep-remote-branch] [--no-admin-docs] [--no-admin-stale-base] [--dry-run]
   ```
   The script emits `KEY=VALUE` lines on stdout; git/gh/fanout chatter goes to
   stderr. Do not issue any other git/gh commands — one Bash call total.

   **Tell the user it may take ~1-3 min**: the merge is server-side, then a
   `fetch` + `hpc/fanout_main.sh` (ssh pushes to the HPC bare repos) + the
   bare-ref deletes run before it returns. There is **no long CI poll** — for a
   code PR `/worktree-land` requires `hpc-ci` to be **already green** and refuses
   otherwise (open/refresh it with `/worktree-pr` first); a **docs-only** PR
   skips that gate via the admin-docs fast-path above (after its own secret scan).

2. **Format the user-facing report** by parsing stdout.

   ### Exit 0 — success
   Keys: `RESULT=success`, `PR`, `PR_URL`, `BRANCH`, `DEFAULT_BRANCH`, `TOP`,
   `PRIMARY`, `MERGE_RESULT` (`merged`/`skipped_already_merged`),
   `MERGE_MODE` (`standard`/`admin_docs`/`admin_stale_base`), `DOCS_ONLY` (`0`/`1`),
   `BASE_DOCS_ONLY` (`0`/`1` — the base moved by documentation only),
   `SECRET_SCAN` (`n/a`/`clean`/`unavailable`),
   `FANOUT_RESULT` (`success`/`warned`/`deferred_arrays_live`/`skipped_no_script`),
   `BARE_CLEANUP` (e.g. `chpc:deleted ris:deleted`, or `skipped`),
   `ARCHIVE_PIN` (e.g. `local:created chpc:pushed ris:failed`; also present in the
   `switch_failed` report),
   `NEXT_BRANCH`, `SWITCH_RESULT` (`switched`/`skipped_no_switch`).

   Report:
   - "Landed PR #`<PR>` (`<PR_URL>`) — `<BRANCH>` squash-merged on `<DEFAULT_BRANCH>`."
   - When `MERGE_MODE=admin_docs`: note it was **admin-merged as docs-only**
     (secret scan `<SECRET_SCAN>`; `hpc-ci`/up-to-date gates bypassed per policy).
   - When `MERGE_MODE=admin_stale_base`: note it was **admin-merged over a
     documentation-only base movement** — say plainly that `hpc-ci` was green on
     the head and ONLY the branch-up-to-date rule was bypassed, so the reader is
     never left guessing whether a test gate was skipped (it was not).
   - "Fanout: `<FANOUT_RESULT>`." If `deferred_arrays_live`, note the fanout was
     **skipped** because `hpc/fanout_guard.sh` reported a live job; the operator
     re-runs `bash hpc/fanout_main.sh --now` (or `/worktree-land --force-fanout`)
     once the array drains. If `warned`, the launchd fanout retry will catch up.
   - "Bare-repo cleanup: `<BARE_CLEANUP>`."
   - "Archive pin: `<ARCHIVE_PIN>`." The script pins the merged PR head as
     `refs/archive/pr/<PR>` (create-only, never overwritten) locally and on each HPC
     bare **before** the branch tips are deleted, because the squash orphans the
     pre-squash commits and a later `git gc` would drop any SHA a doc or result JSON
     cited. origin needs no pin (GitHub keeps `refs/pull/<PR>/head`). Pushing a
     non-`main` ref never touches the shared checkout, so it runs even when the
     fanout is blocked. Failures are non-fatal; flag any `:failed` / `:conflict` /
     `missing_object` to the operator.
   - When `SWITCH_RESULT=switched`: "This worktree is now on `<NEXT_BRANCH>`
     (off the new `<DEFAULT_BRANCH>`); the orphaned `<BRANCH>` was deleted —
     ready for the next increment." When `skipped_no_switch`: remind that HEAD is
     still on the orphaned `<BRANCH>` and give `git switch -c <NEXT_BRANCH>
     origin/<DEFAULT_BRANCH> && git branch -D <BRANCH>`.
   - Remind: the worktree itself persists; `/worktree-pop <basename>` from the
     **primary** is the eventual teardown when all work here is done.

   ### Exit 0 — dry-run
   Keys include `PLAN=land_from_secondary`, `DRY_RUN=1`, `HPC_CI_STATE`,
   `DOCS_ONLY`, `MERGE_MODE`, `SECRET_SCAN`,
   `WOULD_BLOCK` (space-joined gate names that would refuse in real mode, empty if
   clear), and a `PLAN_STEPS_BEGIN … PLAN_STEPS_END` block. Render the parsed
   summary, then the steps verbatim in a fenced block. If `WOULD_BLOCK` is
   non-empty, call it out (e.g. `ci_not_green` → wait for hpc-ci green;
   `secret_detected` → a secret is in the delta, do not proceed). When
   `MERGE_MODE=admin_docs`, note the plan will admin-merge (docs-only, no CI wait).

   ### Refusals (relay the `DETAIL` line; do not retry around them)
   - Exit 1 — not a git repo. `cd` into the worktree first.
   - Exit 2 — usage / unknown flag / detached HEAD. Relay stderr `ERROR:`.
   - Exit 10 — `REFUSE=is_primary`. You're in the primary clone; use
     `/worktree-merge-pr <PR>` instead (or `cd` into the secondary).
   - Exit 11 — `REFUSE=not_pattern_a`. Use `gh pr merge` directly.
   - Exit 12 — `REFUSE=on_default_branch`. You're on the trunk; nothing to land.
   - Exit 13 — `REFUSE=no_commits`. Branch has nothing beyond base.
   - Exit 14 — `REFUSE=dirty`. Commit (`/worktree-commit`) or stash first.
   - Exit 15 — `REFUSE=gh_unavailable`. `brew install gh && gh auth login`.
   - Exit 16 — `REFUSE=bad_branch_prefix`. Rename to a valid prefix.
   - Exit 17 — `REFUSE=no_pr`. Open one first with `/worktree-pr`.
   - Exit 18 — `REFUSE=ci_not_green`. `hpc-ci` is not `success` on the head SHA
     (`HPC_CI_STATE`). Wait for green, or `/worktree-pr` to (re)fire it. If the
     `DETAIL` says the delta IS docs-only but the scanner was unavailable
     (`SECRET_SCAN=unavailable`), install `gitleaks` to unlock the admin-docs
     fast-path (or pass `--no-admin-docs` and fire CI the standard way).
   - Exit 19 — `REFUSE=next_branch_exists`. Pass a different `<next-branch>` or
     `--no-switch`.
   - Exit 23 — `REFUSE=secret_detected`. The docs-only self-contained secret scan
     found a credential on the delta. **Do NOT retry or work around this.** Relay
     the `DETAIL` (gitleaks output is above it); the operator removes the secret
     and re-pushes. Nothing was merged.

   ### Handoffs (a mutation started but did not complete)
   - Exit 20 — `HANDOFF=merge_failed`. `gh pr merge --squash` failed twice
     (required check red, a race landed a new commit on the trunk, or the merge
     approval was denied). Surface `PR_URL` + the recipe. **Note:** an
     auto-approval classifier may block an agent-authored merge — if so, the
     operator merges the PR themselves (or approves), then re-runs `/worktree-land`
     (it resumes at fanout + cleanup + switch because the PR now reads MERGED).
   - Exit 22 — `HANDOFF=switch_failed`. Merged + fanned out, but the branch switch
     failed. Surface the recipe; the merge is done, only the local cleanup remains.

## What this command MUST NOT do

- MUST NOT issue git/gh commands outside the helper (one Bash call).
- MUST NOT `cd` anywhere (the helper resolves primary/secondary itself).
- MUST NOT bypass the Pattern A′ check or a `deferred_arrays_live` fanout gate
  (that gate protects a live HPC job). The `hpc-ci` green gate is bypassed ONLY
  by the helper's built-in docs-only admin path (documentation delta + clean
  self-contained secret scan) — never invent your own admin-merge outside the
  helper.
- MUST NOT force the docs-only admin path onto a non-docs PR, nor retry around a
  `secret_detected` (exit 23) refusal — both are load-bearing safety gates.
- MUST NOT auto-work-around a `merge_failed` approval denial — relay it and let
  the operator decide (approve, merge by hand, or abandon).
- MUST NOT touch `~/.gitconfig` or the operator's git identity.

## Relationship to other worktree commands

- `/worktree-push` creates the secondary worktree.
- `/worktree-commit` commits work-in-progress inside it.
- `/worktree-pr` opens the PR + fires `hpc-ci` for the current branch.
- **`/worktree-land` (this command)** lands that PR *from the secondary* once
  `hpc-ci` is green, cleans up the squash-merge side-effects, and switches to a
  fresh branch. Contrast `/worktree-merge-pr <PR>` (from the **primary**), which
  additionally rebases + pops the secondary.
- `/worktree-pop <basename>` (from the primary) is the eventual worktree teardown.

Typical lifecycle (secondary, keep-iterating loop):
`push` → … work … → `commit` → `pr` → … hpc-ci green … → **`land`** → … keep
working on `<branch>-cont{n}` … → (eventually, from primary) `pop`.
