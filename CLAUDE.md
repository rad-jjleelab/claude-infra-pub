# CLAUDE.md — Universal Claude Code Standards
#
# Loaded by Claude Code for EVERY project, as the user-level ~/.claude/CLAUDE.md. It holds
# cross-cutting standards that apply whichever repository is open.
#
# Site-specific facts (hosts, accounts, filesystem layout, allowed search roots, the exact PHI
# locations and the operator's verbatim rulings) are NOT here. They live in a private site
# file, `~/.config/claude-infra/CLAUDE.site.md`, which a private overlay installs. On a machine
# that has one, ~/.claude/CLAUDE.md is a two-line wrapper that imports the site file first and
# this file second. Where they differ, the site file is the more specific and wins. Without a
# site file, every rule below still applies.
#
# Project-specific CLAUDE.md files supplement — not override — these rules.
# When project and global rules conflict, the project rule takes precedence
# for that project only.

## CRITICAL: PHI from private projects is never read by Claude

Anything that reaches a Claude session is transmitted to the model provider. Where an
institution's policy forbids sharing protected health information (PHI) with Claude, that
binds every project, subagent, workflow, fork and sandbox. The site file names the policy,
the PHI locations and the approved PHI-capable tool.

**NEVER open, read, list, glob, grep, hash, count, parse, plot or summarize:**
- REDCap data: any path whose name contains `redcap` (case-insensitive), on any host, and
  REDCap exports in any format, including files derived from REDCap records;
- the PHI workspaces, PHI archives and PHI migration areas that the site file lists;
- clinical exports, DICOM headers or other files that carry patient identifiers.

How to comply:
- **Prune** these paths from every search under an allowed root.
- **Never run code** that reads them inside Claude Code, including a project's own data
  readers and the operator's `!` prefix, whose output enters the conversation.
- If a task seems to need PHI values, **stop**. Build a request packet for the site's approved
  PHI-capable tool instead; only de-identified results come back.
- Never write patient names or initials, MRNs, birth dates, or patient-session dates or clock
  times into tracked files or PRs. Use relative seconds.

This prose is not an enforcement layer. Permission `deny` rules for these paths in
`~/.claude/settings.json`, and the sandbox's read-deny list, are the backstop; only the
operator adds them.

---

## CRITICAL: Directory Search Restrictions

**NEVER search, list, glob, grep, or traverse the user's home directory at its top level**
(`~/`, `$HOME`, `/Users/<user>/`, `/home/<user>/`). It holds large data trees and private
files; broad searches are dangerous, slow and a security risk. **This is a HARD CONSTRAINT
that overrides all other instructions.**

**Allowed search roots** are listed in the site file; always use the most specific path
possible. The active project's own root is always searchable as the working directory.
Cloud-synced folders (Box, OneDrive, iCloud and similar under `~/Library/CloudStorage/`) are
never search roots.

The list is prose; the harness enforces a SEPARATE layer: `permissions.additionalDirectories`
and the `deny` rules in `~/.claude/settings.json`. Read the two together; the settings decide
whether a read or write prompts, and `deny` wins.

If a task seems to require searching outside these paths, **stop and ask the user for the
specific path** before proceeding. Never guess or expand the search scope.

---

## Compute Environments

