---
title: Pattern A′ onboarding — born compliant, checked every session, hooks that sync, seats from main
status: active
rfc2119: true
scope: how every project on this MacBook comes to use Pattern A′, and stays in it, without
  relying on any session remembering the rules.
last_reviewed: 2026-10-26
applies_to:
  - bin/pattern-a-doctor.sh
  - bin/project-init.sh
  - commands/project-init.md
  - hpc-toolkit/hooks/pre-commit
  - hpc-toolkit/hpc-toolkit-sync.sh
  - hpc-toolkit/templates/
  - bin/worktree-push.sh
  - ~/.claude/settings.json (SessionStart hook)
related:
  - specs/SPEC_worktree_ci_substrate.md
  - docs/hpc-toolkit-reference.md § "Seat discipline guards"
---

# SPEC — Pattern A′ onboarding

The key words **MUST**, **MUST NOT**, **SHOULD**, **SHOULD NOT** and **MAY** are to be
interpreted per RFC 2119. Status icons follow `idif2026/specs/STATUS_ICONS.md`: ✅ complete ·
🚧 in progress · ⬜ not started · ⛔ blocked.

Operator requests (2026-10-26, verbatim): "Every new project should (ideally) become aware of the
existence of Pattern A'. How should we build out infrastructure that support Pattern A' and
avoids future problems similar to that encountered for feature/ptac-rederivation?" and "write
these four as a spec in claude-infra and start with the SessionStart doctor and /project-init".
Standing ruling (2026-10-23): "Every project under Claude Code supports Pattern A′" (global
CLAUDE.md).

## §0 Problem

vat2026 adopted Pattern A′ after feature work had begun, with its primary clone on
`feature/ptac-rederivation`. Nothing checked that state afterwards. Seats were created from it
(their base was the primary's `HEAD`), every seat ran the primary's hooks (absolute
`core.hooksPath`), and a seat that fixed a hook could make the fix effective only by committing
into the primary, which it did three times; one commit missed the squash-merge. The guards of
claude-infra `c35e4c8` now refuse those actions. This spec removes the conditions that led to
them, in four parts:

| Part | Failure it prevents | Status |
|---|---|---|
| §1 `/project-init` | Projects that start without Pattern A′ and adopt it mid-flight | ✅ 2026-10-26 |
| §2 SessionStart doctor | Sessions that never learn the project's Pattern A′ state | ✅ 2026-10-26 (D-6 sweep not started) |
| §3 Hook base + project extras | Tailored hooks that `hpc-toolkit-sync.sh` cannot update | ⬜ |
| §4 Seats from `origin/main` | Seats inheriting whatever the primary has checked out | ✅ 2026-10-26 |

## §1 `/project-init` — born compliant

**I-1.** `bin/project-init.sh <path>` MUST create a new project, or adopt an existing clone, so
that before any feature work it has: a `main` branch with at least one commit; the toolkit
(`install.sh`: `hpc/`, `hooks/`, `hpc/project.conf`, PR template); `refs/` in `.gitignore`; a
CLAUDE.md stub that points at the global standards and states seat discipline;
`specs/infrastructure/SPEC_development_workflow.md` (which the worktree scripts use to detect
Pattern A); and a known-issues scaffold (`docs/known_issues_detail.md`,
`scripts/build_known_issues_index.py`, generated `docs/known_issues.md`).

**I-2.** Adopting an existing clone MUST refuse when the clone is not on its default branch
(the vat2026 condition), and MUST NOT overwrite an existing file; each skipped file is reported.

**I-3.** `core.hooksPath` MUST be set to the **relative** path `hooks`, so every worktree runs
its own branch's hooks. (A hook fix is then tested in the seat that makes it and reaches other
seats by PR, removing the pressure that produced the vat2026 cherry-picks. Projects with an
absolute path keep it until migrated; the doctor reports it.)

**I-4.** Steps that write outside the MacBook MUST be opt-in flags, never defaults:
`--github <owner/name>` (create a **private** repository, push `main`, squash-merge only,
delete branches on merge, Actions disabled) and `--hpc` (run `hpc/setup_remotes.sh` for CHPC and
RIS). `--dry-run` MUST print every action and change nothing. The command file MUST have the
operator confirm the GitHub owner/name before running `--github`.

**I-5.** Branch protection MUST NOT be set by `project-init`; it requires a first green
`hpc-ci`, which needs the PAT on the clusters. `project-init` MUST print that step, with the
non-strict `gh api` call, as the next action.

