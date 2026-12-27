---
title: Git Workflow Best Practices
description: "Commit hygiene, dual-remote push discipline, and test-update coupling for the analytic_signal_sst kinetic modeling pipeline deployed across CHPC and RIS Compute 2"
status: active
completion: complete
spec_type: convention
created: 2026-04-14
authors: [<maintainer>]
keywords:
  - git
  - commit
  - push
  - HPC sync
  - dual-remote
  - editable install
  - RFC 2119
code_keywords:
  - hpc/config.sh
  - hpc/push.sh
  - hpc/setup_remotes.sh
  - hooks/pre-commit
  - hooks/pre-push
  - scripts/install_hooks.sh
  - .claude/commands/commit.md
about:
  - deployment
  - HPC
  - testing
  - verification
related_specs:
  - depends_on: hpc_specs/hpc_cluster_agnostic.md
---
# Git Workflow Best Practices

## 1. Terminology (RFC 2119)

The key words "MUST", "MUST NOT", "REQUIRED", "SHALL", "SHALL NOT",
"SHOULD", "SHOULD NOT", "RECOMMENDED", "NOT RECOMMENDED", "MAY", and
"OPTIONAL" in this document are to be interpreted as described in
[BCP 14](https://www.rfc-editor.org/info/bcp14)
([RFC 2119](https://www.rfc-editor.org/rfc/rfc2119),
[RFC 8174](https://www.rfc-editor.org/rfc/rfc8174)) when, and only
when, they appear in all capitals, as shown here.

## 2. Motivation

analytic_signal_sst is deployed across three distinct filesystems: the developer's
MacBook, CHPC (`<chpc login alias>`, account `<slurm account>`), and RIS
Compute 2 (`<ris login nodes>`, account `<ris slurm account>`). SLURM jobs
execute code from an **editable pip install** of `analytic_signal_sst` on each HPC
target; they do not read the working tree. This topology makes the
following failure modes easy to reach:

1. **Code changed locally but never committed.** A fix sits in the working
   tree for days while `scripts/loop-submit-*.sh` submissions continue
   fitting models with the pre-fix solver. Diagnostics on the resulting
   NIfTI/JSON outputs look normal because *both* arms of a comparison
   came from stale code.
2. **Push only to `origin`, not to `hpc`.** The GitHub mirror advances
   while the HPC bare repo (and therefore the installed package) lags.
   SLURM jobs silently use the old `{Model}Solver`, `{Model}Data`, or
   prior transform.
3. **Test failures discovered only at push time.** A schema change to
   `TissueIO` (new JSON keys, renamed pickle fields) or a new constant
   in `AGDataLoader` breaks tests that were not updated in lockstep.
   The commit is already made; the push is blocked; cleanup requires a
   fixup commit.
4. **Asymmetric parcellation masked by symmetric test fixtures.**
   Schaefer parcellations used by `AGDataLoader` span 6, 63, 249, or 309
   parcels, and per-hemisphere counts are not equal (e.g., Schaefer-249
   splits as LH/RH with unequal counts plus subcortical). Tests that
   hard-code `N // 2` for both hemispheres cannot detect cross-hemisphere
   indexing bugs.

These are preventable with the practices below.

## 3. Requirements

### R1: Commit before submitting HPC jobs

All local code changes MUST be committed and pushed to the `hpc` remote
**before** invoking any `scripts/submit-*.sh` or `scripts/loop-submit-*.sh`
that depends on them.

Checklist:
- `git diff --stat` MUST show no uncommitted changes to files used by the
  pipeline (`src/analytic_signal_sst/**`, `scripts/**`, `hpc/**`).
- `hpc/push.sh` (or `/commit`, which wraps it) MUST succeed against the
  currently-selected `HPC_TARGET` (see `hpc/config.sh`).
- `pip install -e .` MUST run on the HPC target after push. The
  post-receive hook refreshes the working tree, but SLURM jobs import
  from the editable install, which is a separate step.

**Rationale:** HPC runs code from the installed package, not the working
tree. An uncommitted fix is invisible to SLURM jobs, whether they are
input-function fits (1 CPU) or tissue-model fits (30 CPU × 24 GB).

### R2: Run tests before committing

The `fast` tier MUST pass before every commit:

```bash
python -m pytest tests/ -m fast -x -q
```

The `pre-commit` hook (installed via `bash scripts/install_hooks.sh`)
enforces this alongside the secret scan, spec frontmatter check, and
ruff. Developers SHOULD also run `fast` proactively when making
structural changes: new context/solver/IO classes, changed log-likelihood
or prior-transform signatures, or new entries in `AGDataLoader`
parcellation tables.

**Rationale:** Discovering test failures at push time wastes a full
pre-push (mid-tier) cycle with SHA-dedup and may require fixup commits
that complicate the git history used to verify HPC code state (R6).

### R3: Update tests alongside implementation

When a change modifies:
- **Solver contracts** (new log-likelihood terms, changed prior transform
  dimensionality, added nested-sampling parameters) — all `tests/test*.py`
  fixtures that instantiate that `{Model}Solver` MUST be updated.
- **IO schema** (new JSON keys in `TissueIO`, renamed pickle fields,
  additional NIfTI map outputs) — all tests that write or read the
  affected artifacts MUST be updated, including any `AGDataLoader`
  fixtures that consume them.
- **AG reporting inputs** (new measures, changed unit conversions,
  hemisphere-symmetrization toggles) — unit tests in `test_ag_production.py`,
  `test_ag_data_loader.py`, etc. MUST be updated.
- **Config constants or conda env pins** — tests that mock or import
  them MUST follow in the same commit.

Implementation changes MUST NOT be committed without the corresponding
test updates in the same commit (or an immediately following commit
pushed as part of the same logical unit).

### R4: Mirror real parcellation asymmetry in test fixtures

Test constants for parcellated-array dimensions MUST reflect the
asymmetry of real Schaefer outputs used by `AGDataLoader`. Symmetric
test sizes (e.g., `N // 2` for both hemispheres) MUST NOT be used for
any test that exercises cross-hemisphere indexing, symmetrization, or
parcel-by-measure heatmaps.

When a synthetic fixture is unavoidable, it MUST:
- Use distinct LH and RH counts (differ by at least one).
- Place at least one parcel label at the boundary between hemisphere
  blocks.
- Be accompanied by a comment citing R4 and the real parcellation it
  approximates.

**Rationale:** Off-by-one errors across hemisphere boundaries are the
canonical silent failure mode for parcellation code. Symmetric fixtures
mask the entire class.

### R5: Push to both remotes

`/commit` pushes to `origin` (GitHub) and `hpc` (the currently-selected
HPC target via `hpc/config.sh`) by default. Commits MUST be pushed to
both unless there is a specific reason to target only one; in that case,
the operator MUST pass the explicit flag (`--origin-only` or
`--hpc-only`) and SHOULD record the reason in the commit message or a
follow-up note.

After a push to HPC, the editable install SHOULD be verified as current.
Use the SSH alias for the active target (see `hpc/config.sh`
`REMOTE_HOST`):

```bash
ssh ${REMOTE_HOST} 'source ~/miniconda3/etc/profile.d/conda.sh && \
  conda activate analytic_signal_sst && \
  pip install -e . --no-deps'
```

For RIS Compute 2 the conda init path and env name MAY differ; consult
`hpc/config.sh` for the target-specific invocation.

### R6: Verify HPC code version before interpreting outputs ✅ IMPLEMENTED

Before analyzing HPC outputs (NIfTI maps, JSON summaries, AG figures),
the HPC-installed code version MUST be verified against the expected
commit:

```bash
ssh ${REMOTE_HOST} 'source ~/miniconda3/etc/profile.d/conda.sh && \
  conda activate analytic_signal_sst && \
  python -c "import analytic_signal_sst, inspect; print(inspect.getfile(analytic_signal_sst))"'
ssh ${REMOTE_HOST} 'cd ${HPC_PROJECTS}/analytic_signal_sst && git log --oneline -1'
```

Compare the HPC repo HEAD with your local HEAD. If they differ, the
outputs might not reflect your latest changes and MUST NOT be used to
adjudicate scientific claims without first re-running R1 and R5.

**Implementation:** `hpc/verify_code_version.sh` automates R6 with
`--local-only`, `--json`, and `--human` modes; exit codes 0 (match),
1 (drift), 2 (error). Tests in `tests/test_verify_code_version.py`
(5 tests, `@pytest.mark.fast`).

### R7: Don't accumulate uncommitted changes

If `git status` shows more than ~15 modified/untracked files, work
SHOULD be stopped and changes committed in logical groups before
continuing development. `/commit` warns about working tree drift and
suggests grouping by theme (e.g., "tissue solver", "AG reporting",
"SLURM submit scripts").

Large uncommitted backlogs:
- Make it hard to isolate which change caused a kinetic-modeling
  regression (Ki shifts, OEF drift).
- Increase the risk of forgetting to commit a critical file (a new
  `{Model}Solver` prior transform, a new entry in a loop-submit
  manifest).
- Make code review of the eventual commit(s) harder.

### R8: `.gitignore` MUST cover supervised-iteration test-tool artifacts

Ralph Wiggum supervisor iterations (see `specs/ralph_wiggum/supervisor.md`)
run pytest, mypy, ruff, and Hypothesis as part of every TDD cycle. Each
of those tools writes a cache or working directory into the repo root.
If any are NOT in `.gitignore`, the supervisor's `iteration_end` reads
them as untracked dirt via `git status --porcelain`, enters the WIP
commit path, runs R3 (entropy + gitleaks scan on the staged content),
and — if the scan trips on the binary cache content — quarantines the
iteration and resets the branch. The agent's just-completed work is
then preserved only as a quarantine ref (or, when the quarantine ref's
push fails pre-push because the iteration's tip has unrelated test
issues, only in the container's local reflog).

The following entries are REQUIRED in `.gitignore` for the supervisor
to operate without spurious quarantines:

| Entry | Tool | Created when |
|---|---|---|
| `.pytest_cache/` | pytest | every test invocation |
| `.coverage`, `.coverage.*` | pytest --cov | every Phase 3.5 mid-tier run |
| `htmlcov/` | coverage report | optional HTML report generation |
| `.hypothesis/` | Hypothesis | every property-test run (heavy use in `tests/hierarchical/**`) |
| `.mypy_cache/` | mypy | every `mypy --strict` invocation (e.g., SPEC-HB-L3 §13 A14, SPEC-HB-IF A11, SPEC-PVC-IF A11 gates) |
| `.ruff_cache/` | ruff | every lint invocation |
| `.tox/`, `.nox/` | tox / nox | (not currently used; defensive) |

**Motivation:** the 2026-04-28 iter 1 incident on
`ralph/hierarchical_bayes` lost a 1244-line agent commit (`ab1f5f4`,
SPEC-HB-L3 §13 A11 spatial-prior kernel) because the supervisor's
`iteration_end` saw an untracked test-tool artifact, entered the WIP
path, and quarantined. Recovery required reflog inspection in the
container; a container rebuild before recovery would have lost the
work permanently. See `specs/ralph_wiggum/forensic-ref-pushes.md`
for the complementary fix that addresses the symptom-amplifier
(quarantine refs failing to reach the bare); R8 here addresses the
root cause (spurious dirt during routine iterations).

**Maintenance:** new test-tool dependencies added to
`pyproject.toml`'s `[project.optional-dependencies] dev` MUST come with
a corresponding `.gitignore` entry in the same commit if the tool
writes cache files to the repo root. Reviewers SHOULD reject PRs
that add a dev dependency without considering its on-disk artifact.

## 4. Anti-Patterns

| Anti-pattern | Consequence | Fix |
|---|---|---|
| Edit `{Model}Solver` locally, submit `scripts/loop-submit-*.sh` | HPC fits run pre-fix solver; outputs look plausible but are stale | R1 |
| Commit implementation, defer test updates for `TissueIO` schema change | Pre-push fails; commit already made; fixup required | R2, R3 |
| Use `N // 2` split in parcellation tests | Cross-hemisphere indexing bugs pass tests, fail on real Schaefer data | R4 |
| Push to `origin` only | HPC editable install lags; SLURM jobs use old code | R5 |
| Push to `hpc` but skip `pip install -e .` | Working tree refreshed but installed package unchanged | R1 (install step), R5 |
| Accumulate 20+ uncommitted files across `src/`, `scripts/`, `specs/` | Regressions untraceable; critical files forgotten | R7 |
| Trust HPC AG figures without checking code version | Analyze results from wrong commit | R6 |

## 5. Tooling Support

- **`pre-commit` hook** (installed by `scripts/install_hooks.sh`) — runs
  secret scan, spec frontmatter check, ruff, and the `fast` pytest tier.
  Catches lint, schema-frontmatter, and fast-test failures before the
  commit is recorded.
- **`pre-push` hook** — runs the mid-tier test selection with SHA-dedup,
  catching integration-level regressions before code leaves the machine.
- **`/commit`** (`~/.claude/commands/commit.md`) — enforces selective
  staging, dual-remote push to `origin` + `hpc`, working-tree drift
  warnings, and the HPC-target-aware invocation of `hpc/push.sh`.
- **`/hpc-integration`** — full HPC sync manifest and integration-test
  submission workflow for cross-cluster verification against CHPC and
  RIS Compute 2.
- **`hpc/verify_code_version.sh`** — automates R6 by comparing local
  HEAD with HPC-installed HEAD via SSH (`--local-only` skips SSH for
  testing). Produces JSON or human-readable output.
- **`hpc/config.sh`** — source of truth for the active `HPC_TARGET`,
  `REMOTE_HOST`, `SLURM_ACCOUNT`, and `HPC_PROJECT`. All R5/R6
  invocations MUST resolve their SSH target through this script rather
  than hard-coding a hostname.
