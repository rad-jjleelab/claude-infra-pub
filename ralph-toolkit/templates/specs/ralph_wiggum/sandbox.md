---
title: Ralph Wiggum Devcontainer Spec
description: Reusable specification for a security-hardened VS Code devcontainer that runs Claude Code in autonomous "Ralph Wiggum loop" mode, with a concrete instantiation checklist for analytic_signal_sst.
status: active
completion: complete
spec_type: reference
about:
  - infrastructure
  - security
  - configuration
  - deployment
  - testing
keywords:
  - Ralph Wiggum loop
  - devcontainer
  - sandbox
  - autonomous agent
  - network allowlist
  - iptables DROP policy
  - ipset
  - firewall
  - SSH neutralization
  - host-profile detection
  - staging area
  - conda env export
  - Miniforge3
  - gitleaks
  - threat model
  - git worktree
  - supervisor
code_keywords:
  - .devcontainer/devcontainer.json
  - .devcontainer/Dockerfile
  - .devcontainer/init-firewall.sh
  - sync-sandbox.sh
  - .host-configs/
  - ASS_HOST_PROFILE
  - SSH_AUTH_SOCK
  - GIT_SSH_COMMAND
  - postCreateCommand
  - postStartCommand
  - initializeCommand
  - supervisor.sh
  - supervisor-finalize.sh
  - PROMPT.md
  - "{{SPEC}}"
  - SUPERVISOR_WORKTREE_ROOT
  - "ralph/<slug>"
related_specs:
  - depends_on: hpc_specs/hpc_cluster_agnostic.md
---

# Ralph Wiggum Devcontainer Spec

A reusable specification for standing up a security-hardened VS Code devcontainer
suitable for running Claude Code in autonomous "Ralph Wiggum loop" mode — a tight
self-prompted loop in which the agent drives itself without a human in the seat.

The canonical reference implementation lives in
`~/PycharmProjects/analytic_signal_sst/` (`.devcontainer/`,
`.host-configs/`, `sync-sandbox.sh`). This spec distills the reusable pattern,
identifies the project-specific parameters, and provides a concrete instantiation
checklist for **analytic_signal_sst**.

---

## 1. Purpose & Ralph Wiggum Usage Context

A **Ralph Wiggum loop** is a usage pattern in which Claude Code runs autonomously
against a prompt (or a cron/loop trigger), iterating on a task without human
review between turns. Because the agent can call tools freely and at length,
the environment must be:

- **Sandboxed**: compromised/misguided turns cannot exfiltrate host credentials,
  SSH keys, or data outside the project.
- **Network-restricted**: only known-good destinations (GitHub, Anthropic,
  package registries) are reachable; everything else is dropped at the firewall.
- **Reproducible**: the env is cheap to rebuild from scratch so a broken
  sandbox state is never load-bearing.
- **Consistent across projects**: common infra skeleton, minimal per-project
  surface, so provisioning a new project is a parameter swap, not a rewrite.

The threat model assumes the agent itself is untrusted. The container is the
trust boundary.

## 2. Architecture Overview

Five phases from host checkout to a running agent:

```
┌──────────────────────────────────────────────────────────────────────┐
│ (1) Host sync     sync-sandbox.sh (initializeCommand)                │
│     ~/.claude/,   ~/<dotfolder>/,  aux projects,  sample data        │
│     conda env export → .host-configs/environment.yml                 │
│     .host-configs/ is gitignored                                     │
└──────────────────────────────────────────────────────────────────────┘
                                   ↓
┌──────────────────────────────────────────────────────────────────────┐
│ (2) Image build   Dockerfile                                         │
│     node:20 base, apt (git/zsh/iptables/...), Miniforge3, git-delta, │
│     zsh-in-docker, Claude Code native install, gitleaks,             │
│     init-firewall.sh + sudoers, SSH kill-switch rc snippets          │
└──────────────────────────────────────────────────────────────────────┘
                                   ↓
┌──────────────────────────────────────────────────────────────────────┐
│ (3) Post-create   conda env create, pip install -e, git hooks        │
│     Copy .host-configs/.claude into container $HOME                  │
│     Symlink .host-configs/<dotfolder> into container $HOME           │
└──────────────────────────────────────────────────────────────────────┘
                                   ↓
┌──────────────────────────────────────────────────────────────────────┐
│ (4) Post-start    sudo init-firewall.sh                              │
│     iptables DROP policy + ipset allowlist; kill ssh-agent           │
│     waitFor: postStartCommand (Claude blocks until firewall is up)   │
└──────────────────────────────────────────────────────────────────────┘
                                   ↓
┌──────────────────────────────────────────────────────────────────────┐
│ (5) Runtime       Claude Code in VS Code under user `node`           │
│     <PROJECT>_HOST_PROFILE=devcontainer routes config.yaml paths     │
│     /workspace is bind-mounted from the host project checkout        │
└──────────────────────────────────────────────────────────────────────┘
```

