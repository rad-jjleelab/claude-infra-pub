---
title: "Porting Ralph Wiggum infrastructure to a new or existing project"
description: >
  Cookbook for installing Ralph Wiggum supervisor + sandbox infrastructure
  in a new project, and for upgrading an existing Ralph-enabled project to
  match the current analytic_signal_sst reference. Distills the files, parameters,
  order-of-operations, and verification steps so a port is a checklist
  rather than a scavenger hunt. Target audiences: a greenfield project
  adopting Ralph for the first time, and a project (e.g.,
  analytic_signal_sst) whose Ralph bundle predates the 2026-04-21 /
  2026-04-22 hardening round.
status: active
completion: complete
spec_type: reference
about:
  - infrastructure
  - deployment
  - testing
  - security
  - specification quality
keywords:
  - Ralph Wiggum loop
  - porting guide
  - installation checklist
  - upgrade checklist
  - cross-project standardization
  - devcontainer
  - sandbox-clone topology
code_keywords:
  - specs/ralph_wiggum/
  - supervisor.sh
  - supervisor-finalize.sh
  - scripts/setup_sandbox_bridge.sh
  - scripts/install_hooks.sh
  - sync-sandbox.sh
  - .devcontainer/
  - hooks/
related_specs:
  - depends_on: ralph_wiggum/README.md
  - depends_on: ralph_wiggum/supervisor.md
  - depends_on: ralph_wiggum/sandbox.md
  - depends_on: ralph_wiggum/hooks.md
---

# Porting Ralph Wiggum infrastructure

This is the action-oriented companion to [`README.md`](README.md). Use
this document when you need to **install** Ralph Wiggum in a new project
or **upgrade** an existing Ralph-enabled project to the current
reference. [`README.md`](README.md) answers "what's here"; this file
answers "how do I put it on my project."

---

## 1. The complete file inventory

Every file that together constitutes Ralph Wiggum infrastructure. Files
marked *parametrized* need project-specific edits after copying; the
rest are verbatim.

### At repo root

| Path | What it is | Parametrized? |
|---|---|---|
| `supervisor.sh` | In-container autonomous-loop driver. Performs startup integrity checks, runs Claude iterations, enforces R2/R3/R4 guards, archives logs on drain. | `CONDA_ENV_NAME`, `<PROJECT>_HOST_PROFILE` |
| `supervisor-finalize.sh` | Host-side finalizer. Actions: `--status --validate --flip-spec --merge --push --discard --fetch-logs`. | `ASS_CONDA_ENV`, `ASS_HOST_PROFILE` (env-var name) |
| `sync-sandbox.sh` | Host-side stager (devcontainer `initializeCommand`). Builds `.host-configs/` from host dotfolders + conda env export. | `<PROJECT_NAME>`, `<CONDA_ENV_NAME>`, aux-projects list |
| `PROMPT.md` | Supervisor prompt template with `{{SPEC}}` placeholder. | Project-specific body |

### In `scripts/`

| Path | Parametrized? |
|---|---|
| `scripts/setup_sandbox_bridge.sh` | Uses `$(basename $PWD)` → portable |
| `scripts/install_hooks.sh` | None — installs from `hooks/` via `core.hooksPath` |
| `scripts/bootstrap_ralph_bundle.sh` | Target project basename |

### In `hooks/`

| Path | Parametrized? |
|---|---|
| `hooks/pre-commit` | `CONDA_ENV` (currently `analytic_signal_sst`) |
| `hooks/pre-push` | `CONDA_ENV` |
| `hooks/post-commit` | `<PROJECT>_HOST_PROFILE` check |
| `hooks/post-checkout` | `<PROJECT>_HOST_PROFILE` check |

### In `.devcontainer/`

| Path | Parametrized? |
|---|---|
| `.devcontainer/devcontainer.json` | Project name (`analytic_signal_sst` → `<repo-basename>`), conda env name, `<PROJECT>_HOST_PROFILE` env var, bind-mounts, worktree sibling-dir name |
| `.devcontainer/Dockerfile` | Verbatim (do not edit without a strong reason — see [`sandbox.md`](sandbox.md) §6) |
| `.devcontainer/init-firewall.sh` | Verbatim (see [`sandbox.md`](sandbox.md) §7) |
| `.devcontainer/postCreate.sh` | `<CONDA_ENV_NAME>`, pip-install-extras, conda-env-name |

### In `specs/ralph_wiggum/`

The spec bundle itself — **copy verbatim** and then update the
project-specific knob table per [`README.md`](README.md) §3.

---

## 2. Per-project parameters (consolidated)

A single place to fill in the blanks. Copy the table, fill the column on
the right, then grep + rewrite in the parametrized files above.

