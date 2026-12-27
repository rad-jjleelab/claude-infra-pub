# Ralph Wiggum → ecosystem migration plan

**Status:** approved plan, not yet executed. **Date:** 2026-06-01.
**Author of plan:** brainsmash-interop session (handed off for fresh-context execution).
**Parallel reference:** `~/.claude/docs/hpc-toolkit-reference.md` (this migration mirrors that model).

Ralph Wiggum is the sandboxed autonomous-coding-loop infrastructure that today
lives only in `analytic_signal_sst` (asst): a devcontainer sandbox + `supervisor.sh`
loop + host-side `supervisor-finalize.sh` + a host-local `<repo>-sandbox.git` bare
repo + four git hooks + the `specs/ralph_wiggum/` spec bundle. This plan extracts
it into a project-agnostic toolkit and rolls it to three brainsmash repos.

---

## 0. Fresh-context bootstrap (read this first, in order)

1. **This plan** (decisions + phases + seam design + worktree discipline).
2. `~/.claude/docs/hpc-toolkit-reference.md` — the proven extraction/sync model this mirrors.
3. asst `specs/ralph_wiggum/README.md` → `porting.md` (file inventory + the per-project
   knob table) → `hooks.md` (the four hooks' contract). Skim `supervisor.md` / `sandbox.md`
   for topology; cite, don't duplicate.
4. **Start at Phase 0.** Phases 0–1 touch only `~/.claude/` (no project clone).

**Recommended session root:** `analytic_signal_sst` (the read-only-authorized source of
truth; Phases 0–2 read asst heavily and write only to `~/.claude/`).

---

## 1. Locked decisions (2026-06-01)

| # | Decision |
|---|---|
| R1 | **Distribution:** a new project-agnostic toolkit at **`~/.claude/ralph-toolkit/`** (`bin/` + `devcontainer/` + `templates/` + `install.sh` + `ralph-toolkit-sync.sh`), paralleling hpc-toolkit. Copy-not-symlink. NOT the per-repo copy-and-substitute that `porting.md` describes today. |
| R2 | **Hooks:** **base + extension seam.** hpc-toolkit hooks stay the base (gitleaks/ruff/Pattern A′ HPC-CI auto-fire); Ralph layers its sandbox coordination + back-pressure + `post-commit`/`post-checkout` through an extension hook, analogous to hpc-toolkit's existing `ci_pr_extras.sh`. Non-Ralph repos are unaffected. |
| R3 | **Scope (opt-in):** `brainsmash-adapter`, `brainsmash-analysis`, `brainsmash-inference`. **NOT** `brainsmash-interop` (keystone contract layer, must stay dependency-light) and **NOT** the GPL `brainsmash` fork. |
| R4 | **Canary:** **`brainsmash-analysis`** (first full install + proof-out before the other two). |
| R5 | **Boundary:** Ralph is operator/dev infra → lives in `~/.claude/`, never in interop. |
| R6 | **Host-profile knob:** bind Ralph's per-project `<PROJECT>_HOST_PROFILE` to the canonical **`BRAINSMASH_HOST_PROFILE`** (interop's), not four new env vars. |

---

## 2. Worktree discipline (MANDATORY for every cross-repo write)

Every brainsmash-* / asst repo holds a **quiescent-but-live Claude session**. This
migration **MUST NOT write to any project's primary clone.** All cross-repo writes
go through a **secondary git worktree**:

- Use the **`/worktree-push`** skill to create a secondary worktree under a sibling
  dir, do the work there, **`/worktree-commit`** to land WIP, **`/worktree-status`**
  to check drain-readiness, **`/worktree-merge-pr`** to land + clean up, and
  **`/worktree-pop`** to remove a spent worktree. (`/worktree-close` pre-flights a
  secondary worktree for handoff.)
- **asst's own session** performs Phase 2 (re-expressing asst's hooks as
  base+extension) **in a `/worktree-push` worktree of asst**, not on asst's primary
  `main` — its primary clone may hold live Ralph/sandbox state.
- The canary (Phase 3, analysis) and roll-out (Phase 4) are each done in a
  `/worktree-push` worktree of that repo, landing via `/worktree-merge-pr`.