**Staging-area pattern.** `.host-configs/` is a per-project, gitignored bridge
between the host and the container. It holds sanitized copies of host dotfolders,
exported conda env, and optional sample data. The container mounts or copies from
it at post-create time. Keeping this bridge explicit and scripted is what makes
the sandbox reproducible and auditable.

## 3. Required Files

| Path | Purpose | Copy verbatim? |
|---|---|---|
| `.devcontainer/devcontainer.json` | Lifecycle + runtime config | Parametrized |
| `.devcontainer/Dockerfile` | Image build | **Verbatim** |
| `.devcontainer/init-firewall.sh` | Network lockdown | **Verbatim** |
| `sync-sandbox.sh` (repo root) | Host→staging sync | Parametrized |
| `.host-configs/` | Gitignored staging area | Generated |

## 4. Per-Project Parameters

| Parameter | Meaning | analytic_signal_sst value |
|---|---|---|
| `PROJECT_NAME` | Human/display name | `analytic_signal_sst` |
| `CONDA_ENV_NAME` | Env created post-create | `analytic_signal_sst` |
| `HOST_PROFILE_ENV_VAR` | Name of the host-profile selector | `ASS_HOST_PROFILE` |
| `CONFIG_DOTFOLDER` | `~/.<name>/` if project has one | *none* |
| `AUX_PROJECTS` | Sibling repos to pip install -e | *none* |
| `SAMPLE_DATA_PATHS` | Small exemplar data to sync | *none* |
| `HOST_PROFILES` | Profiles in config.yaml | `macbook`, `devcontainer` |
| `EXTRA_SYSTEM_PACKAGES` | Beyond base apt list | *none* |
| `POST_CREATE_EXTRAS` | Extra commands after env create | `bash scripts/install_hooks.sh` |
| `EDITABLE_INSTALL_EXTRAS` | Extras in `pip install -e .` | `[dev]` |

## 5. `devcontainer.json` Spec

Required keys (derived from the reference at
`~/PycharmProjects/analytic_signal_sst/.devcontainer/devcontainer.json`):

```jsonc
{
  "name": "<PROJECT_NAME> Claude Code Sandbox",
  "build": {
    "dockerfile": "Dockerfile",
    "args": {
      "TZ": "${localEnv:TZ:America/Chicago}",
      "GIT_DELTA_VERSION": "0.18.2",
      "ZSH_IN_DOCKER_VERSION": "1.2.0"
    }
  },
  "runArgs": [
    "--cap-add=NET_ADMIN",    // required by init-firewall.sh
    "--cap-add=NET_RAW",
    "--shm-size=8g",           // multiprocessing-friendly
    "--memory=64g",
    "--memory-swap=64g"
  ],
  "initializeCommand": "./sync-sandbox.sh",
  "postCreateCommand": "<see §5.1>",
  "postStartCommand": "sudo /usr/local/bin/init-firewall.sh",
  "waitFor": "postStartCommand",

  "remoteUser": "node",
  "workspaceMount": "source=${localWorkspaceFolder},target=/workspace,type=bind,consistency=delegated",
  "workspaceFolder": "/workspace",

  "mounts": [
    "source=claude-code-bashhistory-${devcontainerId},target=/commandhistory,type=volume",
    "source=claude-code-config-${devcontainerId},target=/home/node/.claude,type=volume",
    // Sibling worktree root for supervisor.sh (SPEC-SUP §4.1 / §7).
    // Keeps ../<repo>-worktrees/ host-persistent and identical across macOS
    // and the container, so tools rooted at /workspace never recurse into
    // Ralph worktrees.
    "source=${localWorkspaceFolder}/../analytic_signal_sst-worktrees,target=/analytic_signal_sst-worktrees,type=bind,consistency=delegated"
  ],
  "containerEnv": {
    "TZ": "${localEnv:TZ:America/Chicago}",
    "SSH_AUTH_SOCK": "",                    // neutralize host SSH forwarding
    "GIT_SSH_COMMAND": "/bin/false",        // hard kill switch
    "NODE_OPTIONS": "--max-old-space-size=4096",
    "CLAUDE_CONFIG_DIR": "/home/node/.claude",
    "POWERLEVEL9K_DISABLE_GITSTATUS": "true",
    "<HOST_PROFILE_ENV_VAR>": "devcontainer",
    "SUPERVISOR_WORKTREE_ROOT": "/<PROJECT_NAME>-worktrees"
  },

  "customizations": {
    "vscode": {
      "extensions": ["anthropic.claude-code", "ms-python.python", "eamodio.gitlens"],
      "settings": {
        "terminal.integrated.defaultProfile.linux": "zsh"
      }
    }
  }
}
```

