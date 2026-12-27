---
id: PLAYBOOK_hierarchical_testing
title: "Hierarchical Testing Infrastructure — Operational Playbook"
description: >
  Operational companion to SPEC_hierarchical_testing.md. How to stand up and
  upgrade the five-tier testing system in a ~/PycharmProjects project: shared
  test-toolkit layout, pyproject marker block, hook templates with change-class
  routing and semantic checks, the single SLURM payload for CHPC and RIS, the
  CI driver and the GitHub coordination seam, the caching setup (numba/pip/
  hypothesis persistence + result memoization), testing under a Ralph
  devcontainer loop, and migrating an existing project's CI onto the
  centralized substrate.
status: operational
authority: non-normative; implements SPEC_hierarchical_testing.md
last_reviewed: 2026-06-03
related:
  - "~/.claude/docs/SPEC_hierarchical_testing.md"
  - "~/.claude/docs/SPEC_development_workflow.md"   # coordination/audit plane
  - "~/.claude/docs/testing-standards.md"
  - "~/.claude/docs/hpc-toolkit-reference.md"
  - "~/.claude/docs/ralph-toolkit-reference.md"
  - "~/.claude/docs/SPEC_ralph_loop.md"
---

# Hierarchical Testing Infrastructure — Operational Playbook

The "how"; `SPEC_hierarchical_testing.md` is the "what MUST be true". Every
`MUST`/`SHOULD` traces to a `§` in the spec. PR mechanics (branch taxonomy,
PR-body contract, squash-merge, fan-out) live in `SPEC_development_workflow.md`;
this playbook covers only the testing seam into them (§6).

## §1 Quick map — what runs when, and where

```
context      tier   trigger                         budget   selection
─────────    ────   ───────────────────────────     ──────   ─────────────────────────────
S or H  T0/T1  git commit (pre-commit)         < 60 s   -m "unit and not unit_io" (differential)
S or H  T2     git push   (pre-push)           < 5 min  -n auto, SHA-dedup; secrets ALWAYS
H only  T3a    hpc/ci_pr.sh (PR / post-merge)  <10 min  -m "not slow and not monthly"; gates merge
H only  T3b    nightly 02:00                   < 2 hr   -m slow
H only  T4     monthly 1st (reserved)          < 1 day  -m monthly
```

Two precedence rules (spec §1.1, §1.2): a tier never runs while the tier below is
red on the same SHA; and **T3+ never runs in the sandbox (S)** — HPC tiers are
reachable only on the host (H), after a Ralph loop drains and `supervisor-finalize.sh`
fans `main` out to the clusters (§9).

## §2 Shared test-toolkit (the centralized half)

Mirror `~/.claude/hpc-toolkit/` and `~/.claude/ralph-toolkit/`: build a `scitest`
toolkit once, install into each project (copy, not symlink — clusters have no
`~/.claude`).

```
~/.claude/test-toolkit/
├── install.sh                 # provisions hooks + pyproject block + payload into a project
├── scitest/                   # pip-installable shared code (spec §12)
│   └── src/scitest/
│       ├── markers.py         # §3.1 core registration
│       ├── numerical.py       # assert_close (rtol/atol/ulp), assert_probability, assert_finite
│       ├── conftest_base.py   # off-cluster HPC auto-skip; timing JSONL; change-class hook
│       ├── changeclass.py     # §4.5 docs-only classifier (fail-safe)
│       ├── semantic.py        # §4.6 Layer A deterministic checks; Layer B claims-diff
│       └── hpc/
│           ├── submit.py      # abstract submit/poll (spec §5)
│           ├── slurm.py       # the ONE scheduler binding (CHPC + RIS)
│           ├── collector.py   # results.xml → summary.json
│           ├── post_pr_status.py  # posts hpc-ci via the GitHub Statuses API (spec §6.3)
│           ├── memo.py        # §7.3 result-memoization selector (testmon wrapper + data-hash guard)
│           └── prolog.sh      # §9.2 per-job worktree isolation; caches kept OUTSIDE the tree
└── templates/
    ├── pre-commit  pre-push
    ├── ci_pr.sh                # driver: push, pick cluster, submit, poll, post hpc-ci
    ├── ci_pr.sbatch            # the single SLURM payload (both clusters)
    ├── ci_nightly.sbatch       # -m slow
    └── pyproject_markers.toml
```