- **Do not confuse** these operator worktrees with Ralph's *own* sandbox/worktree-per-
  spec topology (that is part of what's being installed, not how we install it).

Phases 0–1 are the exception: they write only to `~/.claude/` (machine-global toolkit),
so no project worktree is needed.

---

## 3. The phases (consequential parts in **bold**)

### Phase 0 — Extract the toolkit (`~/.claude/ralph-toolkit/`; touches no project clone)
- Copy asst's executables into `ralph-toolkit/bin/` (`supervisor.sh`,
  `supervisor-finalize.sh`, `sync-sandbox.sh`, `setup_sandbox_bridge.sh`,
  `bootstrap_ralph_bundle.sh`), `devcontainer/` (Dockerfile, devcontainer.json,
  init-firewall.sh, postCreate.sh), `templates/specs/ralph_wiggum/`, `templates/PROMPT.md`.
- **Parametrize the knobs** (`porting.md` §2) into a `ralph.conf` schema that
  **reuses `hpc/project.conf`** where they overlap (`CONDA_ENV`) and binds the
  host-profile knob to **`BRAINSMASH_HOST_PROFILE`** (R6).
- **Author `install.sh` + `ralph-toolkit-sync.sh`** (copy-not-symlink; `--dry-run`;
  per-project `ralph.conf` never overwritten by sync — same partition rules as hpc-toolkit).
- **Split the security layer (§5):** only the portable parts of `git-security.md` go
  in the toolkit; asst-domain gates stay in asst.
- Deliverable that documents the built toolkit: **`~/.claude/docs/ralph-toolkit-reference.md`**
  (write it here, in Phase 0 — it is NOT a pre-/clear artifact).

### Phase 1 — Build the hooks base+extension seam (`~/.claude/`; the linchpin)
- **Add an extension point to the hpc-toolkit hooks** (e.g. `hooks/pre-push` and
  `hooks/pre-commit` source an optional `hooks/ralph_extras.sh` if present — mirroring
  the `ci_pr_extras.sh` seam). This is an edit to **`~/.claude/hpc-toolkit/`** and must
  be a no-op when the extension is absent (non-Ralph repos unchanged).
- **ralph-toolkit ships the extension** (`ralph_extras.sh` + `post-commit` + `post-checkout`)
  carrying: sandbox-lock ref, forensic-ref allowlist (`refs/quarantine/*`,
  `refs/supervisor-logs/*`, `refs/sandbox-lock/*`), L5a intra-sandbox push guard,
  mid-tier back-pressure, host→sandbox auto-sync.
- **Re-sync the hpc-toolkit seam into interop+the three targets is deferred** until the
  seam is proven (Phase 2). Do not broadcast a hooks change before it's validated.

### Phase 2 — Validate the seam against asst (the conformance oracle)
- asst is the **only** repo with the two hook systems already merged. In a
  **`/worktree-push` worktree of asst**, re-express asst's merged hooks as
  **base(hpc-toolkit) + extension(ralph_extras.sh)** with **zero behavior change**.
- **Acceptance:** asst's pre-commit/pre-push/post-commit/post-checkout behave
  byte-for-byte as before (its existing hook tests stay green). This proves the seam
  before any other repo touches it. Land via `/worktree-merge-pr`.

### Phase 3 — Canary install into **brainsmash-analysis** (R4)
- In a **`/worktree-push` worktree of analysis**, run `ralph-toolkit/install.sh` →
  drop `supervisor*.sh`, `sync-sandbox.sh`, `.devcontainer/`, `scripts/`,
  `specs/ralph_wiggum/`, `ralph.conf`, and the `ralph_extras.sh` hook extension.
