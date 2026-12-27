---
title: "SPEC-SUP: Ralph Wiggum Supervisor Layer (analytic_signal_sst) — Path A′ revival, sandbox-clone topology"
description: >
  Operator-layer contract for autonomous Claude Code loops in analytic_signal_sst.
  Revises the Path B (main-checkout) design to a sandbox-clone topology:
  supervisor runs exclusively in the devcontainer against the container's
  own full clone; the host has a separate primary clone; the two
  coordinate through a host-local bare repository bind-mounted read-write
  into the container. No HEAD, index, or working tree ever crosses the
  sandbox boundary. Adds OS-level flock mutex within the container,
  GIT_* env-var sanitization, iteration-boundary branch verification,
  and post-checkout audit logging. Preserves R2/R3/R4 guards, two-stage
  Ctrl-C, WIP preservation. Ground rule: share the abundant git resources
  (objects, refs), never the scarce ones (HEAD, index, working tree); and
  across a trust boundary share only a bare repo.
status: draft
completion: partial
spec_type: convention
about:
  - infrastructure
  - configuration
  - testing
  - deployment
  - security
keywords:
  - Ralph Wiggum loop
  - supervisor
  - autonomous agent
  - sandbox clone
  - bare repo bridge
  - two-stage SIGINT
  - flock mutex
  - GIT_* sanitization
  - multi-entity git
  - air-gapped git
  - concurrency
  - finalize
  - quarantine
  - structural guard
  - secret scanner
  - stale-branch normalization
  - orphan ralph branch
code_keywords:
  - supervisor.sh
  - supervisor-finalize.sh
  - PROMPT.md
  - "{{SPEC}}"
  - .supervisor/
  - analytic_signal_sst-sandbox.git
  - "ralph/<slug>"
  - ASS_HOST_PROFILE
  - SUPERVISOR_MAX_ITERATIONS
  - SUPERVISOR_MAX_AGENT_COMMITS
  - SUPERVISOR_ALLOW_SPARSE_BRANCH
  - SUPERVISOR_NORMALIZE_STALE_BRANCH
  - MOCK_CLAUDE_CMD
  - DRY_RUN
  - flock
  - /sandbox-remote
  - post-checkout hook
  - tests/test_supervisor_cli.py
  - tests/test_supervisor_finalize.py
  - tests/test_supervisor_sandbox.py
  - docs/ralph_loop.md
related_specs:
  - depends_on: ralph_wiggum/sandbox.md
---

# SPEC-SUP: Ralph Wiggum Supervisor Layer (analytic_signal_sst) — Path A′ revival, sandbox-clone topology

## 1. Purpose and Scope

This specification defines the operator-layer contract for running Claude Code
in autonomous **Ralph Wiggum loops** against analytic_signal_sst. It governs:

- How a loop is invoked (`supervisor.sh --spec <path>`) **from inside the
  devcontainer only**.
- How the prompt is composed (`PROMPT.md` as a `{{SPEC}}` template).
- How per-loop state persists (durable branch `ralph/<slug>`).
- **Where the loop runs:** in the devcontainer's own full clone at
  `/workspace`, which is not a bind-mount of the host's primary tree.
- **How the sandbox and host coordinate:** via a host-local bare repository
  at `<project-parent>/analytic_signal_sst-sandbox.git/`, bind-mounted read-write into
  the container at `/sandbox-remote/`. The sandbox pushes to it; the host
  fetches from it.
- How concurrent supervisors cooperate (OS-level `flock` within the
  container).
- How the loop exits cleanly (two-stage Ctrl-C drain).
- How accumulated work is merged, pushed, or discarded
  (`supervisor-finalize.sh`, always run on the host).
- How per-iteration misbehavior is contained (R2 structural guards, R3
  secret scanner, R4 `.git/config` integrity check, B1 branch-invariant
  verification, quarantine state).

The sandbox environment in which these loops run (devcontainer, firewall,
credential handling) is specified by
[`specs/ralph_wiggum/sandbox.md`](sandbox.md). The quick-start operator guide
lives at [`docs/ralph_loop.md`](../docs/ralph_loop.md). Where they overlap,
this spec is authoritative for invariants and semantics; `docs/ralph_loop.md`
is authoritative for user-facing phrasing and examples.

**Normative language.** The key words **MUST**, **MUST NOT**, **REQUIRED**,
**SHALL**, **SHALL NOT**, **SHOULD**, **SHOULD NOT**, **RECOMMENDED**,
**MAY**, and **OPTIONAL** in this document are to be interpreted as
described in RFC 2119. Where a subsection lists numbered steps under a
"SHALL run in this exact order" preamble (e.g., §5.1), every step is
REQUIRED and the ordering is itself REQUIRED; an implementation that
skips or reorders steps does not satisfy this spec. Where a requirement
is tagged with a principle citation (**[P1]**–**[P12]**, **[SB1]**–
**[SB6]**), the citation is the rationale for the normative force;
implementers MUST preserve the tag when the surrounding text is
restructured.

### 1.1 Design history: Path A → Path B → Path A′

| Revision | Commits | Outcome |
|---|---|---|
| **Path A (original)** | `5c0985f`, `160b0be`, `c60a273` | Per-iteration **ephemeral** worktrees under `<repo>-worktrees/<slug>/`. On 2026-04-15 a forensic incident revealed silent accumulation of damage to `ralph/<slug>` that never surfaced in the operator's primary checkout: a tree-wiping `git init` commit, a `core.bare=true` config flip, and a "merge main to recover" attempt all landed without operator-visible symptoms until post-mortem. Root causes were unidentified at the time. |
| **Path B (current)** | `bd871f5` (retire worktrees), `8181383` (R4 guards), `009f1e4` (GIT_\* sanitization) | Supervisor checks out `ralph/<slug>` directly in the main working tree. Operator sees each iteration in their IDE in real time; R2/R3 guards gate WIP commits. Follow-up commits identified the actual Path A failure modes: (a) `GIT_DIR` / `GIT_WORK_TREE` leakage across pre-commit-hook → pytest → `git init` subprocess chains poisoned the outer repo's `.git/config`; (b) concurrent writers on `.git/HEAD` / `.git/index` across a bind-mount boundary produced cache-incoherent views under virtiofs. |
| **Path A′ (this spec)** | (this revision) | **Sandbox-clone topology.** Two full clones: host's primary at `analytic_signal_sst/`, container's own at `/workspace`. They synchronize through a host-local bare repository bind-mounted read-write into the container. Supervisor runs only in the container, committing only to its own clone, pushing only to the bind-mounted bare repo. No HEAD, index, or working tree is ever shared across the sandbox boundary. Every Path A failure mode identified in the 2026-04-15 and 2026-04-17 post-mortems now has either a structural defense (separate clones, sandbox boundary) or a layered defense (flock, GIT_* sanitization, R4 guards, B1 branch invariant, L7 post-checkout audit). |

Path A′ is **not** a return to the pre-2026-04-15 design. The original Path A
shared HEAD and index through bind-mounts — the same hazard this revision is
specifically designed to eliminate. What returns from Path A is the *goal*
(supervisor isolated from the operator's working tree), not the *mechanism*
(bind-mounted worktrees within a single clone).

### 1.2 Abstract principles

This spec is grounded in twelve abstract principles for multi-entity git
and six sandbox-specific refinements. Citations appear inline.

**Multi-entity git principles:**

- **[P1]** Each writer owns its own HEAD and index.
- **[P2]** Share objects freely, refs reluctantly, HEAD never.
- **[P3]** Coordinate through the ref namespace, not the working tree.
- **[P4]** Use remotes as the synchronization barrier.
- **[P5]** Advisory locks are kernel-local.
- **[P6]** Atomic rename is the only concurrency primitive git trusts.
- **[P7]** Reads are not automatically safe under concurrent writes.
- **[P8]** Shared working trees are an anti-pattern.
- **[P9]** When filesystems get weird, git gets weirder.
- **[P10]** Prefer "fork and merge" over "share and coordinate."
- **[P11]** Ownership should be explicit and observable.
- **[P12]** Humans and bots should not contend on the same index.

**Sandbox refinements:**

- **[SB1]** The sandbox has its own `.git/`. It never shares HEAD, index,
  or working tree with the host.
- **[SB2]** The sandbox and host communicate only through refs, never
  through working-tree files.
- **[SB3]** The synchronization point is a bare repository on the trusted
  side. Bare repos have no HEAD/index/working tree; sharing them does not
  violate [P1], [P8], or [P12].
- **[SB4]** Credentials never cross the sandbox boundary. The sandbox's
  only configured remote is the local bare repo.
- **[SB5]** Host-to-sandbox ref propagation is an explicit host-side push
  to the bare repo. No implicit "just update the files."
- **[SB6]** The sandbox's output is verified and merged **outside** the
  sandbox before reaching real remotes.

The single defining move from Path B to Path A′ is a direct consequence of
**[P1]** + **[P8]** + **[P12]** + **[SB1]**: the supervisor MUST have its
own HEAD and index, and therefore its own working tree, and therefore a
sandbox-bounded clone distinct from the host's primary clone.

### 1.3 Implementation roadmap

A **de novo** Claude session implementing Path A′ SHOULD read §1
(this section) and §1.2 (principles) first, then jump to the artifact
table below. §14 (Artifact Contracts) gives the testable contract for
each artifact; §10 Step 3 gives the cutover sequencing; §16 (De Novo
Implementation Guide) gives the recommended order in which to produce
artifacts.

| # | Artifact | New / Modified / Delete | Contract | Test reference |
|---|---|---|---|---|
| A1 | `supervisor.sh` | **Modified** — rewrite Path B → Path A′ | §2.1, §5.1, §5.2, §5.3, §5.5, §14.1 | §11: `TestDevcontainerGuard`, `TestStartupIntegrity`, `TestOriginIntegrity`, `TestFlockMutex`, `TestCrossEnvironmentLock`, `TestBranchInvariant`, `TestCheckoutAudit`, `TestSandboxPush`, `TestQuarantineOnStartup`, `TestExitHostIsolation` |
| A2 | `supervisor-finalize.sh` | **Modified** — sandbox-remote awareness | §2.2, §5.6, §14.2 | §11: `TestDevcontainerGuard` (finalize), `TestStatus`, `TestMerge`, `TestDiscard`, `TestSafety` |
| A3 | `hooks/post-commit` | **New** | §8.2, §14.3 | §11 (see A8; `TestPostCommitSync`) |
| A4 | `scripts/setup_sandbox_bridge.sh` | **New** (drafted and exercised pre-cutover; committed as part of the cutover PR) | §8.1, §14.4 | Smoke-test only (operator ran it on 2026-04-18; bare repo and `sandbox` remote are live) |
| A5 | `.devcontainer/devcontainer.json` | **Modified** — mount topology | §4.6, §14.5 | Static JSON schema assertion + post-rebuild smoke test (§16.4) |
| A6 | `.host-configs/postCreate.sh` | **New** (emitted by `sync-sandbox.sh`) | §4.6, §14.6 | Post-rebuild smoke test (§16.4) |
| A7 | `sync-sandbox.sh` | **Modified** — preflight fail-fast | §10 Step 3 item 3a, §14.7 | §11: `TestSyncSandboxPreflight` |
| A8 | `scripts/install_hooks.sh` | **Modified** — install post-commit | §10 Step 3 item 5a, §14.8 | §11: `TestInstallHooks::test_installs_post_commit` |
| A9 | `tests/test_supervisor_sandbox.py` | **New** | §11 (all Path A′ rows), §14.9 | (self-verifying) |
| A10 | `PROMPT.md` | **Modified** — abort + forbidden-op updates | §3.2, §14.10 | Indirect (via agent-behavior rows of §11) + lint-style keyword check |
| A11 | `CLAUDE.md`, `docs/ralph_loop.md` | **Modified** — rewrite Ralph sections | §13, §14.11 | Human review in PR |
| D1 | `analytic_signal_sst-worktrees/` (sibling dir) | **Delete** — vestigial Path A | §10 Step 2 | Absence verified manually (`! -d ../analytic_signal_sst-worktrees`) |
| D2 | `SUPERVISOR_WORKTREE_ROOT` env + `/analytic_signal_sst-worktrees` mount in `devcontainer.json` | **Delete** | (part of A5) | Part of A5 schema assertion |
| D3 | Path B main-checkout code paths in A1/A2 | **Delete** | (no compat flag; per operator decision 2026-04-18) | `TestDevcontainerGuard::test_refuses_on_host` (no Path-B code path can satisfy it) |

An implementer MUST NOT retain Path B code under an env flag; the
operator has decided against a compatibility shim. Any dead code from
the prior design MUST be deleted in the same PR that lands Path A′.

## 2. CLI Surface

### 2.1 `supervisor.sh`

```
./supervisor.sh --spec <path-to-spec.md | path-to-spec-dir>
                [--dangerously-skip-permissions]
                [--max-turns N]          # default 50
                [--sleep N]              # seconds between iterations; default 2
                [--quiet]                # suppress stream-json passthrough
                [--model <name>]         # opus | sonnet | haiku | <full-id>; default opus
```

**Model selection.** `--model` (or the `CLAUDE_MODEL` env var, which it
overrides) chooses the Claude model passed to `claude -p` for every
iteration of this supervisor run. It accepts the short aliases
`opus`, `sonnet`, `haiku`, or a full model ID.

⚠️ **Corrected 2026-09-22 — this paragraph used to say the default was `sonnet`,
which contradicted the code.** `supervisor.sh` has defaulted to **`opus`** since
the operator's 2026-06-01 decision (Ralph converges better on Opus; the Sonnet
default is retired), and the doc was never updated. The default is `opus`; drop
to `sonnet` or `haiku` only for a spec whose iterations are genuinely
throughput-bound rather than reasoning-bound.