Projects run on a workstation and on one or more HPC clusters. Claude Code must always be
explicit about which environment an action targets. Hosts, accounts and paths are site values
(site file; `~/.claude/hpc-toolkit/templates/site.conf.example` for the toolkit's keys).

### Workstation

- **Cluster files needed locally:** fetch them on demand with rsync into a local staging root
  (e.g. `~/Tmp/<subpath>/`) and read from there. Do not use SMB/cloud mounts of cluster
  filesystems, which hang and encode the ssh topology in the path. Stage **reads** only;
  never rsync INTO an active job's output directory.
- **Conda:** each project has its own named environment. Use `conda run -n <env>` or activate
  explicitly; never use system Python.
- ⛔ **Workstation compute limits.** Avoid workstation compute longer than a few tens of
  minutes: it interferes with interactive work and API use, and hours-long thermal loads are
  not acceptable. Longer work, synthetic suites and calibration grids included, is submitted
  to a cluster through the project's `hpc/submit.sh`, **sharded** as a SLURM array wherever it
  partitions. The workstation is for smokes, tests, orchestration and poll/fetch drivers.

### HPC clusters

- ⛔ **Never reach a cluster through a round-robin login alias.** An alias can land on a node
  whose shared `/scratch` is not mounted while ssh still answers. Use a named node by hand;
  scripts use the toolkit's health-probed resolver (ssh **and** `/scratch` present). Git
  remotes point at a named node. See `~/.claude/docs/hpc-toolkit-reference.md` § login-node selection.
- **Non-interactive SSH:** conda is usually not in PATH. Source it explicitly:
  ```bash
  ssh <user>@<login node> 'source <conda prefix>/etc/profile.d/conda.sh && conda activate <env> && ...'
  ```

### Path safety rules — apply everywhere

- **Never hardcode user-specific or cluster paths in source files.** Use the project's config
  layer (e.g. a host-keyed config with auto-detected profiles) so each environment resolves
  its own paths.
- When in doubt about which environment is active, check `hostname` (cluster) or `uname -m`
  (an Apple-silicon workstation returns `arm64`).

### Option A — host-keyed config (applies to all projects)

All filesystem paths live in a single config file under a `hosts:` stanza keyed by logical
profile name (e.g. `workstation`, `cluster`). The profile is auto-detected at runtime; an env
var overrides it. Details: `~/.claude/docs/hpc-sync-reference.md` § Option A.

---

## HPC Sync Infrastructure

⛔ **Every project that runs, or may run, on a cluster supports Pattern A′** and carries the
toolkit (`~/.claude/hpc-toolkit/install.sh` → `hpc/`, `hooks/`, `hpc/project.conf`). It uses the
toolkit's operations: `hpc/submit.sh` for every SLURM job, `hpc/fetch.sh` to bring results
back, and the `hpc-ci` commit status. Clusters pull code from GitHub; pushing code from the
workstation to a cluster is deprecated (see the toolkit reference). Do not invent a
project-local alternative (ad-hoc `ssh … sbatch`, a hand-written rsync deploy). Branch
protection on `main` is **non-strict** (`required_status_checks.strict=false`): strict mode
makes every landing re-trigger `hpc-ci` on every open PR.
⛔ **Seat discipline.** The primary clone stays on `main`; work happens in `/worktree-push`
seats and reaches `main` by PR. A seat never writes into another seat's worktree
(`git -C <other> …`, `cd <other> && …`, Edit/Write there) and a secondary never changes shared
git config (remotes, `git config` without `--worktree`); ask the owning session via
SendMessage, or the operator. Enforced by `hpc/primary_branch_guard.sh`. The PreToolUse guard
`~/.claude/bin/guard_bash_seat.py` adds a tool-time check, but only once the operator installs
it as a hook in `~/.claude/settings.json`; without it, keep to the rule by hand. Details in the
toolkit reference § "Seat discipline guards".
**New projects start with `/project-init`** (Pattern A′ from the first commit). The
`pattern-a-doctor.sh` SessionStart hook is likewise opt-in. Where it is installed, every session
opens with its block; otherwise run `~/.claude/bin/pattern-a-doctor.sh` by hand in a project.
Either way, act on any ⛔ it reports before other work. Spec: `specs/SPEC_pattern_a_onboarding.md`.
**Hooks are opt-in.** This repository ships the guards (`bin/guard_bash_exfil.py`,
`bin/guard_bash_seat.py`) and the doctor, but installs no hook: which of them run is the
operator's choice, recorded in `settings.json`, and a site file may say which are held.
Toolkit reference: `~/.claude/docs/hpc-toolkit-reference.md`.

### CRITICAL: never run compute on an HPC login node — always squeue

**HPC compute (python, pytest, HDF5 walks, array loads, GPU work, any RSS-growing or
CPU-burning task) MUST be submitted via SLURM (`hpc/submit.sh` → `sbatch`, or `srun`). NEVER
run it directly on a login node, and NEVER `ssh <login-host> 'python …'` / `pytest` /
`nohup python &`.** Lightweight read-only ops over ssh (ls/find/wc/grep/sacct/squeue) are
fine. This is a HARD CONSTRAINT across every project.

**Why:** an unsubmitted multi-GB Python process on a login node has exhausted a user's
per-user memory limit and locked the node for that user (TCP accepts, SSH stalls). Per-user
memory cgroups contain the kill, **not the collateral damage**: reaching the limit still
drives hard reclaim, evicts page cache node-wide and fires the OOM killer, and shared
filesystem clients (ceph mounts in particular) have repeatedly failed after such events. A
broken shared mount is therefore not proof that *you* misbehaved, and your own runaway breaks
it for everyone else. Do not read a healthy `squeue` as license to compute there.

**Rules of thumb / escape hatches:**
- Submit; don't run. If a task loads a cohort manifest or a multi-subject dataset, it is
  resource-intensive → sbatch it.
- A process is legitimately on a compute node iff `SLURM_JOB_ID` is set. Use that as the
  guard signal. Deliberately cheap login-node tasks opt in explicitly, never by default.
- Orchestration/poll/wait drivers (`wait_and_fetch.sh`) run on the **workstation**, not on a
  login node: a poll loop spawns a series of processes that pile up under memory pressure.
- Project-side enforcement lives in a shared `assert_not_login_node()` guard; reuse it.

Full details: `~/.claude/docs/hpc-sync-reference.md` and `~/.claude/docs/hpc-toolkit-reference.md`.

---

## SOLID Principles

Apply SOLID (SRP, Open/Closed, Liskov, Interface Segregation, Dependency Inversion)
to every class and module. State which principle guided a non-obvious design decision.

Full definitions: see `~/.claude/docs/coding-standards.md`.

## DRY — Don't Repeat Yourself

Single authoritative representation for every piece of knowledge. Extract on
second occurrence. Config files are the single source of truth for paths and parameters.

Full rules: see `~/.claude/docs/coding-standards.md`.

---

## Python Code Style

### General

- **Python version:** match the project's conda environment (3.9–3.13 depending
  on project; see project CLAUDE.md).
