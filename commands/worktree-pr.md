Open (or update) a draft pull request and fire `hpc-ci` for the **current
branch** of a Pattern A′ repo, deterministically. The heavy lifting lives in
`~/.claude/bin/worktree-pr.sh`; this file is the contract the assistant follows
to invoke the script and format its output.

This is the "I've committed work in a secondary worktree, now get it into a
PR with CI running" command — the step between `/worktree-commit` and
`/worktree-merge-pr`. It does NOT create the worktree (`/worktree-push`) and
does NOT merge it (`/worktree-merge-pr`).

## Why a dedicated command (the deterministic-fire contract)

The project's pre-push hook auto-fires `hpc/ci_pr.sh` on push, but its
SHA-dedup **silently skips** the fire when a worktree branch is pushed from
the primary clone (memory:
`ci_autofire_skipped_pushing_worktree_branch_from_primary`) → an
orphan-pending PR that never goes green. `/worktree-pr` does not rely on that
auto-fire. It:

1. pushes with `SKIP_HPC_CI=1` (suppressing the hook's fire), then
2. fires `hpc/ci_pr.sh <branch>` itself **exactly once**, idempotently
   (skipped when a live `hpc-ci` status already exists for the head SHA).

Running it **from the secondary** (whose checked-out branch is the PR head) is
the default vantage. From the **primary** clone, name the seat with
`--worktree` (next section).

## From the primary (`/worktree-pr <seat>`)

Operator ruling 2026-11-04: *"When claude-infra work is completed, extend the
existing worktree-pr.sh + "/worktree-pr"."* So the primary-side form is a flag
on this command, not a parallel skill, and it needs no `!`-command.

- `/worktree-pr <seat>` → `bash ~/.claude/bin/worktree-pr.sh --worktree <seat>`,
  where `<seat>` is the seat directory's **basename**
  (`idif2026-chore-ris-hostconfigs-scan`) or its **branch**
  (`chore/ris-hostconfigs-scan`).
- The helper resolves the seat with `git worktree list --porcelain`, then runs
  `worktree-session-lock.sh check` against the seat's git dir (the same check
  `/worktree-pop` and `/worktree-commit` use). It **refuses** (exit 14,
  `REFUSE=seat_session_locked`) when another live Claude session holds the
  seat: that session owns the branch, so open the PR from inside it, or close it
  first. A lock held by this session reads `SEAT_LOCK=self` and passes.
- It then `cd`s into the seat and behaves **exactly** as if run there: the push,
  `gh pr …`, the `hpc-ci` probe and `hpc/ci_pr.sh` all target the seat, and the
  primary stays on `main`. Output adds `SEAT_PATH=` (and `SEAT_LOCK=` in a
  dry-run).
- Without `--worktree`, a primary on the default branch still refuses
  (exit 12, `REFUSE=on_default_branch`); its `DETAIL` and `HINT` now point at
  `--worktree`.
- `--worktree` from inside a seat refuses (exit 17, `REFUSE=not_primary`): a
  seat never acts on another seat's worktree (seat discipline).
- Landing stays a separate, operator-named step: see `/worktree-merge-pr`
  § "From the primary".

## Project-local Pattern A′ requirement

The wrapper REFUSES (exit 11, `REFUSE=not_pattern_a`) unless the repo carries
BOTH `.github/PULL_REQUEST_TEMPLATE.md` and
`specs/infrastructure/SPEC_development_workflow.md`. Non-Pattern-A′ repos
should use `gh pr create` directly.

## Invocation

- `/worktree-pr` — push (SKIP_HPC_CI) → ensure a **draft** PR → fire `hpc-ci`.
- `/worktree-pr --ready` — open a **non-draft** PR (or `gh pr ready` an
  existing draft).
- `/worktree-pr --gpu` — also request the RIS `general-gpu` shard
  (forwards `--gpu` to `hpc/ci_pr.sh`).
- `/worktree-pr <seat>` (primary only) — `--worktree <seat>`; see above.
- `/worktree-pr --force-ci` — fire the full `hpc-ci` even where the project's
  docs-only fast path would apply (see below).