⚠️ **Prefer the short aliases over a dated model ID.** A pinned full id
(`claude-opus-4-7`, `claude-sonnet-4-6` — both cited here until 2026-09-22, both
now retired) goes stale *silently*: the loop still runs, just on a model that no
longer exists as named. Pin a full id only where run-to-run provenance requires
it (devcontainer `containerEnv`), and verify the id against the current roster
first. Lane-by-lane model/effort guidance for non-Ralph work:
`~/.claude/docs/orchestration-standards.md`.

The
model in effect MUST be echoed in the supervisor's startup banner and
recorded in `.supervisor/<slug>/owner.txt` (§9) so post-hoc log
inspection can attribute behavior to the right model. Mid-run model
swaps are not supported — restart the supervisor to change models.

Invariants:

- `--spec` MUST be provided. The argument MUST resolve to either a
  regular file or a directory containing at least one `.md` file. Any
  other value (missing path, special file, empty directory) MUST exit
  with code 2. Directory specs let a single supervisor run iterate
  against a multi-file plan (e.g., `specs/pvc/`, where the agent reads
  all sibling `.md` files as one entity per `PROMPT.md`).
- Unknown flags MUST exit with code 2 without side effect.
- `supervisor.sh` MUST run inside the devcontainer. Startup SHALL
  verify `ASS_HOST_PROFILE=devcontainer`; absence or any other
  value MUST exit with code 1 and a diagnostic message. This applies
  to **all** supervisor invocations, not only those passing
  `--dangerously-skip-permissions`. The host operator MUST NOT run
  `supervisor.sh` in any form. [**[SB1]**, **[SB6]**, **[P11]**]
- `--dangerously-skip-permissions` is additionally gated by the same
  devcontainer check. The flag MAY be present to distinguish
  semi-supervised (macOS Terminal, not supported under Path A′) from
  sandboxed runs; without the devcontainer profile it MUST exit 1.
- `DRY_RUN=1` (env var) short-circuits before invoking `claude`. The
  script SHALL still perform flag parsing, slug derivation, the §5.1
  startup integrity checks, template rendering, remote verification,
  and flock acquisition so tests can assert those effects hermetically.
- The operator's primary checkout (on the host) MUST NOT be modified by
  `supervisor.sh` at any time. The supervisor SHALL have no file-level
  access to the host's primary tree and only ref-level access to
  `ralph/<slug>` via `git push origin ralph/<slug>` →
  `/sandbox-remote/`. [**[P1]**, **[SB1]**]

### 2.2 `supervisor-finalize.sh`

`supervisor-finalize.sh` is a **host-only** tool. It has no credentials
the container has; it runs on the primary clone where `origin` and `hpc`
are reachable.

```
./supervisor-finalize.sh --spec <path-to-spec.md>
                         [--status | --merge | --push | --discard]
                         [--force]
```

Default action is `--status`. Actions operate on `ralph/<slug>` as seen
from the host-side `sandbox` remote (the bare repo).

| Action | Effect |
|---|---|
| `--status` | Print branch presence on `sandbox`, commits ahead/behind host's `main`, recent subjects on `sandbox/ralph/<slug>` not on `main`, container flock holder if detectable, any stale `.supervisor/<slug>/` on the host side. Exit 0. |
| `--merge` | `git fetch sandbox ralph/<slug>`; then in the primary checkout on `main`: `git merge --no-ff sandbox/ralph/<slug> -m "Merge ralph/<slug> autonomous loop"`. Push `main` to `origin` and `hpc`. Delete the ref from `sandbox` (`git push sandbox :ralph/<slug>`). Wipe `.supervisor/<slug>/` on the host. |
| `--push` | `git fetch sandbox ralph/<slug>`; then `git push origin ralph/<slug>` and `git push hpc ralph/<slug>`. Retain the branch on `sandbox`. |
| `--discard` | `git push sandbox :ralph/<slug>` (delete ref on the bare). Remove `.supervisor/<slug>/` on the host. Primary checkout untouched. |

Safety:

- `supervisor-finalize.sh` MUST refuse to run inside the container.
  Startup SHALL probe `ASS_HOST_PROFILE` and exit 1 when its value
  is `devcontainer`. [**[SB6]**]
- Destructive actions (`--merge`, `--push`, `--discard`) MUST be
  refused while the container holds the supervisor flock (§7.1).
  Liveness SHALL be detected by reading `refs/sandbox-lock/<slug>` in
  the bare repo (written by the container at §5.1 step 9, deleted at
  §5.5 teardown). The `.supervisor/<slug>/owner.txt` on the host side
  MAY be consulted for diagnostic detail but MUST NOT be used as the
  sole liveness signal (host-side state can be stale).
- `--force` is deprecated under Path A′ and SHALL be a no-op, preserved
  only for command-line backward compatibility.

## 3. Prompt Template Contract

`PROMPT.md` in the repo root is a template containing the literal placeholder
`{{SPEC}}`. Before each supervisor run, `supervisor.sh` renders the template
to `.supervisor/<slug>/PROMPT.rendered.md` by substituting the placeholder
with the `--spec` value (path-escaped for `sed`). `claude -p` receives the
rendered text, not the template. The substituted value is the `--spec`
argument verbatim, so it MAY be either a single `.md` file or a directory
containing `.md` files; `PROMPT.md` itself instructs the agent how to
handle the latter (read all `.md` files in the folder as one entity).

The template itself is tracked in git. Rendered files live under
`.supervisor/` and are gitignored. Under the sandbox-clone topology,
`.supervisor/<slug>/` exists **in both the container's clone and on the
host** — they are independent copies; the container's is operational, the
host's receives status/finalize artifacts.

### 3.1 Slug derivation

Given `--spec <path>`, the **spec slug** is:

1. `basename <path>` → final path component (file with `.md`, or
   directory name with no extension)
2. Strip trailing `.md` if present (no-op for directory specs)
3. Strip leading `SPEC_` if present

The same algorithm covers both single-file and directory specs:
directory basenames have no `.md` suffix, so step 2 is a no-op; if a
directory happens to be named `SPEC_<name>`, step 3 still applies.

Examples:

| `--spec` argument | slug |
|---|---|
| `specs/ralph_wiggum/sandbox.md` | `sandbox` |
| `specs/hierarchical_bayes/SPEC_carson_noise.md` | `carson_noise` |
| `specs/hpc_cluster.md` | `hpc_cluster` |
| `specs/pvc/` | `pvc` |
| `specs/hierarchical_bayes` | `hierarchical_bayes` |

Slug is used for the git branch (`ralph/<slug>`) and the per-slug state
directory (`.supervisor/<slug>/`). Directory specs and same-name file
specs (e.g., `specs/pvc/` vs. a hypothetical `specs/pvc.md`) would
collide on slug `pvc`; operators MUST NOT introduce such pairs. The
current tree contains no collisions.

### 3.2 Prompt hardening

The in-repo `PROMPT.md` MUST include clauses implementing each of the
following:

- **Abort conditions.** If the agent's environment is anomalous — current
  branch ≠ `ralph/<slug>`, HEAD tree < 100 files, a forbidden operation
  is about to be invoked, or any `GIT_*` variable is present in the
  environment — the agent MUST write a single-line diagnostic to stderr
  and exit without modifying any file or ref. Under Path A′ the agent
  runs in the container's own clone; a branch mismatch is a structural
  anomaly rather than a cross-entity race, and the abort SHALL be
  treated as fatal.
- **Forbidden operations.** The agent MUST NOT invoke any of: `git
  init`, `git merge`, `git pull`, `git rebase`, `git config core.bare`,
  direct writes to `.git/config`, `git worktree *`, `git add -A`, `git
  reset --hard`, `git checkout -- .`, `git clean`, `/commit --yes`,
  `git push` to any target other than the configured `origin` (which
  MUST resolve to `/sandbox-remote/`), `git remote add`, `git remote
  set-url`, or any command that sets `GIT_*` environment variables in
  a child process.
- **Subagent discipline.** The agent MAY dispatch up to 8 read-only
  subagents in parallel for exploration and SHOULD dispatch a **single**
  subagent for TDD build/test. The agent MUST NOT dispatch more than
  one write-capable subagent at a time.
- **Signal discipline.** If a test reports "X is not tracked" or "file
  Y is missing," the agent MUST treat it as a corruption signal
  (triggering abort per §3.2 abort conditions), and MUST NOT `git add`
  the ostensibly missing file.

## 4. Topology

### 4.1 Two clones, one bare bridge

The sandbox-clone topology has three git directories:

1. **Host primary clone** at `~/PycharmProjects/analytic_signal_sst/`. The
   operator's normal working directory. Has real remotes (`origin`,
   `hpc`).