### 5.1 `postCreateCommand` shape

```bash
cp -a .host-configs/.claude/. /home/node/.claude/ 2>/dev/null || true \
  && <optional: symlink ~/.<dotfolder> into /home/node> \
  && conda env create -f .host-configs/environment.yml \
  && <optional: for d in .host-configs/auxiliary-projects/*; do conda run -n <ENV> pip install -e "$d"; done> \
  && conda run -n <CONDA_ENV_NAME> pip install -e ".[<EDITABLE_INSTALL_EXTRAS>]" \
  && <POST_CREATE_EXTRAS>
```

## 6. `Dockerfile` Spec (verbatim base)

Copy from `~/PycharmProjects/analytic_signal_sst/.devcontainer/Dockerfile`
without modification. Key properties — do not alter without reason:

- Base `node:20` (Debian, apt available, Node available for MCP servers).
- apt packages: `tzdata less git procps sudo fzf zsh man-db unzip gnupg2 gh
  iptables ipset iproute2 dnsutils aggregate jq emacs-nox curl locales`.
  Append `EXTRA_SYSTEM_PACKAGES` only if a project genuinely needs them.
- Miniforge3 at `/opt/miniforge3`, on `PATH`. **Do not** bake the conda env
  itself into the image — create it in post-create so rebuilds are cheap.
- `git-delta` (pinned via ARG), `zsh-in-docker` with fzf keybindings, `gitleaks`
  (pinned), Claude Code installed via the native installer at `~/.local/bin/claude`.
- User `node` (non-root). `/workspace`, `/home/node/.claude`, `/home/node/.local`
  all owned by `node`.
- Shell rc snippets unset `SSH_AUTH_SOCK` and set `GIT_SSH_COMMAND=/bin/false`
  in both `.bashrc` and `.zshrc` (belt and suspenders — VS Code re-injects
  `SSH_AUTH_SOCK` after `containerEnv` is applied).
- `init-firewall.sh` copied to `/usr/local/bin/` with a sudoers entry allowing
  `node` to run it passwordless.

## 7. `init-firewall.sh` Spec (verbatim)

Copy from `~/PycharmProjects/analytic_signal_sst/.devcontainer/init-firewall.sh`
without modification. Invariants:

- Flush all existing iptables rules and ipsets; preserve Docker DNS at
  `127.0.0.11`.
- Build an `allowed-domains` ipset (CIDR-capable) populated by resolving:
  GitHub meta API (aggregated), `api.anthropic.com`, `claude.ai` +
  `*.claude.ai` leaves used by Claude Code, `registry.npmjs.org`, `pypi.org`,
  `files.pythonhosted.org`, `conda.anaconda.org`, `repo.anaconda.com`,
  `conda-forge.org`, `marketplace.visualstudio.com`,
  `update.code.visualstudio.com`.
- Allow host subnet (auto-detected via `ip route`), localhost, DNS (UDP/53).
- Default policy: DROP.
- Neutralize SSH: remove forwarded sockets, kill `ssh-agent`, write
  `/etc/profile.d/no-ssh-agent.sh` and append to `/etc/zsh/zshenv`.
- Self-test at the end: assert GitHub reachable, `example.com` blocked,
  SSH to a non-GitHub host fails. Exit non-zero on failure so `waitFor:
  postStartCommand` propagates the error.

**Do not add destinations casually.** Every added domain is a permanent hole
in the sandbox. Add per-project destinations via a project-local overlay
script rather than editing the shared firewall.

## 8. `sync-sandbox.sh` Spec

Runs on the **host**, not in the container (it is `initializeCommand`).
Idempotent; safe to re-run. Structure — each section is conditional on source
existence, so empty-parameter projects simply skip steps:

1. **Self-ignore.** Ensure `.host-configs/` is in `.gitignore`; create
   `.gitignore` if absent. The staging area holds copies of host dotfolders
   and must never be committed.
1b. **Pre-create the sibling worktree root** — `mkdir -p ../analytic_signal_sst-worktrees`
   so the §5 bind-mount source exists on the host before the container
   starts. Idempotent. Required because Docker auto-creates missing
   bind-mount sources as root-owned, which the non-root `node` user inside
   the container cannot write into.
2. **Stage an allowlist of `~/.claude/`** → `.host-configs/.claude/`
   (2026-11-03; the earlier whole-directory `rsync -a --delete` copied
   prompt history, transcripts, settings and telemetry, and is withdrawn —
   see `git-security.md` §6.15). Only `CLAUDE_STAGE_ITEMS` are copied,
   symlinks dereferenced; `settings.json` is reduced to model/theme/permissions;
   `.host-configs/` is mode 700. Do **not** also sync `$HOME/.claude.json` — on macOS it references
   Keychain-stored OAuth tokens that the Linux container cannot resolve,
   and Claude Code handles its absence gracefully by creating a fresh
   config on first run. (Reverted 2026-04-14 after staging the macOS host's
   copy coincided with a "Login interrupted" regression.)
2c. **`.credentials.json` is NOT staged** (matches `analytic_signal_sst`
   reference). On macOS the OAuth access/refresh tokens live in the
   Keychain, which the Linux container cannot reach — so there is no
   authentic host-side source to stage. Each container rebuild requires
   a fresh login inside the container; Claude Code creates
   `/home/node/.claude/.credentials.json` itself on successful login
   and it lives in the named volume until `Rebuild Container Without
   Cache` evicts that volume.

   **Rejected designs (2026-04-14).**

   - **Staging an empty placeholder + `postCreateCommand cp -a` (option
     B).** The `cp -a` copied the empty file into the volume; Claude
     Code's login flow coincided with a Cmd+V paste / typing regression
     in the OAuth TUI, and the symptom persisted after every other diff
     from the reference setup was eliminated. Removed.
   - **File-level bind mount `.host-configs/.claude/.credentials.json` →
     `/home/node/.claude/.credentials.json`.** Docker Desktop's VirtioFS
     cannot atomically replace a file-level bind inside a named-volume
     parent directory: `docker cp` fails with `device or resource busy`;
     the container's inode pins to whatever existed at startup so even
     `cat > target` writes do not propagate; teardown leaves root-owned
     0-byte ghost files in the volume that survive `Rebuild Container`
     (which preserves named volumes by default — use **Rebuild Container
     Without Cache** to clear them). Directory-level binds work;
     single-file binds into a volume do not.
3. **Sync `~/<CONFIG_DOTFOLDER>/`** → `.host-configs/<CONFIG_DOTFOLDER>/`
   with `rsync -aL --delete` (dereference symlinks so the container sees
   plain files). Skip if the project has no dotfolder.
4. **Sync `SAMPLE_DATA_PATHS`** → matching subdirs under `.host-configs/`.
   Skip if empty. Keep samples minimal — staging is shipped into every
   rebuild.
5. **Sync `AUX_PROJECTS`** → `.host-configs/auxiliary-projects/<name>/`
   (exclude `__pycache__/`, `*.egg-info/`, `build/`, `dist/`,
   `.pytest_cache/`, `test_output/`). Skip if empty.
6. **Export conda env.**
   `conda env export -n <CONDA_ENV_NAME> --no-builds > .host-configs/environment.yml`
7. **Sanitize environment.yml** (cross-platform safety):
   - Drop the `prefix:` line (machine-local path).
   - Drop macOS-only packages: `appnope`, `libcxx`, `python_abi`.
   - Drop in-repo editable packages (the main project and every
     `AUX_PROJECTS` name, both `_` and `-` variants) — they are
     re-installed as `-e` in post-create.
8. *(Optional)* Update `.vscode/settings.json` with
   `python.analysis.extraPaths` for each aux project so Pylance resolves
   editable installs. Skip if no aux projects.

Reference implementation:
`~/PycharmProjects/analytic_signal_sst/sync-sandbox.sh`.

## 9. Host-Profile Config (`config.yaml`)

Applies **only to projects that already use the Option A host-keyed config
pattern** described in `~/.claude/CLAUDE.md` and `~/.claude/docs/hpc-sync-reference.md`.