- `/worktree-pr --dry-run` — print the plan; mutate nothing. Safe anywhere.
- `/worktree-pr --help` — usage block.

Flags compose (e.g. `--ready --gpu`).

## Docs-only diffs (absent is not passing)

The helper classifies the net delta vs the merge target (`DOCS_ONLY=0/1`, via
`hpc/docs_only.sh` when present, else the built-in allowlist). What a docs-only
delta *does* is a project decision, read the way `hooks/pre-push` reads it:

- **Default: no executable `hpc/docs_only.sh` (`DOCS_FAST_PATH=0`).** `hpc-ci`
  **fires** like any other change (`CI_RESULT=fired`). idif2026's audit argued
  against a docs-only fast path: ~100 of its tests read `specs/`.
- **Project opt-in: executable `hpc/docs_only.sh` (`DOCS_FAST_PATH=1`).** No
  SLURM job; the helper **posts `hpc-ci=success`** on the head SHA with a
  `docs-only fast-path (worktree-pr) …` description
  (`CI_RESULT=docs_only_success_posted`). If that post fails it hands off
  (exit 23) rather than report success.

Either way the required `hpc-ci` check is never left absent. The old
`CI_RESULT=skipped_docs_only` posted nothing and left idif2026 #163 BLOCKED.
`--force-ci` fires the full suite even on an opted-in project.

## CI-fire bound

`hpc/ci_pr.sh` runs under `WORKTREE_PR_CI_TIMEOUT` seconds (default **900**; it
was 300, which killed idif2026 #163/#165/#166/#167 while they waited on the RIS
push lock, after `sbatch` had already returned). Its output goes to a log file
(`CI_LOG=`), so lines printed before the bound expires are kept:

- A `CPU JOB_ID=<id>` line is evidence of submission. If the bound then expires
  (rc 124/137), the result is `CI_RESULT=submitted` (exit 0), never a failure.