- **Verify the full loop:** devcontainer builds; `supervisor.sh` runs an iteration;
  the composed hooks fire (gitleaks/ruff/**Pattern A′ `hpc-ci` auto-fire still works**
  + Ralph back-pressure); `supervisor-finalize.sh --validate/--flip-spec/--merge`
  lands a spec; the `<repo>-sandbox.git` bridge round-trips.
- **Author `docs/ralph_loop.md`** for analysis (operator runtime guide — in scope).
- Land via `/worktree-merge-pr`.

### Phase 4 — Roll to inference + adapter
- Repeat Phase 3 per repo, each in its own `/worktree-push` worktree + PR, **after**
  the analysis canary proves out. Each gets its own `docs/ralph_loop.md`.
- **Note inference's packaging churn** (setup.py→pyproject + src-layout, its own pending
  SDK work) — sequence Ralph adoption around that to avoid colliding with the held session.

### Phase 5 — Per-repo finish + cleanup
- Each repo: finalize **`docs/ralph_loop.md`**, add a pointer from
  `specs/ralph_wiggum/README.md`, update **`PROJECT_DIVERGENCES.md`** with the
  substitution map actually used, and **retire any ad-hoc vendored copies**.
- Backfill `ralph-toolkit-reference.md` with the per-project profiles table
  (mirroring hpc-toolkit-reference's profiles section).

---

## 4. Hooks seam — design detail
- The seam is a **source-if-present** include: hpc-toolkit's `pre-commit`/`pre-push`
  end with `[ -f "$REPO/hooks/ralph_extras.sh" ] && . "$REPO/hooks/ralph_extras.sh"`.
- `ralph_extras.sh` contributes only the Ralph-specific phases; it **must not**
  re-implement gitleaks/ruff/Pattern A′ (those stay in the base).
- `post-commit`/`post-checkout` are Ralph-only hooks (hpc-toolkit doesn't ship them),
  so they install cleanly alongside without a seam.
- **Invariant:** with no `ralph_extras.sh`, the hooks behave exactly as today. This is
  what protects interop and the GPL fork.

## 5. Security-layer split (`git-security.md`, 901 lines)
- **Portable → toolkit:** gitleaks config, secret-scan regex catalogue, `GIT_*`
  environment sanitization, the `SafeDataRoot` path-allowlist primitive, large-binary/
  DICOM/credential data-control guards.
- **asst-domain → stays in asst:** `zeta_tilde` on-disk guard, entropy-scanner
  thresholds, project-specific sensitive-path lists. (Same discipline applied when the
  repo-mgmt audit declined to propagate asst's project-specific gates.)

## 6. Knob reconciliation (`porting.md` §2 → ecosystem)
- `CONDA_ENV_NAME` ← `hpc/project.conf::CONDA_ENV` (already per-repo).
- `<PROJECT>_HOST_PROFILE` env var → **`BRAINSMASH_HOST_PROFILE`** (R6); inside the
  sandbox it is set to `devcontainer` as today.
- `REPO_BASENAME` / `PACKAGE_NAME` / sandbox + worktree sibling dirs → derived from the
  repo basename (already portable in asst's scripts).
- `EDITABLE_INSTALL_EXTRAS` → `dev` (matches each repo's `.[dev]`).

## 7. Risks / watch-items
- **The hooks seam is load-bearing** — a regression silently disables the Pattern A′
  `hpc-ci` auto-fire the whole ecosystem's CI depends on. Phase 2's zero-behavior-change
  proof against asst is the gate; do not skip it.
- **Held-session collisions** — every target repo has live WIP; worktree discipline (§2)
  is mandatory, and inference's packaging migration needs sequencing (Phase 4 note).
- **Devcontainer weight** — firewall + named volume + clone-from-bare; the canary
  (Phase 3) must actually build and round-trip before rolling further.
- **Don't write Ralph into interop or the GPL fork** (R3/R5).

---

## 8. Phase 4 execution plan (added 2026-06-02; Phases 0–3 complete)

Phase 3's canary on `brainsmash-analysis` is **PROVEN** (live loop closes
end-to-end on Opus 4.8). The toolkit now carries the fixes the canary surfaced,
so Phase 4 rolls Ralph onto `brainsmash-adapter` + `brainsmash-inference` using
the canary as the template. Full record: `~/.claude/docs/ralph-toolkit-reference.md`
§ Phase 3.

### 8.0 Live facts (2026-06-02)

| | `brainsmash-adapter` | `brainsmash-inference` |
|---|---|---|
| conda env (`hpc/project.conf`) | `brainsmash_adapter_py313` | `brainsmash_inference` |
| packaging | pyproject, flat layout | **setup.py** (no pyproject), flat |
| working tree | `main`, clean | `chore/prune-stubs`, ~20 dirty (live WIP) |
| hard blocker | pyproject pins `brainsmash @ git+…@python313-support` — **branch never pushed to GitHub** → main-package `pip install -e .` fails in the sandbox | setup.py→pyproject+src migration churn + held session |

### 8.1 Bake in the canary lessons (verify per repo)
- **F1** — launch `supervisor.sh --dangerously-skip-permissions` (firewalled sandbox).
- **F2** — `HOOK_TOOLING` by-name install is in `postCreate.sh.template`; **tune the
  list per repo** if its hooks use extra tools (mypy/flake8). NEVER rely on a
  project `.[dev]` extra (may pin private/cross-repo deps → unsatisfiable).
- **F3** — `.supervisor/` auto-gitignored by `sync-sandbox.sh`.
- **Model** — set `CLAUDE_MODEL`/`ANTHROPIC_MODEL` in each devcontainer `containerEnv`
  to the **current** Opus id (`claude-opus-5` as of 2026-09-22; this line read
  `Opus 4.8` until then — verify the roster before pinning, since a retired id runs
  the wrong model without erroring). The supervisor default is already `opus`.
- **Auth** — operator `/login` in-container once.
- **Install delivery** — the install sits on a `chore/*` branch, which the
  post-commit hook does NOT sync to the bare. Either **seed the bare locally**
  (canary Option A, prove-before-merge) or **merge the install PR to main first**,
  before the container can run the loop.
- **Worktree discipline (§2)** — each install in its own `/worktree-push`
  worktree + draft PR; both target repos hold live sessions → never touch primaries.

### 8.2 Sequencing: adapter first, inference second
Adapter is structurally ready (clean `main`, pyproject) with one surgical blocker;
inference needs a packaging migration and has live WIP (matches §3's "sequence
around inference's churn").

**Step A — `brainsmash-adapter`** *(HELD — see 8.3)*
- **A0 (gating prerequisite):** resolve the `brainsmash@python313-support` pin so a
  clean `pip install -e .` works in the firewalled sandbox — either push the
  `python313-support` branch to `github.com/jjleewustledu/brainsmash`, or re-pin to
  `@master`/a commit SHA on origin. This is the main package, not a tolerated aux —
  the build hard-fails without it.
- A1 `/worktree-push chore/install-ralph-wiggum` in adapter.
- A2 `install.sh <adapter> --conda-env brainsmash_adapter_py313 --aux-projects "brainsmash brainsmash-interop"`.
- A3 review `ralph.conf`; add `CLAUDE_MODEL`/`ANTHROPIC_MODEL=claude-opus-5` (current id; was `claude-opus-4-8`) to the
  rendered `devcontainer.json`; confirm `HOOK_TOOLING` covers adapter's hook tools.
- A4 `setup_sandbox_bridge.sh` → `brainsmash-adapter-sandbox.git`; `install_hooks.sh`;
  commit → draft PR.
- A5 build devcontainer; verify the canary checklist (env name, aux warn+skip,
  pytest-cov via HOOK_TOOLING, `.supervisor/` ignored, `/login`, model=opus).
- A6 dry-run + one live `--dangerously-skip-permissions` iteration on a small spec to
  prove the loop closes (commit → pre-push → push-to-bare).
- A7 author `docs/ralph_loop.md`; land via `/worktree-merge-pr`.

**Step B — `brainsmash-inference`** *(after A proves + inference churn settles)*
- B0 sequencing gate: wait for `chore/prune-stubs` to land; decide on setup.py→
  pyproject+src. Toolkit `pip install -e .` works with setup.py, so Ralph CAN install
  pre-migration — but coordinate with the held inference session.
- B1–B7 mirror A1–A7 with `--conda-env brainsmash_inference --aux-projects "brainsmash brainsmash-interop"`;
  watch `HOOK_TOOLING` if inference's test/lint stack differs, and src-layout once migrated.

### 8.3 HOLD on Step A (operator gate, 2026-06-02)
**Step A is held until `brainsmash-adapter`'s preliminary refactoring completes**
(operator decision). Do not begin A0–A7 before then. The refactoring may also change
or subsume A0 (the `brainsmash` dependency pin), so re-confirm 8.0's adapter facts
when the hold lifts. Inference (Step B) remains gated behind A regardless.

### 8.4 Risks (additions for Phase 4)
- **Adapter `brainsmash` dep (A0)** is the critical-path build blocker — nothing
  builds until it's resolved (and it's now behind the preliminary-refactor hold).
- **CI capacity** — asst PR #78 timed out at 45 min on tier1_cpu (job 6943275);
  adapter/inference CI suites may need timeout headroom or sharding before relying on
  their `hpc-ci` gates.
