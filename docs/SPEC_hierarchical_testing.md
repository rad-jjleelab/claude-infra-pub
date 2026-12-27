---
id: SPEC_hierarchical_testing
title: "Hierarchical Testing Infrastructure — Cross-Project Normative Contract"
description: >
  Machine-wide, host-agnostic normative contract for the tiered testing system
  used across every project under ~/PycharmProjects. Defines the five-tier
  pyramid (T0 smoke / T1 commit / T2 push / T3 CI / T4 monthly), the
  execution-context capability boundary (sandbox vs host), the REQUIRED marker
  core, the git-hook surface including docs-only routing and semantic doc↔code
  checks, the single-scheduler (SLURM) batch-submission contract for CHPC and
  RIS, the coordination plane (GitHub control vs HPC compute), the three-class
  caching contract (correctness / performance / result-memoization), the
  numerical-correctness contract, reproducibility and per-job isolation, and
  per-project conformance.
status: normative
authority: >
  Canonical for the testing-system ARCHITECTURE shared across ~/PycharmProjects.
  Per-project specs (e.g. analytic_signal_sst/specs/infrastructure/
  SPEC_testing_architecture.md) instantiate this contract and add only
  project-specific content; they MUST NOT redefine the tiers, the marker core,
  the budget ladder, the capability boundary, or the submission contract.
last_reviewed: 2026-06-03
applies_to:
  - "~/PycharmProjects/**/hooks/pre-commit"
  - "~/PycharmProjects/**/hooks/pre-push"
  - "~/PycharmProjects/**/hpc/*.sbatch"    # single SLURM family (CHPC + RIS)
  - "~/PycharmProjects/**/hpc/ci_*.sh"
  - "~/PycharmProjects/**/pyproject.toml"   # marker registration, addopts
  - "~/PycharmProjects/**/tests/**"
  - "~/PycharmProjects/**/supervisor-finalize.sh"  # host-side HPC gate (post-drain)
related:
  - "~/.claude/CLAUDE.md"                       # § TDD, § Compute Environments
  - "~/.claude/docs/testing-standards.md"       # generic TDD reference (peer)
  - "~/.claude/docs/coding-standards.md"        # SOLID/DRY, canonical Ruff config
  - "~/.claude/docs/hpc-sync-reference.md"      # Option A host-keyed config
  - "~/.claude/docs/ralph-toolkit-reference.md" # sandbox devcontainer topology
  - "~/.claude/docs/SPEC_ralph_loop.md"         # autonomous-loop contract (context S; §6.2 merge gate)
  - "~/.claude/docs/SPEC_development_workflow.md"  # coordination/audit plane (PR mechanics)
  - "~/.claude/docs/PLAYBOOK_hierarchical_testing.md"  # operational companion
  - "~/PycharmProjects/analytic_signal_sst/specs/infrastructure/SPEC_testing_architecture.md"
---

# Hierarchical Testing Infrastructure — Cross-Project Normative Contract

## §0 Conformance notation

The key words **MUST**, **MUST NOT**, **REQUIRED**, **SHALL**, **SHALL NOT**,
**SHOULD**, **SHOULD NOT**, **RECOMMENDED**, **MAY**, and **OPTIONAL** are to be
interpreted as in RFC 2119 / RFC 8174 when, and only when, capitalized.

This document is the **architecture** authority. The generic TDD workflow is
owned by `~/.claude/docs/testing-standards.md` (peer; not restated); the PR /
coordination / audit workflow is owned by `~/.claude/docs/SPEC_development_workflow.md`
(peer; this spec covers only the testing seam into it, §6.3). Where this spec and
a per-project spec conflict, the per-project spec wins **for that project only**
and MUST record the deviation in a `deviations:` block.

## §1 Scope and motivation

The portfolio is ~10 scientific Python codebases, $L \in [10^5,10^6]$ LOC each,
developed on one MacBook Pro M3 Max and executed on two HPC clusters, **CHPC**
and **RIS**, *both running SLURM* (§5). The dominant failure mode is **silent
numerical drift** and **reproducibility gaps**, not broken endpoints; tiers,
markers, hooks, caching, and CI are tuned to that.

### §1.1 Resource-monotonicity invariant

