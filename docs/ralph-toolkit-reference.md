# ralph-toolkit reference

Project-agnostic toolkit for the **Ralph Wiggum** autonomous-coding-loop
substrate first proven out in `analytic_signal_sst` (asst): a sandboxed
devcontainer + `supervisor.sh` loop + host-side `supervisor-finalize.sh` +
a host-local `<repo>-sandbox.git` bare repo + the `specs/ralph_wiggum/`
spec bundle. Parallels `~/.claude/docs/hpc-toolkit-reference.md`.

Migration plan: `~/.claude/docs/ralph-toolkit-migration-plan.md`
(approved 2026-06-01). This document is the **Phase 0** deliverable —
it describes the toolkit as built, the extraction decisions, and the
distribution model.

Normative contract (the "what MUST be true" this toolkit operationalizes):
`~/.claude/docs/SPEC_ralph_loop.md` — a peer of `SPEC_hierarchical_testing.md`.
This reference is the operational companion ("how"); the SPEC is the authority.

Spec anchor (the per-project bundle the toolkit installs):
`~/PycharmProjects/analytic_signal_sst/specs/ralph_wiggum/README.md`
→ `porting.md` → `hooks.md` / `supervisor.md` / `sandbox.md`.

> **Status:** Phases 0–3 complete (2026-06-02). The canary's live devcontainer
> loop is **PROVEN** on `brainsmash-analysis` — autonomous Opus 4.8 iterations
> close end-to-end (a SPEC-020 characterization pin + a red→green probe), with
> the composed hooks, push-to-bare, forensic archiving, and the drain quorum all
> firing. Phases 4–5 (roll to inference+adapter, finish) are **unblocked**; the
> canary install PR (bsa #7) carries the install + the Phase-3 fixes. See the
> migration plan.

## What this toolkit is

The repo-root scripts + `.devcontainer/` + `specs/ralph_wiggum/` bundle
that drive a Claude Code loop inside a firewalled devcontainer, with the
host and container coordinating only through a host-local **bare** repo
(Path A′ sandbox-clone topology):

```
host primary clone ──post-commit──► <repo>-sandbox.git (bare) ◄──clone── container /workspace
        │                                    ▲                              │
   supervisor-finalize.sh                     └───────── supervisor.sh ──────┘
   (--validate/--flip-spec/--merge)                       (iterates in-sandbox)
```

The substrate is project-agnostic IF the per-project values (conda env,
package name, dotfolder, aux projects, devcontainer resources) come from
a single config file — `hpc/ralph.conf` — read at runtime, plus a small
set of install-time-rendered artifacts (devcontainer.json, postCreate.sh)
that cannot self-configure.

## Layout

```
~/.claude/ralph-toolkit/
├── bin/                              — verbatim, runtime-config-driven (synced)
│   ├── supervisor.sh                 — in-container loop driver
│   ├── supervisor-finalize.sh        — host-side finalizer
│   ├── sync-sandbox.sh               — host-side .host-configs/ stager
│   ├── setup_sandbox_bridge.sh       — one-time bare-repo bridge (→ scripts/)
│   └── install_hooks.sh              — core.hooksPath installer (→ scripts/)
├── devcontainer/
│   ├── Dockerfile                    — verbatim (synced)
│   ├── init-firewall.sh              — verbatim (synced)
│   ├── postCreate.sh.template        — RENDERED once → .devcontainer/postCreate.sh
│   └── devcontainer.json.template    — RENDERED once → .devcontainer/devcontainer.json
├── hooks/                            — Ralph extension (verbatim, synced)
│   ├── ralph_extras.sh               — sourced by base pre-commit/pre-push (the seam)
│   ├── post-commit                   — host → sandbox bare auto-sync (standalone)
│   └── post-checkout                 — container-side HEAD audit (standalone)
├── templates/
│   ├── ralph.conf.template           — RENDERED once → hpc/ralph.conf (never synced)
│   ├── PROMPT.md.template            — RENDERED once → PROMPT.md (operator-owned)
│   └── specs/ralph_wiggum/*.md       — copied + name-substituted → specs/ralph_wiggum/
├── install.sh                        — initializer
└── ralph-toolkit-sync.sh             — refresh verbatim files in an install
```

### File partition (mirrors hpc-toolkit discipline)

| Class | Files | Sync behavior |
|---|---|---|
| **Verbatim** | `supervisor.sh`, `supervisor-finalize.sh`, `sync-sandbox.sh`, `scripts/setup_sandbox_bridge.sh`, `scripts/install_hooks.sh`, `.devcontainer/Dockerfile`, `.devcontainer/init-firewall.sh`, `hooks/ralph_extras.sh`, `hooks/post-commit`, `hooks/post-checkout` | Re-copied by `ralph-toolkit-sync.sh` |
| **Rendered once** | `.devcontainer/devcontainer.json`, `.devcontainer/postCreate.sh` | NEVER touched by sync |
| **Operator-owned** | `hpc/ralph.conf`, `PROMPT.md`, `specs/ralph_wiggum/*`, optional `.devcontainer/sync-sandbox-extras.sh` | NEVER touched by sync |

The verbatim scripts stay byte-identical across every Ralph-enabled repo
because all per-project values are read at runtime from `hpc/ralph.conf`
(or are derived from `$(basename $PWD)`). This is the key improvement over
`porting.md`'s historical per-repo `sed` loop (migration-plan R1: copy,
not per-repo copy-and-substitute).

