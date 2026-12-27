---
id: SPEC_ralph_loop
title: "Ralph Autonomous-Coding Loop — Cross-Project Normative Contract"
description: >
  Machine-wide, host-agnostic normative contract for the "Ralph Wiggum"
  autonomous-coding-loop substrate shared across ~/PycharmProjects projects.
  Defines the sandbox-clone (Path A′) topology, the execution-context boundary
  (sandbox S vs host H) it shares with SPEC_hierarchical_testing, the four-hook
  self-coordination surface and base+extension seam, the supervisor lifecycle
  obligations, the iteration-hang watchdog contract, the completion-drain
  protocol, the host-side finalizer / extraction seam into
  SPEC_development_workflow, the concurrency & multi-loop isolation patterns,
  the portable-vs-project security-layer split, and the copy-not-symlink
  distribution + dependency-direction contract. The OPERATIONAL "how" lives in
  ralph-toolkit-reference.md (toolkit build/distribution) and the per-project
  specs/ralph_wiggum/ bundle; this document owns the "what MUST be true".
status: normative
authority: >
  Canonical for the autonomous-loop ARCHITECTURE shared across ~/PycharmProjects.
  Per-project bundles (e.g. analytic_signal_sst/specs/ralph_wiggum/*) instantiate
  this contract and add only project-specific content (paths, conda env, markers,
  domain gates, upgrade/divergence plans); they MUST NOT redefine the topology,
  the execution-context boundary, the watchdog requirement, the drain quorum, the
  finalize/extraction seam, or the dependency direction.
last_reviewed: 2026-06-07
applies_to:
  - "~/PycharmProjects/**/supervisor.sh"
  - "~/PycharmProjects/**/supervisor-finalize.sh"
  - "~/PycharmProjects/**/sync-sandbox.sh"
  - "~/PycharmProjects/**/hooks/{post-commit,post-checkout,ralph_extras.sh}"
  - "~/PycharmProjects/**/.devcontainer/{devcontainer.json,Dockerfile,init-firewall.sh,postCreate.sh}"
  - "~/PycharmProjects/**/specs/ralph_wiggum/**"
  - "~/.claude/ralph-toolkit/**"
related:
  - "~/.claude/docs/SPEC_hierarchical_testing.md"   # context S⊑H (§1.2), Ralph merge gate (§6.2), auto-mode (§9.3)
  - "~/.claude/docs/SPEC_development_workflow.md"   # extraction (§8), fan-out (§9), reserved ralph/<slug> namespace
  - "~/.claude/docs/PLAYBOOK_hierarchical_testing.md"  # testing under a loop (§9)
  - "~/.claude/docs/ralph-toolkit-reference.md"     # the toolkit as built (operational companion; the "how")
  - "~/.claude/docs/ralph-toolkit-migration-plan.md"  # phased rollout R1–R6
  - "~/.claude/docs/hpc-toolkit-reference.md"       # base hooks + push.sh (B4 lives here)
  - "~/PycharmProjects/analytic_signal_sst/specs/ralph_wiggum/README.md"  # reference bundle (the source of extraction)
---

# Ralph Autonomous-Coding Loop — Cross-Project Normative Contract

## §0 Conformance notation

The key words **MUST**, **MUST NOT**, **REQUIRED**, **SHALL**, **SHALL NOT**,
**SHOULD**, **SHOULD NOT**, **RECOMMENDED**, **MAY**, and **OPTIONAL** are to be
interpreted as in RFC 2119 / RFC 8174 when, and only when, capitalized.

This document is the **architecture** authority for the autonomous loop. The
operational "how" (toolkit layout, install/sync mechanics, render-once vs
verbatim partition, per-project profiles) is owned by
`ralph-toolkit-reference.md` and the per-project `specs/ralph_wiggum/` bundle
(peers; the bundle is the reference *instantiation* and the source of the
extraction). The loop touches two neighbouring contracts at fixed seams and
MUST NOT duplicate them: the **execution-context boundary** and per-iteration
test tiers are owned by `SPEC_hierarchical_testing.md` (§1.2, §6.2, §9.3); the
**branch taxonomy, PR/extraction mechanics, squash-merge, and fan-out** are
owned by `SPEC_development_workflow.md` (§3, §8, §9). Where this spec and a
per-project bundle conflict, the bundle wins **for that project only** and MUST
record the deviation in a `deviations:` block.

## §1 Scope and motivation

A Ralph loop runs Claude Code autonomously inside a firewalled devcontainer,
iterating a single project spec (`IMPLEMENTATION_PLAN_*` / `specs/*.md`) red→green
under a supervisor, with the host and container coordinating **only** through a
host-local bare git repository. The design goals are: (1) an autonomous agent
can never reach the network, `origin`, or the HPC clusters from inside the loop;
(2) every iteration is auditable and any wedged or broken state is preserved as
forensic evidence rather than lost; (3) the substrate is project-agnostic, so the
same scripts drive every Ralph-enabled repo with per-project values supplied by
config, not by edited code.

### §1.1 Sandbox-clone (Path A′) topology — REQUIRED invariants

```
host primary clone ──post-commit──► <repo>-sandbox.git (bare) ◄──clone── container /workspace
        │                                    ▲                              │
   supervisor-finalize.sh                     └───────── supervisor.sh ──────┘
   (--validate/--flip-spec/--merge)                       (iterates in-sandbox)
```

- The host↔container boundary is the bare repo `<repo>-sandbox.git`. **No HEAD,
  index, or working tree crosses that boundary** — only refs, pushed/fetched.
- The container holds its **own** `/workspace` clone of the bare; it MUST NOT
  bind-mount the host working tree.
- `supervisor.sh` MUST run **only** inside the devcontainer (guarded by the
  host-profile env var resolving to `devcontainer`) and MUST refuse on the host.
- `supervisor-finalize.sh` MUST run **only** on the host and MUST refuse in
  context S (§2).

### §1.2 Reserved namespace

`ralph/<spec-slug>` is the in-sandbox working branch (RESERVED per
`SPEC_development_workflow.md` §3). It is the **source** for
`feature/ralph-<spec-slug>` extraction (§7) and is itself NEVER pushed to `main`.

## §2 Execution-context boundary (seam into SPEC_hierarchical_testing)

The loop runs in context **S** (sandbox); the finalizer in context **H** (host).
The capability lattice $S \sqsubseteq H$, the per-tier capability requirement, and
the rule that the loop's per-iteration gate is **T0–T2 only** are owned by
`SPEC_hierarchical_testing.md` §1.2 and §6.2 and are not restated here. This spec
adds the loop-side obligations that enforce that boundary:

- The in-sandbox push guard (the "L5a" guard, §3) MUST block any push to a remote
  other than the sandbox bare while in context S.
- No HPC submission and no `origin` push is reachable from context S; the HPC
  gate is established only post-drain on the host (§7), exactly as
  `SPEC_hierarchical_testing.md` §6.2 requires.
- Under the loop, the suite MUST honour the auto-mode shared-state prohibition
  (`SPEC_hierarchical_testing.md` §9.3): no deletion of shared on-disk state.

## §3 Hook self-coordination surface

A conforming project MUST install four git hooks that make the topology
self-coordinating. Two are shared with the base testing hooks; two are Ralph-only.

- **`pre-commit` / `pre-push` (base + extension).** The base hooks (owned by the
  hpc-toolkit; `SPEC_hierarchical_testing.md` §4) compose with a Ralph extension
  via a **source-if-present seam**: each base hook sources
  `hooks/ralph_extras.sh` when present and is a behavioural no-op when absent.
  In `pre-push` the include MUST sit after the stdin refspec parse and before the
  test phase, so the extension can short-circuit *before* any tests run. The
  extension carries only Ralph-generic phases:
  - **Forensic-ref allowlist.** A push whose refs are ALL under
    `refs/{quarantine,supervisor-logs,sandbox-lock}/*` MUST skip the mid-tier
    gate (`exit 0`); if any branch/tag ref rides along, the push MUST fail
    closed (run the full gate).
  - **In-sandbox push guard (L5a).** In context S, block any push to a remote
    other than the sandbox bare.
- **`post-commit` (Ralph-only, standalone).** Auto-syncs `main`/`ralph/*` from
  the host primary to the sandbox bare. It MUST NOT block the commit (post-hooks
  never block; `SPEC_hierarchical_testing.md` §11) and MUST implement the
  bounded-retry + sentinel contract of §8 (P-CONC-3).
- **`post-checkout` (Ralph-only, standalone).** Audits container-side HEAD moves
  for forensic reconstruction; inert on the host.

**`--no-verify` exceptions.** Bypassing the hooks is PROHIBITED except for the
enumerated forensic/automation paths (forensic-ref pushes, the supervisor's
work-in-progress safety-net commit, and the finalizer's fixup commit). Each such
exception MUST be documented in the project bundle (`hooks.md`) and MUST NOT be
used for ordinary feature commits.

## §4 Supervisor lifecycle obligations

`supervisor.sh` MUST, at minimum:

- **Startup integrity.** Verify it is in context S, the sandbox remote resolves,
  and the working branch matches `ralph/<slug>`; refuse otherwise.
- **Per-slug run mutex.** Hold an advisory `flock` on a slug-keyed runlock so two
  supervisors on the *same* slug cannot interleave (§8 P-CONC-1).
- **Branch invariant.** Guarantee every iteration's commit lands on
  `ralph/<slug>` and never on a shared/default branch.
- **Sandbox-lock ref.** Maintain `refs/sandbox-lock/<slug>` as the multi-loop
  anchor (§8 P-CONC-1).
- **Quarantine on failure.** On a wedged or failed iteration, preserve the tip
  and logs under `refs/quarantine/<slug>/<ts>-iter<N>` and
  `refs/supervisor-logs/<slug>/<ts>` (write-only forensic refs, never merged).
- **Work-in-progress safety net.** Ensure no agent work is lost if the agent
  stalls awaiting approval — autonomous runs require the non-interactive commit
  path; the supervisor MUST capture uncommitted work before killing a hung
  iteration (§5).

## §5 Iteration-hang watchdog contract (REQUIRED, architecture-independent)

Client-side CLI / tool-call failures can wedge an iteration while the supervisor
blocks waiting for it. These failure modes are **architecture-independent**:
every Ralph supervisor — not only the reference implementation — MUST implement a
watchdog with all three layers:

1. **Log-silence watchdog** — if the iteration emits no log output for a bounded
   interval, treat it as wedged.
2. **Hard per-iteration budget** — an absolute wall-clock ceiling independent of
   log activity.
3. **Session-group kill** — terminate the whole process group (not just the
   top-level PID), because the hang is often a child (`pgrep`/poll loop, missing
   `.exitcode`, generic tool-call stall).

On a watchdog trip the supervisor MUST preserve in-progress work (§4) and
quarantine the iteration (forensic refs) before proceeding. A watchdog trip is a
recoverable event, not a loop-terminating error.

## §6 Completion-drain contract

The loop MUST stop programmatically when the spec is complete, with false-positive
protection:

- **Drain marker.** At the end of a "no remaining work" iteration the agent
  writes `.supervisor/drain-on-complete`.
- **Frontmatter backstop.** A spec whose frontmatter declares `completion:
  complete` is an independent stop signal.
- **Quorum.** A drain MUST be confirmed by a **two-iteration quorum** (two
  consecutive completion votes) before the loop self-terminates, to reject false
  positives from stale state. The operator Ctrl-C drain (`supervisor.md` §5.5) is
  an independent state machine and MAY fire concurrently.

## §7 Finalize / extraction seam (into SPEC_development_workflow)

Because context S cannot reach `origin` or HPC, loop results land on `main` only
through host-side extraction. `supervisor-finalize.sh` automates the
`--validate → --flip-spec → --merge` sequence and MUST:

- refuse to run in context S;
- be **stamp-gated** (refuse on stale drain / divergence);
- on `--merge`, fast-forward `main` from `origin/main`, merge the extracted
  branch, push `main` to `origin`, and **fan `main` out to the HPC remotes**
  (`SPEC_development_workflow.md` §9), with per-remote failure isolation;
- after a successful extraction, reset the sandbox bare and container working
  branch to the post-merge `main` tip and remove the drained `.supervisor/<slug>/`
  state, so the next loop starts clean.

The PR mechanics of extraction (rename to `feature/ralph-<slug>`, draft PR, the
four-field PR body embedding the loop's final `PROMPT.md`, conflict resolution on
the PR branch never on `main`, squash-merge) are owned by
`SPEC_development_workflow.md` §8 and MUST NOT be duplicated here. The HPC gate on
the extracted SHA is the `hpc-ci` status (`SPEC_hierarchical_testing.md` §6.2).

## §8 Concurrency & multi-loop isolation (named, project-agnostic patterns)

Running N≥2 simultaneous loops on distinct slugs is supported only if shared
mutable state is partitioned or serialized. The following patterns are the
project-agnostic generalization of the per-project blocker analysis (the
reference project's "B1–B5"); a project running concurrent loops MUST satisfy
each pattern for every shared resource it owns. The toolkit ships reference
implementations; a project SHOULD reuse them rather than reinvent.

- **P-CONC-1 — Per-slug resource partitioning (REQUIRED).** Every loop-scoped
  resource MUST be keyed by spec slug: the worktree
  (`../<repo>-worktrees/<slug>/`), the branch (`ralph/<slug>`), the forensic refs
  (`refs/{quarantine,supervisor-logs,sandbox-lock}/<slug>/…`), the run mutex
  (`.supervisor/<slug>/runlock`), and any commit-dedup stamp (keyed by branch
  slug). Two loops on two slugs then never contend on these. This is the bulk of
  the isolation surface and is the default the supervisor establishes (§4).

- **P-CONC-2 — Per-key advisory flock for non-idempotent external sync
  (REQUIRED for such operations).** Any operation that pushes/rsyncs to a shared
  external target, or mutates a shared ref like `main`, MUST hold a per-key
  advisory `fcntl.flock(LOCK_EX)` on a keyed lockfile for the operation's whole
  duration. The lock MUST be held via a file descriptor inherited by the parent
  shell so it releases automatically on parent exit by **any** cause (including
  SIGKILL) via kernel fd closure — no stale-lock recovery needed. The pattern is
  non-blocking-probe → fall-back-to-blocking-acquire-with-banner, so the operator
  sees a "waiting for …" message instead of an opaque hang. Keys MUST be chosen so
  independent targets do not serialize against each other. Reference
  implementations: the per-target push lock (`hpc-toolkit/bin/push.sh`,
  `push-<target>.lock`) and the finalize lock (`supervisor-finalize.sh`,
  `.supervisor/finalize.lock`, held by `--merge`/`--sync-sandbox`; read-only
  actions do not acquire it). `fcntl.flock` (via a one-line `python3`) is used
  rather than the BSD `flock(1)` binary because macOS does not ship `/usr/bin/flock`.

- **P-CONC-3 — Bounded retry + append-only sentinel for advisory async sync
  (REQUIRED for non-blocking post-hooks).** An advisory background sync (e.g. the
  `post-commit` push to the sandbox bare) MUST retry a bounded number of times
  with backoff (parameters env-overridable for testability), and on permanent
  failure append a one-line ISO-timestamped record to a slug-keyed sentinel
  (`.supervisor/[<slug>/]<op>-failure.txt`, append-mode so evidence accumulates).
  A consumer (a later iteration, or `supervisor-finalize.sh --status`) MUST be
  able to detect drift from the sentinel **without scraping stderr**. The hook
  still MUST NOT block. Reference implementation: `hooks/post-commit`
  (`POST_COMMIT_PUSH_ATTEMPTS` / `POST_COMMIT_PUSH_DELAYS`).

- **P-CONC-4 — Per-instance identity for runtime/container resources (REQUIRED
  where the resource has a global name).** Resources with a singleton name
  (devcontainer name, workspace volume, container env) MUST be parameterized by
  slug with a sensible default so concurrent instances do not collide. Reference
  implementation: `.devcontainer/devcontainer.json` interpolating
  `${localEnv:RALPH_SLUG:main}` on the container name, the workspaceMount volume
  source, and a propagated `RALPH_SLUG`.

- **P-CONC-5 — Shared mutable counters: derive, else flock (REQUIRED).** A counter
  or tally shared across loops (e.g. a documented test count) MUST either be
  **derived deterministically from the tree** (recomputed, not stored — the
  preferred, race-free form) or, if stored, be updated under P-CONC-2 with
  retry-on-stale-read. A naive read-modify-write counter in a hook is PROHIBITED
  under concurrent loops. Reference implementation: the flocked
  `scripts/auto_bump_security_count.py`; the derive-from-tree alternative is
  RECOMMENDED where feasible.

Each pattern a project implements SHOULD carry a concurrency test asserting the
invariant (e.g. N concurrent acquirers never overlap; SIGKILL releases the lock;
independent keys do not block; the sentinel appends rather than overwrites).

## §9 Security-layer split

The secret/data-control surface MUST be split by portability:

- **Portable → toolkit / base hooks.** gitleaks configuration, the secret-scan
  regex catalogue, `GIT_*` environment sanitization, the path-allowlist primitive
  (`SafeDataRoot`), and large-binary / DICOM / credential data-control guards.
- **Project-domain → stays in the project.** Project-specific entropy-scanner
  thresholds, domain on-disk-artifact guards, and project sensitive-path lists.

The split is about **which gates execute where**, not about deleting spec text:
the copied `git-security.md` remains the full reference in each bundle. The
portable secret scan MUST **degrade cleanly** — if a project ships no
domain scanner, the supervisor falls back to the portable gitleaks layer (a
"scanner unavailable; proceeding" result), never a hard failure.

## §10 Distribution and dependency direction

### §10.1 Copy, not symlink (REQUIRED)

Each project MUST carry **real files**, not symlinks into `~/.claude/`. The HPC
clusters receive the project tree via a bare-repo + post-receive checkout during
`git push`; `~/.claude/` does not exist there. The toolkit therefore
**copies/renders** at install and **re-copies** the verbatim subset on sync. A
runtime dependency on a `~/.claude/` path is a defect (it cannot be satisfied on
a cluster).

### §10.2 Dependency direction (the inversion that IS available)

Because of §10.1, a project's dependency on the shared abstraction is necessarily
a **build-time / install-time** dependency (copy + render + checksum-verify),
**never a runtime import or path reference**. The runtime-resolvable abstractions
a project MAY depend on are the ones it carries *in-repo*: the host-keyed `Config`
singleton / `load_shared_config()` (`SPEC_hierarchical_testing.md` §9.1), and the
`hpc/project.conf` + `hpc/ralph.conf` config seam from which the verbatim scripts
read every per-project value at runtime. The verbatim scripts stay byte-identical
across projects **because** all per-project values are inverted into that config
(decisions R1–R6 / D1–D5 in `ralph-toolkit-reference.md`); the host-profile env
var name is an ecosystem constant (hardcoded, not a knob).

Normative consequences:

- A project MUST NOT introduce a runtime code path that reads from `~/.claude/`.
- New shared behaviour MUST be inverted through the config seam (a `ralph.conf` /
  `project.conf` variable with an env-override default), not through per-repo
  edits to the verbatim scripts.
- The spec bundle is **operator-owned and copy-distributed**: it MUST NOT be
  auto-overwritten by sync (it intermixes portable contract with per-project
  prose). To keep the copies from silently diverging from the canonical toolkit
  source, the sync tool MUST provide a **drift detector**
  (`ralph-toolkit-sync.sh --check-specs`, run report-only at the end of every
  sync) that classifies each bundle doc identical / drifted / missing /
  project-local and exits non-zero on divergence of a shared doc.

## §11 Acceptance criteria (per-project, testable)

- **AC-1** `supervisor.sh` refuses on the host; `supervisor-finalize.sh` refuses
  in context S.
- **AC-2** No HEAD/index/working-tree crosses the sandbox-bare boundary; the
  container uses its own `/workspace` clone.
- **AC-3** The base hooks are a behavioural no-op when `ralph_extras.sh` is
  absent; a forensic-only push skips the mid-tier gate; a forensic+branch push
  fails closed; the L5a guard blocks a non-sandbox push in context S.
- **AC-4** The supervisor implements all three watchdog layers (§5) and preserves
  in-progress work + quarantines on a trip.
- **AC-5** A drain requires a two-iteration quorum (§6); a single stale-state vote
  does not terminate the loop.
- **AC-6** `--merge` is stamp-gated, refuses on divergence, and fans `main` out to
  every HPC remote with per-remote failure isolation (§7).
- **AC-7 (concurrency)** Every shared resource the project owns satisfies its
  §8 pattern; each implemented lock/sentinel carries a concurrency test
  (overlap-free under N acquirers; SIGKILL-released; independent keys; sentinel
  appends).
- **AC-8 (security split)** The portable secret scan runs from the base hooks and
  degrades cleanly when no domain scanner is present (§9).
- **AC-9 (dependency direction)** No runtime code path or script reads from
  `~/.claude/`; all per-project values resolve through `Config` /
  `project.conf` / `ralph.conf` (§10.2).
- **AC-10 (drift)** `ralph-toolkit-sync.sh --check-specs` reports the bundle
  against the toolkit canonical copies and exits non-zero on drift of a shared
  doc (§10.2).

## §12 Per-project conformance profile

Each Ralph-enabled project's bundle (e.g. `specs/ralph_wiggum/README.md` or
`porting.md`) SHOULD carry:

```yaml
conformance:
  spec: SPEC_ralph_loop
  topology: path-a-prime            # sandbox-clone via host-local bare
  context: S                        # the loop runs in the sandbox
  host_profile_var: <PROJECT>_HOST_PROFILE   # set to 'devcontainer' in the container
  hooks: [pre-commit, pre-push, post-commit, post-checkout]  # base+extension seam
  watchdog: [log-silence, hard-budget, session-group-kill]   # §5, all REQUIRED
  drain: quorum-2                   # §6
  multi_loop: false                 # true ⇒ §8 patterns all satisfied
  concurrency_patterns: []          # e.g. [P-CONC-1, P-CONC-2, P-CONC-3]
  distribution: copy                # §10.1; never symlink into ~/.claude
  deviations: []                    # each cites the §ref overridden
```

## §13 References

- `~/.claude/docs/SPEC_hierarchical_testing.md` — execution-context boundary
  (§1.2), Ralph per-iteration tiers + merge gate (§6.2), auto-mode shared-state
  prohibition (§9.3), the base-hook surface (§4).
- `~/.claude/docs/SPEC_development_workflow.md` — reserved `ralph/<slug>`
  namespace (§3), extraction-to-PR mechanics (§8), post-merge fan-out (§9).
- `~/.claude/docs/ralph-toolkit-reference.md` — the toolkit as built: file
  partition, extraction decisions D1–D5, security-layer split, `ralph.conf`
  schema, install/sync (the operational companion).
- `~/.claude/docs/ralph-toolkit-migration-plan.md` — phased rollout, locked
  decisions R1–R6.
- `~/.claude/docs/hpc-toolkit-reference.md` — base hooks and `push.sh` (the B4 /
  P-CONC-2 per-target push lock lives here).
- `~/PycharmProjects/analytic_signal_sst/specs/ralph_wiggum/` — the reference
  bundle and the source of the extraction (`README.md` index → `porting.md` →
  `supervisor.md` / `sandbox.md` / `hooks.md` / `iteration-hangs.md` /
  `completion-drain.md` / `git-security.md`; project-local `UPGRADE_PLAN.md`,
  `MULTI_LOOP_PLAN.md`, `PROJECT_DIVERGENCES.md`).
```