- Any other non-zero `ci_pr.sh` rc after a job-id line is `ci_pr.sh`'s **own
  refusal** (idif2026 rc 8: the cluster reported a different snapshot sha, so
  the job's prolog will refuse the run). `ci_pr.sh` withholds pending on purpose,
  so the helper does **not** post it: `HANDOFF=ci_fire_failed`,
  `CI_RESULT=refused_after_submit`, `CI_JOB_ID` reported (exit 21).
- The pending status is then **ensured**: `ci_pr.sh`'s own
  `[post_pr_status] OK … state=pending` line, or a pending/success already on
  GitHub, counts as evidence; otherwise the helper posts pending itself
  (`CI_PENDING=posted_by_worktree_pr`), but only on the sha `ci_pr.sh` bound.
- No job-id line: an expired bound, or `ci_pr.sh` rc 5/6 (origin binding could
  not be verified), is **could not run** (exit 22); any other non-zero is
  **failed** (exit 21).

## What this command MUST do

1. **Run the helper in a single Bash call**, passing flags verbatim:
   ```
   bash ~/.claude/bin/worktree-pr.sh [--worktree <seat>] [--ready] [--gpu] [--dry-run]
   ```
   (`--worktree <seat>` only when invoked as `/worktree-pr <seat>` from the
   primary.) The script emits `KEY=VALUE` lines on stdout; git/gh/ci_pr chatter
   goes to stderr. Do not issue any other git/gh commands — one Bash call total.
   Give the Bash call a timeout above the CI bound (e.g. 1200000 ms).

   **Tell the user it usually takes ~30-60 s, and up to ~15 min** when the HPC
   push lock is contended: the push runs the pre-push Tier-2 gate and
   `hpc/ci_pr.sh` does an ssh push to the HPC bare repo + an `sbatch` before
   returning.

2. **Format the user-facing report** by parsing stdout.

   ### Exit 0 — success
   Keys: `RESULT=success`, `BRANCH`, `DEFAULT_BRANCH`, `HEAD_SHA`,
   `PUSH_RESULT` (`pushed`/`up_to_date`), `PR`, `PR_URL`,
   `PR_RESULT` (`created`/`existed`/`readied`),
   `CI_RESULT` (`fired`/`submitted`/`already_pending`/`already_success`/`docs_only_success_posted`),
   `CI_JOB_ID` (set when `fired`/`submitted`), `CI_RC`, `CI_PENDING`
   (`posted_by_ci_pr`/`posted_by_worktree_pr`/`present`/`n/a`), `CI_LOG`,
   `DOCS_ONLY` (`0`/`1`), `DOCS_FAST_PATH` (`0`/`1`), `SEAT_PATH` (with
   `--worktree`), `BODY_UNFILLED` (`0`/`1`), `GPU`.

   Report:
   - "PR #`<PR>` (`<PR_URL>`) — `<PR_RESULT>`; `<BRANCH>` → `<DEFAULT_BRANCH>`."
     With `--worktree`, add "seat `<SEAT_PATH>`".
   - "Push: `<PUSH_RESULT>`."
   - "hpc-ci: `<CI_RESULT>`" — when `fired`, add "job `<CI_JOB_ID>`,
     pending; goes green/red when the SLURM job exits." When `submitted`, say
     the job was submitted but `ci_pr.sh` exited `<CI_RC>` afterwards (e.g. 124 =
     bound expired) and the pending status is `<CI_PENDING>`; do **not** re-fire.
     When `already_pending`/`already_success`, note the existing status was
     reused (no duplicate submission). When `docs_only_success_posted`, say the
     project's docs-only fast path posted `hpc-ci=success` (no tests ran); add
     `--force-ci` if they actually want the full suite.
   - Remind: mark the PR ready with `gh pr ready <PR>` (if draft), then land
     it from the **primary** with `/worktree-merge-pr <PR>` (add `--no-pop`
     to keep this worktree), or from this secondary with `/worktree-land`
     (the docs-only path admin-merges without waiting on `hpc-ci`).

   ### Exit 0 — dry-run
   Keys: `PLAN=open_pr_and_fire_ci`, `DRY_RUN=1`, then a
   `PLAN_STEPS_BEGIN … PLAN_STEPS_END` block. Render the parsed summary, then
   the steps verbatim in a fenced block.

   ### Refusals (relay the `DETAIL` line; do not retry around them)
   - Exit 1 — not a git repo. `cd` into the worktree first.
   - Exit 2 — usage / unknown flag / detached HEAD. Relay stderr `ERROR:`.
   - Exit 11 — `REFUSE=not_pattern_a`. Use `gh pr create` directly.
   - Exit 10 — `REFUSE=seat_lock_unverified` (`--worktree`). The seat's
     session lock could not be checked; a live session cannot be ruled out.
   - Exit 12 — `REFUSE=on_default_branch`. You're on the trunk. From the
     primary, name the seat: `/worktree-pr <seat>`; otherwise check out a
     `feature/`/`fix/`/`experiment/`/`chore/` branch.
   - Exit 13 — `REFUSE=no_commits`. The branch has nothing beyond
     `<BASE_REF>`; commit work first (`/worktree-commit`).
   - Exit 14 — `REFUSE=seat_session_locked` (`--worktree`). Another live
     Claude session owns the seat (`LOCK_OWNER`/`LOCK_SESSION_ID`); run
     `/worktree-pr` inside it, or close it first. Never steal the lock.
   - Exit 15 — `REFUSE=gh_unavailable`. `brew install gh && gh auth login`.
   - Exit 16 — `REFUSE=bad_branch_prefix`. Rename to a valid prefix
     (SPEC_development_workflow.md §2).
   - Exit 17 — `REFUSE=not_primary` (`--worktree` from inside a seat).
   - Exit 18 — `REFUSE=worktree_no_match`; exit 19 — `REFUSE=worktree_ambiguous`.
     Show the `TABLE_BEGIN … TABLE_END` rows (`basename|branch|path`) and ask
     which seat was meant.

   ### Handoffs (the push/CI started but did not complete)
   - Exit 20 — `HANDOFF=push_failed`. The pre-push gate was red or the push
     was non-fast-forward. Surface the recipe; the operator inspects the
     pre-push output.
   - Exit 21 — `HANDOFF=ci_fire_failed` (or `pr_create_failed`). `ci_pr.sh`
     **ran and failed** (`CI_RC`, `CI_LOG`); no `hpc-ci` posted. Either no job
     was submitted, or — `CI_RESULT=refused_after_submit` — `ci_pr.sh` refused
     after `sbatch` returned `CI_JOB_ID` (its prolog refuses/reports that run).
     Surface `CI_LOG`'s reason and the recipe; check `squeue` before re-firing.
   - Exit 22 — `HANDOFF=ci_fire_could_not_run`. `hpc/ci_pr.sh` is missing, could
     not verify its origin binding (rc 5/6), or hit the bound before printing a
     job id. On a timeout, **whether a job was submitted is unknown**: check
     `squeue` / `CI_LOG` before re-firing.
   - Exit 23 — `HANDOFF=ci_pending_unposted` (a job **was** submitted,
     `CI_JOB_ID`, but no pending status could be posted; the job posts the
     terminal state on exit, so do **not** re-fire) or
     `HANDOFF=docs_only_status_unposted` (docs fast path applied but the
     success post failed; the required check is absent).

3. **Author the scientific rationale when the body is unfilled
   (`BODY_UNFILLED=1`, exit-0 success path).** A freshly-created PR is seeded
   with the raw `PULL_REQUEST_TEMPLATE.md` — its **Scientific rationale** and
   **Spec references** sections are empty placeholders.
   `SPEC_development_workflow.md` §4 requires all four sections filled before
   Ready-for-review, and the rationale is *freshest now*, while this session
   still holds the context that produced the commits (deferring it risks a later
   session reconstructing it cold — the exact failure mode this step prevents).
   So when the helper reports `BODY_UNFILLED=1` (fires for a newly `created` PR
   and for an `existed` PR still on the template), you MUST, before handing
   back:
   - Draft the body from **this session's transcript + the commits on the
     branch** (`git log <default>..<branch>`) + any pertinent recalled
     memories: fill **Scientific rationale** (1–3 paragraphs on *why*, not a
     diff recap — reference the methodology / publication aim / project goal),
     **Spec references** (bulleted `specs/**` paths with the section/AC each
     one `closes`/`advances`/`informs`), and the **CI checklist** (note the
     `hpc-ci` fire + job id; mark N/A items with reasons). **Delete the Ralph
     section** unless the branch is Ralph-extracted.
   - Apply it with a single `gh pr edit <PR> --body-file <tmpfile>` (write the
     body to a scratch file first; do not inline a huge `--body`). This is the
     one sanctioned `gh` call outside the helper.
   - If you cannot confidently reconstruct the rationale from context, do NOT
     invent one — say so and ask the operator for the scientific framing rather
     than shipping a plausible-but-wrong body.
   - When `BODY_UNFILLED=0`, the body was already authored — do NOT overwrite it.

## What this command MUST NOT do

- MUST NOT issue git/gh/python commands outside the helper — with the SINGLE
  exception of the `gh pr edit <PR> --body-file` in step 3 when
  `BODY_UNFILLED=1`. Everything else is one Bash call to the helper.
- MUST NOT `cd` anywhere (from the primary, `--worktree` does the `cd` inside
  the helper).
- MUST NOT pass `--worktree` from inside a seat, nor land the PR afterwards on
  inference — landing needs the operator to name the PR (`/worktree-merge-pr`).
- MUST NOT overwrite an already-authored PR body (`BODY_UNFILLED=0`).
- MUST NOT push the branch a second time, nor fire `hpc/ci_pr.sh` itself —
  the helper owns the deterministic single fire and its idempotency.
- MUST NOT bypass the Pattern A′ check.
- MUST NOT touch `~/.gitconfig` or the operator's git identity.

## Relationship to other worktree commands

- `/worktree-push` creates the secondary worktree.
- `/worktree-commit` commits work-in-progress inside it.
- **`/worktree-pr` (this command)** opens the PR + fires `hpc-ci`
  deterministically for the current branch.
- `/worktree-close` pre-flights the secondary for handoff (read-only).
- `/worktree-merge-pr <PR>` lands it from the primary (add `--no-pop` to keep
  this worktree alive for follow-up work).

Typical lifecycle:
`push` → … work … → `commit` → **`pr`** → … review / CI green … →
`merge-pr [--no-pop]` (from primary).
