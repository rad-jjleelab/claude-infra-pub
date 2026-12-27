---
title: "Ralph Wiggum — Sandboxed Supervisor Bundle"
description: >
  Index for the Ralph Wiggum autonomous-coding-loop specifications.
  This directory is the portable bundle: drop it into a new project,
  adjust project-specific paths and markers, and the supervisor +
  sandbox topology come along as a unit. Organized 2026-04-20 by
  pulling SPEC_supervisor, ralph_wiggum (sandbox), git, and
  SPEC_git_repo_security out of the flat specs/ directory and
  grouping them here, plus extracting the hook contracts from
  hpc_cluster.md §6 into hooks.md so the bundle is self-contained.
status: draft
completion: complete
spec_type: reference
about:
  - infrastructure
  - specification quality
  - testing
  - security
keywords:
  - Ralph Wiggum loop
  - sandboxed supervisor
  - portable spec bundle
  - project bootstrapping
  - cross-project standardization
code_keywords:
  - specs/ralph_wiggum/
  - supervisor.sh
  - sync-sandbox.sh
  - setup_sandbox_bridge.sh
related_specs:
  - depends_on: ralph_wiggum/supervisor.md
  - depends_on: ralph_wiggum/sandbox.md
  - depends_on: ralph_wiggum/hooks.md
  - depends_on: ralph_wiggum/git-conventions.md
  - depends_on: ralph_wiggum/git-security.md
  - depends_on: ralph_wiggum/iteration-hangs.md
  - depends_on: ralph_wiggum/completion-drain.md
  - depends_on: ralph_wiggum/porting.md
---

# Ralph Wiggum — Sandboxed Supervisor Bundle

> **Vendored from `idif2026` on 2026-04-29** as part of the Ralph-loop
> upgrade described in [`UPGRADE_PLAN.md`](UPGRADE_PLAN.md). Bulk
> string substitutions (project name, conda env, host-profile env var,
> SLURM account, paths) were applied during vendoring. A residual list
> of paragraphs whose meaning broke under substitution and need manual
> rewriting is tracked in [`PROJECT_DIVERGENCES.md`](PROJECT_DIVERGENCES.md).

This directory is the portable, reusable specification bundle for
running Claude Code in autonomous "Ralph Wiggum" loops inside a
sandboxed devcontainer, with supervisor-orchestrated iteration,
quarantine, and host-to-container coordination through a bare git
repository. Drop the whole directory into a new project, adjust the
four frontmatter keys called out in §3 below, and you have the
operator-layer contract and the hook surface a new project needs.

## 1. Contents

| File | What it specifies |
|---|---|
| [`supervisor.md`](supervisor.md) | The operator-layer contract for `supervisor.sh` and `supervisor-finalize.sh`: flag surface, startup integrity checks, iteration lifecycle, B1 branch invariant, flock mutex, sandbox-lock ref, L7 post-checkout audit, quarantine semantics, finalize modes, and the Path A′ sandbox-clone topology (container's own `/workspace` clone + host's primary clone + host-local bare repo). |
| [`sandbox.md`](sandbox.md) | The devcontainer environment that hosts the supervisor: firewall, SSH neutralization, mount topology, credential policy, `ASS_HOST_PROFILE=devcontainer`, `initializeCommand` → `sync-sandbox.sh` staging, and `postCreateCommand` → `.host-configs/postCreate.sh` clone-from-bare bootstrap. |
| [`hooks.md`](hooks.md) | The four git hooks that make the sandbox topology self-coordinating: `pre-commit` (secret scan + fast tests), `pre-push` (differential + mid-tier back-pressure), `post-commit` (host → sandbox bare auto-sync), `post-checkout` (container-side HEAD audit). Includes the marker-arithmetic table (`fast` / `hpc` / strict vs fallback mid-tier) and the three `--no-verify` exceptions. |
| [`git-conventions.md`](git-conventions.md) | Conventional-commits template, semver-bump rules, branch model, remote topology, and the `/commit` slash-command contract. |
| [`git-security.md`](git-security.md) | Secret-scan regex catalogue, entropy scanner, gitleaks configuration, data-control guard rules (large binaries, DICOM, credentials), GIT_\* leakage forensics from April 2026, and the `SafeDataRoot` path-allowlist primitive. |
| [`iteration-hangs.md`](iteration-hangs.md) | Client-side Claude CLI / BashTool failure modes that wedge iterations while the supervisor waits: three observed `pgrep -f` / missing-`.exitcode` polling-loop variants, the generic tool-call hang class, detection and mitigation requirements (log-silence watchdog + hard-budget + session-group kill), recovery recipes, and the orthogonality argument — these failures are architecture-independent, so every Ralph supervisor (not just the ralph_wiggum reference) MUST implement the watchdog. |
| [`completion-drain.md`](completion-drain.md) | Programmatic stop on spec completion — the complement to `iteration-hangs.md`. Defines a drain-marker protocol (Claude writes `.supervisor/drain-on-complete` at the end of a "no remaining work" iteration) + frontmatter-`completion: complete` backstop + two-iteration quorum confirmation to prevent false positives from stale state. Architecturally mirrors `supervisor.md` §5.5's operator Ctrl-C drain; the two are independent state machines and MAY both fire during the same iteration. |
| [`porting.md`](porting.md) | **Start here** for installing Ralph Wiggum infrastructure in a new project, or upgrading an existing Ralph-enabled project to the current reference. File inventory, parametrization checklist, one-time remote-URL conversion, canonical operator flow (validate → flip-spec → merge → fetch-logs), verification, and a commit-SHA reference for cherry-picking individual fixes. |
| [`UPGRADE_PLAN.md`](UPGRADE_PLAN.md) | **Project-local.** Phased plan (P0–P3) for adopting this bundle in `analytic_signal_sst`. P0 is in flight as of 2026-04-29 (vendor + security tests + gitleaks); P1–P3 add finalize tooling, worktree-per-spec topology, and operator docs. |
| [`PROJECT_DIVERGENCES.md`](PROJECT_DIVERGENCES.md) | **Project-local.** Vendored-from notes, the substitution table, and the manual-review queue for paragraphs broken by mechanical substitution. |