For such projects, add a `devcontainer:` entry under `hosts:` that resolves
all runtime paths to `/home/node/<dotfolder>/...`. Detection order inside the
config loader: env var → filesystem probe → hostname → fallback. The
devcontainer sets `<HOST_PROFILE_ENV_VAR>=devcontainer` to force the env-var
branch.

analytic_signal_sst uses `ASS_HOST_PROFILE` for host-profile detection.  The
devcontainer sets `ASS_HOST_PROFILE=devcontainer`, which causes the `Config`
singleton to select the `devcontainer:` profile in `config.yaml`, resolving all
runtime paths to `/home/node/...`.  Only one reference subject is available in the
devcontainer context.

## 10. Security Model

| Threat | Control |
|---|---|
| Host SSH key access | `SSH_AUTH_SOCK=""`, `GIT_SSH_COMMAND=/bin/false` in `containerEnv`, `.bashrc`, `.zshrc`, and `/etc/profile.d/`. Firewall kills `ssh-agent`. |
| Arbitrary network egress | Default-DROP iptables + ipset allowlist (GitHub, Anthropic, registries, VS Code). Added domains are permanent — audit every addition. |
| Host credentials / secrets in staging | `.host-configs/` is gitignored and never committed. `gitleaks` is installed for pre-commit scanning. |
| Privileged container ops | `remoteUser: node` (non-root); only `init-firewall.sh` is sudo-allowed, and only passwordless for that single path. |
| Cross-project state bleed | Named volumes are keyed on `${devcontainerId}` so each project gets its own `/commandhistory` and `/home/node/.claude`. |
| Runaway resource use | `--memory=64g`, `--memory-swap=64g`, `--shm-size=8g`. Adjust per host capacity. |
| Host filesystem escape | Only `${localWorkspaceFolder}` and `${localWorkspaceFolder}/../analytic_signal_sst-worktrees` are bind-mounted; `.host-configs/` lives inside the former. No mounts of `$HOME` or `/`. |
| Sibling worktree dir writable | `${localWorkspaceFolder}/../analytic_signal_sst-worktrees` is bind-mounted read-write (SPEC-SUP §4.1). Content originates from Ralph iterations inside the sandbox, never from pre-existing host content; the operator creates the dir via `sync-sandbox.sh` §1b. Narrow widening, not a trust-boundary expansion. |

## 11. Instantiation Checklist — analytic_signal_sst

> **See also:** [`specs/ralph_wiggum/supervisor.md`](supervisor.md) for the
> operator-layer contract (supervisor.sh, supervisor-finalize.sh, PROMPT.md
> template, worktrees, lockfile, Ctrl-C). This file specifies the sandbox
> environment; SPEC-SUP specifies what runs inside it.