Install: `pip install -e ~/.claude/test-toolkit/scitest` into the project env;
register the plugin (`addopts = "-p scitest.conftest_base"`).

## §3 `pyproject.toml` — marker registration

```toml
[tool.pytest.ini_options]
addopts = "-ra --tb=short --strict-markers -p scitest.conftest_base"
markers = [
    "unit: pure synthetic-data unit test; no I/O, no network (T1)",
    "unit_io: unit-scoped behaviour touching the filesystem via tmp_path only (T2)",
    "property: hypothesis-driven; tol bounded by finfo(dtype).eps (T2/T3a)",
    "integration: multi-module / fixture-bound; may require real data or a cluster (T3b)",
    "slow: wall > 30 s or > 32 GB RAM, or breaches a T3a stage budget (T3b)",
    "monthly: runtime unsuitable for nightly; reserved Tier 4",
    "analytical: verifies output against an exact closed-form oracle (T3a)",
    "security: security-relevant; runs regardless of change-class",
    "gpu: requires a CUDA/Metal device",
    # OPTIONAL project markers below, documented in the project spec:
    # "hcp_data: requires the real HCP cache",
]
```

## §4 Hook templates

### §4.1 `hooks/pre-commit` (T1) — with change-class + semantic checks

```bash
#!/usr/bin/env bash
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
source ~/miniconda3/etc/profile.d/conda.sh 2>/dev/null || true
conda activate "<project-env>" 2>/dev/null || true
T0=$(date +%s)
mapfile -t CHANGED < <(git diff --cached --name-only --diff-filter=ACM)

# 1. secrets / entropy — ALWAYS, every path incl. docs (spec §4.5)  BLOCK
command -v gitleaks >/dev/null && gitleaks protect --staged -v || echo "WARN: gitleaks absent"

# classify change (spec §4.5); fail safe to code-touching
CLASS=$(python -m scitest.changeclass "${CHANGED[@]}")   # prints "docs-only" or "code"

# 2. lint (BLOCK) — canonical Ruff config
ruff check src tests 2>/dev/null || true   # docs-only: src/tests may be unchanged; never block on absence

# 3. semantic doc↔code checks (spec §4.6) — Layer A BLOCK, Layer B warn
if printf '%s\n' "${CHANGED[@]}" | grep -qE '\.(md)$|^docs/|^specs/'; then
  python -m scitest.semantic --layer-a "${CHANGED[@]}" || { echo "FAIL semantic xref/symbol"; exit 1; }
  python -m scitest.semantic --layer-b "${CHANGED[@]}" || true   # advisory; never blocks
fi

# 4. T1 differential pytest (BLOCK) — skipped entirely when docs-only
if [[ "$CLASS" != "docs-only" ]]; then
  TESTS=(); for f in "${CHANGED[@]}"; do
    [[ "$f" == src/*.py ]] && { t="tests/test_$(basename "$f")"; [[ -f "$t" ]] && TESTS+=("$t"); }; done
  ((${#TESTS[@]})) && { pytest "${TESTS[@]}" -m "unit and not unit_io" -x -q --timeout=300 || exit 1; }
fi

printf '{"ts":"%s","sha":"%s","branch":"%s","n_staged":%d,"change_class":"%s","exit_code":0,"total_s":%d,"marker_expr":"unit and not unit_io"}\n' \
  "$(date -u +%FT%TZ)" "$(git rev-parse --short HEAD 2>/dev/null||echo none)" \
  "$(git branch --show-current)" "${#CHANGED[@]}" "$CLASS" "$(( $(date +%s)-T0 ))" \
  >> logs/pre-commit-timings.jsonl
```

### §4.2 `hooks/pre-push` (T2) — login-node + context-S guards