### Adjacent operator guide (project-side, not in this bundle)

| File | What it covers |
|---|---|
| [`../../docs/ralph_loop.md`](../../docs/ralph_loop.md) | Day-to-day operator runtime guide for this project: container vs host remote names, one-time host setup, supervisor invocation, integrity guards (including stale-branch normalization), iteration-end push to sandbox, two-stage Ctrl-C drain, the seven `supervisor-finalize.sh` actions (`--status`, `--fetch-logs`, `--validate`, `--flip-spec`, `--merge`, `--push`, `--discard`), periodic ralph←main sync, troubleshooting table, an operator-cadence playbook (when to validate+merge), and the standard merge cycle. |

`docs/ralph_loop.md` lives outside this bundle because it documents
project-host runtime behavior (filesystem paths, conda env names,
specific commit SHAs of incidents on this project), not the spec
contract. **New projects copying this bundle SHOULD create an
analogous `docs/ralph_loop.md` on their side**, parametrized to their
own paths and conventions, and link it from this README. The
section structure of this project's `ralph_loop.md` is a reasonable
template; the §"Operator playbook" section in particular is
project-agnostic and can be copied with minimal edits.

### Where the executable infrastructure lives

The hooks themselves live at the project root under `hooks/`. The
supervisor scripts live at the project root as `supervisor.sh`,
`supervisor-finalize.sh`, `scripts/setup_sandbox_bridge.sh`,
`scripts/install_hooks.sh`, and `sync-sandbox.sh`.

## 2. Dependency graph

```
supervisor.md ──────┬──► hooks.md
                    └──► sandbox.md
iteration-hangs.md ────► supervisor.md  (watchdog layers on top of §5 lifecycle)
completion-drain.md ───► supervisor.md  (programmatic drain mirrors §5.5 Ctrl-C)
completion-drain.md ───► iteration-hangs.md  (complementary stop conditions)
sandbox.md ─────────┬──► hooks.md
                    └──► git-security.md  (credential policy)
hooks.md ───────────┬──► git-conventions.md  (/commit contract)
                    └──► git-security.md  (secret scan)
git-conventions.md ────► git-security.md
(all depend on) ───────► ../hpc_cluster.md §5.2 login-node guard
```

## 3. Project-specific knobs for bootstrapping a new project

When copying this bundle into a new project, adjust the following
references. Everything else is portable as-is.

| Knob | Appears in | Change to |
|---|---|---|
| `ASS_HOST_PROFILE` | `sandbox.md`, `hooks.md`, `supervisor.md`, `.devcontainer/devcontainer.json` | `<PROJECT>_HOST_PROFILE` (e.g., `ANALYTIC_SIGNAL_SST_HOST_PROFILE`) |
| `analytic_signal_sst-sandbox.git` | `supervisor.md`, `sandbox.md`, `scripts/setup_sandbox_bridge.sh` | `<repo-basename>-sandbox.git` |
| `analytic_signal_sst-workspace` (fixed volume name) | `supervisor.md` §14.5, `.devcontainer/devcontainer.json` | `<repo-basename>-workspace` |
| `analytic_signal_sst` (conda env) | `hooks.md`, `sandbox.md`, `supervisor.md`, hook scripts | the new project's conda env name |
| `src/analytic_signal_sst/**` (differential-test glob) | `hooks.md` §2 step 4 | `src/<package>/**` |
| SPEC section numbers | `supervisor.md`, `hooks.md`, `sandbox.md` | Keep unless the new project adds/removes sections |

`supervisor.sh` reads the first knob from `${ASS_HOST_PROFILE:-}`
and the third from `${SUPERVISOR_SANDBOX_REMOTE:-/sandbox-remote}`;
the rest are textual per project.

## 4. What this bundle does NOT cover

- HPC push/fetch plumbing beyond the login-node guard — see
  [`../hpc_cluster.md`](../hpc_cluster.md) for persistent/volatile
  storage policy, host-profile dispatch (CHPC vs. RIS), the git-based
  deployment topology, and SLURM submission.
- Domain-specific test markers beyond `fast`, `slow`, `security`,
  `hpc` — each project adds its own (e.g., `gpu`, `network`, `phi`)
  and updates `hooks.md` §5 accordingly.
- The `/hpc-integration` slash command — defined per project, but
  conceptually it runs the `hpc`-marked band on the host after the
  sandbox supervisor stops.

## 5. Why this directory exists

Before 2026-04-20 the five files lived flat under `specs/` and the
hooks contract was buried inside `hpc_cluster.md` §6. Bootstrapping a
new project required grepping across the flat directory and mentally
assembling the bundle. This reorganization makes "copy this folder"
the bootstrap step, with `git mv` preserving the forensic history on
all four original files. The extracted `hooks.md` replaces what used
to be `hpc_cluster.md` §6; `hpc_cluster.md` still owns the login-node
guard (§5.2) that pre-push calls into.