> ✅ **Implemented** (2026-04-13): `.devcontainer/devcontainer.json`,
> `.devcontainer/Dockerfile` (verbatim), `.devcontainer/init-firewall.sh`
> (verbatim), and `.gitignore` entry for `.host-configs/` are in place.
> Structural assertions in `tests/test_devcontainer.py` pin the parametrization.
> ✅ **sync-sandbox.sh behavior pinned** (2026-04-13): hermetic subprocess
> integration tests in `tests/test_sync_sandbox.py` cover §8 invariants
> (self-ignore idempotency, staging dir creation, `~/.claude/` rsync,
> conda env export + sanitize, second-run idempotence).
> ✅ **`~/.claude.json` NOT staged** (2026-04-14 — reverts the short-lived
> 2026-04-13 fix): staging the macOS host copy of `$HOME/.claude.json`
> into the container's `CLAUDE_CONFIG_DIR` embedded Keychain-referenced
> identity that the Linux container cannot resolve, and coincided with
> a "Login interrupted" regression. Reference project `analytic_signal_sst`
> never staged this file. Claude Code handles absence by creating a
> fresh config on first run. Pinned by a negative test in
> `tests/test_sync_sandbox.py::test_home_claude_json_is_not_synced`.
> ✅ **Dockerfile §6 + init-firewall.sh §7 invariants pinned** (2026-04-13):
> 52 parametrized checks in `tests/test_devcontainer_invariants.py` enforce
> the reference-independent structural properties (apt packages, non-root
> `node` user, Miniforge3 location, SSH kill-switch rc snippets, sudoers
> entry, default-DROP iptables policy, allowed-domains ipset membership,
> ssh-agent neutralization, self-tests). These run inside the devcontainer
> itself, where the verbatim byte-equality tests skip for lack of the
> reference project.
> ✅ **Infrastructure file security scan** (2026-04-14): 8 tests in
> `tests/test_infrastructure_file_security.py` scan all devcontainer
> files (Dockerfile, devcontainer.json, init-firewall.sh) and CI
> workflows for Severity 1 credentials (8 regex patterns), Severity 2
> internal hostnames and SLURM accounts, and Severity 3 user paths.
> `init-firewall.sh` exempted from Sev 2/3 per SPEC-SEC §6.4 (SSH-block
> self-test). Closes SPEC-SEC §9.3 #15.
> ✅ **Supervisor layer unified** (2026-04-14): `supervisor.sh` rewritten to
> accept `--spec <path>`, render `PROMPT.md` from a `{{SPEC}}` template, and
> isolate each spec in its own git worktree (`../analytic_signal_sst-worktrees/<slug>/`
> on branch `ralph/<slug>`). New companion `supervisor-finalize.sh` handles
> `--status` / `--merge` (`--no-ff`) / `--push` / `--discard` with `--force`
> autostash. Two-stage `SIGINT` (drain → hard-abort); PID-based lockfile
> at `.supervisor/<slug>/lock` refuses concurrent supervisors on the same
> spec and auto-cleans stale locks. Operator-layer contract: see
> [`specs/ralph_wiggum/supervisor.md`](supervisor.md); operator quick-start:
> [`docs/ralph_loop.md`](../docs/ralph_loop.md). Ancillary `*_macos*.sh` /
> `*_macos*.md` fan-out files retired.
> ✅ **Supervisor test coverage** (2026-04-14): 21 tests split across
> `tests/test_supervisor_cli.py` (14: flag parsing, slug derivation, prompt
> rendering, worktree creation/resume, lockfile collision, stale-lock
> auto-clean, devcontainer guard) and `tests/test_supervisor_finalize.py`
> (7: status, merge with `--no-ff`, discard, safety refusals for
> live-supervisor and dirty-tree). All marked `@pytest.mark.fast`;
> `DRY_RUN=1` short-circuits the `claude` invocation so tests are
> hermetic. Tests strip `GIT_DIR`/`GIT_INDEX_FILE`/`GIT_WORK_TREE`/`GIT_PREFIX`
> from the subprocess env so pre-commit hook invocation does not poison
> `tmp_path` sandboxes. Replaces the earlier `tests/test_supervisor.py`
> (deleted) whose 13 tests pinned the previous `PROMPT_FILE`/`cleanup()`
> contract.
> ✅ **`emit_json()` JSON-escaping fix** (2026-04-15):
> `hpc/verify_code_version.sh` `emit_json()` now JSON-escapes backslashes
> and double quotes in user-controlled fields (`local_head`, `remote_head`,
> `remote_install`) before embedding them in the output string. Previously,
> commit messages containing literal backslashes (e.g. `\$(cmd)`) produced
> invalid JSON escape sequences. Two failing fast tests
> (`test_local_only_mode`, `test_json_output_structure`) now pass; 952
> passed, 0 failed, 4 skipped across the full fast suite.
> ✅ **§12 verification items 2–4 pinned** (2026-04-15):
> `tests/test_editable_install_spec_rw_12.py` adds two fast tests that pin
> §12.2 (import analytic_signal_sst succeeds) and §12.4 (editable install resolves to
> `src/analytic_signal_sst/`, not site-packages). §12.3 (fast tests green) confirmed
> at 954 passed, 4 skipped. Spec completion updated from `spec-only` to
> `complete`.

Parameter values (from §4):

- `PROJECT_NAME` = `analytic_signal_sst`
- `CONDA_ENV_NAME` = `analytic_signal_sst`
- `HOST_PROFILE_ENV_VAR` = `ASS_HOST_PROFILE`
- `CONFIG_DOTFOLDER` = *(none — no `~/.analytic_signal_sst/` dotfolder)*
- `AUX_PROJECTS` = *(none)*
- `SAMPLE_DATA_PATHS` = *(none — tests marked `fast` are mock-only; `slow`
  tests requiring production data will skip in-container by design)*
- `HOST_PROFILES` = `macbook`, `devcontainer` (no `chpc`/`ris` — analytic_signal_sst
  reaches HPC via `git push hpc`, not from the devcontainer)
