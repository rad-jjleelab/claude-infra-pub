---
id: SPEC_development_workflow
title: "Development Workflow — Cross-Project PR Coordination & Audit Contract"
description: >
  Machine-wide normative contract for the PR-based, trunk-development workflow
  shared across every project under ~/PycharmProjects. Defines the two-plane
  model (GitHub control/audit plane vs HPC compute plane), the Pattern A / A′
  CI-substrate doctrine, branch taxonomy, worktree-per-feature with matching
  draft PR, the PR description/audit contract, squash-merge discipline, the
  required hpc-ci status gate and branch protection, HPC push routing, Ralph
  autonomous-loop result extraction, and post-merge fan-out. The compute side
  (test tiers, markers, CI stages, caching) is owned by
  SPEC_hierarchical_testing.md; this document owns coordination and audit.
status: normative
authority: >
  Canonical for the PR / coordination / audit WORKFLOW shared across
  ~/PycharmProjects. Per-project specs (e.g. analytic_signal_sst/specs/
  infrastructure/SPEC_development_workflow.md) instantiate this contract and add
  only project-specific content (e.g. regression-sensitive file lists, oracle-
  equivalence gates); they MUST NOT redefine the branch taxonomy, the PR
  contract, the merge discipline, or the two-plane model.
last_reviewed: 2026-06-03
applies_to:
  - "~/PycharmProjects/**/.github/PULL_REQUEST_TEMPLATE.md"
  - "~/PycharmProjects/**/hpc/post_pr_status.py"
  - "~/PycharmProjects/**/hpc/push.sh"
  - "~/PycharmProjects/**/hpc/ci_pr.sh"
  - "~/PycharmProjects/**/supervisor-finalize.sh"
  - "~/.claude/commands/worktree-*.md"     # the operator-facing slash commands
  - "~/.claude/bin/worktree-*.sh"
related:
  - "~/.claude/docs/SPEC_hierarchical_testing.md"   # the compute plane (test tiers, CI, caching)
  - "~/.claude/docs/PLAYBOOK_hierarchical_testing.md"
  - "~/.claude/docs/git-standards.md"               # remotes, commit format, semver
  - "~/.claude/docs/ralph-toolkit-reference.md"     # sandbox devcontainer topology
  - "~/.claude/docs/SPEC_ralph_loop.md"             # autonomous-loop contract (extraction seam §8)
  - "~/.claude/docs/worktree-merge-pr-design.md"    # /worktree-merge-pr design
  - "~/PycharmProjects/analytic_signal_sst/specs/infrastructure/SPEC_development_workflow.md"  # reference instantiation
---

# Development Workflow — Cross-Project PR Coordination & Audit Contract

## §0 Conformance notation

The key words **MUST**, **MUST NOT**, **REQUIRED**, **SHALL**, **SHALL NOT**,
**SHOULD**, **SHOULD NOT**, **RECOMMENDED**, **MAY**, and **OPTIONAL** are to be
interpreted as in RFC 2119 / RFC 8174 when, and only when, capitalized.

This document owns **coordination and audit**; `SPEC_hierarchical_testing.md`
owns the **compute** (tiers, markers, CI stages, caching). They meet at exactly
one seam: the testing system produces a verdict, this workflow consumes it as the
merge gate (§6). Where this spec and a per-project spec conflict, the per-project
spec wins **for that project only** and MUST record the deviation in a
`deviations:` block.

## §1 Scope and motivation

Each project is an **auditable single-human scientific codebase**: the developer
is author, reviewer, and operator simultaneously. There is no second pair of eyes
by default, so the mitigation is procedural — every non-trivial change to `main`
MUST land via a pull request whose description records the scientific rationale,
cites the relevant specs, and documents the gates that ran green before merge.

`main` under this discipline is a **digital lab notebook**: each squash-merged
commit is one experiment-grade entry carrying rationale + spec refs + gating
results inline. The audit trail it produces is the substrate for invention
disclosures with the Tech Transfer Office, methods documentation for preprints,
and reproducibility audits — a future reader of `git log main --oneline` plus the
linked PR bodies MUST be able to reconstruct why each change advanced the science.

### §1.1 Two-plane model (control vs compute)

The architecture separates two planes that meet only at the status seam:

| Plane | Substrate | Owns | Authority |
|---|---|---|---|
| **Control / audit** | **GitHub** (`origin`) | PRs, web-UI review, branch protection, squash-merge, the audit trail | this spec |
| **Compute** | HPC SLURM (CHPC, RIS) | running the test tiers, producing the `hpc-ci` verdict | `SPEC_hierarchical_testing.md` |

Consequences (normative):

- `origin` (GitHub) is the canonical history and the audit surface. The HPC
  remotes (`chpc`, `ris`) are **deploy/compute targets that only ever receive
  `main`** (§7); they are not collaboration targets.