| Parameter | Example (`analytic_signal_sst`) | Your value |
|---|---|---|
| `PROJECT_NAME` (display) | `analytic_signal_sst` | |
| `REPO_BASENAME` (top-level dir) | `analytic_signal_sst` | |
| `PACKAGE_NAME` (Python import path) | `analytic_signal_sst` | |
| `CONDA_ENV_NAME` | `analytic_signal_sst` | |
| `<PROJECT>_HOST_PROFILE` (env var name) | `ASS_HOST_PROFILE` | |
| `SANDBOX_BARE_DIR` (derived) | `../analytic_signal_sst-sandbox.git` | derived |
| `WORKTREE_SIBLING_DIR` (derived) | `../analytic_signal_sst-worktrees` | derived |
| `EDITABLE_INSTALL_EXTRAS` (`pip install -e ".[…]"`) | `dev` | |
| `POST_CREATE_EXTRAS` (shell snippet) | `bash scripts/install_hooks.sh` | |
| `AUX_PROJECTS` (sibling editable installs) | *(none)* | |
| `SAMPLE_DATA_PATHS` | *(none)* | |
| `DEVCONTAINER_MEM` / `DEVCONTAINER_SHM` | `16g` / `2g` | |

---

## 3. Fresh install — new project

Assumes a new project with no Ralph Wiggum infrastructure yet.

### 3.1 Copy files

```bash
# From the analytic_signal_sst reference project:
REF=~/PycharmProjects/analytic_signal_sst
NEW=~/PycharmProjects/<your-project>

cd "$NEW"
cp -a "$REF/supervisor.sh" .
cp -a "$REF/supervisor-finalize.sh" .
cp -a "$REF/sync-sandbox.sh" .
cp -a "$REF/PROMPT.md" .
cp -a "$REF/.devcontainer/" .
cp -a "$REF/hooks/" .
mkdir -p scripts specs
cp -a "$REF/scripts/setup_sandbox_bridge.sh" scripts/
cp -a "$REF/scripts/install_hooks.sh" scripts/
cp -a "$REF/specs/ralph_wiggum/" specs/
```

### 3.2 Parametrize

For each file listed as *parametrized* in §1, do a search-and-replace:

```bash
# Example for ANALYTIC_SIGNAL_SST:
for f in supervisor.sh supervisor-finalize.sh sync-sandbox.sh \
         .devcontainer/devcontainer.json .devcontainer/postCreate.sh \
         hooks/pre-commit hooks/pre-push hooks/post-commit \
         hooks/post-checkout specs/ralph_wiggum/*.md ; do
    sed -i.bak \
        -e 's/ASS_HOST_PROFILE/ANALYTIC_SIGNAL_SST_HOST_PROFILE/g' \
        -e 's/analytic_signal_sst/analytic_signal_sst/g' \
        -e 's/analytic_signal_sst/<your-conda-env>/g' \
        "$f"
    rm -f "${f}.bak"
done
```

Audit the result — a few places reference `analytic_signal_sst` semantically (e.g.,
paths like `src/analytic_signal_sst/...` in the differential-test mapping at
`hooks/pre-push` §Phase 1). Hand-edit those to match your package
layout.

### 3.3 Git bootstrap

```bash
bash scripts/install_hooks.sh                    # core.hooksPath → hooks/
bash scripts/setup_sandbox_bridge.sh             # creates ../<repo>-sandbox.git + `sandbox` remote
# Commit the Ralph bundle as a single chore commit:
git add supervisor*.sh sync-sandbox.sh PROMPT.md \
        .devcontainer/ hooks/ scripts/ specs/ralph_wiggum/
git commit -m "chore(ralph): bootstrap Ralph Wiggum infrastructure from analytic_signal_sst reference"
```

### 3.4 Devcontainer sanity check

```bash
./sync-sandbox.sh                                # populates .host-configs/ (idempotent)
# Open in VS Code:
code .
# Command Palette → "Dev Containers: Reopen in Container"
# Once built, in the container terminal:
pwd                                              # /workspace
git remote -v                                    # should show: origin → /sandbox-remote
git config --get user.email                      # 16329959+jjleewustledu@users.noreply.github.com
```

### 3.5 First supervisor run

```bash
# Inside the devcontainer:
./supervisor.sh --spec specs/<your-first-spec>.md --dangerously-skip-permissions
# Let it do a few iterations, Ctrl-C once to drain, wait for banner.

# On the host:
./supervisor-finalize.sh --spec specs/<your-first-spec>.md --status
# If happy: --validate, then --flip-spec, then --merge. See §4.3.
```

---

## 4. Upgrade — existing Ralph-enabled project

Assumes an existing Ralph bundle predating the 2026-04-21 / 2026-04-22
hardening round (L5a narrowing, PYTHONPATH auto-prepend, absolute
sandbox URL, `--validate`, `--flip-spec`, `--merge` hardening, log
archival).

### 4.1 Self-assessment