2. **Host-local bare repository** at
   `~/PycharmProjects/analytic_signal_sst-sandbox.git/`. A plain
   `git init --bare` on the host side. No HEAD file (by definition —
   it's a bare repo), no index, no working tree. Exists solely as a
   rendezvous point for refs.
3. **Container's clone** at `/workspace` inside the devcontainer. A full
   clone made from the bare repo at container-start time. Has its own
   HEAD, index, reflog, working tree — entirely inside the container.

The host's bare repo is bind-mounted into the container at
`/sandbox-remote/`, read-write. Bare repos have only the resources git
designed for concurrent access ([**[P2]**]): content-addressed objects
(append-only), and refs (atomic-rename writes). No HEAD file to race on
[**[P1]**]. No index to corrupt [**[P12]**]. No working tree to double-edit
[**[P8]**]. Virtiofs incoherence on objects is a non-issue; incoherence on
refs is already handled by git's own write-to-temp-and-rename protocol
[**[P6]**] and is rare in practice (one ref update per commit, per-push).

### 4.2 Filesystem layout

```
Host:
  ~/PycharmProjects/analytic_signal_sst/              ← primary clone
      .git/                                         ← host's private .git
      .supervisor/<slug>/                           ← host-side state (finalize artifacts)
  ~/PycharmProjects/analytic_signal_sst-sandbox.git/  ← bare repo (bind-mount source)
      objects/, refs/, packed-refs, HEAD-ref-file, config

Container:
  /workspace/                                       ← container's own clone
      .git/                                         ← container's private .git
      .supervisor/<slug>/                           ← container-side state (active)
          runlock                                    ← flock target
          owner.txt
          pid
          checkout-audit.log
          PROMPT.rendered.md
          logs/iteration_<ts>.jsonl
          quarantine/...
  /sandbox-remote/                                  ← bind-mounted bare repo
      (same inode as host's analytic_signal_sst-sandbox.git/)
```

The host's primary `.git/` is **not** bind-mounted into the container at
any path. The host's primary working tree is **not** bind-mounted into the
container at any path. If either were, we would be back in the Path
B/Path A hazard zone.

### 4.3 Remotes per environment

**Host primary clone** has four remotes:

| Remote | URL | Purpose |
|---|---|---|
| `origin` | `git@github.com:<org>/analytic_signal_sst.git` (or equivalent HTTPS) | GitHub publication. |
| `hpc` | `ssh://<chpc login node>:<path>` | HPC deployment. |
| `sandbox` | `../analytic_signal_sst-sandbox.git` (relative local path) | Ref-level bridge to the container. Read/write. |
| `sandbox-ris` | (optional) `../analytic_signal_sst-sandbox.git` | Alias for readability if multiple sandboxes ever coexist. |

**Container clone** has exactly **one** remote:

| Remote | URL | Purpose |
|---|---|---|
| `origin` | `/sandbox-remote` (filesystem path) | The ONLY push target. Same bare repo as host's `sandbox`. |

The container has no `github.com` credentials, no SSH key for HPC, no
access to the host's `origin` or `hpc` URLs. `git push` from the container
can physically reach only `/sandbox-remote/`, and startup (§5.1 step 5)
verifies this. [**[SB4]**]

### 4.4 What each entity sees

| Entity | Host primary tree | Container `/workspace` | Host bare repo `/sandbox-remote` |
|---|---|---|---|
| Operator (host shell) | read-write | not reachable | read-write (via host `sandbox` remote) |
| Operator's IDE (host) | read-write | not reachable | — (read-only in practice) |
| Devcontainer shell | not reachable | read-write | read-write (via container `origin`) |
| Supervisor (in container) | not reachable | read-write | read-write (via container `origin`) |
| Agent `claude` subprocess | not reachable | read-write (cwd) | read-write (via container `origin`) |

No entity has file-level access to another entity's working tree. The
bare repo is the only cross-boundary resource, and it is bare. [**[SB1]**,
**[SB2]**, **[SB3]**]

### 4.5 Ref and branch flow

```
                            ┌─ origin (GitHub) ───────────┐
                            │                              │
                            │                              ▼
Host primary clone:         │          main ◄─── git push origin main
  refs/heads/main ◄──┬──────┘          (operator's normal work)
                     │
                     │    git merge --no-ff
                     │    sandbox/ralph/<slug>
                     │
                     └──── sandbox/ralph/<slug>  ◄────  git fetch sandbox
                                                      │
Host bare repo (analytic_signal_sst-sandbox.git):                │
  refs/heads/ralph/<slug>  ◄────── git push origin ralph/<slug>
                                                      ▲
                                                      │
Container clone:                                      │
  refs/heads/ralph/<slug>  (iterations commit here) ──┘
  refs/heads/main  (tracks the bare's main; updated by operator sync)
```

Two canonical operations:

**Operator sync (host → sandbox), occasional:**

```
# On host, in the primary clone
git push sandbox main
```

Lets the container see the operator's latest `main` the next time it
fetches. Typically done before launching a new supervisor run so the
container starts from current `main`, or before merging ralph back so
that merge bases are consistent.

**Sandbox publish (container → host), automatic:**

Inside `supervisor.sh`, after each successful `iteration_end`:

```bash
git push origin "ralph/${SPEC_SLUG}"
```

Pushes the container's ralph branch to `/sandbox-remote/`, where the host
sees it as `sandbox/ralph/<slug>` after a fetch. The push is the only
cross-boundary operation that runs in the hot path. It's a ref write only
— fast, atomic, and idempotent.

### 4.6 Devcontainer mount configuration

`devcontainer.json` MUST NOT bind-mount the host's primary tree, the
host's primary `.git/`, or any path that contains either. The supported
configuration SHALL be:

```jsonc
{
  "mounts": [
    "source=${localWorkspaceFolder}/../analytic_signal_sst-sandbox.git,target=/sandbox-remote,type=bind,consistency=delegated",
    "source=${localWorkspaceFolder}/.host-configs,target=/host-configs,type=bind,readonly,consistency=cached"
    // plus existing volume mounts for bash history, Claude config, MASH data
  ],
  "workspaceMount": "source=analytic_signal_sst-workspace,target=/workspace,type=volume",
  "workspaceFolder": "/workspace",
  "containerEnv": {
    "ASS_HOST_PROFILE": "devcontainer"
    // SUPERVISOR_WORKTREE_ROOT is REMOVED
  }
}
```

Two mount invariants are REQUIRED:

- The `workspaceMount` MUST be a named volume (not a bind-mount) so the
  container's clone lives in Docker-managed storage, structurally
  isolated from the host's primary working tree. The volume name MUST
  be a literal string; **`${devcontainerId}` is NOT resolved inside
  `workspaceMount`** by the VS Code Dev Containers extension (the
  container id is computed from id-labels that themselves include the
  mount spec, so the substitution is intentionally disabled there to
  avoid cycles — pre-2026-04-20 drafts of this spec incorrectly called
  for `${devcontainerId}` here and caused boot-time failures). A fixed
  name is sufficient because isolation (not ephemerality) is the
  structural requirement. Operators who want a fresh clone run
  `docker volume rm analytic_signal_sst-workspace` on the host between rebuilds.
  The container's `postCreate.sh` is idempotent: it clones from
  `/sandbox-remote` into `/workspace` when `.git` is absent, and
  refuses (exit 1) when `.git` is present with a non-matching origin.
  [**[P8]**, operator decision Q2]
- The `analytic_signal_sst-sandbox.git` bind-mount MUST be delegated-consistency
  (not cached). Delegated is the macOS Docker Desktop default that
  honors POSIX advisory locks; cached weakens lock semantics. [**[P5]**]

On container create, `postCreateCommand` MUST delegate to
`.host-configs/postCreate.sh` (emitted by `sync-sandbox.sh` on the
host; bind-mounted into the container at `/host-configs/postCreate.sh`).
The delegating form is:

```jsonc
"postCreateCommand": "bash /host-configs/postCreate.sh"
```

The `postCreateCommand` MUST be idempotent. If `/workspace/.git` exists
and points at `/sandbox-remote`, it SHALL skip the clone and only run
the per-create setup (conda env, pip install, hooks install). If
`/workspace/.git` exists with a different `origin`, it SHALL refuse
with exit 1 and direct the operator to recreate the container.

The container's `/workspace` clone SHALL NOT persist across rebuilds
(per operator decision: re-clone on every rebuild, both to safeguard
against slow degradation and to force a re-verification of the sandbox
bridge on every container-create). Conda env reinstall cost (~5–10
min) is accepted as a consequence; no conda-env caching volume is
introduced. [Operator decision Q2]

## 5. Iteration Lifecycle

Under Path A′ the supervisor operates in three phases per invocation,
entirely inside the container:

1. **Startup** (§5.1) — integrity checks, environment sanitization, flock
   acquisition, origin verification, branch setup.
2. **Loop body** (§5.2) — `iteration_begin` → run `claude` → `iteration_end`.
3. **Exit** (§5.3) — final push, release flock, print finalize hints.

### 5.1 Startup integrity checks

Before any loop iteration, `supervisor.sh` SHALL run in this exact order,
all inside the container:

1. **Devcontainer guard** — `ASS_HOST_PROFILE` MUST equal
   `devcontainer`; else exit 1. [**[SB1]**, **[SB6]**]
2. **GIT_\* sanitization** — unset `GIT_DIR`, `GIT_INDEX_FILE`,
   `GIT_WORK_TREE`, `GIT_PREFIX`, `GIT_COMMON_DIR`,
   `GIT_OBJECT_DIRECTORY`, and any other `GIT_*` variable (via a generic
   loop). Rationale: the primary 2026-04-15 Path A failure mode was
   `GIT_DIR` / `GIT_WORK_TREE` leakage from a pre-commit-hook-invoked
   pytest run that called `git init` in a tmpdir, which reinterpreted
   the outer `.git/config` and wrote `core.bare=true`. Sanitization at
   the supervisor-entry boundary MUST precede any `git` invocation in
   the supervisor, its hooks, its child processes, or the agent.
   [**[P9]**]
3. **R4: `.git/config` integrity** — in the container's clone, refuse to
   start if any of:
   - `git config --get core.bare` returns `true`
   - `git config --local --get core.worktree` is set
   - `git config --get remote.origin.url` does not resolve to the
     bind-mounted `/sandbox-remote/` inode (§5.1 step 5 below verifies
     the path; this step verifies the string). [**[SB4]**]

   Exit 5 with a remediation hint.
4. **Working-tree cleanliness** — `git status --porcelain` must be empty,
   OR the only dirty state is a WIP commit that a previously drained run
   left behind. Otherwise quarantine-on-startup (§5.4).
5. **Origin integrity** — `readlink -f $(git config remote.origin.url)`
   MUST equal `/sandbox-remote/` or resolve to the same inode. This is
   [**[SB4]**] enforcement at startup: the container's only remote is
   the bind-mounted bare repo. If any other URL is configured, refuse
   with exit 11 and a remediation hint
   (`git remote set-url origin /sandbox-remote`).
6. **Initial-branch capture** — record
   `git rev-parse --abbrev-ref HEAD` into `INITIAL_BRANCH` for
   forensics. Path A′ does not modify this on exit; the supervisor runs
   the loop on `ralph/<slug>` and can safely leave it that way because
   nothing outside the container cares about the container's HEAD.
7. **flock acquisition** — acquire an exclusive `flock` on
   `.supervisor/<slug>/runlock` using `flock -n -x 9 9>$RUNLOCK`. On
   failure, read the PID from the sibling `pid` file (diagnostic only),
   read `owner.txt` for the identity of the holder (hostname +
   container-id + start time), and exit 3. [**[P5]**, **[P11]**]

   **Step 6.5 — lock-busy fast-path (RECOMMENDED, optimization).**
   Implementations MAY insert a fast-path check IMMEDIATELY after slug
   derivation, BEFORE steps 1, 3, 4, 5, 6: if `.supervisor/<slug>/pid`
   exists AND `kill -0 $(cat <pid>)` succeeds, exit 3 with the same
   "supervisor already running for spec '<slug>'" message and an
   appended `(lock-busy fast-path)` marker for diagnostic distinction.
   This is purely an optimization — the step 7 flock remains the
   authoritative race-resolver — but it eliminates the integrity-gate
   startup cost (typically ~110 ms idle, several hundred ms under heavy
   parallel load) on the steady-state busy case. Bounded false-positive
   risk: rare PID-recycling after a crashed prior supervisor that did
   not run `cleanup_and_exit`; recovery is `rm .supervisor/<slug>/pid`.
   Eliminates a class of subprocess-timeout flakes in concurrent-
   invocation tests under CPU/IO contention (e.g., `test_supervisor/
   test_worktree_lifecycle.py::TestFlockMutex`).
8. **Owner record** — write `owner.txt` with
   `{container hostname, container id (from /etc/hostname or
   /proc/self/cgroup), unix start time, invoking user, supervisor PID}`.
9. **Bare-repo lock ref** — create/update ref
   `refs/sandbox-lock/<slug>` in the bind-mounted bare repo pointing at
   the supervisor's start SHA. `supervisor-finalize.sh` on the host
   reads this ref to detect a live supervisor without inspecting files
   inside the container. Cleared on exit.
10. **Sparse-branch guard** (§6.8) — refuse a branch whose tree is <
    half of `main`'s tracked-file count (exit 4), unless
    `SUPERVISOR_ALLOW_SPARSE_BRANCH=1`. Computed in the container's
    clone.
11. **Post-checkout audit log install** — install a per-run post-checkout
    hook pointer that appends to
    `.supervisor/<slug>/checkout-audit.log` every HEAD movement in the
    container's clone (§6.7). Removed on exit.
12. **Stale-branch normalization** — if `INITIAL_BRANCH` matches
    `ralph/<other-slug>` where `other-slug ≠ <SPEC_SLUG>`, the
    container's HEAD reflects a leftover orphan from a prior supervisor
    run. `/workspace` is on a named Docker volume that survives
    container rebuilds (§4.6), so an orphan HEAD persists indefinitely
    until normalized — including across `Rebuild Container Without
    Cache`. To prevent iterations from operating against a stale `main`
    snapshot, the supervisor SHALL:

    a. Skip if `DIRTY_AT_STARTUP=1` (let step 4's quarantine handle it).
    b. `git fetch origin --prune` (refresh remote-tracking refs from
       `/sandbox-remote/`). Non-fatal on failure.
    c. If `refs/remotes/origin/<INITIAL_BRANCH>` exists AND the local
       tip is not an ancestor of the remote tip, refuse with **exit 7**
       and a remediation hint — the orphan has unpushed commits and
       silent abandonment would lose work.
    d. Otherwise, `git checkout main && git merge --ff-only
       origin/main`. The orphan branch ref is retained in the
       container's clone for forensics.

    This step MUST run BEFORE step 13 (branch setup) so
    `ensure_branch_and_ff` sees an updated local `main`, and BEFORE
    step 11 (audit-log sentinel creation) so the post-checkout hook
    remains inert for the intentional normalization checkout.

    Operators MAY opt out with `SUPERVISOR_NORMALIZE_STALE_BRANCH=0`;
    the default is enabled. **Motivating incident (2026-04-25):** a
    prior supervisor run on `specs/nnunet_liver.md` never pushed
    `ralph/nnunet_liver` to the bare; subsequent rebuilds preserved the
    orphan HEAD, causing `ls specs` inside the container to omit the
    `pvc/` and `hierarchical_bayes/` bundles which had landed on `main`
    since.
13. **Branch setup** — in the container's clone, create `ralph/<slug>`
    from `main` if absent; fast-forward it to `main` when it has no
    commits of its own. Then `git checkout ralph/<slug>`.

Step 2 defuses the 2026-04-15 incident class. Steps 3 and 5 together
enforce the sandbox boundary at ref-config level. Steps 7–9 provide
cross-environment mutex visibility. Step 12 defuses the 2026-04-25
stale-orphan-HEAD class. [**[SB4]**, **[SB5]**]

### 5.2 Loop body

Each iteration runs in the container's clone at `/workspace`:

```
iteration_begin          # reap_stale_pytests (defense in depth vs
                         # iteration-hangs.md §3.5); record
                         # ITER_START_SHA + ITER_START_BRANCH.
claude -p $PROMPT ...    # or MOCK_CLAUDE_CMD under tests; wrapped
                         # in setsid so the post-result watcher can
                         # SIGTERM/SIGKILL the claude pgid on a
                         # known_issues #2 wedge.
iteration_verify         # B1: HEAD is still ralph/<slug>; tip is ==
                         #     ITER_START_SHA or a descendant.
                         #     Quarantine otherwise.
iteration_end            # R2/R3 guards, WIP commit or quarantine,
                         # and a final `git push origin ralph/<slug>`.
```

**B1 branch-invariant verification** (§6.6) is new in Path A′ and runs
between `claude` exit and `iteration_end`.

**Iteration-end push** is new in Path A′. Each iteration's committed work
is pushed to `/sandbox-remote/` at iteration end so the host can observe
progress via `git fetch sandbox` + `git log sandbox/ralph/<slug>` without
waiting for drain. Push failures do not abort the loop — the container
can retry on the next iteration — but repeated failures (3 consecutive)
trigger drain. [**[SB3]**, **[SB5]**]

### 5.3 WIP commit and quarantine semantics

`iteration_end` decides between three outcomes.

**Accept as WIP.** If the R2 structural guards and R3 secret scan pass
and the tree is dirty:

1. `git add -A` (in the container's index; no cross-boundary effect
   [**[P1]**])
2. `git commit --no-verify -m "WIP: iter N <UTC-timestamp>"`
3. `git push origin ralph/<slug>` (best-effort; log on failure).
4. `--no-verify` is by design — WIP commits are forensic checkpoints,
   not publishable history. R3 above already ran entropy + gitleaks on
   the staged content.

**Accept as the agent's commit.** If the agent advanced the branch by
exactly `${SUPERVISOR_MAX_AGENT_COMMITS:-1}` commits via `/commit`, R2
lets it through, and `iteration_end` only does the push.

**Quarantine.** If any guard (R2, R3, B1) trips, the supervisor:

1. Saves `git diff HEAD` and staged diff to
   `.supervisor/<slug>/quarantine/<ts>-iterN*`.
2. Writes a `<ts>-iterN-reason.txt` with full state snapshot (HEAD,
   `git status`, reflog tail, `git config -l --local`,
   `.supervisor/<slug>/checkout-audit.log` tail).
3. If the agent advanced the branch, preserves the advanced tip at
   `refs/quarantine/<slug>/<ts>-iterN-tip` in the container clone AND
   pushes it to `/sandbox-remote/` so the host can reach it. The push
   uses `--no-verify` so the local pre-push gate cannot silently drop
   the postmortem record (see `forensic-ref-pushes.md`); the quarantined
   tip is, by definition, the tip whose state we are rejecting, so
   running pre-push's mid-tier band against it would reject the push
   and the `|| true` fallback would swallow the error. Forensic refs
   never enter publishable history, so the gate is not load-bearing here.
4. `git reset --hard --quiet $ITER_START_SHA`.
5. `git push origin ralph/<slug>` (to keep sandbox in sync with the
   reset; may be a force-push, which is acceptable on the sandbox
   branch since the sandbox is never a publishable history destination).
   This push DOES invoke pre-push: the post-reset tip is
   `ITER_START_SHA`, a previously-validated state, so the gate naturally
   passes — only forensic refs bypass.
6. Sets `DRAIN=1`.
7. Logs a loud diagnostic.

### 5.4 Quarantine-on-startup

If §5.1 step 4 finds an unexpected dirty state in the container's clone
(prior supervisor run crashed mid-iteration), the supervisor:

1. Runs the full quarantine routine from §5.3.
2. Refuses to start new iterations; exits cleanly with a message pointing
   the operator at `.supervisor/<slug>/quarantine/` (in the container) and
   the equivalent `sandbox/refs/quarantine/<slug>/*` on the host.

### 5.5 Exit behavior

The EXIT trap:

1. Final `git push origin ralph/<slug>` (idempotent if iteration_end
   already pushed).
2. Deletes `refs/sandbox-lock/<slug>` from the bare repo (via
   `git push origin :refs/sandbox-lock/<slug>`).
3. Releases the flock (automatic on exit; also `flock -u` explicitly).
4. Removes the post-checkout audit hook.
5. Removes the `pid` file (retains `owner.txt` for forensic continuity
   until explicit finalize).
6. On drain-exit, prints the exact `supervisor-finalize.sh` command.
7. Does **not** modify any host state. No primary-tree branch to restore
   — the supervisor was never outside the container. [**[SB1]**]

### 5.6 Merge semantics (ralph → main)

`--merge` on the host does `git merge --no-ff` against the fetched
`sandbox/ralph/<slug>`. Ralph work is preserved as a visible subhistory
on `main`, not squashed. The container never merges — merging is a host
responsibility. [**[SB6]**, **[P10]**]

### 5.7 Periodic ralph ← main sync (operator-only)

Long-lived `ralph/<slug>` branches diverge from `main` as infrastructure
commits land on the host side: new hook rules, marker changes,
devcontainer retopology, supervisor fixes. When a divergence exists,
the supervisor's `ensure_branch_and_ff` (§5.1 step 13) cannot
fast-forward ralph onto main because neither is an ancestor of the
other; every iteration on ralph runs with the pre-divergence version of
the hooks and tests. This produces a class of spurious iteration
failures whose root cause is "the branch predates a fix you already
shipped on `main`."

**When to do this:** after any `main` commit that changes hook
behavior, marker arithmetic, `.devcontainer/` mount topology,
`supervisor.sh` / `supervisor-finalize.sh`, or `specs/ralph_wiggum/`
contracts — and before resuming Ralph loops whose branches predate
those commits. Routine feature commits on `main` that don't touch the
supervisor or hook surface MAY be left un-merged; they only matter if
the agent's work on ralph conflicts with them.

**Who does it:** the **operator only**. [`PROMPT.md`](../../PROMPT.md)
explicitly forbids the agent from invoking `git merge`, `git rebase`,
`git pull`, or writing to `.git/config` (§3.2 "Forbidden operations").
This keeps the agent's failure surface small and makes every merge an
operator decision with a real operator reviewing the diff. The
supervisor itself never merges in either direction — neither
ralph → main (§5.6, via `supervisor-finalize.sh --merge`) nor main →
ralph (here, via manual host-side commands).

**How to do it safely** (run on the host with the supervisor stopped
— confirm `refs/sandbox-lock/<slug>` is absent on the bare):

1. If the container has un-pushed iteration work that drained before
   reaching the bare (e.g., a pre-push gate defect blocked it), have
   the agent's session or the operator push it with the
   **supervisor-rescue** `--no-verify` exception ([`hooks.md`](hooks.md)
   §6). Rescue-push first, then merge — otherwise the merge misses
   the most recent iteration's work.
2. On the host primary clone, stash any uncommitted work, fetch from
   `sandbox`, check out a throwaway branch at the ralph tip, merge
   `main` into it with `--no-ff`, force-push back to the bare's
   `ralph/<slug>`, delete the throwaway, and restore the stash:

   ```bash
   git stash push -m "pending host work (stash for ralph merge)"
   git fetch sandbox
   git checkout -b ralph-merge-tmp sandbox/ralph/<slug>
   git merge main --no-ff -m "Merge main into ralph/<slug> — pick up <what>"
   git push sandbox ralph-merge-tmp:ralph/<slug> --force-with-lease
   git checkout main
   git branch -D ralph-merge-tmp
   git stash pop
   ```

3. Relaunch the supervisor inside the existing devcontainer — no
   container rebuild is required, because the branch itself now
   carries the fix. Startup's `ensure_branch_and_ff` recognizes ralph
   as a descendant of main and proceeds without rewriting the branch.

**Merge direction matters:** `git merge main` into ralph (not the
other way around) preserves all ralph commits as-is, reachable from
the merge commit. A later `supervisor-finalize.sh --merge` on main
then sees ralph as a clean integrable subhistory (§5.6). Using
`git rebase` instead of `git merge` would rewrite ralph's history,
which breaks the bare's force-with-lease safety and loses forensic
continuity on quarantine refs.

## 6. Layered Defense

Each layer addresses a specific class of failure. Ordered from
architectural (hardest to bypass) to behavioral (softest).

### 6.1 L1 — Sandbox-clone topology

**Principle:** [**[P1]**], [**[P8]**], [**[P12]**], [**[SB1]**]

**What it prevents:** HEAD/index contention between supervisor and any
host entity. The two environments share only a bare repo, which has
neither HEAD nor index.

**Implementation:** §4.1–§4.6, §5.1 steps 1, 5.

**What it does NOT prevent:** ref-level races (L6), agent misbehavior
(L10), secret leakage (L9).

### 6.2 L2 — `flock` OS-level mutex

**Principle:** [**[P5]**]

**What it prevents:** two supervisors racing for the same spec within
the container. Works across PID namespaces and survives SIGKILL.

**Implementation:** §5.1 step 7. `flock -n -x 9 9>.supervisor/<slug>/runlock`.

**What it does NOT prevent:** filesystem backends that do not honor
POSIX advisory locks. The container's own filesystem (container's
ephemeral layer) is standard Linux and supports `flock` correctly.

### 6.3 L3 — Devcontainer-only enforcement

**Principle:** [**[SB1]**], [**[SB6]**], [**[P11]**]

**What it prevents:** an operator (or another tool) from invoking
`supervisor.sh` on the host, which would have no sandbox isolation and
would re-create the Path B hazards.

**Implementation:** §5.1 step 1 — `ASS_HOST_PROFILE=devcontainer`
check. The environment variable is set by `devcontainer.json`'s
`containerEnv` and is therefore present only inside the container.

**What it does NOT prevent:** an operator manually exporting
`ASS_HOST_PROFILE=devcontainer` on the host to bypass the check. At
that point it is an explicit operator decision, documented as a foot-gun.

### 6.4 L4 — `GIT_*` environment sanitization

**Principle:** [**[P9]**]

**What it prevents:** the 2026-04-15 failure mode. A hook, a test, a
subprocess, or the agent inherits `GIT_DIR` / `GIT_WORK_TREE` from the
parent and then invokes `git init` or similar on a tmpdir, causing the
outer repo's `.git/config` to be reinterpreted and poisoned.

**Implementation:** §5.1 step 2 + identical sanitization in
`hooks/pre-commit` and `hooks/pre-push` (already present per `009f1e4`).
Supervisor re-sanitizes at every iteration boundary.

### 6.5 L5 — R4 `.git/config` integrity

**Principle:** [**[P11]**], [**[SB4]**]

**What it prevents:** silent resume on a repo that a prior run or
external tool has already broken; also catches remote-URL tampering
(sandbox-boundary violation).

**Implementation:** §5.1 step 3. Rejects:
- `core.bare=true`
- `core.worktree` set in local config
- `remote.origin.url` not pointing at `/sandbox-remote/`.

### 6.6 L6 — B1 branch-invariant verification

**Principle:** [**[P1]**], [**[P7]**]

**What it prevents:** mid-iteration branch drift or tip rewind —
whatever its cause (agent mistake, race, concurrent tool).

**Implementation:** between `claude` exit and `iteration_end`:

```bash
iteration_verify() {
    local cur_branch cur_sha
    cur_branch="$(git rev-parse --abbrev-ref HEAD)"
    cur_sha="$(git rev-parse HEAD)"
    if [ "$cur_branch" != "ralph/$SPEC_SLUG" ]; then
        quarantine_iteration "$ITER_N" \
            "branch drifted from ralph/$SPEC_SLUG to $cur_branch"
        return 1
    fi
    if ! git merge-base --is-ancestor "$ITER_START_SHA" "$cur_sha"; then
        quarantine_iteration "$ITER_N" \
            "branch tip rewound below ITER_START_SHA=$ITER_START_SHA"
        return 1
    fi
}
```

### 6.7 L7 — Post-checkout audit log

**Principle:** [**[P7]**], [**[P11]**]

**What it prevents:** undiagnosable branch switches. Gives every HEAD
movement in the container's clone a recorded origin.

**Implementation:** §5.1 step 11. Install a per-run hook that appends
`{timestamp, prev-HEAD, new-HEAD, reflog-selector, pid, ppid, cmdline}`
to `.supervisor/<slug>/checkout-audit.log`. At `iteration_end` extra
entries → quarantine.

### 6.8 L8 — R2 structural guards

**Principle:** [**[P11]**]

Unchanged from Path B:

- **Commit-count guard** — ≤ `${SUPERVISOR_MAX_AGENT_COMMITS:-1}` commits
  per iteration.
- **Tracked-file guard** — post-stage index file count ≥ ½ of `main`'s.
- **Sparse-branch guard** — same test at startup.

### 6.9 L9 — R3 secret scanner

**Principle:** independent security concern; included for completeness.

Unchanged from Path B. `analytic_signal_sst.entropy_scanner.scan_staged_files` +
optional `gitleaks protect --staged`. Exit 0 → no findings; 1 →
quarantine; 2 → log and proceed.

### 6.10 L10 — Prompt-level abort conditions

**Principle:** behavioral backstop.

Covered by §3.2. The agent aborts (without modifying anything) on any
observed environmental anomaly. Tonight's iter-3 abort was this layer
doing its job; under Path A′ the underlying race cannot recur, but the
behavior remains valuable as defense-in-depth.

## 7. Concurrency and Lockfile

### 7.1 Within-container mutex: `flock`

Inside the container, at most one supervisor per slug. Acquired via
exclusive, non-blocking `flock` on `.supervisor/<slug>/runlock` (§5.1
step 7). OS-enforced; survives SIGKILL. [**[P5]**]

### 7.2 Cross-environment mutex: `refs/sandbox-lock/<slug>`

The container advertises its active run by writing a ref in the bind-
mounted bare repo (§5.1 step 9). The host's `supervisor-finalize.sh` reads
that ref before acting on `ralph/<slug>` (§2.2 safety). Stale refs (from a
crashed container) are cleanable via `supervisor-finalize.sh --discard`.

### 7.3 Human/automation isolation

The host operator works in their primary clone. The supervisor works in
the container's clone. The two have **zero shared mutable state** beyond
refs in the bare repo. The operator can run any git command they like —
`git log`, `git checkout`, `git rebase`, even experimental branch work —
without any risk of interfering with an active supervisor. Conversely,
the supervisor cannot see or touch operator-local state. [**[P12]**,
**[SB1]**]

### 7.4 Multiple supervisors on distinct specs

Each spec has its own flock and its own `refs/sandbox-lock/<slug>`.
Multiple supervisors can run concurrently if the operator opens multiple
devcontainer instances (one per spec), each with its own clone-of-the-
bare. Single-container multi-supervisor is out of scope for v1 but not
architecturally precluded. [**[P10]**]

## 8. Sandbox Interaction

`supervisor.sh` is meaningful only inside the sandbox. The contract with
the devcontainer spec (`specs/ralph_wiggum/sandbox.md`):

- **Bind-mount**: the bare repo at
  `${localWorkspaceFolder}/../analytic_signal_sst-sandbox.git/` is mounted
  read-write at `/sandbox-remote/`. Nothing else from the host
  filesystem is mounted.
- **Environment**: `ASS_HOST_PROFILE=devcontainer`.
- **Network**: the sandbox firewall blocks outbound network to
  `github.com` and the HPC cluster. This is enforced by
  `specs/ralph_wiggum/sandbox.md`; `supervisor.sh` does not rely on network
  absence for correctness but does rely on the `origin = /sandbox-remote`
  invariant (§5.1 step 5) which cannot be bypassed by network games.
- **Filesystem backend**: the bind-mount MUST use a backend that honors
  POSIX advisory locks (virtiofs on Docker Desktop ≥ 4.20, native Linux
  bind mount, or equivalent). gRPC-FUSE is not supported. [**[P9]**]
- **Credentials**: no GitHub token, no SSH key for HPC. `git config
  user.email` is set to the GitHub no-reply anonymizer address per the
  project's Git Identity rules.

### 8.1 One-time setup on the host

The operator runs once per repo:

```bash
cd ~/PycharmProjects/dynesty
git init --bare analytic_signal_sst-sandbox.git
cd analytic_signal_sst
git remote add sandbox ../analytic_signal_sst-sandbox.git
git push sandbox main      # seed
```

`scripts/setup_sandbox_bridge.sh` automates this, idempotently.

### 8.2 Host-to-sandbox sync — automatic via post-commit hook

A `hooks/post-commit` hook on the host's primary clone pushes the
current branch to `sandbox` whenever the branch is `main` or matches
`ralph/*`. Installed by `scripts/install_hooks.sh` under Path A′.

Hook behavior:

- Read `git rev-parse --abbrev-ref HEAD`.
- If it matches `main` or `ralph/*`, attempt
  `git push sandbox "<branch>"`.
- Refuse only if `$ASS_HOST_PROFILE = devcontainer` (inside the
  sandbox, never run this hook).
- On push failure (bare repo missing, FS error), emit a single-line
  warning on stderr but **do not fail the commit** — the operator has
  already committed; the push is a convenience, not a precondition.
- If the `sandbox` remote is not configured (fresh clone, prior to
  `setup_sandbox_bridge.sh`), skip silently.

Effect: every commit to `main` (including `--merge --no-ff` finalizes
from ralph) and every commit to a local ralph branch (rare — host-side
ralph commits only happen during manual recovery) propagates to the
bare immediately. A container rebuild therefore always clones a
current bare.

Opt-out: `rm hooks/post-commit` (or unset `core.hooksPath` if you
want to opt out of ALL hooks, not just this one). Opt-back-in: re-run
`install_hooks.sh`. HPC sync (`git push <chpc|ris> main`) is **not**
automatic — HPC is a deployment target, distinct from the sandbox
bridge.

### 8.3 What the sandbox cannot do

- Push to GitHub or HPC (no credentials, no network, no configured
  remote URL that resolves to them).
- Modify the host's primary `.git/` (not bind-mounted).
- Modify the host's primary working tree (not bind-mounted).
- Read the host's SSH keys or GitHub tokens (not present in the
  container).