## Distribution model — copy, not symlink

Each project carries **real files**, not symlinks into `~/.claude/`.
CHPC/RIS bare-repo + post-receive checkout puts the project tree onto the
cluster during `git push`; `~/.claude/` does not exist there. `install.sh`
copies/renders; `ralph-toolkit-sync.sh` re-copies the verbatim subset.

## `ralph.conf` schema

Per-project source of truth at `hpc/ralph.conf`. Sources `hpc/project.conf`
first and only fills knobs it doesn't carry (REUSE, not duplicate — DRY).
Every value uses `${VAR:-default}` so env-var overrides win at the call site.

`sync-sandbox.sh` (host side) does NOT source this file (fix round 1, 2026-11-04): the sandboxed
agent can author it, so sourcing would run its shell code on the host. The stager parses
`KEY=VALUE` lines for its own keys only (`PROJECT_NAME`, `REPO_BASENAME`, `PACKAGE_NAME`,
`PYTHON_PKG`, `CONDA_ENV_NAME`, `CONDA_ENV`, `DOTFOLDER_BASENAME`, `AUX_PROJECTS_GLOB`,
`CLAUDE_STAGE_ITEMS`), expanding `${VAR}`, `${VAR:-default}` and `~`, and follows
`. "${_RALPH_CONF_DIR}/project.conf"`. Command substitution and any other line are ignored, so
keep these knobs as plain assignments.

**Fix round 2 (2026-11-04).** `DOTFOLDER_BASENAME` (and its default `.${PROJECT_NAME}`) must be a
single `.name` component that is not `.claude`, `.ssh`, `.config`, `.gnupg`, `.aws`, `.docker`,
`.netrc`, `.git*`, `.local`, `.cache` or another key/account store (case-insensitively), must not
resolve to HOME, an ancestor of HOME or into those stores, and its tree may hold no symlink into
them and no hard link to Claude account state — otherwise the stager refuses (`REFUSE=bad_dotfolder`).

**The extras overlay is opt-in, per file, by the operator.** `.devcontainer/sync-sandbox-extras.sh`
runs as host code with `HOME` and `STAGING_DIR` in scope, and the sandboxed agent can author it, so
the stager sources it only when `~/.config/ralph/overlays.sha256` (outside every project, and a
path the Bash guard will not let Claude write) holds a line `<sha256>  <absolute real path>` that
matches it. Unpinned or changed → `REFUSE=overlay_unpinned`. A private copy is re-verified and
sourced, and all of `.host-configs/` is scanned afterwards. After reviewing a new or changed
overlay, the operator pins it:

```bash
f="$(cd <project>/.devcontainer && pwd -P)/sync-sandbox-extras.sh"
mkdir -p ~/.config/ralph && chmod 700 ~/.config/ralph
grep -v "  $f\$" ~/.config/ralph/overlays.sha256 2>/dev/null > /tmp/ov.$$ || true
printf '%s  %s\n' "$(shasum -a 256 "$f" | awk '{print $1}')" "$f" >> /tmp/ov.$$
mv /tmp/ov.$$ ~/.config/ralph/overlays.sha256
```

After every copy step, after the overlay and at the end, the stager scans ALL of `.host-configs/`
and refuses (removing the staging area) on account-state or key names (`.credentials*`,
`history*.jsonl`, `.claude.json*`, `id_*`, `*.pem`, `hosts.yml`, …), transcript paths, hard links
to account state, symlinks into `~/.claude`/`~/.ssh`/`~/.config`/`~/.gnupg`, and — at the end —
any file whose bytes equal a transcript, prompt history, credential or session file under any
name. The script parses and runs under macOS `/bin/bash` 3.2 (its shebang, and what
`initializeCommand: ./sync-sandbox.sh` runs); `tests/test_sync_sandbox.sh` runs every case that way.