```bash
#!/usr/bin/env bash
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"

# 1. login-node abort (spec §4.2)  BLOCK
case "$(hostname)" in *login*.<chpc domain>|*.<ris domain>)
  echo "FAIL: pre-push must not run on an HPC login node"; exit 1;; esac

# 2. context-S external-push guard (spec §1.2/§4.2)  BLOCK
#    in the Ralph sandbox, only the host-local sandbox bare is a legal target.
if [[ "${BRAINSMASH_HOST_PROFILE:-${ASS_HOST_PROFILE:-}}" == "devcontainer" ]]; then
  case "${_PUSH_REMOTE_NAME:-}" in origin|sandbox|"") : ;;
    *) echo "FAIL: sandbox may push only to origin/sandbox, not '$_PUSH_REMOTE_NAME'"; exit 1;; esac
fi

# 3. SHA-dedup (spec §4.4)
BRANCH=$(git branch --show-current); SLUG=${BRANCH//\//_}
STAMP="$(git rev-parse --git-dir)/pre-push-tested-sha-${SLUG}"; HEAD=$(git rev-parse HEAD)
[[ -f "$STAMP" && "$(cat "$STAMP")" == "$HEAD" ]] && { echo "T2 already green"; exit 0; }

# 4. full T2
if pytest -m "unit_io or property or security" -n auto --dist loadscope -q; then echo "$HEAD" > "$STAMP"
else rm -f "$STAMP"; exit 1; fi

# 5. fire CI in background — host context only (spec §1.2)
if [[ "${BRAINSMASH_HOST_PROFILE:-${ASS_HOST_PROFILE:-}}" != "devcontainer" ]]; then
  case "$BRANCH" in feature/*|fix/*|experiment/*|chore/*)
    [[ "${SKIP_HPC_CI:-0}" == 1 ]] || ( bash hpc/ci_pr.sh "$BRANCH" >/dev/null 2>&1 & );; esac
fi
```

## §5 The single SLURM payload (CHPC and RIS)

Both clusters run SLURM, so there is **one** payload (spec §5). Per-cluster values
come from host-keyed config, never literals.

`hpc/ci_pr.sbatch`:

```bash
#!/usr/bin/env bash
#SBATCH --account=<your SLURM account>   # #SBATCH lines cannot expand variables
#SBATCH --partition=${HPC_CPU_PARTITION:-tier1_cpu}
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --time=00:12:00
#SBATCH --output=%x_%j.log
set -uo pipefail
source hpc/prolog.sh                       # per-job worktree isolation (spec §9.2)
source ~/miniconda3/etc/profile.d/conda.sh && conda activate "$CONDA_ENV"

# performance caches live OUTSIDE the per-job worktree (spec §7.2/§9.2)
export NUMBA_CACHE_DIR="${HPC_CACHE_ROOT}/numba"
export PIP_CACHE_DIR="${HPC_CACHE_ROOT}/pip"
export HYPOTHESIS_STORAGE_DIRECTORY="${HPC_CACHE_ROOT}/hypothesis"
mkdir -p "$NUMBA_CACHE_DIR" "$PIP_CACHE_DIR" "$HYPOTHESIS_STORAGE_DIRECTORY"

RESULT_DIR="results/$(git rev-parse HEAD)/t3a/${PROJECT}"; mkdir -p "$RESULT_DIR"
pytest -m "not slow and not monthly and not hcp_data" -n 8 \
       --force-rerun-static-audit \           # correctness caches COLD (spec §7.1)
       --junit-xml="$RESULT_DIR/results.xml"   # NO testmon here — authoritative run (spec §7.3)
python -m scitest.hpc.collector "$RESULT_DIR"  # → summary.json
```

The host-keyed config supplies `HPC_ACCOUNT`, `HPC_CPU_PARTITION`,
`HPC_CACHE_ROOT` (a persistent scratch path), and `CONDA_ENV` per cluster
(`chpc` vs `ris`). Submit + poll from the driver: `sbatch --parsable`;
`sacct -j <id> --format=State`. GPU work uses the same script with
`HPC_GPU_PARTITION` and `#SBATCH --gres=gpu:1`.

## §6 CI driver, status post-back, and the GitHub coordination seam (spec §6, §6.3)