Tier $k$ has wall-budget $B_k$ and trigger frequency $f_k$. The contract REQUIRES

$$
B_0 < B_1 < B_2 < B_3 < B_4
\qquad\text{and}\qquad
f_0 \ge f_1 \ge f_2 > f_3 > f_4 .
$$

Expected daily test-compute $E[C]=\sum_k f_k B_k$; the inverse ordering bounds it.
The **gating rule** is strict precedence: tier $k{+}1$ runs on a SHA only if
tier $k$ is green on that SHA. Any scheduler that runs tier $k{+}1$ while tier $k$
is red on that SHA violates this spec.

### §1.2 Execution-context capability boundary

Tests execute in one of two **contexts**, which differ in capability:

| Context | Where | Network | HPC reachable? | Can push origin / cluster? |
|---|---|---|---|---|
| **S** (sandbox) | Ralph devcontainer (VS Code), firewalled | restricted | **no** | only to the host-local sandbox bare |
| **H** (host) | MacBook host primary clone | full | **yes** (via `chpc`/`ris` remotes) | yes |

Define the capability lattice $S \sqsubseteq H$ (H dominates S). Each tier
declares a required capability:

$$
\mathrm{cap}(T0)=\mathrm{cap}(T1)=\mathrm{cap}(T2)=S, \qquad
\mathrm{cap}(T3)=\mathrm{cap}(T4)=H .
$$

**Normative constraint (extends §1.1).** A tier $k$ MUST NOT be scheduled in a
context $c$ unless $\mathrm{cap}(T_k)\sqsubseteq \mathrm{cap}(c)$. Concretely:
the Ralph loop, which runs in **S**, MUST restrict itself to **T0–T2**; it MUST
NOT attempt HPC tiers and MUST NOT push to `origin`/`chpc`/`ris`. Compute-heavy
tiers (**T3/T4**) become reachable only after the loop **drains** and an operator
runs the host-side finalizer (`supervisor-finalize.sh`), which lands the work on
`main` and fans it out to the `chpc`/`ris` remotes where HPC CI then runs
(§6.2). The finalizer itself MUST refuse to run in context S.

## §2 The tiered pyramid (host-agnostic)

| Tier | Name | $B_k$ | Trigger | Substrate | Context | Default marker expr |
|---|---|---|---|---|---|---|
| **T0** | smoke | < 5 s | pre-commit fast path | local | S or H | `smoke` |
| **T1** | commit | < 60 s | every `git commit` | local | S or H | `unit and not unit_io` |
| **T2** | push | < 60 s | every `git push` | local | S or H | `unit_io or property or security` |
| **T3a** | CI fast pass | < 10 min | PR / post-finalize main | HPC node | **H only** | `not slow and not monthly and not <data>` |
| **T3b** | CI nightly | < 2 hr | scheduled ~02:00 | HPC node/array | **H only** | `slow` |
| **T4** | monthly | < 1 day | scheduled, 1st | HPC array | **H only** | `monthly` |

Constraints: T0/T1 no network, no real-data I/O (in-repo fixtures < 100 MB MAY be
read). T1 SHOULD run only the differential subset (§4.3). T2 MUST use
`-n auto --dist loadscope` and be SHA-dedup cached (§4.4).

⚠️ **$B_2$ was < 5 min until 2026-08-08; it is now < 60 s.** Five minutes is a
*CI commit-build* budget (the Fowler "10-minute build" lineage), and T2 is not CI
— it is a **local blocking hook** standing between the developer and `git push`.
The governing property there is not coverage but **non-bypass**: a hook slow
enough to interrupt flow trains habitual `--no-verify`, at which point its real
coverage is zero. Industry practice for local hooks clusters at seconds for
pre-commit and under a minute for pre-push. A project MAY target tighter (e.g.
`analytic_signal_sst` contracts `hooks/pre-push` at ≤45 s); it MUST NOT exceed
$B_2$.