| Variable | Source / default | Purpose |
|---|---|---|
| `PROJECT_NAME` / `REPO_BASENAME` | basename(project) | Identity; sandbox/worktree sibling-dir derivation. |
| `PACKAGE_NAME` | `project.conf::PYTHON_PKG`, else basename `-`→`_` | Importable package; `<pkg>.entropy_scanner` probe; conda-yaml local-strip. |
| `CONDA_ENV_NAME` | **`project.conf::CONDA_ENV`** | Conda env (the deliberate overlap with hpc-toolkit). |
| `HOST_PROFILE_VAR` | fixed `BRAINSMASH_HOST_PROFILE` | Informational only; scripts hardcode this name (see R6 below). |
| `DOTFOLDER_BASENAME` | `.<basename>` | Host dotfolder staged into the sandbox + symlinked in-container. |
| `AUX_PROJECTS_GLOB` | from `--aux-projects` | Space-separated globs of sibling projects to bind-mount as editable installs. |
| `EDITABLE_INSTALL_EXTRAS` | `dev` | `pip install -e ".[<x>]"`. |
| `DEVCONTAINER_MEM` / `DEVCONTAINER_SHM` | `16g` / `2g` | Rendered into `devcontainer.json` runArgs. |

## Install (`install.sh`)

```bash
~/.claude/ralph-toolkit/install.sh <project-path> \
    [--conda-env <name>] [--package-name <name>] \
    [--dotfolder-basename <.name>] [--aux-projects "<a b c>"] \
    [--devcontainer-mem 16g] [--devcontainer-shm 2g] \
    [--editable-extras dev] [--dry-run]
```

Refuses if `<project>/supervisor.sh` already exists (use the sync script to
update). Reads `hpc/project.conf` (if present) to default `CONDA_ENV` and
`PYTHON_PKG`. With `--dry-run`, prints `WOULD: ...` and mutates nothing.

Canary example (`brainsmash-analysis`, migration-plan Phase 3):

```bash
~/.claude/ralph-toolkit/install.sh \
    ~/PycharmProjects/brainsmash-analysis \
    --conda-env brainsmash-analysis \
    --aux-projects "brainsmash brainsmash-adapter brainsmash-inference"
```

After install, follow the printed next-steps (review `hpc/ralph.conf`,
tailor `PROMPT.md` + first spec, `setup_sandbox_bridge.sh`, install hooks
via the Phase-1 seam, optional data overlay, build the devcontainer).

## Sync (`ralph-toolkit-sync.sh`)

```bash
~/.claude/ralph-toolkit/ralph-toolkit-sync.sh <project-path> [--dry-run]
```

Re-copies only the **verbatim** files (the 7 in the partition table).
Never touches `hpc/ralph.conf`, `PROMPT.md`, `devcontainer.json`,
`postCreate.sh`, or `specs/ralph_wiggum/*`. Prints a `+adds/-dels` diff
stat per file. (There is intentionally no `--force-hooks` analog: the
hooks are not part of this toolkit — see Phase 1.)

## Extraction decisions (Phase 0)

These are the choices made turning asst's in-tree Ralph infra into a
toolkit. They instantiate the migration plan's locked decisions R1–R6.

- **D1 — host-profile var is ecosystem-constant (R6).** `ASS_HOST_PROFILE`
  was globally substituted to **`BRAINSMASH_HOST_PROFILE`** in every
  toolkit copy. Because the plan binds all targets to interop's canonical
  name, the scripts can *hardcode* it and stay verbatim-copyable to every
  brainsmash repo — there is no per-repo host-profile knob. Inside the
  sandbox it is still set to `devcontainer` (in `devcontainer.json`).
- **D2 — config seam over sed loop (R1).** The verbatim bin scripts source
  `hpc/ralph.conf` at runtime for `CONDA_ENV_NAME` / `PACKAGE_NAME` /
  `DOTFOLDER_BASENAME` / `AUX_PROJECTS_GLOB`. Only `devcontainer.json`
  (JSON, cannot self-configure) and `postCreate.sh` are install-time
  rendered. `ASS_CONDA_ENV` was renamed `RALPH_CONDA_ENV` (project-neutral
  override).