- `git push origin` and `git push chpc|ris` are independent operations; pushing to
  one MUST NOT push to the other as a side effect (per `git-standards.md`).
- **Direct pushes to `origin/main` are PROHIBITED.** `main` is written only
  through the PR → squash-merge gate (§5). The only literal `git push <remote>
  main` in the system is the one-directional post-merge fan-out
  `origin/main → host → chpc/ris` (§9).
- The compute plane reports back to the control plane through GitHub's **free
  Statuses API** (`hpc/post_pr_status.py`), which does **not** run Actions and
  does **not** accrue Actions minutes (§6).

## §2 CI-substrate doctrine — Pattern A and Pattern A′

- **Pattern A — trunk-based with required CI status.** CI is the authoritative
  merge gate; local hooks are advisory. The required status check on `main` is the
  CI verdict.
- **Pattern A′ — HPC-driven CI (the current default).** A variant of Pattern A
  adopted to eliminate hosted-CI billing on private repos during the
  pre-publication / invention-disclosure window. Under A′: GitHub Actions are
  disabled repo-wide; the CI substrate is `hpc/ci_pr.sh` + the SLURM payload on
  CHPC/RIS (`SPEC_hierarchical_testing.md` §5–§6); the required-status-check
  context on `main` is the single aggregated **`hpc-ci`** posted via the Statuses
  API; local hooks evolve from advisory to "advisory + opportunistic HPC trigger"
  (the `hooks/pre-push` auto-fire, host context only).
- **Restoration path.** The retired Actions workflow files are archived verbatim
  under `.github/workflows-archived/`. Returning to Pattern A (e.g. when a repo
  goes public at publication and Actions are free again) is a `git mv` of the
  archived workflows + re-enabling Actions + a branch-protection edit swapping the
  required context from `hpc-ci` back to the per-stage Actions contexts. Divergence
  of the SLURM payload from the archived YAML is treated as a defect.

## §3 Branch taxonomy

Every working branch MUST use one of four prefixes; any other prefix is REJECTED
at PR-creation time:

- `feature/<slug>` — a new capability, refactor, or extension with a clear
  acceptance criterion; produces one human-readable commit on `main`.
- `fix/<slug>` — a defect repair; the PR MUST cite the issue / known-issues entry
  being closed.
- `experiment/<slug>` — exploratory work; the PR records the hypothesis and the
  merge / archive / discard criterion.
- `chore/<slug>` — housekeeping with no externally observable behaviour change
  (dependency bumps, formatter refreshes, doc-only updates, cache refreshes); the
  PR states why it is housekeeping.

`<slug>` is kebab-case, ≤ 50 chars, descriptive. Two namespaces are RESERVED:
`main` (the trunk; only fast-forward post-squash-merge updates) and
`ralph/<spec-slug>` (the autonomous-loop working branch inside the sandbox; the
**source** for `feature/ralph-<spec-slug>` extraction per §8, but itself NEVER
pushed to `main`).

## §4 Worktree-per-feature with a matching draft PR

Each secondary worktree carries a matching **draft PR** on `origin`. The
operator-facing interface is the user-global slash-command family in
`~/.claude/commands/worktree-*.md` (`worktree-push`, `-pop`, `-status`,
`-commit`, `-close`, `-merge-pr`); a conforming project does not reimplement these
per-project. `worktree-push` MUST: create the worktree, push the branch to
`origin`, open a draft PR (`gh pr create --draft --base main --head <branch>
--body-file .github/PULL_REQUEST_TEMPLATE.md`), and print the worktree path and PR
URL together. The PR updates implicitly on each push. `worktree-pop` MUST refuse
to remove a worktree whose PR is still open-and-unmerged unless an explicit
abandon flag is supplied.

## §5 PR description contract and squash-merge discipline

### §5.1 PR body — REQUIRED fields

Every PR body MUST contain (template at `.github/PULL_REQUEST_TEMPLATE.md`):
(1) **Scientific rationale** — why the change advances the science, not what
changed; (2) **Spec references** — the `specs/**` sections / acceptance criteria
the PR closes, advances, or grandfathers; (3) **Ralph spec reference** — when
extracted from a loop (§8), the `IMPLEMENTATION_PLAN_*` / spec drained plus commit
count and AC closure (embed the agent's final `PROMPT.md` verbatim when present —
it is the auditable agent narrative); (4) **CI checklist** — the operator's
pre-merge self-checks, including the `hpc-ci`-green box, any HPC-integration box,
a known-issues update box, and a `CHANGELOG.md [Unreleased]` entry box.

### §5.2 Squash-and-merge