- Run `supervisor-finalize.sh` (§2.2 refuses inside the container).

Each of these is enforced by at least two independent mechanisms: a
structural one (the mount topology or the filesystem boundary) and a
behavioral one (a startup check, a prompt forbidden-operation rule, or
a finalize-side refusal).

## 9. State Directory Layout

**Inside the container (`/workspace/.supervisor/<slug>/`)** — active:

```
PROMPT.rendered.md
runlock                    ← flock target
owner.txt
pid                        ← diagnostic; may be stale
checkout-audit.log
logs/
    iteration_<ts>.jsonl
quarantine/
    <ts>-iterN.patch
    <ts>-iterN-staged.patch
    <ts>-iterN-reason.txt
```

**On the host (`~/PycharmProjects/analytic_signal_sst/.supervisor/<slug>/`)**
— passive, populated only by finalize for artifact archival:

```
finalize_<ts>.log          ← --merge/--push/--discard output
fetched_quarantine/        ← copies of refs/quarantine from sandbox
```

Both are gitignored. Quarantined advanced tips live at
`refs/quarantine/<slug>/*` in the container's clone and are pushed to
the bare repo for host inspection.

## 10. Migration from Path B to Path A′

Path B is retired in a single cutover PR. No env-flag compatibility
shims, no stabilization window. Rationale: the Path B → Path A′
boundary is not a feature-flag-able behavior change — the two
topologies have incompatible mount sets and incompatible remote
configurations. A half-migrated repo is worse than either end state.
The cutover is organized into two sequential host-side steps followed
by a single PR.