⛔ **Path-based differential selection is marker-BLIND, and that is a
conformance hazard.** §4.3 lets T2 select tests by path (every changed test
file). The per-tier marker expressions in the table above then do *not* apply to
that phase, so a correctly-marked `slow` test — which this table assigns to
**T3b** — is silently promoted into T2 the moment someone edits it. A
path-selecting differential phase MUST therefore also apply its tier's marker
exclusion (concretely: `-m "not slow"`), or it violates §2 while appearing to
honour it. Measured 2026-08-08: a `[integration, slow]` test needing a 1.22 GB
data mirror entered a T2 differential set and blocked the push for ~130 s. T3a is the required
merge gate and MUST force-cold its *correctness* caches (§7.1) while reusing its
*performance* caches (§7.2). T3b/T4 report but never gate per-commit merges
(§11). T4 is RESERVED until a project has a test that genuinely outgrows
$B_3 = 2\,\text{hr}$.

## §3 Marker scheme

Markers MUST be registered in `pyproject.toml`; selection logic draws only from
registered markers (`--strict-markers`).

### §3.1 REQUIRED core (identical semantics in every project)

| Marker | Semantics | Tier |
|---|---|---|
| `unit` | pure synthetic-data unit test; no I/O, no network | T1 |
| `unit_io` | unit-scoped behaviour touching the filesystem (`tmp_path` only) | T2 |
| `property` | Hypothesis-driven; tolerances bounded by `np.finfo(dtype).eps` | T2 / T3a |
| `integration` | multi-module / fixture-bound; may require real data or a cluster | T3b |
| `slow` | individual wall > 30 s **or** > 32 GB RAM, **or** cumulatively breaches a T3a stage budget | T3b |
| `monthly` | runtime unsuitable for nightly | T4 |
| `analytical` | verifies output against an exact closed-form oracle | T3a |
| `security` | security-relevant; runs regardless of change-class (§4.5) | T1 (collect) + T2 + T3a |
| `gpu` | requires a CUDA/Metal device | project-defined |

The `slow` boundary (30 s / 32 GB) is uniform so the T2↔T3 partition is portable.

### §3.2 OPTIONAL project extensions

Projects MAY register data/domain markers (`hcp_data`, `supporting_files`,
`benchmark`, `falsification`, …), documented in the project's own testing spec.
They MUST NOT shadow a §3.1 name. A test SHOULD carry the most-specific marker.

## §4 Git-hook surface

A conforming project MUST install `hooks/pre-commit` (T1) and `hooks/pre-push`
(T2). Ralph projects compose these with `hooks/ralph_extras.sh` via the
source-if-present seam; that seam is out of scope here (pointer only).

### §4.1 `hooks/pre-commit` — T1

Phases run sequentially; any **BLOCK** aborts the commit. Minimum set, in order:
(1) secret/entropy scan — **BLOCK**, runs on **all** staged paths including docs
(§4.5); (2) Ruff lint (canonical config) — **BLOCK**; (3) semantic doc↔code
checks (§4.6) — deterministic layer **BLOCK**, advisory layer warn-only;
(4) T1 differential pytest `-m "unit and not unit_io"` over the differential set
(§4.3) — **BLOCK**. The hook MUST emit one JSON line per invocation to
git-ignored `logs/pre-commit-timings.jsonl`
(`{ts, sha, branch, n_staged, change_class, exit_code, total_s, marker_expr}`).

### §4.2 `hooks/pre-push` — T2

(1) **HPC login-node abort** — **BLOCK** if `hostname` matches a login node;
(2) **context-S external-push guard** — in context S, **BLOCK** pushes to any
remote other than the sandbox bare (§1.2); (3) SHA-dedup short-circuit (§4.4);
(4) differential then full T2 under `-n auto --dist loadscope`; (5) in context H
only, OPTIONAL background fire of the CI driver for working branches (opt-out via
env). The driver MUST NOT be fired from context S.

### §4.3 Differential set (T1 and T2 Phase 1)

With staged source $S$ and mirror map $\phi:\texttt{src/<p>.py}\mapsto
\texttt{tests/test\_<basename>.py}$, the differential set is
$T_\Delta=\bigcup_{s\in S}\phi(s)$. $T_\Delta=\varnothing$ ⇒ the differential
phase is a no-op pass.

### §4.4 SHA-dedup stamp

After a green T2, write a branch-keyed stamp
`$(git rev-parse --git-dir)/pre-push-tested-sha-<slug>`; remove on any failure.
A second push of an unchanged HEAD on the same branch MUST skip T2.