`hpc/ci_pr.sh <branch> [--cluster=chpc|ris] [--gpu]`:

1. `git push origin "$branch"`.
2. Pick cluster by queue depth (`squeue -t PD` on each; route to shallower; default
   configurable) — both are SLURM so the probe is identical.
3. Apply the §4.5 classifier; if docs-only, run only the secrets + doc-lint +
   semantic stages and skip the code test stages (spec §6.1).
4. Submit `hpc/ci_pr.sbatch`; poll `sacct`; rsync `<result-dir>` back.
5. Post one `hpc-ci` commit status (`success` iff `summary.json` all-pass) via the
   free **GitHub Statuses API** (`scitest.hpc.post_pr_status`) — never paid
   minutes, never re-enabling Actions (spec §6.3).

**The coordination plane is GitHub; the compute plane is the cluster.** The driver
is the *only* bridge between them: tests run on SLURM, the verdict appears on the
PR as the `hpc-ci` check. Operators read that check, self-review the diff, mark
Ready-for-review, and squash-merge in the GitHub web UI (or via `gh` / the
`~/.claude/commands/worktree-*` slash commands). The PR-side mechanics — branch
taxonomy, the four-field PR body, squash-merge discipline, branch protection, the
post-merge fan-out to `chpc`/`ris` — are specified in `SPEC_development_workflow.md`;
do not duplicate them here. Make `hpc-ci` the only required check; prohibit direct
pushes to the protected branch. The fan-out to both clusters is symmetric (mirrors
`supervisor-finalize.sh::_push_all_hpc_remotes`).

## §7 Caching setup (spec §7) — avoiding hours-long CI

Three classes, three rules:

| Class | Rule in CI | How |
|---|---|---|
| **Correctness** (static-audit, content-hash audit) | **cold** | pass `--force-rerun-static-audit` on every pytest call (§7.1) |
| **Performance** (numba, pip, conda, hypothesis) | **warm + persisted** | env vars → `$HPC_CACHE_ROOT/...`, outside the per-job tree (§7.2) |
| **Result-memoization** (skip unchanged tests) | fast tier only; **off** nightly | `scitest.hpc.memo` wraps testmon + a data-hash guard (§7.3) |

Concrete performance-cache setup (the part that turns hours into seconds):

- **Numba.** Decorate hot kernels `@njit(cache=True)`; set
  `NUMBA_CACHE_DIR=$HPC_CACHE_ROOT/numba` (shared, persistent). Numba keys each
  entry on source + version + CPU target, so a stale kernel is auto-recompiled and
  an unchanged one is a cache hit — sharing across concurrent jobs/SHAs is safe.
- **pip.** `PIP_CACHE_DIR=$HPC_CACHE_ROOT/pip`. The per-job `pip install -e .`
  (in `prolog.sh`) only drops a finder; the cost it avoids is dependency wheel
  builds, which the cache serves.
- **conda.** Reuse the project's long-lived **named** env (each project already has
  one); never rebuild per job. Only the editable install is per-job, serialized by
  the prolog's flock.
- **Hypothesis.** `HYPOTHESIS_STORAGE_DIRECTORY=$HPC_CACHE_ROOT/hypothesis` so the
  shrink corpus survives across runs.

Local fast-tier result memoization (spec §7.3 guards):

```bash
# T1/T2 local iteration only — NOT in the authoritative CI run
pytest -m "unit" --testmon            # reruns only tests whose code closure changed
```

`scitest.hpc.memo` augments testmon's key with content hashes of declared data
dependencies, so a test that reads an out-of-repo file is **not** skipped when that
file changes (testmon alone would miss it). The nightly run sets `--testmon-off`
(or simply omits `--testmon`) so every $\kappa(t)$ is revalidated cold.

## §8 Numerical assertions (spec §8)

```python
from scitest.numerical import assert_close, assert_probability, assert_finite
assert_close(vt, vt_ref, rtol=1e-3, context="Logan V_T")              # relative
assert_close(spec, spec_ref, mode="ulp", rtol=4, context="SSQ band")  # 4 ULP
assert_probability(binding_fraction, name="f_NS")                     # ∈ [0,1]
assert_finite(bold_residual, name="GLM residual")
```