### Step 1 — Host-side bridge setup (one-time, out-of-band)

Operator runs (idempotent):

```bash
bash scripts/setup_sandbox_bridge.sh
```

Effect:

- Creates `../analytic_signal_sst-sandbox.git/` as a bare repo on the host.
- Adds `sandbox` remote to the host's primary clone.
- Seeds the bare with `main` via `git push sandbox main`.
- Prints next-step instructions.

This step is safe to run while Path B is still active; it creates the
future sandbox bridge without touching the supervisor or the
devcontainer.

**Carry-forward of active ralph branches.** For each active
`ralph/<slug>` branch that the operator intends to continue under
Path A′, push it to the sandbox so the container's first fresh clone
sees it:

```bash
git push sandbox ralph/<slug>
```

This preserves Ralph loops that were mid-flight at cutover time. For
the 2026-04-17 run, `ralph/nnunet_liver` (tip `70d9547` — ElastixConfig
§4.3, RegistrationResult §4.4, body_contour §4.8b) is carried forward
by this mechanism.

### Step 2 — Cleanup of vestigial Path A state

Delete the pre-2026-04-15 Path A remnants:

```bash
rm -rf ../analytic_signal_sst-worktrees/
```

(This directory is already inert under Path B; it's removed here only
to avoid confusion with the new `../analytic_signal_sst-sandbox.git/` bridge.)