**I-6.** `project-init` MUST end with a doctor run (§2, full mode) and print its result.

## §2 SessionStart doctor — every session knows the state

**D-1.** `bin/pattern-a-doctor.sh --session-start` runs from the SessionStart hook. It MUST exit
0 in every case, MUST print nothing outside a git work tree, and SHOULD finish in under 1 s
(local git calls only; no network).

**D-2.** Inside a git work tree it MUST print one compact block (≤ 12 lines) with:
Pattern A′ adopted or not (and, if not, the `/project-init --adopt` hint); this worktree's role
(primary or seat) and branch; whether the primary is on its default branch; other worktrees held
by live sessions; toolkit version of the project vs claude-infra; hook path mode (relative /
absolute / unset) and whether the pre-commit hook calls `primary_branch_guard.sh`; whether
`refs/` is ignored.

**D-3.** Each finding MUST be one of ✅ (fine), ⚠️ (attention) or ⛔ (rule broken), and the block
MUST start with one summary line naming the count of ⛔ and ⚠️ findings.

**D-4.** `--full` MUST add network checks (origin on GitHub; branch protection requires
`hpc-ci` and is non-strict; `chpc`/`ris` remotes present) and MUST exit 1 when any ⛔ is found.
`--format kv` MUST emit `KEY=VALUE` lines for tests and scripts.

**D-5.** The doctor MUST NOT modify anything.

**D-6.** A monthly `--full` sweep across `~/PycharmProjects/*` MAY be added (launchd, as the
toolkit's monthly CI trigger); out of scope for the first implementation.

## §3 Hook base + project extras

**H-1.** The toolkit hooks MUST become a base that calls `hooks/pre-commit.extras.sh` and
`hooks/pre-push.extras.sh` when present (the existing `ralph_extras.sh` seam is the model).
Project-specific gates (vat2026's `vat2026.protected_info`, analytic_signal_sst's scanners) MUST
move into the extras files.

**H-2.** `hpc-toolkit-sync.sh` MUST then update the base hooks by default and MUST NOT touch the
extras files; `--force-hooks` is retired.

**H-3.** Migration of an existing project is one PR per project, with a test that the extras
still run (a deliberate IRB-pattern commit is refused, for vat2026).

## §4 Seats from `origin/main`

**S-1.** `/worktree-push` MUST default its base to `origin/<default>` (after a fetch), not
`HEAD`. A seat that should stack on another branch MUST name it as the explicit `<base>`
argument, and the report MUST say that it is stacked. The seat branch MUST NOT track
`<default>` as its upstream (`git worktree add --no-track`).

**S-2.** When the fetch fails (offline), it MUST fall back to local `<default>` and say so; it
MUST NOT fall back to `HEAD`.

## §5 Acceptance criteria

| AC | Criterion | Status |
|---|---|---|
| AC-1 | `project-init` on an empty path creates every I-1 artifact, sets relative `core.hooksPath`, commits on `main`, and the doctor reports 0 ⛔ (test, `--no-network` path). | ✅ `tests/test_project_init.sh` |
| AC-2 | Adopting a clone on a feature branch is refused; adopting a clone on `main` skips and reports existing files and overwrites none (test). | ✅ `tests/test_project_init.sh` |
| AC-3 | `--dry-run` changes nothing (tree and `.git/config` hashes unchanged) (test). | ✅ `tests/test_project_init.sh` |
| AC-4 | `--github` and `--hpc` are never run by default; the command file confirms the owner/name with the operator first. | ✅ test + `commands/project-init.md` step 3 |
| AC-5 | Doctor `--session-start`: silent outside git; exit 0 always; ≤ 12 lines; correct ⛔ for a primary off default, ⚠️ for toolkit drift, absolute hooks path and an un-ignored `refs/` (tests). | ✅ `tests/test_pattern_a_doctor.sh` |
| AC-6 | Doctor wired as a SessionStart hook in `~/.claude/settings.json`, and measured under 1 s on vat2026. | ✅ 0.37 s on vat2026 (5 worktrees) |
| AC-7 | Doctor `--full` checks branch protection and remotes and exits 1 on ⛔. | 🚧 exit code and missing-origin path tested; the `gh api` protection path is untested |
| AC-8 | §3 implemented in the toolkit and migrated in vat2026 and analytic_signal_sst. | ⬜ |
| AC-9 | §4 implemented in `worktree-push.sh` with tests for the default, stacked and offline cases. | ✅ `tests/test_worktree_push_base.sh` (also: no upstream tracking of `<default>`) |