Seeds: `rng = np.random.default_rng(seed)` everywhere; never `np.random.seed`.

## §9 Testing under a Ralph devcontainer loop (spec §1.2, §6.2)

The Ralph loop runs in the firewalled devcontainer (context **S**), which has **no
HPC access** and may push only to the host-local sandbox bare. So during the loop:

1. **Per-iteration gate = T0–T2 only.** The composed `pre-commit`/`pre-push`
   (base + `ralph_extras.sh`) run the local tiers; the context-S guard (§4.2)
   blocks any external push; the CI driver is never fired (§4.1/§4.2 host-only).
   `slow`/`integration`/HPC-data tests do not run in the loop — design specs so
   the loop's red→green probes are local-tier testable.
2. **Drain.** The loop self-terminates when its drain quorum votes the spec
   complete (a `.supervisor/<slug>/drain-on-complete` marker).
3. **Host finalize = the HPC gate.** On the host (context **H**):

   ```bash
   ./supervisor-finalize.sh --status   --spec <slug>     # inspect ahead/behind, locks
   ./supervisor-finalize.sh --validate --spec <slug>     # refuses on stale drain / divergence
   # OPTIONAL pre-merge HPC dry-run against the ralph branch (spec §6.2):
   git fetch sandbox "ralph/<slug>" && bash hpc/ci_pr.sh "sandbox/ralph/<slug>"
   ./supervisor-finalize.sh --merge    --spec <slug>     # ff main, merge, push origin + fan out chpc/ris
   ```

   `--merge` fans `main` out to both SLURM remotes (`_push_all_hpc_remotes`), whose
   post-receive checkout lands the tree on each cluster; T3a then runs on the merged
   `main` SHA as the post-merge HPC gate, and T3b/T4 on schedule.

Net: the loop never touches HPC; **compute-heavy testing is deferred to the host
post-drain**, exactly where `supervisor-finalize.sh` has the credentials and
network to reach the clusters. The extraction-to-PR mechanics (rename to
`feature/ralph-<slug>`, draft PR, conflict resolution, squash-merge body) are in
`SPEC_development_workflow.md` §8.

## §10 Upgrading an existing project's CI onto the centralized substrate

For a project that already has *some* CI (GitHub Actions, ad-hoc scripts, or
nothing) and needs to move to the shared Pattern A′ HPC substrate. Distinct from
§11 (which is about markers, not substrate).

1. **Inventory.** List current workflows/stages and their selection
   (`grep -rl 'on:\|pytest' .github/ ci/ 2>/dev/null`). Note which stages are
   correctness-authoritative vs performance.
2. **Archive, don't delete.** Move existing workflows to
   `.github/workflows-archived/` verbatim (the reference project did exactly this).
   They remain valid drop-in restoration targets and the historical record of stage
   semantics; divergence from them is later treated as a defect. Disable Actions
   repo-wide once archived (`gh api -X PUT /repos/.../actions/permissions -F enabled=false`).
3. **Install the toolkit.** `pip install -e ~/.claude/test-toolkit/scitest`;
   `bash ~/.claude/test-toolkit/install.sh <project>` to drop hooks + payloads +
   the marker block.
4. **Map stages → `run_stage`.** Recreate each archived stage as a `run_stage`
   call in `hpc/ci_pr.sbatch`, preserving names so `summary.json` reads like the
   old check list. Split or merge only where the per-stage budget (spec §2) demands.
5. **Wire driver + status.** Point `hooks/pre-push` at `hpc/ci_pr.sh`; set the
   aggregated `hpc-ci` context as the new required check (branch-protection command
   in `SPEC_development_workflow.md` §6.2); keep the **old** checks required too,
   for one parity window.
6. **Parity window.** For ~1–2 weeks run both the archived CI and the new HPC CI on
   the same SHAs; diff verdicts. Any disagreement is a migration bug — reconcile
   before proceeding. (Math: require the verdict functions agree,
   $v_{\text{old}}(\text{sha}) = v_{\text{new}}(\text{sha})$ for every SHA in the
   window; a single mismatch blocks cut-over.)