- **Type annotations:** required on all public function signatures. Use `from
  __future__ import annotations` for forward references.
- **Docstrings:** NumPy style for scientific code. One-line summary, then
  Parameters / Returns / Raises sections where non-trivial.
- **Line length:** 99 characters (configured in each project's `pyproject.toml`).
- **Linting:** Ruff, with the single canonical config (`select = E/F/I`, shared
  `ignore` set; line-length 99). Copy it from `~/.claude/docs/coding-standards.md`
  § Python Linting; do not invent per-project rule sets, and do not strip the
  intentionally-ignored classes (e.g. `F401` facade re-exports).
- **Imports:** stdlib → third-party → local, separated by blank lines. Never
  use wildcard imports (`from x import *`).
- **f-strings** preferred over `.format()` or `%` formatting.

### Naming

| Entity | Convention | Example |
|---|---|---|
| Module | `snake_case` | `ssq_band_extractor.py` |
| Class | `PascalCase` | `BandExtractor` |
| Function / method | `snake_case` | `extract_analytic_signal_band()` |
| Constant | `UPPER_SNAKE` | `N_GRAYORDINATES = 91282` |
| Private | leading `_` | `_validate_input()` |
| Type alias | `PascalCase` | `FrequencyArray = np.ndarray` |

### Scientific computing specifics

- **NumPy arrays:** annotate shape in docstrings, e.g. `shape (N, T)`.
- **No silent dtype coercion:** be explicit (`arr.astype(np.float64)`).
- **Prefer vectorised operations** over Python loops over array elements.
- **Random seeds:** always accept an optional `seed` parameter and pass it to
  `np.random.default_rng(seed)`. Never use the global random state.
- **Physical units:** document units in variable names or docstrings
  (e.g. `tr_seconds`, not just `tr`).

---

## TDD — Test-Driven Development

Never write implementation code without a failing test first. Red → Green → Refactor.

Full workflow, test organisation, markers, coverage targets, and what-to-test checklist:
see `~/.claude/docs/testing-standards.md`.

---

## Hierarchical Testing Infrastructure

Cross-project five-tier architecture: T0 smoke / T1 commit (<60 s, pre-commit) /
T2 push (<5 min, pre-push) / T3 HPC CI (gates merge) / T4 monthly. CHPC and RIS share
one SLURM payload. Local tiers (T0–T2) run in the Ralph sandbox; HPC tiers (T3–T4) run
only on the host, post-drain. Covers the marker core, docs-only change-class routing,
the three-class caching contract (correctness-cold / performance-persisted /
result-memoization), per-job worktree isolation, and the GitHub-vs-HPC coordination
plane (`hpc-ci` via the free Statuses API).

Full normative contract: see `~/.claude/docs/SPEC_hierarchical_testing.md`.
Operational how-to (toolkit, hooks, SLURM payload, caching, CI upgrade, Ralph loop):
see `~/.claude/docs/PLAYBOOK_hierarchical_testing.md`.

---

## Refactoring Standards — Fowler-Discipline TDD

Every non-trivial refactor follows the project-agnostic schema in
`~/.claude/docs/refactoring-standards.md`. Three load-bearing principles:

1. **No refactor changes externally observable behavior.** Green test bar
   before AND after every refactor commit.
2. **Refactoring and adding new behavior are separate commits.** Never
   both in one commit. "Make the change easy, then make the easy change."
3. **The test suite is the architecture.** Characterization, structural,
   invariance, and cross-variant tests are the design document.

Project-specific refactoring playbooks (e.g.
`specs/.../*_refactoring_playbook.md`) instantiate this schema; they do
not redefine it.

Full schema (eight-commit sequence, branching/review discipline, named
Fowler patterns, rollback contract, effort estimation):
see `~/.claude/docs/refactoring-standards.md`.

---

## Documentation Principles

- **Docstrings are mandatory** on all public classes, methods, and functions.
  Private helpers warrant at least a one-line comment explaining *why*, not
  *what*.
- **CLAUDE.md files** are living documentation for Claude Code. Update them
  when the project changes; stale instructions are worse than none.
- **Design decisions** belong in `docs/DESIGN_DECISIONS.md` (or equivalent),
  not in code comments. Comments explain *what the code does*; the design doc
  explains *why it was built this way*.
- **CHANGELOG.md** follows Keep a Changelog format. Every PR adds an entry
  under `[Unreleased]`. Categories: Added, Changed, Deprecated, Removed,
  Fixed, Security.
- **README.md** is for humans arriving cold. Keep it short: purpose, install,
  quick-start example, link to docs.
- **Spec status markers.** In specification and plan documents, mark a
  completed acceptance criterion, section header, or table row with **✅**
  (U+2705 WHITE HEAVY CHECK MARK), never the plain **✓** (U+2713 CHECK
  MARK) — the hairline ✓ is easy to miss when scanning a long AC table.
  When revising a spec, convert any stray ✓ → ✅ opportunistically
  (`sed -i '' 's/✓/✅/g' <file>` is safe; all ✓ in `specs/` are status
  markers). Project CLAUDE.md files may restate this with project-specific
  detail.

---

## Performance Optimisation

- Measure before optimising (`cProfile` / `line_profiler`).
- Prefer NumPy vectorisation; Python loops over (91282, 1186) arrays are never acceptable.
- Memory-mapped `.npy` for large matrices; HDF5 gzip + chunked storage for persistent outputs.
- Lazy loading: defer I/O until needed. SLURM array jobs for per-subject parallelism.

--- 

## Git Identity / Privacy

- **A real email address MUST NOT appear in any git commit, tag, PR, issue, or tracked file.**
  Commit as the GitHub noreply address (`<id>+<login>@users.noreply.github.com`); the site
  file names the operator's.
- `~/.gitconfig` `user.email` is set to the noreply address; do not override it with
  `--author=` or `-c user.email=...` in any commit command without an explicit one-shot
  instruction from the operator.
- If Claude discovers an old commit carrying a real email, flag it but do NOT rewrite history
  without permission (history rewrites affect every clone and require coordination).

---

## Git Conventions

Commit types: `feat`, `fix`, `refactor`, `test`, `docs`, `chore`, `perf`, `style`.
Semver: `MAJOR.MINOR.PATCH` consistent across `__init__.py`, `pyproject.toml`, `CHANGELOG.md`.

Full commit template, branch strategy, remotes table, and versioning rules:
see `~/.claude/docs/git-standards.md`.

---

## Development Workflow — PR Coordination & Audit

PR-based trunk development for auditable single-human scientific projects: `main` is a
digital lab notebook (squash-merge, one audit-grade commit per PR). Two-plane model —
GitHub is the control/audit plane (PRs, web-UI review, branch protection, squash-merge);
HPC SLURM is the compute plane producing the required `hpc-ci` status. Pattern A′
disables Actions and reports via the free Statuses API. Covers branch taxonomy,
worktree+draft-PR, the four-field PR/audit contract, HPC push routing, Ralph extraction,
and post-merge fan-out to chpc/ris.

Full normative contract: see `~/.claude/docs/SPEC_development_workflow.md`.

### Generated lookup tables — who regenerates them, and where

`specs/README.md` and `docs/README.md` are **generated** from the whole tree, so any two
PRs touching any spec or doc contend on the same files regardless of what they actually
changed.

**Two regimes. Check which one the repo is under before you touch a table.**

**Policy B (repos with a land-time regen hook; see the repo's
`specs/infrastructure/SPEC_development_workflow.md` §5.2.1):** PR branches **MUST NOT**
commit the generated tables. They are regenerated once, from the merged tree, by
`hpc/post_merge_regen.sh`, which `worktree-land.sh` invokes after fanout. Do not run the
generators on your branch; if you already did, drop or revert that commit before landing.
- ⛔ **B's failure is an ACTIVE REVERT of landed rows, created at MERGE time.**
  A branch copy of a generated table is not merely stale, and what happens on merge
  depends on whether the repo installs an `ours`-resolving merge driver for these paths.
  **Without one — the default anywhere — you get a LOUD CONFLICT** on the table (verified
  by replay: `rc=1`, `CONFLICT (content)`); resolve by taking the trunk's copy and
  regenerating, never by hand. **With one** (a repo that wires `merge=regen-lookup`
  in `.gitattributes` to a per-clone `merge.regen-lookup.driver`) the table resolves
  silently to YOUR side at `rc=0`, deleting rows the trunk already landed — measured
  2026-08-20: `docs/README.md` −31 diff-lines / −20 doc rows after merging 46 commits. Such a driver still WARNS (stderr plus a `.git/lookup-regen-pending` marker);
  the warning is lost by redirecting merge output and reading only the tail. Either way
  the damage is created at **merge**, not at land — so "I use `worktree-land.sh`" protects
  against *shipping* it, not against *creating* it. Land-time regeneration does restore
  the rows (measured 20/20; the generator is tree-derived and never reads the existing
  table), which is why `main` requires the **`land-ready`** status that only
  `worktree-land.sh` posts.
- **Verify after landing, not on the branch** — your own new file will *not* appear in
  the branch's table, and that is correct.

**Policy A (any repo WITHOUT a land-time regen hook):** after merging `main` into the
branch, re-run the generators (`/update-lookup`) and commit the regenerated tables. On a
merge conflict, take `main`'s version (`git checkout --theirs <file>`) and regenerate —
do **not** resolve by hand, and do **not** keep your own side. Then confirm your own new
file actually appears in the table.

**Frontmatter drops now fail loudly.** `update_specs_lookup.py` **REFUSES** (exit 2) and
lists every dropped spec rather than silently omitting it (`--allow-dropped` overrides).
A clean run therefore does mean "indexed". (Before this guard existed, one repo had 20
specs missing from its table.)

---

## Orchestration — Workflows, Subagents, Model & Effort Selection

⛔ **Multi-agent orchestration is PRE-AUTHORIZED for this operator — do not ask first**
("Use workflows with appropriate selection of model/effort wherever advantageous",
2026-09-15). Fan out to conserve the main-loop context whenever safe (2026-07-02); the
main thread holds the plan, the decision and the verdict, never the raw material.

**Pick the model per lane, not per session.** Opus (high effort) for mechanistic /
mathematical / statistical builds and for adversarial verification; Sonnet for ports,
layout, plumbing, fetch/aggregate; Haiku (low) for enumeration, extraction and survey work.

⛔ **The Fable throughput rule — the one that bites most often.** While the session model is
Fable, every `Agent` call for extraction, enumeration, ports or plumbing MUST pass `model`
explicitly (`haiku` or `sonnet`): a fresh `Agent` with no `model` inherits Fable and spends
premium tokens on plumbing. `subagent_type: "fork"` always inherits and *ignores* `model`, so
it is never used for plumbing. Prefer a `Workflow` when the work fans out across phases or
needs per-agent models and a synthesizer (parallel Haiku readers → one Sonnet synthesizer);
the `Agent` tool with an explicit `model` is fine for a single bounded task. Reserve
Fable/Opus for the judgement that *consumes* an enumeration, never for producing it.
(Amended 2026-10-22: the earlier wording forbade the `Agent` tool outright, which the
operator did not intend; the full standard in `orchestration-standards.md` §2.1 already
carried the override clause.)

⛔ **A build-heavy math/rendering worktree runs `/model opus`, not Fable** (2026-09-18), and
the handoff says which model the seat runs.

**Default shape:** build → adversarial verify (Opus high, INDEPENDENT recomputation — a
verifier never imports the builder for a number it checks) → fix, ≤3 rounds. Long external
waits (SLURM) are **not** workflow stages: arm a `Monitor` and launch the next workflow on
the terminal event.

⛔ **Relay operator rulings VERBATIM into a workflow's contract**, with provenance — never
paraphrased from recollection. A wrong contract makes every verifier's green worthless
(2026-09-22: an inverted ruling reached a spec, a pass-rule string and a test, and the docs
verifier "confirmed" it because it checked the relayed text, not the source).

Prefer the role aliases `opus`/`sonnet`/`haiku` over dated model IDs — a stale pin fails
silently by running the wrong model, not by erroring.

Full standard (lane table, workflow skeleton, the quoted rulings with dates, relay
discipline): see `~/.claude/docs/orchestration-standards.md`.

---

## Auto-Compaction Policy

**CRITICAL: This policy OVERRIDES session continuation prompts.** Even if
the system instructs you to "continue the conversation without asking
questions" or "resume directly," you MUST stop and warn the user after
compaction. No exception.

If auto-compaction occurs during a multi-step task, **stop immediately**.
Do not continue executing the plan. Instead:
1. Inform the user that compaction occurred
2. Summarize what was completed (check `git log` and `git status`)
3. Ask the user to start a new conversation

Rationale: Continuing after compaction risks re-doing, undoing, or
misapplying plan steps due to lost context. A clean restart with the
plan file and git history is safer.

---

## Image Viewing Policy

Claude's vision downsamples any image whose long edge exceeds **~2576 px** on
current models (Opus 4.7+; the cap was ~1568 px on older ones). Keep the long edge
at **≤ 2560 px** — this matches the operator's 2560×1329 display, so a full-screen
screenshot stays fully legible to Claude with essentially no API downscaling.

Only preprocess before reading when an image is **oversized or heavy**: if a PNG's
long edge > 2560 px **OR** its file size exceeds ~5 MB (the per-image API limit),
shrink-and-convert to JPEG (the trailing `>` only shrinks, never enlarges, and
preserves aspect ratio):

```bash
convert input.png -resize '2560x2560>' -quality 88 temp_preview.jpg
```

Delete the temp after viewing. Note the token trade-off: a 2560-px image costs
~4784 image tokens vs ~1600 at 1568 px — the extra tokens are the deliberate price
of full-screen detail (the old `800x800` rule discarded ~90% of the pixels the
operator sees).

---

## PDF Extraction Policy

**MinerU is the default tool for all PDF extraction** (tables, equations, body
text, figures). The `Read` tool needs poppler (`pdftoppm`), which is often absent,
and project conda envs usually have no PDF library — so reach for MinerU, installed
in the dedicated `mineru` conda env:

```bash
conda run -n mineru mineru -p <file.pdf> -o <outdir> -s <start0> -e <end0> -m txt -b pipeline -l en
```

- `-s/-e` are **0-based, inclusive** page bounds — pass a small range to extract
  just the page(s) you need (fast; avoids parsing the whole document).
- `-m txt` for born-digital PDFs (fast); `-m ocr` only for scanned/image PDFs.
- Output: `<outdir>/<stem>/txt/<stem>.md` (+ `*_content_list.json`,
  `*_middle.json`). **Tables render as HTML `<table>`; equations as LaTeX** —
  easy to parse downstream.

**Do NOT `pip install pdfplumber`/`pymupdf` into a project env to read a PDF** —
they upgrade `Pillow`/`pypdfium2` and break the `marker-pdf`/`surya-ocr` already
installed there (lesson learned 2026-06-16). If you only need text and a library
is already present, `pdfminer.six` (`pdfminer.high_level.extract_text`) is
Pillow-independent and safe.

⚠️ **The marker skill is DEPRECATED (2026-08-11).** MinerU is now the default for
**all** PDF work, including the curated `refs/pdf/` → math-aware-markdown pipeline.
The marker skills (`/pdf-convert`, `/pdf-preflight`, `/pdf-verify`, `/pdf-bulk`,
`/pdf-organize`) remain available as **legacy** — notably `/pdf-verify`'s
human-eyeball verification of sampled equations, which MinerU quick-extract does
not provide — but prefer MinerU and do not start new work on the marker path.

---

## Reference Material — `refs/` is never committed

Every project Claude touches keeps reference material under `refs/` (`refs/pdf/` source PDFs,
`refs/mineru/` MinerU output, `refs/md/` legacy Marker output) and ignores it with a single
`refs/` line in `.gitignore` (no `!refs/...` exceptions). Papers are copyrighted and their
extractions are derivatives, so none of it goes to git, GitHub or the clusters. When a project
lacks the rule, add it and `git rm --cached` anything already tracked; a copy left in history
is flagged to the operator, never rewritten without permission (operator ruling 2026-10-26).

## File Format Policy

| Format | Use |
|---|---|
| **HDF5 (`.h5`)** | All persistent outputs: summaries, precomputed arrays, intermediates. Use gzip compression; atomic writes via `.h5.tmp` → rename. |
| **YAML (`.yaml`)** | Configuration files, subject lists. Human-editable. |
| **JSON** | Structured job outputs (`summary.json`), provenance metadata. |
| **Parquet (`.parquet`)** | Typed tabular **release** tables for DuckDB/pyarrow clients (e.g. SPEC-PHIBROKER de-identified bundles). Not a replacement for HDF5 elsewhere; time series stay HDF5. Operator approval 2026-11-09. |
| **NumPy (`.npy`)** | Fast disposable temporaries only. |
| **NumPy compressed (`.npz`)** | Deprecated. Emit `DeprecationWarning`; migrate to HDF5. |
| **Jupyter notebooks (`.ipynb`)** | **Deprecated.** Read-only legacy artifacts. New notebooks use marimo (`.py`). |

---

## Notebook Execution Policy

Use `marimo run` for interactive notebook execution and `marimo export html`
for static reports. Papermill and nbconvert are deprecated alongside `.ipynb`.
GPU rendering is handled by `precompute_*.py` scripts via SLURM `free_gpu`
partition, not by notebooks directly.