### Step 3 — The single-PR cutover

One feature branch, one PR, one review. Contents:

1. `supervisor.sh` — replace Path B body with Path A′. Devcontainer-only
   enforcement (§5.1 step 1) is unconditional. Origin-URL verification
   (§5.1 step 5) is unconditional. `flock` replaces PID-based mutex
   (§5.1 step 7). B1 verification (§6.6) and L7 audit log (§6.7) are
   enforced (not log-only). `GIT_*` sanitization runs at startup and at
   each iteration boundary.
2. `supervisor-finalize.sh` — rewritten to operate on host-primary with
   `sandbox` remote. Refuses to run in the container
   (`ASS_HOST_PROFILE=devcontainer` → exit 1). `--merge` fetches
   from `sandbox` and merges in the primary tree.
3. `.devcontainer/devcontainer.json` — `workspaceMount` changes from a
   host bind-mount to a `${devcontainerId}`-scoped named volume so each
   rebuild re-clones from the bare (per operator decision). Add
   `/sandbox-remote/` bind-mount. Add read-only `/host-configs/`
   bind-mount (since the container no longer sees the host's primary
   `.host-configs/` directly). Remove vestigial
   `SUPERVISOR_WORKTREE_ROOT` env and `/analytic_signal_sst-worktrees` mount.
   `postCreateCommand` delegates to a new `.host-configs/postCreate.sh`
   which clones from `/sandbox-remote` into `/workspace`, then runs the
   conda env create + pip install + hooks install (accepted at ~5–10
   minutes per rebuild, per operator decision — no conda cache volume).

3a. `sync-sandbox.sh` — add a preflight check that
    `../analytic_signal_sst-sandbox.git/` exists and is a bare repo; fail fast
    with the exact `setup_sandbox_bridge.sh` invocation if not (per
    operator decision Q5).
4. `PROMPT.md` — update forbidden operations list to include
   `git remote add` and `git remote set-url`; update abort conditions
   to reference `/sandbox-remote` invariant.
5. `CLAUDE.md` and `docs/ralph_loop.md` — rewrite Ralph sections to
   describe the sandbox-clone topology and the
   `setup_sandbox_bridge.sh` prerequisite. Remove all references to
   worktrees and to Path B's "main-checkout mode."

5a. `hooks/post-commit` — new file implementing §8.2
    (auto-push `main` and `ralph/*` to `sandbox`; warn-and-proceed on
    failure; skip if remote absent or inside container).
    `scripts/install_hooks.sh` installs it alongside pre-commit/pre-push.
6. `tests/test_supervisor_sandbox.py` — new file. Covers all §11
   Path A′ rows. `tests/test_supervisor_cli.py` updates the rows that
   still apply.
7. Old Path B code paths deleted (not left under a compat flag). The
   pre-commit hook continues to strip `GIT_*` from its own subprocess
   environment, per `009f1e4`.

Pre-merge checklist:

- All §11 rows pass in CI.
- One successful full ralph iteration against a toy spec on Path A′.
- `supervisor.sh` on the host exits 1 with the expected message.
- `supervisor-finalize.sh` inside the container exits 1 with the
  expected message.
- `git config remote.origin.url` in the container resolves to the
  bind-mounted bare.

Post-merge: the next time the operator opens the devcontainer, VS Code
rebuilds the container (due to `devcontainer.json` change); the new
`postCreateCommand` clones from the bare; the supervisor works on the
container's own clone from that point forward.

Path B commits remain in git history for reference. No orphan env
flags, no dead code paths.

## 11. Verification

All rows MUST be green in CI (fast band) before the cutover PR is
merged. Rows that reference `tests/test_supervisor_sandbox.py` are
created by the PR itself; rows that reference
`tests/test_supervisor_cli.py` are carried forward with Path B-only
cases removed.

| Requirement | Verification |
|---|---|
| CLI surface (§2) | `tests/test_supervisor_cli.py::TestFlagParsing` |
| Slug derivation (§3.1) | `tests/test_supervisor_cli.py::TestSpecSlug` |
| Prompt rendering (§3) | `tests/test_supervisor_cli.py::TestPromptRender` |
| Devcontainer-only enforcement (§5.1 step 1, §6.3) | `tests/test_supervisor_sandbox.py::TestDevcontainerGuard::test_refuses_on_host`, `::test_accepts_in_devcontainer` |
| GIT_\* sanitization (§5.1 step 2, §6.4) | `tests/test_supervisor_cli.py::TestGitEnvSanitization` |
| R4 `.git/config` integrity (§5.1 step 3, §6.5) | `tests/test_supervisor_cli.py::TestStartupIntegrity::test_refuses_core_bare_true`, `::test_refuses_core_worktree_local`, `::test_refuses_wrong_origin_url` |
| Working-tree cleanliness (§5.1 step 4) | `tests/test_supervisor_sandbox.py::TestStartupIntegrity::test_refuses_dirty_working_tree`, `::test_tolerates_prior_wip_commit` |
| Origin inode check (§5.1 step 5, §6.5) | `tests/test_supervisor_sandbox.py::TestOriginIntegrity::test_refuses_non_sandbox_origin`, `::test_accepts_bind_mounted_bare` |
| flock acquisition (§5.1 step 7, §6.2) | `tests/test_supervisor_sandbox.py::TestFlockMutex::test_second_supervisor_exits_3`, `::test_flock_released_on_sigkill` |
| Bare-repo lock ref (§5.1 step 9, §7.2) | `tests/test_supervisor_sandbox.py::TestCrossEnvironmentLock::test_writes_sandbox_lock_ref`, `::test_clears_on_exit` |
| Sparse-branch guard (§5.1 step 10, §6.8) | `tests/test_supervisor_cli.py::TestSparseBranchGuard` |
| Stale-branch normalization (§5.1 step 12) | `tests/test_supervisor_cli.py::TestStaleBranchNormalization` |
| Post-finalize auto-refresh + drop merged branch (§5.1 step 12b) | `tests/test_supervisor_cli.py::TestAutoRefreshAndDropMergedBranch` |
| B1 branch-invariant verification (§5.2, §6.6) | `tests/test_supervisor_sandbox.py::TestBranchInvariant::test_quarantines_on_branch_drift`, `::test_quarantines_on_tip_rewind` |
| L7 post-checkout audit (§6.7) | `tests/test_supervisor_sandbox.py::TestCheckoutAudit::test_logs_expected_movements`, `::test_detects_out_of_band_checkout` |
| Iteration-end push to sandbox (§5.2, §5.3) | `tests/test_supervisor_sandbox.py::TestSandboxPush::test_pushes_after_wip_commit`, `::test_tolerates_transient_push_failure`, `::test_drains_on_repeated_push_failure` |
| R2 commit-count guard (§6.8) | `tests/test_supervisor_cli.py::TestR2StructuralGuards::test_excessive_agent_commits_quarantined` |
| R2 tracked-file guard (§6.8) | `tests/test_supervisor_cli.py::TestR2StructuralGuards::test_sparse_tree_quarantined` |
| R3 secret scanner (§6.9) | `tests/test_supervisor_cli.py::TestR3SecretScanner` |
| Quarantine-on-startup (§5.4) | `tests/test_supervisor_sandbox.py::TestQuarantineOnStartup` |
| Exit behavior: no host mutation (§5.5) | `tests/test_supervisor_sandbox.py::TestExitHostIsolation::test_primary_tree_unchanged_after_supervisor_run` |
| Finalize refused in container (§2.2) | `tests/test_supervisor_finalize.py::TestDevcontainerGuard::test_refuses_inside_container` |
| Finalize `--status` (§2.2) | `tests/test_supervisor_finalize.py::TestStatus::test_reports_sandbox_state` |
| Finalize `--merge` from host primary (§5.6) | `tests/test_supervisor_finalize.py::TestMerge::test_fetches_and_merges_no_ff`, `::test_deletes_sandbox_ref_after_merge` |
| Finalize `--discard` clears sandbox ref (§2.2) | `tests/test_supervisor_finalize.py::TestDiscard::test_deletes_sandbox_ref`, `::test_removes_host_supervisor_state` |
| Finalize safety: live sandbox-lock (§2.2) | `tests/test_supervisor_finalize.py::TestSafety::test_refuses_while_sandbox_lock_present` |
| post-commit hook auto-push (§8.2, §14.3) | `tests/test_supervisor_sandbox.py::TestPostCommitSync::test_pushes_main_on_commit`, `::test_pushes_ralph_on_commit`, `::test_skips_other_branches`, `::test_warns_on_push_failure`, `::test_skips_when_no_sandbox_remote` |
| sync-sandbox preflight fail-fast (§14.7) | `tests/test_supervisor_sandbox.py::TestSyncSandboxPreflight::test_refuses_when_bare_absent`, `::test_proceeds_when_bare_present` |
| install_hooks installs post-commit (§14.8) | `tests/test_supervisor_sandbox.py::TestInstallHooks::test_installs_post_commit` |