7. **Cut over.** Drop the archived checks from required-status; `hpc-ci` (and
   optionally `hpc-ci-gpu`) becomes the sole gate. The archived workflows stay
   on disk (not deleted) as the Pattern A restoration target.
8. **Backfill caching.** Set the §7.2 cache env vars on the cluster; confirm the
   first post-cut nightly is cache-cold once then warm thereafter (watch wall-time
   drop on the second run). If nightly still exceeds $B_3$, profile with
   `--durations=25` **before** marking anything `slow` (often it's cold numba/pip,
   not genuinely slow tests).
9. **Declare conformance.** Fill the spec §14 profile in the project's testing spec
   and the `SPEC_development_workflow.md` §13 profile in its workflow spec.

## §11 Migrating a legacy under-marked suite (markers, not substrate)

1. Register markers first; add `--strict-markers` last.
2. Bulk-tag the fast majority `unit`; `pytest --durations=25` → demote > 30 s /
   > 32 GB tests to `slow` (spec §3.1 boundary).
3. Real-data tests → `integration` (+ a data marker).
4. Temporary pre-commit fallback: if `pytest -m unit --collect-only` yields < 20
   tests, widen to `-m "not slow and not integration and not property and not unit_io"`
   until tagging completes; track removal as a gap in the project spec.
5. Convert bare float `==` → `assert_close`, global seeds → `default_rng`
   (spec §8, AC-9) as you touch each file.

## §12 Bootstrapping a fresh project — checklist

1. `pip install -e ~/.claude/test-toolkit/scitest` into the env.
2. `bash ~/.claude/test-toolkit/install.sh <project-path>`.
3. Fill host-keyed config: `HPC_ACCOUNT`, `HPC_CPU_PARTITION`, `HPC_GPU_PARTITION`,
   `HPC_CACHE_ROOT`, per-cluster `CONDA_ENV`; remotes `chpc`, `ris`.
4. `tests/{unit,integration}/`; tag with §3.1 markers (start `unit`).
5. Add the spec §14 conformance profile to the project testing spec; add the
   `SPEC_development_workflow.md` §13 profile to the workflow spec.
6. No-op commit → T1 < 60 s, JSONL line written, `change_class` correct.
7. Push → T2 + (host only) CI driver; second push short-circuits.
8. Verify the project ACs (spec §13) with the one-liners.

## §13 Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Nightly takes hours | cold numba/pip every run | persist `NUMBA_CACHE_DIR`/`PIP_CACHE_DIR` outside the per-job tree (§7.2) |
| Perf caches vanish between jobs | caches inside the per-job worktree | move to `$HPC_CACHE_ROOT`; prolog cleanup only removes the tree (§9.2) |
| A changed data file didn't rerun its test | testmon is code-only | use `scitest.hpc.memo` data-hash guard; nightly runs cold anyway (§7.3) |
| Docs PR ran the full suite | classifier saw a non-DOCS path | check $C$; fail-safe treats ambiguous paths as code (§4.5) |
| Secret slipped through a docs PR | secret scan gated on change-class | secrets MUST run regardless of class (§4.5) |
| `hpc-ci` never appears on the PR | driver not fired, or posting via Actions not Statuses API | confirm host-context auto-fire (§4.2) and `scitest.hpc.post_pr_status` (§6.3) |
| Tests "ran in GitHub" / minutes accrued | Actions not disabled under Pattern A′ | disable Actions; report only via the Statuses API (§6.3) |
| Ralph loop tried to push to chpc | context-S guard missing/misnamed | confirm the host-profile var and the §4.2 guard |
| HPC tests "never ran" for a Ralph spec | expected — S has no HPC | run them post-drain via `supervisor-finalize.sh --merge` (§9) |
| Concurrent CI clobbers source | shared working tree | confirm `hpc/prolog.sh` worktree isolation (§9.2) |
| Heisenbug not reproducible | global random state | replace `np.random.seed` with `default_rng(seed)` (§8) |
| Flaky property test gates merge | no re-run policy on property | re-run-once for property only; never for deterministic stages (spec §11) |