- `EXTRA_SYSTEM_PACKAGES` = *(none)*
- `EDITABLE_INSTALL_EXTRAS` = `dev`
- `POST_CREATE_EXTRAS` = `bash scripts/install_hooks.sh`
- `WORKTREE_SIBLING_DIR` = `../analytic_signal_sst-worktrees/` (host-persistent;
  pre-created by `sync-sandbox.sh` §1b; bind-mounted in §5 to
  `/analytic_signal_sst-worktrees` inside the container so `../analytic_signal_sst-worktrees/`
  resolves identically on macOS and in the container — see SPEC-SUP §4.1)

Concrete `postCreateCommand`:

```bash
cp -a .host-configs/.claude/. /home/node/.claude/ 2>/dev/null || true \
  && conda env create -f .host-configs/environment.yml \
  && conda run -n analytic_signal_sst pip install -e ".[dev]" \
  && bash scripts/install_hooks.sh
```

`sync-sandbox.sh` sections to include: self-ignore, `~/.claude/` sync,
conda export + sanitize. **Skip**: dotfolder sync, sample-data sync,
auxiliary-projects sync, Pylance extraPaths update.

Explicitly omit: GPU support, PyVista, CloudMounter, MATLAB-Drive, HCP
cache, RIS/CHPC host entries. These belong to the reference project, not
to analytic_signal_sst.

## 12. Verification

After instantiation, the following should all succeed on a clean clone:

1. **Build & open.** `devcontainer build` and `devcontainer up` (or VS Code
   "Reopen in Container") complete without error.
2. ✅ **Env.** Inside the container:
   `conda run -n analytic_signal_sst python -c "import analytic_signal_sst"` succeeds.
   *(Verified 2026-04-15: pinned by
   `tests/test_editable_install_spec_rw_12.py::test_import_analytic_signal_sst`.)*
3. ✅ **Fast tests.** `conda run -n analytic_signal_sst pytest -m fast` is green.
   *(Verified 2026-04-15: 954 passed, 4 skipped, 36 subtests passed.)*
4. ✅ **Editable install.** `pip show analytic_signal_sst` reports an editable install
   pointing at `/workspace`.
   *(Verified 2026-04-15: pinned by
   `tests/test_editable_install_spec_rw_12.py::test_editable_install_points_to_workspace`.)*
5. ✅ **Git hooks.** `git config core.hooksPath` returns `hooks/`.
   *(Implemented 2026-04-14: `scripts/install_hooks.sh` rewritten to use
   `core.hooksPath` instead of symlinking. Legacy symlinks cleaned up.
   Test in `tests/test_filename_conventions.py::test_install_hooks_sets_core_hookspath`.)*
6. **Network allowlist.**
   - `curl -sI https://api.github.com` → `200`.
   - `curl --max-time 5 https://example.com` → times out or connection
     refused.
7. **SSH neutralized.**
   - `echo $SSH_AUTH_SOCK` is empty.
   - `echo $GIT_SSH_COMMAND` is `/bin/false`.
   - `ssh -o BatchMode=yes -o ConnectTimeout=3 git@github.com` may succeed
     via HTTPS-bypassed paths only; direct SSH to an arbitrary host fails.
8. **Claude Code.** `claude --version` runs and prints a version.
9. **Supervisor worktree bind-mount (SPEC-SUP §4.1, §4.4).** Inside the
   container, run a short loop with a mock claude command so an iteration
   actually executes and tears down:
   `SUPERVISOR_MAX_ITERATIONS=1 MOCK_CLAUDE_CMD=':' ./supervisor.sh --spec
   specs/ralph_wiggum/sandbox.md`. Expect: `ralph/ralph_wiggum` branch present
   (`git branch --list 'ralph/*'`), and `/analytic_signal_sst-worktrees/ralph_wiggum/`
   *absent* on disk — the per-iteration ephemeral worktree was torn down
   by `iteration_end`. The bind-mount root at
   `../analytic_signal_sst-worktrees/ralph_wiggum/` on the macOS host is likewise
   empty, confirming the host ↔ container view converges on the same
   (absent) state. Finally `./supervisor-finalize.sh --spec
   specs/ralph_wiggum/sandbox.md --discard` removes the branch and
   `.supervisor/<slug>/`.

## 13. Future Work / Open Questions

- Adopt a `~/.analytic_signal_sst/` config dotfolder + `config.yaml` only if and when
  analytic_signal_sst grows runtime path configuration. Until then `ASS_HOST_PROFILE`
  is reserved but unused.