New test module `tests/test_supervisor_sandbox.py` is created in the
cutover PR and SHALL pass in full before merge. Tests simulate the
container environment by setting `ASS_HOST_PROFILE=devcontainer`
and staging a local bare repo in `tmp_path` as the sandbox bridge. All
tests strip `GIT_*` from subprocess environments per
`tests/_hermetic.py`.

## 12. Out of Scope

- Auto-merging Ralph work to `main`. Always operator-explicit, always on
  the host.
- Cross-host locking (two machines via a shared network filesystem).
  Out of scope under this topology: the bare repo is host-local. Multi-
  host coordination is a future spec.
- Pull request creation. `--push` stops at pushing the branch to real
  remotes.
- Single-container multi-supervisor. One container = one supervisor;
  operators who want parallelism open multiple devcontainer instances.
- Automatic host-to-sandbox main sync after each host commit (mentioned
  as opt-in in §8.2; default remains manual).
- Migration of pre-2026-04-15-style Path A state dirs
  (`<repo>-worktrees/<slug>/`) into Path A′. Operators delete those dirs
  manually during the cutover (per §10 Step 2).

## 13. Cross-References

- [`specs/ralph_wiggum/sandbox.md`](sandbox.md) — devcontainer sandbox spec;
  governs network, mounts, `ASS_HOST_PROFILE`. Under Path A′ the
  mount set MUST include `/sandbox-remote/` and MUST NOT include the
  host's primary tree.
- [`docs/ralph_loop.md`](../docs/ralph_loop.md) — operator quick-start.
- [`CLAUDE.md`](../CLAUDE.md) — project-level summary; updated in the
  cutover PR (§10 Step 3 item 5).
- [`PROMPT.md`](../PROMPT.md) — hardened prompt template; see §3.2.
- [`hooks/pre-commit`](../hooks/pre-commit),
  [`hooks/pre-push`](../hooks/pre-push) — share the `GIT_*` sanitization
  contract (§6.4).
- [`tests/_hermetic.py`](../tests/_hermetic.py) — 2026-04-15 incident
  regression fence; documents the `GIT_*` leakage failure mode.
- `scripts/setup_sandbox_bridge.sh` (new) — one-time bare-repo + sandbox
  remote setup on the host.

## 14. Artifact Contracts

Each row in §1.3's roadmap table has a contract below. A de novo
implementer MAY treat each contract as a testable unit: the artifact
is correct when every post-condition holds for every exercised
pre-condition. Contracts are written in the SHALL/MUST/SHOULD/MAY
idiom of RFC 2119; see §1 "Normative language."

### 14.1 `supervisor.sh` (A1)

**Purpose.** Runs the Ralph Wiggum autonomous Claude loop, inside the
devcontainer only, against `ralph/<slug>` in the container's own clone.

**Pre-conditions** (verified at startup, exit codes in parens):

- `ASS_HOST_PROFILE=devcontainer` (exit 1)
- `--spec` resolves to a regular file OR a directory containing at
  least one `.md` file (exit 2)
- Working directory is the root of a valid git clone whose
  `remote.origin.url` resolves to `/sandbox-remote/` (exit 1, 11)
- No `GIT_*` env vars (MUST be unset before any `git` call; exit 5 if
  `.git/config` integrity check fails after sanitization)
- No other process holds the `.supervisor/<slug>/runlock` flock (exit 3)
- Container's clone tree is clean or matches §5.4 quarantine-on-startup
  conditions (exit 5)
- `ralph/<slug>` branch exists or can be created from `main` (exit 5
  if neither)
- `ralph/<slug>`'s tracked-file count ≥ ½ of `main`'s (exit 4; override
  `SUPERVISOR_ALLOW_SPARSE_BRANCH=1`)

**Invariants during the loop:**

- HEAD MUST be `ralph/<slug>` at every `iteration_begin` and
  `iteration_end` (B1, §6.6).
- `ITER_START_SHA` MUST be recorded at every `iteration_begin`.
- `iteration_end` MUST quarantine when any of R2/R3/B1 trips (§5.3).
- After every successful iteration, `git push origin ralph/<slug>` MUST
  be attempted. Three consecutive push failures SHALL trigger drain.
- `refs/sandbox-lock/<slug>` in the bare repo MUST be set at §5.1
  step 9 and cleared at §5.5 exit.
- Pushes of `refs/quarantine/<slug>/...` (from `quarantine_iteration`)
  and `refs/supervisor-logs/<slug>/...` (from `archive_logs_to_sandbox`)
  MUST use `git push --no-verify` so the local pre-push gate cannot
  drop the postmortem record. These are the ONLY supervisor pushes
  exempt from pre-push: every branch-ref push and the bare-repo
  sandbox-lock push MUST continue to invoke pre-push. See
  `forensic-ref-pushes.md` (§4.1, §3 acceptance criteria A1–A3).

**Post-conditions (normal exit):**

- Flock released
- `refs/sandbox-lock/<slug>` deleted from the bare repo
- `pid` file removed; `owner.txt` retained
- Drain hint printed (on drain-exit)
- Exit 0 (clean drain) or 130 (hard abort)

**Exit codes:**

| Code | Meaning |
|---|---|
| 0 | Clean exit (drain or `SUPERVISOR_MAX_ITERATIONS` reached) |
| 1 | Not in devcontainer, or `--dangerously-skip-permissions` outside devcontainer |
| 2 | Flag parse error (missing `--spec`, unknown flag, invalid numeric arg) |
| 3 | `flock` failed (another supervisor running) |
| 4 | Sparse-branch guard tripped |
| 5 | R4 `.git/config` poisoned, or quarantine-on-startup triggered, or no `main` / `ralph/<slug>` |
| 6 | Detached HEAD at startup (cannot capture initial branch) |
| 7 | Stale-branch normalization refused: orphan `ralph/<other>` has unpushed commits (§5.1 step 12) |
| 11 | Origin URL does not resolve to `/sandbox-remote/` |
| 130 | Hard abort (second SIGINT) |

**Environment variables consumed:**

- `ASS_HOST_PROFILE` (required = `devcontainer`)
- `MAX_TURNS` (default 50), `SLEEP_BETWEEN` (default 2), `VERBOSITY`
  (default `full`)
- `DRY_RUN` (any non-empty value → short-circuit before `claude`)
- `SUPERVISOR_MAX_ITERATIONS` (test cap; default unbounded)
- `SUPERVISOR_MAX_AGENT_COMMITS` (default 1)
- `SUPERVISOR_ALLOW_SPARSE_BRANCH` (override §5.1 step 10)
- `SUPERVISOR_NORMALIZE_STALE_BRANCH` (default `1`; set `0` to disable
  §5.1 step 12 stale-branch normalization)
- `MOCK_CLAUDE_CMD` (test hook; replaces `claude` invocation)
- `CONDA_ENV_NAME` (default `analytic_signal_sst`)

**Environment variables produced** (to `claude` subprocess): none
required beyond what the parent shell already exports. PATH is
prepended with the conda env's bin.

### 14.2 `supervisor-finalize.sh` (A2)

**Purpose.** Host-side driver for merge/push/discard of Ralph output.

**Pre-conditions:**

- `ASS_HOST_PROFILE` NOT equal to `devcontainer` (exit 1)
- Working directory is the host's primary clone root
- `sandbox` remote exists and resolves to `../analytic_signal_sst-sandbox.git`
- No `refs/sandbox-lock/<slug>` exists in the bare (for destructive
  actions; `--status` MAY proceed regardless)

**Actions and post-conditions** (see §2.2 table). All destructive
actions SHALL be idempotent — re-running after partial failure MUST
leave the system in a consistent state.

**Exit codes:**

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Inside container, OR not in host primary clone |
| 2 | Flag parse error |
| 3 | Live sandbox-lock ref found (destructive action refused) |
| 5 | `sandbox` remote missing or misconfigured |
| 6 | `ralph/<slug>` not on sandbox |

### 14.3 `hooks/post-commit` (A3)

**Purpose.** Auto-sync `main` and `ralph/*` branches from the host to
the sandbox bare repo.

**Invocation context.** Runs after every `git commit` in the host
primary clone. Git provides no arguments or stdin data.

**Behavior** (per §8.2):

1. Read current branch via `git rev-parse --abbrev-ref HEAD`.
2. If `ASS_HOST_PROFILE=devcontainer`, exit 0 silently
   (hook installed in container by accident; do nothing).
3. If current branch does NOT match `main` or `ralph/*`, exit 0.
4. If `sandbox` remote is not configured, exit 0 (fresh clone; bridge
   not yet built).
5. Attempt `git push sandbox <current-branch>`.
6. On push failure, print a single-line warning to stderr and exit 0
   (the commit has already succeeded; push is convenience, not a gate).

**Invariants:**

- MUST NOT block the commit.
- MUST NOT push anything other than `main` or `ralph/*`.
- MUST NOT sync to `hpc` or any other remote.

### 14.4 `scripts/setup_sandbox_bridge.sh` (A4) — drafted in the working tree

The script exists in the working tree (uncommitted) and has been
exercised by the operator on 2026-04-18: the bare repo at
`../analytic_signal_sst-sandbox.git/` exists, the `sandbox` remote is configured
on the host's primary clone, and `main` + `ralph/nnunet_liver` are
already seeded into the bare. The cutover PR SHALL commit this file
verbatim as part of the single-PR landing. Contract:

- Refuses inside devcontainer (exit 1).
- Creates `../${REPO_NAME}-sandbox.git` as a bare repo if absent
  (exit 2 if path exists but is not a bare repo).
- Adds `sandbox` remote pointing at `../${REPO_NAME}-sandbox.git` if
  absent; verifies the URL resolves to the bare if present (exit 3
  on mismatch).
- Seeds `main` to the bare (`git push sandbox main`).
- Idempotent across re-runs.

### 14.5 `.devcontainer/devcontainer.json` (A5)

**Required changes** from the Path B form:

- REMOVE `"source=${localWorkspaceFolder}/../analytic_signal_sst-worktrees,...,type=bind,..."`
- REMOVE `"SUPERVISOR_WORKTREE_ROOT": "/analytic_signal_sst-worktrees"` from
  `containerEnv`.
- REPLACE `"workspaceMount": "source=${localWorkspaceFolder},target=/workspace,type=bind,..."` with
  `"workspaceMount": "source=analytic_signal_sst-workspace,target=/workspace,type=volume"`.
  Use a literal volume name (no `${devcontainerId}`): VS Code does not
  resolve that token inside `workspaceMount`, and a pre-2026-04-20
  draft of this spec incorrectly called for it, causing `docker run`
  to reject the literal `${devcontainerId}` as an invalid volume name.
  See §4.6 for the rationale.
- ADD `"source=${localWorkspaceFolder}/../analytic_signal_sst-sandbox.git,target=/sandbox-remote,type=bind,consistency=delegated"`
  to `mounts`.
- ADD `"source=${localWorkspaceFolder}/.host-configs,target=/host-configs,type=bind,readonly,consistency=cached"`
  to `mounts`.
- REPLACE the long one-liner `postCreateCommand` with
  `"bash /host-configs/postCreate.sh"`.

All other fields (build config, runArgs, initializeCommand,
containerEnv besides the noted removal, customizations, remoteUser)
SHALL be preserved verbatim.

### 14.6 `.host-configs/postCreate.sh` (A6)

**Purpose.** Runs once on container create, inside the container.
Bootstraps the container's clone from the bind-mounted bare.