`main` MUST receive **only** squash-merged commits. Repository settings: allow
squash merging only; disallow merge commits and rebase merging; default the squash
commit to the PR title + description. Rationale: `git log main --oneline` reads as
one line per landed PR, and each merged-commit body carries the rationale + spec
refs; the messy intermediate graph (often 50–100 WIP or loop commits) stays
reachable via the merged-PR link without polluting linear history. The squash body
format is: `<slug>: <human title>` / rationale / spec refs / Ralph ref if any /
`Refs: PR #<n>` / `Co-Authored-By:`.

## §6 CI as the authoritative gate; the coordination seam

CI is the only gate that blocks merge to `main`. Under Pattern A′ the verdict is
the single aggregated **`hpc-ci`** commit status, produced by the compute plane
(`SPEC_hierarchical_testing.md` §6) and posted via the Statuses API
(`hpc/post_pr_status.py`). Branch protection on `main` REQUIRES `hpc-ci` (and
OPTIONALLY a sibling `hpc-ci-gpu`), so a PR is structurally un-mergeable until the
operator — or the `hooks/pre-push` auto-fire — submits `hpc/ci_pr.sh` for the head
SHA. `--no-verify` on local hooks is acceptable precisely because the required
`hpc-ci` status cannot be bypassed; it catches what a skipped hook missed.

### §6.1 What the GitHub web UI is for (normative)

The web UI is the **control/audit surface**, not a compute surface. Its sanctioned
uses are: self-review of the PR diff (the single-human surrogate for a second
reviewer); reading the `hpc-ci` status before merge; marking the PR
Ready-for-review (or `gh pr ready`); the squash-merge action (or `gh pr merge
--squash --delete-branch`); and reading the merged-commit + PR body as the audit
trail. It MUST NOT be relied on for compute — under Pattern A′ Actions are
disabled, so no test runs in GitHub. Operators MAY perform any of these via the
`gh` CLI or the `~/.claude/commands/worktree-*` slash commands instead of the web
UI; the two are interchangeable surfaces over the same control plane.

### §6.2 Branch-protection configuration

`main` protection (Pattern A′) requires the `hpc-ci` context, linear history, and
forbids force-push and deletion. The required-status check MUST be **non-strict**
(`strict:false`, GitHub's "require branches to be up to date before merging" OFF), as in the
reference instantiation analytic_signal_sst. Strict mode forces every open PR to re-merge `main`
and re-run `hpc-ci` (a full SLURM cycle) whenever any other PR lands, so concurrent PRs queue
behind one another and each landing invalidates the rest — the "up-to-date treadmill" measured
in analytic_signal_sst KI-55 (2026-08-22: two of four `hpc-ci` cycles spent on base movement
alone). Squash-merge plus linear history already serialises `main`; integration drift is caught
by post-merge fan-out and the scheduled tiers, not by re-running CI per landing. Operator
ruling 2026-10-26: "We should ensure that all Pattern A' installations adhere to the
non-strict mode of analytic_signal_sst, which prevents serious congestion of PR ops." e.g.:

```bash
gh api -X PUT repos/<org>/<repo>/branches/main/protection \
  --input <(jq -n '{required_status_checks:{strict:false,contexts:["hpc-ci"]},
                    required_linear_history:true, enforce_admins:false,
                    required_pull_request_reviews:null, restrictions:null,
                    allow_force_pushes:false, allow_deletions:false}')
```

## §7 HPC push routing

`hpc/push.sh` MUST refuse to push a non-`main` branch by default. A feature branch
reaches the clusters only by explicit opt-in (`hpc/push.sh --integration-test
<branch>`), transiently, for an integration-test window; the clusters do not
retain feature branches. Rationale: the HPC clones are an integration-test
datastore, not a collaboration target — keeping `main` as the only durable
reference on `chpc`/`ris` means every SLURM submission runs canonical code.

## §8 Ralph autonomous-loop result extraction

A Ralph loop runs in the sandbox devcontainer (context **S**;
`SPEC_hierarchical_testing.md` §1.2) and produces a long `ralph/<slug>` branch of
many small commits on the host-local sandbox bare. Because context S has no HPC
access and cannot reach `origin`, its results reach `main` only through host-side
extraction. On drain (the loop's `drain-on-complete` marker, or a clean supervisor
exit):

1. **Fetch** `ralph/<slug>` from the sandbox bare.
2. **Rename + push** to `feature/ralph-<slug>` on `origin` only.
3. **Open the draft PR** with the full §5.1 template; embed the loop's final
   `PROMPT.md` and cite commit count + AC closure.
4. **Identify and resolve conflicts** on the PR branch (never on `main`): the
   intersection of files touched on `main` since merge-base with files touched on
   the loop branch.
5. **Gate on HPC.** Run `hpc/ci_pr.sh` for the head SHA (the compute plane) and,
   for high-risk specs, optionally a pre-merge dry-run against the ralph branch
   (`SPEC_hierarchical_testing.md` §6.2).
6. **Squash-merge** with a body summarising what the loop achieved (the AC closure,
   spec sections inserted/amended, any deferred ACs), not "merged ralph branch".

The host-side finalizer `supervisor-finalize.sh` automates the
validate → (flip-spec) → merge sequence; it MUST refuse to run in context S, and
its `--merge` fans `main` out to the HPC remotes (§9). After a successful
extraction merge, the sandbox bare and container working branch MUST be reset to
the post-merge `main` tip and the drained loop's `.supervisor/<slug>/` state
removed, so the next loop starts clean (see `ralph-toolkit-reference.md`).

## §9 Post-merge fan-out

After a squash-merge on `origin/main`: (1) the host primary fetches and
`merge --ff-only origin/main`; (2) `hpc/push.sh main` pushes `main` to each HPC
remote (`chpc`, `ris`) — NOT the feature branch — with per-remote failure
isolation so one cluster's outage does not abort the other (the
`_push_all_hpc_remotes` pattern); (3) the worktree is popped; (4) the merged
feature branch is deleted on `origin`. The clusters therefore only ever see
`main`, with linear history matching `origin/main` exactly.