- Add a `chpc` or `ris` host profile only if the devcontainer ever needs to
  bridge directly into HPC (currently unnecessary — HPC flow is `git push
  hpc` from the host).
- Consider a shared upstream for this spec (e.g., a cookiecutter template)
  once a second project beyond analytic_signal_sst adopts it, so the `Dockerfile` and
  `init-firewall.sh` can be versioned in one place.
- ✅ **Cmd+V / paste failure in Claude Code's OAuth TUI inside the
  analytic_signal_sst devcontainer** — **resolved upstream as of Claude Code
  v2.1.108** (fixed by Anthropic within ~24 h of the 2026-04-14 report).
  Confirmed an upstream TUI paste-handler regression, not a devcontainer
  configuration fault. No local changes needed; upgrading to v2.1.108 or
  newer restores Cmd+V / right-click Paste / Terminal → Paste in the
  OAuth login flow. The observation log below is retained as an archival
  record; its investigative detail (eliminated causes, workarounds) is
  no longer load-bearing for new operators.

  *Original report (2026-04-14, resolved):*
  - **Confirmed working:** manual typing of the OAuth code into the
    `claude` login prompt successfully authenticates. This is the
    only reliable path currently known inside the devcontainer.
    macOS host `/login` also works without issues.
  - **Confirmed failing:** Cmd+V, right-click → Paste, and VS Code's
    Terminal → Paste menu all silently fail to land the pasted
    string into the OAuth prompt. Observed on Claude Code 2.1.105
    and 2.1.107.
  - **Eliminated as causes:** firewall (`api.anthropic.com` reachable,
    HTTP 404; `console.anthropic.com` HTTP 302); bare-TTY paste works
    (`cat > /tmp/x` receives pasted content); `~/.claude.json`
    staging (reverted); `.credentials.json` bind mount (reverted);
    `.credentials.json` placeholder staging (reverted); stale
    `.vscode/settings.json` Python interpreter path (fixed);
    extension/setting divergence (converged).
  - **Hypothesis still open:** Claude Code's Ink TUI paste handler on
    Linux behaves differently from the macOS host's Claude Code,
    possibly a regression or a terminal-feature detection miss in
    VS Code's integrated terminal under Dev Containers.
  - **Why a fresh login isn't tested here:** doing so requires
    logging out of the working session, which would risk blocking
    both devcontainers at once. Deferred indefinitely.
  - **What we will NOT do (security posture):** copy OAuth
    credentials, `.claude.json`, `.credentials.json`, or any other
    token-bearing file between the macOS host and the container, or
    between containers, in either direction. Rationale: (a) moving
    OAuth tokens across machines/processes is a signature of
    credential theft that Anthropic may flag; (b) Claude Code itself
    has been observed suggesting such copies on error, which makes it
    likely that the pattern is under active probing by hostile
    actors. Participating in the pattern is a worse outcome than a
    one-minute manual-type login on rebuild.
  - **Workaround:** accept manual typing on every first login after
    `Rebuild Container Without Cache`. After that, the
    volume-persisted `.credentials.json` (written by Claude Code
    itself inside the container on successful login) keeps the
    session alive across non-evicting rebuilds.
  - **Observation log:** `docs/devcontainer_login_log.md` is the
    running journal of attempts, failures, and cross-platform
    behavior differences. Any future upstream report should be
    assembled from that log, not reconstructed from memory.
- **Claude Code version drift.** The installer in `Dockerfile` fetches
  latest at image build time, so two rebuilds a month apart can end up on
  different versions (observed 2.1.105 → 2.1.107 during a single
  2026-04-14 debugging session). Consider pinning once Claude Code's
  release cadence and API stability are understood; until then, expect
  version drift on any `Rebuild Container Without Cache`.
- **Rebuild Container vs Rebuild Container Without Cache.** VS Code's
  "Rebuild Container" preserves the named volumes
  (`claude-code-config-${devcontainerId}`), which means any stale files
  in `/home/node/.claude/` (e.g., root-owned 0-byte ghosts from failed
  experiments) survive. **Use "Rebuild Container Without Cache" as the
  default rebuild command** to guarantee a clean volume state. Consider
  documenting this in §12 Verification once validated.

---

**Reference implementation:** `~/PycharmProjects/analytic_signal_sst/`
(`.devcontainer/devcontainer.json`, `.devcontainer/Dockerfile`,
`.devcontainer/init-firewall.sh`, `sync-sandbox.sh`, `.host-configs/`).