**Emitted by** `sync-sandbox.sh` on the host, copied into
`.host-configs/` before the container starts, so the bind-mount makes
it visible at `/host-configs/postCreate.sh`.

**Behavior (SHALL run in this exact order):**

1. If `/workspace/.git` does NOT exist, `git clone /sandbox-remote /workspace`.
2. `cd /workspace`.
3. If `/workspace/.git` existed and `remote.origin.url` ≠
   `/sandbox-remote`, exit 1 with a diagnostic.
4. `git remote set-url origin /sandbox-remote`.
5. `git config --local user.email "16329959+jjleewustledu@users.noreply.github.com"`.
6. `git config --local user.name  "John Lee (sandbox)"`.
7. `mkdir -p /home/node/PycharmProjects/dynesty`.
8. `ln -sfn /workspace /home/node/PycharmProjects/analytic_signal_sst`.
9. `cp -a /host-configs/.claude/. /home/node/.claude/` (best effort).
10. `cp .devcontainer/settings.local.json.template .claude/settings.local.json`
    (best effort).
11. `conda env create -f /host-configs/environment.yml`.
12. `conda run -n analytic_signal_sst pip install -e ".[dev,segmentation]"`.
13. `bash scripts/install_hooks.sh`.

**Exit code:** 0 on success; non-zero on any step failure (propagated
to VS Code as a postCreate failure).

### 14.7 `sync-sandbox.sh` (A7)

**Modifications** from the existing host-side file:

- Add a preflight (§10 Step 3 item 3a): verify
  `../analytic_signal_sst-sandbox.git/` exists and is a bare repo. If not, exit
  1 with the exact message:

  ```
  ERROR: sandbox bridge not built. Run:
    bash scripts/setup_sandbox_bridge.sh
  ```

- Copy `.devcontainer/postCreate.sh` (now the canonical location for
  the postCreate script source) into `.host-configs/postCreate.sh` so
  the container's bind-mount sees it.
- Preserve existing staging behavior (`.host-configs/.claude/`,
  `environment.yml`, etc.).

### 14.8 `scripts/install_hooks.sh` (A8)

**Modifications:** install `hooks/post-commit` alongside the existing
`pre-commit` and `pre-push`. Hooks directory layout is unchanged;
only a new file is installed.

### 14.9 `tests/test_supervisor_sandbox.py` (A9)

**Test classes** (each corresponds to a §11 verification row):

- `TestDevcontainerGuard` — §5.1 step 1, §6.3
- `TestGitEnvSanitization` — §5.1 step 2, §6.4
- `TestStartupIntegrity` — §5.1 steps 3, 4
- `TestOriginIntegrity` — §5.1 step 5, §6.5
- `TestFlockMutex` — §5.1 step 7, §6.2
- `TestCrossEnvironmentLock` — §5.1 step 9, §7.2
- `TestBranchInvariant` — §5.2, §6.6
- `TestCheckoutAudit` — §6.7
- `TestSandboxPush` — §5.2, §5.3
- `TestQuarantineOnStartup` — §5.4
- `TestExitHostIsolation` — §5.5

**Fixtures:** create a `tmp_path` bare repo to simulate
`/sandbox-remote`; set `ASS_HOST_PROFILE=devcontainer` in
`monkeypatch.setenv`. Strip `GIT_*` from subprocess env per
`tests/_hermetic.py`.

**Runtime:** all tests MUST run under `pytest -m fast` (no real
network, no real `claude`, `MOCK_CLAUDE_CMD` for loop-body tests).

### 14.10 `PROMPT.md` (A10)

**Updates** per §3.2: expand abort conditions and forbidden operations
to name `git remote add`, `git remote set-url`, `GIT_*` environment
variable manipulation, and origin resolution to anything other than
`/sandbox-remote`. Remove references to worktree-mode behavior.

### 14.11 `CLAUDE.md` and `docs/ralph_loop.md` (A11)

**Updates:** rewrite Ralph sections. Name `setup_sandbox_bridge.sh`
as the one-time prerequisite. Describe the two-clone-plus-bare
topology in one sentence; link to this spec for detail. Remove all
references to worktrees, main-checkout mode, and Path B.

## 15. Glossary of Principles Cited

| Tag | Principle |
|---|---|
| **[P1]** | Each writer owns its own HEAD and index. |
| **[P2]** | Share objects freely, refs reluctantly, HEAD never. |
| **[P3]** | Coordinate through the ref namespace, not the working tree. |
| **[P4]** | Use remotes as the synchronization barrier. |
| **[P5]** | Advisory locks are kernel-local. |
| **[P6]** | Atomic rename is the only concurrency primitive git trusts. |
| **[P7]** | Reads are not automatically safe under concurrent writes. |
| **[P8]** | Shared working trees are an anti-pattern. |
| **[P9]** | When filesystems get weird, git gets weirder. |
| **[P10]** | Prefer "fork and merge" over "share and coordinate." |
| **[P11]** | Ownership should be explicit and observable. |
| **[P12]** | Humans and bots should not contend on the same index. |
| **[SB1]** | The sandbox has its own `.git/`; never shares HEAD, index, or working tree. |
| **[SB2]** | Sandbox–host communication is ref-only. |
| **[SB3]** | Synchronization point is a bare repo on the trusted side. |
| **[SB4]** | Credentials never cross the sandbox boundary. |
| **[SB5]** | Host-to-sandbox ref propagation is explicit. |
| **[SB6]** | Sandbox output is verified outside before reaching real remotes. |

## 16. De Novo Implementation Guide

This section is prescriptive. A fresh Claude session tasked with
implementing Path A′ SHALL proceed in the order below. Steps are
ordered so that each step's pre-conditions are satisfied by prior
steps, and so that incremental progress can be verified without a
container rebuild until the final phases.

### 16.1 Pre-flight (operator-side, out-of-band)

The following MUST be completed on the host before the implementer
starts:

1. `bash scripts/setup_sandbox_bridge.sh` has been run; bare repo
   exists at `../analytic_signal_sst-sandbox.git/`; `sandbox` remote is
   configured; `main` is pushed.
2. Each `ralph/<slug>` branch to carry forward has been pushed:
   `git push sandbox ralph/<slug>`.
3. The currently-running devcontainer (if any) has been closed
   cleanly (Command Palette → Close Remote Connection).

An implementer SHOULD `git log sandbox/main --oneline -5` and
`git branch -r | grep sandbox/` on the host to verify preconditions
before coding.

### 16.2 Implementation phases

Each phase ends at a commit boundary. All commits go to a single
feature branch (e.g., `feat/supervisor-path-a-prime`) and the
eventual PR merges that branch into `main`.

**Phase I — Host-side artifacts (no container rebuild required).**

1. Implement A3 `hooks/post-commit` per §14.3. Unit-test via a
   temporary bare-repo fixture on the host.
2. Modify A8 `scripts/install_hooks.sh` to install the new hook.
   Run on the host to self-install.
3. Modify A7 `sync-sandbox.sh` to add the preflight check
   (§14.7, §10 Step 3 item 3a). Test by running with and without
   the bare present.
4. Commit Phase I. The host now auto-pushes `main`/`ralph/*` to the
   sandbox on every commit.

**Phase II — Supervisor + finalize rewrite (no container rebuild
yet).**

5. Modify A1 `supervisor.sh` per §14.1. Preserve the existing
   startup-integrity-check ordering; add §5.1 steps 5, 7, 8, 9, 11
   (origin integrity, flock, owner, sandbox-lock ref, post-checkout
   audit). Add §5.2 B1 verification. Add §5.5 final-push. Delete
   Path B main-checkout code.
6. Modify A2 `supervisor-finalize.sh` per §14.2. Delete Path B code.
   Add `sandbox`-remote awareness.
7. Commit Phase II. Do NOT rebuild the container yet — the
   devcontainer still has the old mount set, so the new supervisor
   would fail §5.1 step 5 (origin integrity) inside the current
   container.

**Phase III — Tests.**

8. Implement A9 `tests/test_supervisor_sandbox.py` per §14.9. Run
   `pytest -m fast tests/test_supervisor_sandbox.py` on the host to
   pass them all without requiring the new container. Tests use a
   `tmp_path` bare repo and `MOCK_CLAUDE_CMD`, so they're
   container-independent.
9. Update the existing `tests/test_supervisor_cli.py` to remove
   Path B tests that no longer apply, and add/adjust the ones in
   §11's retained rows.
10. Commit Phase III.

**Phase IV — Prompt and documentation.**

11. Modify A10 `PROMPT.md` per §14.10.
12. Modify A11 `CLAUDE.md` and `docs/ralph_loop.md` per §14.11.
13. Commit Phase IV.

**Phase V — Container cutover.**

14. Modify A5 `.devcontainer/devcontainer.json` per §14.5. This is
    the commit that forces a container rebuild.
15. Create A6 `.host-configs/postCreate.sh` per §14.6 (by augmenting
    A7 `sync-sandbox.sh` to emit it).
16. Commit Phase V.
17. Open a PR against `main`.

**Phase VI — Operator cutover (post-PR-merge).**

18. Operator merges the PR on the host.
19. Operator rebuilds the devcontainer (Command Palette → "Rebuild
    Container"). VS Code recreates the container with the new
    config; `postCreateCommand` runs `.host-configs/postCreate.sh`;
    a fresh `/workspace` is cloned from `/sandbox-remote`.
20. Operator runs a supervisor against a small spec to validate:
    `./supervisor.sh --spec specs/ralph_wiggum/sandbox.md --dangerously-skip-permissions`.
21. Operator confirms the spec under test (e.g., `nnunet_liver`)
    resumes from the carried-forward commit on `sandbox/ralph/<slug>`.

### 16.3 Rollback

If any phase's commits produce test failures on `main`, the rollback
is `git revert <sha>...<sha>` against Phase V's devcontainer.json
commit first (to restore the container), then the earlier Phases as
needed. `setup_sandbox_bridge.sh` state (bare repo + remote) MAY
remain in place after rollback; it is inert without the supervisor
code.

### 16.4 Acceptance criteria for the PR

The PR SHALL be merged only when:

- All §11 rows pass in CI (fast band).
- `supervisor.sh` on the host exits 1 with "not in devcontainer"
  (manual smoke test on host before container rebuild, post-rebuild).
- `supervisor-finalize.sh` in the container exits 1 with "refuse to
  run inside devcontainer" (manual smoke test in container).
- `git config remote.origin.url` inside the container returns
  `/sandbox-remote`.
- One full `supervisor.sh` iteration completes against
  `specs/ralph_wiggum/sandbox.md` with one `/commit --no-push` landing on
  `ralph/ralph_wiggum`.
- `hooks/post-commit` successfully pushes a new `main` commit to
  `sandbox/main` within the duration of the `git commit` invocation
  (verified on the host).

### 16.5 What NOT to do

- **Do NOT** retain Path B code behind an env flag. Per operator
  decision 2026-04-18, the cutover is absolute.
- **Do NOT** add a conda-env cache volume. Per operator decision Q2,
  the 5–10 minute reinstall per rebuild is accepted as the cost of
  ephemeral-workspace hygiene.
- **Do NOT** persist `.supervisor/<slug>/` across rebuilds. Per Q3,
  forensic loss is accepted; the operator finalizes before rebuilds.
- **Do NOT** bind-mount the host's primary tree or primary `.git/`
  into the container at any path, for any reason. This is the
  specific hazard Path A′ exists to eliminate.