## §10 Scheduled validation (operator-side)

Nightly (T3b) and monthly (T4) tiers are owned by `SPEC_hierarchical_testing.md`.
The portable operational constraint is that **CHPC `crontab` is disabled by site
policy**, so the scheduler MUST run off-cluster: a macOS **launchd** agent (or
MacBook `crontab`) that SSHes in and submits the SLURM job is the RECOMMENDED
pattern, with manual operator trigger as the always-available fallback. A failing
scheduled run SHOULD open a GitHub issue (`gh issue create`) so the failure is
visible on the control plane even though no specific PR triggered it.

## §11 Enforcement

Branch-name and PR-template enforcement layers: the `worktree-push` slash command
rejects unprefixed names at worktree-creation time; a `gh pr create` wrapper (or a
repo check) rejects non-prefixed head refs at PR-open time; the PR template
auto-populates the §5.1 fields as blank sections for the operator to fill before
Ready-for-review.

## §12 Acceptance criteria (per-project, testable)

- **AC-1** `.github/PULL_REQUEST_TEMPLATE.md` exists with the four §5.1 fields.
- **AC-2** Repo settings: squash-merge only; no merge commits; no rebase merge;
  direct push to `main` blocked.
- **AC-3** Branch protection on `main` requires `hpc-ci` (§6.2); Actions disabled
  under Pattern A′; archived workflows present under `.github/workflows-archived/`.
- **AC-4** `hpc/post_pr_status.py` posts `hpc-ci` via the Statuses API (no Actions
  minutes consumed).
- **AC-5** `hpc/push.sh` refuses non-`main` pushes by default; `--integration-test`
  is the only opt-in; HPC remotes hold `main` only.
- **AC-6** The worktree slash commands open a draft PR on `worktree-push` and
  refuse an open-PR `worktree-pop` without the abandon flag.
- **AC-7** At least one `feature/ralph-<slug>` PR has been extracted and
  squash-merged per §8 (where the project runs Ralph loops).
- **AC-8** No direct-to-`origin/main` push exists in history after adoption; every
  `main` commit traces to a squash-merged PR.

## §13 Per-project conformance profile

Each project's own development-workflow spec (or testing spec) MUST carry:

```yaml
conformance:
  spec: SPEC_development_workflow
  pattern: A-prime                 # or 'A' if Actions are enabled
  control_plane: github
  required_status: [hpc-ci]        # + hpc-ci-gpu if the GPU shard gates
  hpc_remotes: [chpc, ris]
  ralph_extraction: true           # false if the project runs no loops
  deviations: []                   # each cites the §ref overridden
```

## §14 References

- `~/.claude/docs/SPEC_hierarchical_testing.md` — the compute plane (tiers, CI,
  caching); the `hpc-ci` verdict this workflow consumes.
- `~/.claude/docs/git-standards.md` — remotes, commit format, semver.
- `~/.claude/docs/ralph-toolkit-reference.md` — sandbox devcontainer topology;
  `supervisor-finalize.sh`.
- `~/.claude/docs/worktree-merge-pr-design.md` — `/worktree-merge-pr` design.
- `~/.claude/commands/worktree-*.md` — operator-facing slash commands.
- `~/PycharmProjects/analytic_signal_sst/specs/infrastructure/SPEC_development_workflow.md`
  — the reference instantiation (carries project-specific gates such as the
  oracle-equivalence regression-sensitive file list, left out of this contract).