### §4.5 Change-class routing (docs-only special case)

Let $C$ be the changed-path set of the commit/PR. Define
$\mathrm{DOCS}=\{\texttt{*.md}, \texttt{docs/**}, \texttt{specs/**}\}$ and
$\mathrm{CODE}=\{\texttt{src/**}, \texttt{tests/**}, \texttt{scripts/**},
\texttt{*.py}, \texttt{*.sh}, \texttt{pyproject.toml}, \texttt{*.yaml}, \dots\}$.
A change is **docs-only** iff $C\subseteq\mathrm{DOCS}$ and $C\cap\mathrm{CODE}=
\varnothing$. Routing:

- The secret/entropy scan and Ruff-on-docs-where-applicable **MUST run regardless
  of change-class** — security is never skipped, and a leaked credential in a
  Markdown file is still a leaked credential.
- For a docs-only change, source-dependent test stages (`unit`, `unit_io`,
  `property`, `integration`, numerical regression) MAY be skipped, because the
  reverse-dependency cone (§7.3) of $C$ contains no code under test. The doc lint
  and semantic checks (§4.6) **MUST** still run.
- Classification MUST fail safe: if any path in $C$ is not unambiguously in
  $\mathrm{DOCS}$, the change is treated as code-touching and the full gate runs.
  Executable or runnable docs (e.g. a Markdown file containing a runnable code
  block under doctest, or a `commands/` / `SKILL.md` file) are treated as CODE.

Docs-only is the limiting case of result-memoization (§7.3): an empty code
cone makes the code stages cache-skippable. Implementations MAY realize it either
as an explicit classifier or as a consequence of §7.3.

### §4.6 Semantic doc↔code consistency checks

These guard against documentation drifting out of agreement with the code it
describes. Two layers; a project SHOULD implement Layer A and MAY implement
Layer B.

- **Layer A — deterministic (cheap, BLOCK-capable, fits T0/T1).** No LLM; the
  repo itself is the context. REQUIRED checks when docs/specs are in $C$:
  cross-reference resolution (every file path, `§`-anchor, and named public
  symbol cited by a changed doc resolves to an existing target — a grandfather
  baseline file MAY exempt pre-existing dangling refs); frontmatter validity and
  `applies_to:` / `code_keywords:` path existence; and **symbol-drift**: a public
  symbol a changed doc presents in signature form MUST exist in `src/` with a
  matching name. Runnable doc examples SHOULD be executed under
  `--doctest-glob`/`--doctest-modules` within the tier budget.
- **Layer B — LLM-assisted (OPTIONAL, advisory, non-blocking, context-reusing).**
  A blocking LLM call in a hook is PROHIBITED (nondeterministic, slow,
  context-hungry). Instead, Layer B MUST consume a **claims manifest** that the
  agentic coding session already produced — a compact append-only artifact
  (e.g. `docs/.semantic-cache/claims.jsonl`) recording, per edit, which doc
  sections assert which code behaviours/signatures. The pre-commit check then
  performs a **deterministic diff**: if the current commit changes a symbol whose
  signature is referenced by a changed (or unchanged) doc section in the
  manifest, it warns. Requirements: (i) absent manifest ⇒ silent no-op (degrade
  to Layer A); (ii) warn-only, never BLOCK; (iii) bounded — it reads a cached
  artifact and performs no fresh model inference, so it adds negligible wall-time.
  This is the only sanctioned way to "reuse existing agentic context": the
  expensive reasoning happened during editing and was persisted; the hook only
  diffs it.

## §5 Batch-submission contract — single scheduler (SLURM)

Both CHPC and RIS run **SLURM**. To honour DRY, a conforming project MUST express
all HPC test execution through **one** SLURM payload family; per-cluster
differences are *configuration*, not separate code paths, and resolve through the
Option A host-keyed config (§9.1). Maintaining a second scheduler binding for the
same logical job is PROHIBITED.

**Abstract contract.** A submission is

$$
\textsf{submit}:(\textit{test-path},\ \textit{marker-expr},\ \textit{resources},\ \textit{result-dir})\mapsto \textit{job-handle},
$$

with `poll(handle) → {PENDING, RUNNING, COMPLETED, FAILED, TIMEOUT}`. The payload
MUST: write JUnit XML to `<result-dir>/results.xml` and a `summary.json` whose
verdict is `success` iff every stage passed; address `<result-dir>` by submission
SHA (`results/<sha>/<tier>/<project>/`); run under per-job source isolation
(§9.2); and never run on a login node.

**SLURM binding (CHPC and RIS).** Submit `sbatch --parsable`; directives via
`#SBATCH`. Poll `sacct -j <id> --format=State --noheader -P`; terminal
`{COMPLETED, FAILED, CANCELLED, TIMEOUT}`. Arrays `#SBATCH --array=0-<N-1>`,
index `${SLURM_ARRAY_TASK_ID}`. Non-interactive conda MUST be sourced explicitly.
Per-cluster values that differ — `--account`, partition (`tier1_cpu`, GPU
partition), remote name (`chpc`/`ris`), and any storage roots — come from the
host-keyed config; the `.sbatch` body references variables, never literals. The
host finalizer fans `main` out to both remotes symmetrically (§6.2), so the same
payload runs on whichever cluster a remote's post-receive checkout targets.

## §6 CI surface (Pattern A′)

CI runs on the operator's clusters, not a paid hosted runner. A host-side driver
`hpc/ci_*.sh` pushes to origin, picks a cluster (load-balancing across CHPC/RIS
RECOMMENDED), submits the T3a payload via §5, polls, collects `<result-dir>`, and
posts a **single aggregated commit status** `hpc-ci` via GitHub's free Statuses
API — never paid minutes. The required merge gate is `hpc-ci` (`success` iff every
T3a stage passes). Nightly (T3b) and monthly (T4) post sibling contexts and do
not gate. Direct pushes to the protected branch are PROHIBITED.

### §6.1 Change-class routing in CI

CI MUST apply the §4.5 classifier. A docs-only PR runs the secrets scan, doc lint,
and §4.6 semantic checks, MAY skip the code test stages, and still posts `hpc-ci`
(green iff the doc/secret stages pass). This keeps a docs PR from consuming an
hour of cluster time while preserving the secret-scan guarantee.

### §6.2 Autonomous-loop (Ralph) merge gate

Because context S cannot push to origin, the live `hpc-ci` check cannot run during
a Ralph loop. Therefore:

- The **per-iteration** gate inside the loop is **T0–T2** only (§1.2).
- The **HPC gate** is deferred: on drain, an operator runs
  `supervisor-finalize.sh --validate` then `--merge` on the host. `--merge`
  fast-forwards `main` to origin, merges `ralph/<slug>`, pushes `main` to origin
  and fans out to `chpc`/`ris`. T3a then runs on the merged `main` SHA (and T3b/T4
  on their schedules) as the post-merge HPC gate.
- An operator MAY run a **pre-merge dry-run** of T3a on the host against the
  ralph branch (a normal `hpc/ci_pr.sh <ralph-branch>`) before `--merge`, to gate
  *before* landing on `main`. This is RECOMMENDED for high-risk specs.

A correct earlier in-loop T0–T2 result is never treated as an HPC gate; HPC
coverage is established only in context H.

### §6.3 Coordination plane (control vs compute)

The architecture separates a **control/audit plane** (GitHub) from this
**compute plane** (HPC SLURM); they meet only at the `hpc-ci` status. This section
fixes the testing-side obligations of that seam; the PR mechanics themselves
(branch taxonomy, PR-body contract, squash-merge, fan-out, Ralph extraction) are
owned by `~/.claude/docs/SPEC_development_workflow.md` and MUST NOT be duplicated
here.

Normative obligations of the compute plane toward the control plane:

- **GitHub is the control plane; the cluster is compute.** Under Pattern A′,
  GitHub Actions are disabled — **no test runs in GitHub**. The cluster produces
  the verdict and reports it back via GitHub's free **Statuses API**
  (`hpc/post_pr_status.py`), which does not trigger Actions or accrue minutes. The
  testing system MUST report through the Statuses API under Pattern A′, never by
  re-enabling Actions.
- **One aggregated context.** The compute plane MUST post exactly one required
  context `hpc-ci` per PR head SHA (`success` iff every T3a stage in
  `summary.json` passes), plus OPTIONAL sibling `hpc-ci-gpu`/`hpc-ci-nightly`.
  The required merge gate consumes this context (§6); the testing system does not
  itself merge.
- **`origin/main` is canonical; the clusters mirror it.** The compute plane MUST
  treat `origin/main` as the source of truth and the `chpc`/`ris` remotes as
  receive-only mirrors of `main` (§5, §9 of the workflow spec). A SLURM job
  therefore always runs canonical code; the testing system MUST NOT write to
  `origin` as a side effect of running tests.
- **The web UI is a control surface, not a compute surface.** The verdict the
  operator reads in the GitHub web UI (the `hpc-ci` check, the PR diff for
  self-review, Ready-for-review, squash-merge) is the *only* GitHub-side
  representation of the compute plane; tests never execute there. What the web UI
  is normatively *for* is specified in `SPEC_development_workflow.md` §6.1.
- **Restoration path.** If a project goes public at publication and Actions become
  free again, the testing system MAY restore Pattern A by re-enabling the archived
  workflows; the SLURM payload's stage list MUST remain faithful to the archived
  YAML so the swap is mechanical (workflow spec §2). Under either pattern the
  required-status-check contract (a single green gate before merge) is invariant.

## §7 Caching contract

Three cache classes with different correctness obligations. Conflating them is the
root cause of either stale CI verdicts (over-caching authority) or multi-hour CI
(under-caching performance).

### §7.1 Correctness / authority caches — MUST be cold in CI

Caches whose stale reuse could mask a real failure: static-audit spec scans,
content-hash audit caches, and similar. In T3a/T3b/T4 these MUST be force-rerun
(pass the project's force-rerun flag); CI is the one environment guaranteed to
start authoritative. Locally they MAY be warm for speed.

### §7.2 Performance caches — SHOULD be warm and persisted

Caches that only affect *speed*, never *verdict*, and that are content-keyed so
stale entries are auto-skipped. These dominate wall-clock; cold-starting them
turns minutes into hours and is **not tolerable**. They MUST be persisted on
shared cluster storage **outside** the per-job worktree (so §9.2 cleanup does not
delete them) and MAY be shared across concurrent jobs because content-keying makes
cross-SHA collisions safe:

| Cache | Mechanism | Key (auto-invalidation) |
|---|---|---|
| Numba JIT kernels | `@njit(cache=True)` + `NUMBA_CACHE_DIR=<persistent>` | function source + numba version + CPU target |
| pip wheels | `PIP_CACHE_DIR=<persistent>` | requirement + platform tag |
| conda env | long-lived **named** env reused; per-job `pip install -e .` only | env spec hash (rebuild only on spec change) |
| Hypothesis corpus | persisted `.hypothesis/examples/` | test-file hash |

The editable install in the per-job prolog (§9.2) is near-instant given a warm
`PIP_CACHE_DIR`; the expensive costs it must avoid are dependency wheel builds
(→ `PIP_CACHE_DIR`) and Numba recompilation (→ `NUMBA_CACHE_DIR`). A project whose
nightly CI exceeds $B_3$ purely from JIT or install MUST first verify these caches
are persisted before marking tests `slow`.

### §7.3 Test-result memoization — skip tests irrelevant to the change

To avoid repeating expensive tests whose inputs did not change. For test $t$ let
$D(t)$ be its dependency closure (source modules it executes, declared
fixtures/data, toolchain versions) and define the content-addressed key

$$
\kappa(t)=H\!\Big(\textstyle\bigcup_{d\in D(t)}\mathrm{content}(d)\ \big\|\ \text{tool-versions}\Big).
$$

For a commit touching file set $F$, only tests whose closure intersects the
**reverse-dependency cone** $\mathrm{revdeps}(F)$ need rerun:

$$
\mathcal{R}(F)=\{\,t : D(t)\cap \mathrm{revdeps}(F)\neq\varnothing\,\}.
$$

A test $t\notin\mathcal{R}(F)$ with a prior **green** result at the current
$\kappa(t)$ MAY be skipped at the fast tiers. Normative guards:

1. **Coverage-based selectors are blind to data.** A test MAY be result-skipped
   only if (i) its code-closure hash is unchanged **and** (ii) it declares no
   out-of-repo data dependency, **or** its declared data hashes are unchanged.
   Otherwise it runs. (This closes the known blind spot of coverage-based tools
   such as `pytest-testmon`, which track executed code but not data files,
   fixture parameter values, or environment.)
2. **The authoritative run is cold.** Result-memoization MAY accelerate T1/T2 and
   the *local* iteration loop. It MUST NOT gate the authoritative T3b nightly or
   T4 monthly runs, which run the full selected marker set with memoization
   disabled. A periodic full cold run (nightly) revalidates every $\kappa(t)$.
3. **The cache key includes the toolchain.** A numba/numpy/python version bump
   invalidates all $\kappa(t)$ — version is in the hash.

Docs-only changes (§4.5) are exactly the case $\mathcal{R}(F)=\varnothing$ for the
code stages.

## §8 Numerical-correctness contract

For any test asserting on floating-point output: no bare `==` on floats (use a
tolerance-aware assertion with explicit `rtol`/`atol`; ULP-mode for cross-platform
kinetic/spectral outputs); physical invariants MUST be asserted where they exist
(probabilities/fractions in $[0,1]$, phases in $[-\pi,\pi]$, unit-norm spinors,
finiteness); every assertion's tolerance is explicit with a justifying comment
naming the dominant error source (a bare "near zero" is PROHIBITED); seeds are
always explicit via `np.random.default_rng(seed)` — never the global state;
regression baselines (T3b/T4) are tracked in-repo and changed only by review;
analytical oracles (`@pytest.mark.analytical`) are RECOMMENDED wherever a
closed-form solution exists. Numerical-regression, property, and characterization
families MUST be kept distinct in code organization so a CI failure's *kind* is
unambiguous from its location.

## §9 Reproducibility and isolation

### §9.1 Host-keyed paths (Option A)

Tests and payloads MUST NOT hardcode `/scratch/<user>/...` or other host paths;
they resolve through the project's `Config` singleton / `load_shared_config()`
host-profile detection. This is also where the §5 per-cluster values
(`--account`, partition, remote, storage roots) live. A hardcoded host path is a
defect.

### §9.2 Per-job source isolation

Every HPC payload MUST, on startup, materialise the exact submission SHA into a
per-job working tree (`git worktree add --detach` from a bare repo), prepend its
`src/` onto `PYTHONPATH`, perform the editable install under a file lock against
the shared conda env, and register a cleanup trap. The §7.2 performance caches
(`NUMBA_CACHE_DIR`, `PIP_CACHE_DIR`, `.hypothesis/`) MUST point **outside** this
per-job tree, so the cleanup trap never deletes them.

### §9.3 Auto-mode shared-state prohibition

Under any autonomous agent loop (context S), the suite MUST NOT delete shared
on-disk state. A test MAY delete only files it created in the same iteration, and
only inside `tmp_path`; it MUST NOT `rm -rf` an oracle cache, fixture store, the
§7.2 caches, or any path outside `tmp_path`.

## §10 Coverage targets

Per `~/.claude/docs/testing-standards.md`: T1/fast $\ge 30\%$; T2/validation
$\ge 80\%$; T3/integration $\ge 80\%$. A tier below its threshold MUST fail.
Coverage is necessary, not sufficient — §8 invariants carry correctness.

## §11 Failure semantics

Blocking ladders by **reversibility**: pre-commit checks **BLOCK** the commit;
pre-push checks **BLOCK** the push; T3a **gates the merge** (reversible by a fix
push); T3b/T4 **report only**; `post-*` hooks **NEVER BLOCK** (surface a
sentinel). Re-run-once MAY apply to non-deterministic stages (property, figure
regeneration) and MUST NOT apply to deterministic stages (unit,
numerical-regression, static analysis, manifest validation). A persistently flaky
test MUST be fixed or marked with a written justification naming the variation
source.

## §12 Shared infrastructure vs per-project

DRY governs the split. **Centralized** (shared toolkit, consumed not copied): the
§3.1 marker block; numerical assertion wrappers (§8); the single SLURM submission
contract and its driver/collector/status-poster (§5–§6); the §7.2/§7.3 cache
configuration and the result-memoization selector; the deterministic semantic-check
runner (§4.6 Layer A); the canonical Ruff config; the pre-commit/pre-push hook
templates including the change-class classifier (§4.5). **Per-project**: domain
Hypothesis strategies, ground-truth fixtures, regression baselines, OPTIONAL
markers (§3.2), the claims-manifest emitter (§4.6 Layer B), and the concrete CI
stage list.

## §13 Acceptance criteria (per-project, testable)

- **AC-1** §2 tier table present in the project spec; every §3.1 core marker
  registered with `--strict-markers`.
- **AC-2** Median `total_s` over the last 12 `pre-commit-timings.jsonl` entries
  < 60 s on the M3 Max.
- **AC-3** A second push of an unchanged HEAD on the same branch exits < 1 s.
- **AC-4** `hooks/pre-push` refuses on a login node, and in context S refuses any
  non-sandbox push.
- **AC-5 (single scheduler)** Exactly one SLURM payload family exists; it writes
  `results.xml` + `summary.json` to a SHA-addressed dir and uses `sbatch`/`sacct`.
  No second-scheduler binding (e.g. `bsub`/`bjobs`) exists for the same job.
- **AC-6 (docs-only)** A docs-only PR runs the secret scan + doc lint + §4.6 checks
  and posts `hpc-ci`, while the code test stages are skipped; a docs PR carrying a
  planted secret is blocked.
- **AC-7 (caches)** `NUMBA_CACHE_DIR`, `PIP_CACHE_DIR`, and `.hypothesis/` resolve
  outside the per-job worktree; the force-rerun flag is passed on every CI pytest
  invocation (§7.1); test-result memoization is disabled in the nightly run (§7.3).
- **AC-8 (Ralph boundary)** No HPC submission is reachable from context S; the
  finalizer refuses in context S; HPC tiers run only post-finalize on `main`.
- **AC-9** No bare float `==` in tests; no `np.random.seed`; no test deletes
  outside `tmp_path` (`grep` one-liners in the PLAYBOOK).
- **AC-10 (gate precedence)** No config schedules a T3+ job for a SHA whose prior
  tier is red (§1.1), and none schedules a T3+ tier in context S (§1.2).
- **AC-11 (coordination seam)** The compute plane posts exactly one required
  `hpc-ci` context via the Statuses API and never writes `origin` as a test
  side effect (§6.3); Actions remain disabled under Pattern A′.

## §14 Per-project conformance profile

Each project's testing spec MUST carry:

```yaml
conformance:
  spec: SPEC_hierarchical_testing
  tiers_implemented: [T0, T1, T2, T3a, T3b]   # T4 reserved
  clusters: [chpc, ris]                        # both SLURM (§5)
  contexts: [S, H]                             # Ralph-enabled ⇒ include S
  optional_markers: [hcp_data, benchmark]
  caching:
    correctness_force_cold: true               # §7.1
    perf_caches_persisted: [numba, pip, hypothesis]   # §7.2
    result_memoization: testmon-fast-tier-only  # §7.3, or 'none'
  semantic_checks: {layer_a: true, layer_b: advisory}  # §4.6
  coordination_plane: github                   # §6.3; control plane
  deviations: []                               # each cites the §ref overridden
```

## §15 References

- `~/.claude/CLAUDE.md` — universal standards (§ Compute Environments, § TDD,
  § DRY, Option A, auto-compaction).
- `~/.claude/docs/testing-standards.md` — generic TDD workflow (peer).
- `~/.claude/docs/coding-standards.md` — SOLID/DRY, canonical Ruff config.
- `~/.claude/docs/hpc-sync-reference.md` — Option A; cluster topology.
- `~/.claude/docs/ralph-toolkit-reference.md` — sandbox devcontainer topology;
  `supervisor-finalize.sh` host-side finalizer.
- `~/.claude/docs/SPEC_development_workflow.md` — coordination/audit plane: PR
  taxonomy, PR-body contract, squash-merge, branch protection, fan-out, Ralph
  extraction (the consumer of the `hpc-ci` verdict).
- `~/.claude/docs/PLAYBOOK_hierarchical_testing.md` — operational companion.
- `~/PycharmProjects/analytic_signal_sst/specs/infrastructure/` — reference
  implementation (testing architecture, CI, numerical regression).