Check which of these you're missing:

```bash
# L5a narrowing (intra-sandbox pushes allowed):
grep -q 'external push blocked from devcontainer sandbox' hooks/pre-push \
    && echo "✓ L5a narrowed" || echo "✗ need L5a narrowing"

# pre-commit PYTHONPATH prepend:
grep -q 'export PYTHONPATH="\${PWD}/src' hooks/pre-commit \
    && echo "✓ pre-commit PYTHONPATH" || echo "✗ need pre-commit PYTHONPATH"

# pre-push PYTHONPATH prepend:
grep -q 'export PYTHONPATH="\${PWD}/src' hooks/pre-push \
    && echo "✓ pre-push PYTHONPATH" || echo "✗ need pre-push PYTHONPATH"

# Absolute sandbox URL (setup_sandbox_bridge.sh):
grep -q 'REMOTE_URL_ABSOLUTE' scripts/setup_sandbox_bridge.sh \
    && echo "✓ absolute sandbox URL" || echo "✗ need structural fix"

# Finalize actions:
for act in --validate --flip-spec --fetch-logs; do
    grep -q -- "$act" supervisor-finalize.sh \
        && echo "✓ $act present" || echo "✗ $act missing"
done

# --merge hardening (validate-stamp gate):
grep -q 'MERGE_SKIP_VALIDATE' supervisor-finalize.sh \
    && echo "✓ --merge stamp gate" || echo "✗ need --merge hardening"

# Log archival:
grep -q 'archive_logs_to_sandbox' supervisor.sh \
    && echo "✓ log archival" || echo "✗ need log archival"
```

### 4.2 Apply the deltas

Each bullet is the single-commit unit that introduced the fix; cherry-pick
or copy the corresponding files from the analytic_signal_sst reference, preserving
your project-specific parametrization.

| Missing | Files to copy from analytic_signal_sst reference | analytic_signal_sst commit |
|---|---|---|
| L5a narrowing | `hooks/pre-push` (L5a section); `tests/test_pre_push_sandbox_guard_l5a.py` | `0eb45a3` |
| pre-commit PYTHONPATH | `hooks/pre-commit` (top); `tests/test_pre_commit_worktree_pythonpath.py` | `05f3710` |
| Absolute sandbox URL | `scripts/setup_sandbox_bridge.sh`; `tests/test_setup_sandbox_bridge.py` | `30700fb` |
| `--validate` | `supervisor-finalize.sh` (action); `tests/test_supervisor_finalize.py::TestValidate` | `cc1155a` |
| `--flip-spec` + `--merge` hardening | `supervisor-finalize.sh` (action, stamp gate, mirror, local delete); `tests/test_supervisor_finalize.py::{TestFlipSpec,TestMergeHardening}` | `c496197` |
| pre-push PYTHONPATH + push-from-worktree | `hooks/pre-push`; `supervisor-finalize.sh` flip-spec subshell; `tests/test_pre_push_worktree_pythonpath.py` | `9e74199` |
| Container remote-topology doc | `docs/ralph_loop.md` "Container vs host" section | `1cb9007` |
| Stale-stamp warning | `supervisor-finalize.sh` (in action_merge); `tests/test_supervisor_finalize.py::TestMergeHardening::test_warns_when_stamp_is_stale` + 2 others | `9acc5d2` |
| Log archival | `supervisor.sh` (archive_logs_to_sandbox); `supervisor-finalize.sh` (action_fetch_logs); `tests/test_supervisor_archive_logs.py`; `tests/test_supervisor_finalize.py::TestFetchLogs` | `b1268f0` |

After each copy, run `conda run -n <env> pytest tests/ -m fast -q` to
confirm the new tests pass in your project.

### 4.3 One-time remote URL conversion

If your `sandbox` remote is stored as a relative path, convert it to
absolute (the structural fix in `setup_sandbox_bridge.sh` handles new
clones; existing clones need a manual rewrite):

```bash
cd ~/PycharmProjects/<your-project>
git remote get-url sandbox                       # if relative (../…), continue
git remote set-url sandbox "$(cd ../<repo>-sandbox.git && pwd -P)"
git remote get-url sandbox                       # should now be absolute
# Re-running setup_sandbox_bridge.sh also does this upgrade idempotently.
```

### 4.4 Canonical operator flow (post-upgrade)

The landing flow is now three commands on the host, gated by the
validate-stamp:

```bash
./supervisor-finalize.sh --spec specs/<slug>.md --validate     # writes stamp
./supervisor-finalize.sh --spec specs/<slug>.md --flip-spec    # atomic spec flip on ralph
./supervisor-finalize.sh --spec specs/<slug>.md --merge        # gated by stamp
```

After `--merge`, the ralph branch is gone (sandbox + local), `main` has
advanced on `origin`, `hpc`, and the sandbox bare, and
`.supervisor/<slug>/` is wiped. Optionally:

```bash
./supervisor-finalize.sh --spec specs/<slug>.md --fetch-logs   # retrieve archived container logs
```

---

## 5. Verification checklist

After install or upgrade, all of the following MUST succeed:

1. **Hook installation**
   ```bash
   git config --local core.hooksPath   # → hooks/
   ls -la hooks/{pre-commit,pre-push,post-commit,post-checkout}
   ```

2. **Sandbox bridge**
   ```bash
   bash scripts/setup_sandbox_bridge.sh        # idempotent
   git remote get-url sandbox                  # absolute /.../sandbox.git
   git ls-remote sandbox main                  # returns current main SHA
   ```

3. **Fast suite** (sets PYTHONPATH correctly, passes)
   ```bash
   conda run -n <env> pytest tests/ -m fast -q
   ```

4. **Finalize discovery**
   ```bash
   ./supervisor-finalize.sh --spec specs/<any-existing-spec>.md --status
   # Should print spec=<slug>, branch absence/presence report.
   ```

5. **Devcontainer build** (if you use it)
   - `code .` → "Reopen in Container"
   - In the container terminal:
     - `pwd` → `/workspace`
     - `git remote -v` → `origin → /sandbox-remote`
     - `conda run -n <env> python -c 'import <package>'` succeeds

6. **Worktree-push smoke test**
   ```bash
   git worktree add --detach ../<repo>-worktrees/smoke main
   (cd ../<repo>-worktrees/smoke && git push sandbox main)  # should succeed
   git worktree remove --force ../<repo>-worktrees/smoke
   ```
   If step 6 fails with "`../sandbox.git` does not appear to be a git
   repository", §4.3's URL conversion was not applied.

---

## 6. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `fatal: 'sandbox' does not appear to be a git repository` from a worktree | Relative sandbox URL | §4.3 — convert to absolute |
| `ModuleNotFoundError` during pre-commit fast-tests in a worktree | pre-commit lacks PYTHONPATH prepend | §4.2 — copy `05f3710` |
| `ModuleNotFoundError` during pre-push mid-tier tests in a worktree | pre-push lacks PYTHONPATH prepend | §4.2 — copy `9e74199` |
| Supervisor drains after exactly 3 iterations with "sandbox push failed" | Un-narrowed L5a blocking sandbox pushes | §4.2 — copy `0eb45a3` |
| `--merge` refuses with "validate-stamp missing/mismatch" | New stamp gate; stamp absent or stale | Run `--validate` first; or `MERGE_SKIP_VALIDATE=1` (audited bypass) |
| `WARNING: validate-stamp is older than 24h` | Stamp mtime exceeds `MERGE_VALIDATE_MAX_AGE_HOURS` | Re-run `--validate`; or set the env var to `0` to silence |
| `no archived logs for spec=<slug>` from `--fetch-logs` | Supervisor never drained cleanly, or drained before log archival landed (pre-`b1268f0`) | Accept the gap for this spec; upgrade the supervisor before the next run |
| Container's `/workspace` volume wiped but logs lost | "Rebuild Container Without Cache" evicts the named volume | Use `--fetch-logs` BEFORE the rebuild next time |

---

## 7. What does NOT port

- **`.devcontainer/init-firewall.sh`** allowlisted domains — add
  project-specific destinations in a per-project overlay rather than
  editing the shared file (see [`sandbox.md`](sandbox.md) §7).
- **Domain-specific test markers** beyond `fast` / `slow` / `security`
  / `hpc` — each project declares its own, and updates `hooks.md` §5.
- **HPC cluster configuration** — see [`../hpc_cluster.md`](../hpc_cluster.md).
- **`~/.<project>/` dotfolders or `config.yaml`** — only projects that
  adopted the Option A host-profile pattern have one; analytic_signal_sst does not.

---

## 8. Commit-SHA reference (analytic_signal_sst, 2026-04-21 / 2026-04-22)

For cherry-picking or forensic reference:

```
9e74199 fix(hooks,finalize): pre-push prepends worktree src/ + --flip-spec pushes from worktree
c496197 feat(finalize): add --flip-spec action and harden --merge
cc1155a feat(finalize): add --validate action for read-only pre-merge gate
30700fb fix(scripts): store sandbox remote URL as absolute path
05f3710 feat(hooks): pre-commit auto-prepends worktree src/ to PYTHONPATH
0eb45a3 fix(hooks): narrow L5a to exempt /sandbox-remote pushes
1cb9007 docs(ralph): clarify container vs host remote-name topology
9acc5d2 feat(finalize): non-blocking stale-stamp warning in --merge gate
b1268f0 feat(supervisor,finalize): archive container logs to sandbox bare at drain
```

All are on `main` at `github.com/jjleewustledu/analytic_signal_sst`.