- **D3 — conda-env reuse (R6 / §6).** `ralph.conf` sources `hpc/project.conf`
  and takes `CONDA_ENV` from it rather than re-declaring — single source of
  truth shared with hpc-toolkit.
- **D4 — `bootstrap_ralph_bundle.sh` does not exist in asst.** The
  migration plan's Phase-0 file list names it, but asst's `scripts/` has no
  such file. `install.sh` subsumes its role (it *is* the bundle bootstrapper),
  so nothing was lost; the name is retired.
- **D5 — `install_hooks.sh` is carried** (not in the plan's bin list) because
  `postCreate.sh` step 12 calls it; it installs whatever hooks the project
  has via `core.hooksPath`. The Ralph **hook content** still arrives in
  Phase 1 via the base+extension seam.

## Hooks base+extension seam (Phase 1)

The four Ralph hooks compose with the hpc-toolkit base hooks rather than
replacing them. The split:

- **Base (hpc-toolkit `hooks/pre-commit`, `hooks/pre-push`):** black/ruff,
  gitleaks, differential pytest, the `invariant or security` pins, and the
  Pattern-A′ `hpc-ci` auto-fire. Each base hook ends/continues with a
  **source-if-present** include:
  ```bash
  _RALPH_EXTRAS="$(git rev-parse --show-toplevel 2>/dev/null)/hooks/ralph_extras.sh"
  [ -f "$_RALPH_EXTRAS" ] && { export RALPH_HOOK_PHASE=…; . "$_RALPH_EXTRAS"; }
  ```
  In `pre-push` the include sits **after** the stdin parse and **before** the
  test phase, so the extension can short-circuit a forensic-only push or block
  an illegal in-sandbox push *before* any tests run. The base additionally
  buffers the raw push refspecs into `_PUSH_REFS_RAW[]` and exports
  `_PUSH_REMOTE_NAME` for the extension.
- **Extension (`ralph-toolkit/hooks/ralph_extras.sh`):** sourced, dispatches on
  `RALPH_HOOK_PHASE`. Carries only Ralph-generic phases:
  - *Forensic-ref allowlist* — a push whose refs are ALL
    `refs/{quarantine,supervisor-logs,sandbox-lock}/*` skips the mid-tier gate
    (`exit 0`); any branch/tag ref riding along makes it fail-closed.
  - *L5a guard* — inside the sandbox (`BRAINSMASH_HOST_PROFILE=devcontainer`),
    blocks pushes to any remote other than `origin`/`sandbox` (=/sandbox-remote).
  - The `pre-commit` branch is a deliberate no-op (asst's extra pre-commit gates
    are project-domain per the security split below).
- **Standalone Ralph hooks (`post-commit`, `post-checkout`):** hpc-toolkit ships
  no such hooks, so these install alongside without a seam — `post-commit`
  auto-syncs `main`/`ralph/*` to the sandbox bare; `post-checkout` audits HEAD
  moves in the container.

**Invariant (validated Phase 1):** with no `ralph_extras.sh`, the base hooks
behave exactly as before — this is what protects interop and the GPL fork. The
seam was behaviour-tested in a throwaway repo: no-op when absent; forensic-only
push skips the gate; forensic+branch fails closed; L5a blocks an external
`hpc` push from the sandbox while allowing `origin`. All hooks pass `bash -n`.

**Editing the base hooks is toolkit-internal.** It only reaches a project when
someone runs `hpc-toolkit-sync.sh <proj> --force-hooks`. Per the migration plan,
that broadcast is **deferred until the seam is proven against asst (Phase 2)**.

## Security-layer split (migration plan §5)

`specs/ralph_wiggum/git-security.md` (901 lines) documents both portable
and asst-domain gates. The split applied during extraction:

- **Portable → toolkit / base hooks:** gitleaks config, the secret-scan
  regex catalogue, `GIT_*` env sanitization, the `SafeDataRoot`
  path-allowlist primitive, and large-binary/DICOM/credential data-control
  guards. In `supervisor.sh` the **gitleaks** secret scan is the portable
  R3 layer and runs whenever `.gitleaks.toml` is present.
- **asst-domain → stays in asst:** the `<pkg>.entropy_scanner` thresholds,
  the `zeta_tilde` on-disk guard, and project-specific sensitive-path
  lists. The toolkit `supervisor.sh` calls `${PACKAGE_NAME}.entropy_scanner`
  only if the project ships one; absence yields `rc=2` ("unavailable;
  proceeding") and degrades cleanly to gitleaks-only. No project-specific
  threshold is baked into the toolkit.

The copied `specs/ralph_wiggum/git-security.md` remains the full reference;
the split is about which *gates execute* where, not about deleting spec text.

## Pattern this toolkit implements

- Supervisor runs **only** inside the devcontainer (guarded by
  `BRAINSMASH_HOST_PROFILE=devcontainer`); refuses on the host.
- Host ↔ container coordinate through `<repo>-sandbox.git` (bare); no HEAD,
  index, or working tree crosses the sandbox boundary.
- `supervisor-finalize.sh` lands a spec on the host via
  `--validate → --flip-spec → --merge` (stamp-gated).
- The four git hooks (pre-commit/pre-push/post-commit/post-checkout) make
  the topology self-coordinating — installed via the **Phase 1** seam, not
  by this toolkit's `install.sh`.

## Phase rollout (from the migration plan)

- **Phase 0** — *complete* (this toolkit + reference). Touches only
  `~/.claude/`. Installer validated end-to-end against a throwaway repo
  (render correctness, JSON validity, no orphan tokens, `ralph.conf`
  sources `project.conf`, all scripts pass `bash -n`).
- **Phase 1** — *complete*. Source-if-present seam added to
  `~/.claude/hpc-toolkit/hooks/{pre-commit,pre-push}` (no-op when the extension
  is absent); `~/.claude/ralph-toolkit/hooks/` ships `ralph_extras.sh` +
  `post-commit` + `post-checkout`. Behaviour-validated in a throwaway repo (see
  the seam section above). Base-hook broadcast deferred to Phase 2.
- **Phase 2** — *complete*. Seam proven against asst (the conformance oracle)
  on branch `chore/ralph-seam-phase2` (commit `e951edb`, worktree). asst's
  pre-push inline forensic-ref allowlist was extracted into
  `hooks/ralph_extras.sh` (byte-identical to the toolkit's shipped extension)
  and sourced via the seam; pre-commit got the symmetric no-op include.
  Results: 213 hook/supervisor tests green before AND after; forensic-only
  pushes still skip the mid-tier gate; empty/normal pushes fall through
  unchanged; the Tier-2 + Pattern-A′ auto-fire phases are byte-untouched; the
  live commit's own (modified) pre-commit ran clean. L5a is dormant in asst
  because asst's sandbox sets `ASS_HOST_PROFILE` not `BRAINSMASH_HOST_PROFILE`
  (confirmed inert under the former, arming under the latter).
  **Findings surfaced (carried to Phase 3):**
  1. `scripts/install_hooks.sh` had a self-check that grepped the forensic
     allowlist *inline in pre-push*; updated (here and in the toolkit's
     `bin/install_hooks.sh`) to search the composed system (pre-push **plus**
     its sourced `ralph_extras.sh`).
  2. The toolkit's `bin/install_hooks.sh` still carries **asst-domain**
     validations (`BRANCH_SLUG=`, `fast-path parity check`, §10.1 count) that a
     fresh non-asst install would fail — must be generified before the Phase 3
     canary (drop or gate the asst-only pins).
  3. `forensic-ref-pushes.md` was missing from the Phase-0 toolkit bundle
     (the hooks reference it) — now added to `templates/specs/ralph_wiggum/`.
  4. The literal plan goal "re-express asst's hooks as base(hpc-toolkit) +
     extension" is **not** achievable as a drop-in: asst's pre-push carries
     substantial asst-domain logic (SPEC-SEC parity, Tier-2 lock coordination)
     the generic toolkit base lacks, and asst's post-commit/post-checkout key
     on `ASS_HOST_PROFILE` (replacing them with the toolkit's
     `BRAINSMASH_HOST_PROFILE` versions WOULD change behavior). So asst keeps
     its own base + standalone Ralph hooks; the seam + the exact `ralph_extras.sh`
     extension are what Phase 2 proves. The toolkit base is for fresh installs.

  **Landed:** PR #72 squash-merged to `main` (`92d718c`, 2026-06-01) after a
  green `hpc-ci` (all 9 stages; CHPC job 6942885 on the fix SHA `e6678a0`),
  fanned out to chpc/ris/sandbox, worktree popped. The first push SHA
  (`e951edb`) failed `hpc-ci` on `test_reinstalls_hooks_by_default` — its
  fixture didn't include `ralph_extras.sh` after the forensic logic moved
  there; fixed in `e6678a0` (a 5th finding for Phase 3's install-fixture
  awareness).
- **Phase 3** — *complete (live loop proven 2026-06-02)*. Canary installed
  into `brainsmash-analysis` via a worktree (branch `chore/install-ralph-wiggum`,
  **draft PR #7**). Static-verified: correct render (`PROJECT_NAME=brainsmash-analysis`,
  valid `devcontainer.json`, `ralph.conf` → `brainsmash_analysis`),
  `install_hooks.sh` green (forensic allowlist via the seam), all scripts
  `bash -n`. Base hooks updated to the seam-carrying hpc-toolkit baseline (the
  Phase-1 "broadcast the seam to targets", unblocked by Phase 2). L5a is
  **active** in bsa (it uses `BRAINSMASH_HOST_PROFILE`, unlike asst). The live
  devcontainer-build + supervisor-iteration + bridge-round-trip verification
  needs Docker and is the operator's pre-merge step (`docs/ralph_loop.md` §5).
  **Toolkit fixes this phase:** (a) `install.sh` git-repo check accepts a
  worktree's `.git` *file* (was `-d .git` only); (b) `install.sh` derives
  `PROJECT_NAME` from the repo's common git dir, not `basename($PROJECT_PATH)`,
  so a worktree install gets the repo name not `<repo>-<branch>`; (c)
  `bin/install_hooks.sh` generified — asst-domain pins (`BRANCH_SLUG`,
  `fast-path parity`, post-merge `auto_bump`) removed so a fresh install
  validates; (d) `forensic-ref-pushes.md` added to the bundle (Phase-0 gap).
  **Live loop PROVEN (2026-06-02):** autonomous Opus 4.8 iterations closed
  end-to-end inside the bsa devcontainer — a SPEC-020 characterization pin
  (10 thread-safety/cache/error tests) and an `IMPLEMENTATION_PLAN_canary`
  red→green probe (fizzbuzz, `ImportError`→green), each a clean single agent
  commit that passed the composed pre-push gate, pushed to the sandbox bare,
  and archived forensic logs; the drain quorum recorded its first vote on the
  completable spec. **Live findings + fixes:** (F1) the loop needs
  `--dangerously-skip-permissions` for autonomous commits — else the agent
  stalls for approval and only the supervisor WIP-net preserves the work.
  (F2) the sandbox env (`conda env export --from-history`) drops pip-tier deps,
  and the project's `.[dev]` extra is unsatisfiable (it hard-pins a private
  `brainsmash-adapter>=1.0.0` that is not on PyPI and whose real version is
  <1.0), so the hooks' pytest (`--cov` in addopts) broke → (e) **postCreate now
  installs hook tooling BY NAME** via a `HOOK_TOOLING` knob (template +
  `sync-sandbox.sh` gitignore both generic; canary copy names the dep
  explicitly). (F3) `.supervisor/` was untracked, so the WIP-net committed
  per-slug runtime ephemera on top of the agent's clean commit → (f)
  **`sync-sandbox.sh` now gitignores `.supervisor/`**. Separately, the supervisor
  default model was flipped **Sonnet→Opus** (operator decision 2026-06-02;
  applied to the toolkit, asst PR #78, and the canary). Latent bsa bug flagged
  (not fixed here): the `dev`/`all`/`pipeline` extras' `brainsmash-adapter>=1.0.0`
  pin is unsatisfiable for anyone — a bsa-primary fix.
- **Phase 4** — roll to `brainsmash-inference` + `brainsmash-adapter`
  (sequence around inference's packaging churn).
- **Phase 5** — per-repo finish; backfill the per-project profiles table
  below.

## Per-project profiles (filled in Phase 5)

| Project | `CONDA_ENV` | `AUX_PROJECTS` | Notes |
|---|---|---|---|
| `analytic_signal_sst` | `analytic_signal_sst` | brainsmash*, cortical-notebooks | Toolkit's birthplace; canonical reference (NOT a toolkit install — its tree IS the source). |
| `brainsmash-analysis` | `brainsmash_analysis` | brainsmash, brainsmash-adapter, brainsmash-inference | Canary — **Phase 3 live loop PROVEN (2026-06-02)**. `HOOK_TOOLING` installed by name; `.supervisor/` gitignored; Opus default. |
| `brainsmash-inference` | — | — | Phase 4 (pending; packaging churn). |
| `brainsmash-adapter` | — | — | Phase 4 (pending). |

Out of scope (migration-plan R3/R5): `brainsmash-interop` (keystone
contract layer, dependency-light) and the GPL `brainsmash` fork.
