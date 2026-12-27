#!/usr/bin/env bash
################################################################################
# ~/.claude/bin/bootstrap-scientific-project.sh
#
# Stand up the shared testing/CI + (optional) Ralph autonomous-loop substrate
# in a fresh ~/PycharmProjects project, by composing the two toolkits'
# install.sh scripts plus a minimal package skeleton and conda env.
#
# Safe to run from a Claude session sitting in the new project folder. It does
# ONLY local, offline, idempotent work and confines all writes to the project
# directory. Every outward-facing / secret / sequenced step (gh repo create,
# GitHub PAT install, HPC remote wiring, first CI run, branch protection) is
# PRINTED as a checklist — never executed — because those need credentials,
# cluster reachability, or first-green-CI sequencing a script cannot verify.
#
# Idempotent: each phase detects "already done" and skips, so re-running after a
# partial run is safe. Reversible: nothing leaves the project dir; `rm -rf` it
# to undo (plus `conda env remove -n <env>` if the env was created).
#
# Usage:
#   bootstrap-scientific-project.sh [PROJECT_PATH] --gh-repo <owner/repo> [flags]
#
# Flags:
#   --gh-repo <owner/repo>     REQUIRED (written into hpc/project.conf).
#   --conda-env <name>         Default: basename(PROJECT_PATH).
#   --python-pkg <name>        Default: basename with hyphens → underscores.
#   --clone-env <src-env>      Create the conda env by cloning <src-env>.
#   --python <X.Y>             Create a FRESH conda env at python X.Y (default 3.13,
#                              the ecosystem standard; override only with reason).
#                              (--clone-env and --python are mutually exclusive.)
#   --no-conda                 Skip conda env + editable installs entirely.
#   --aux-install "<p1 p2>"    Sibling project paths to `pip install -e` (e.g. a
#                              private dependency not on PyPI).
#   --aux-projects "<a b>"     Sibling basenames bind-mounted into the Ralph
#                              devcontainer as editable installs (Ralph only).
#   --single-cluster chpc|ris  Restrict hpc-ci to one cluster. Default: both.
#   --no-ralph                 Install only the hpc-toolkit (no autonomous loop).
#   --dry-run                  Print intended actions; mutate nothing.
#   -h, --help                 Show this header.
#
# Build-time dependency on ~/.claude is intentional and allowed: this runs on the
# host where ~/.claude exists. The artifacts it installs are real copies (the
# clusters never see ~/.claude). See ~/.claude/docs/SPEC_ralph_loop.md §10.
################################################################################

set -euo pipefail

HPC_TOOLKIT="${HOME}/.claude/hpc-toolkit"
RALPH_TOOLKIT="${HOME}/.claude/ralph-toolkit"

# ── args ──────────────────────────────────────────────────────────────────────
PROJECT_PATH=""
GH_REPO="" CONDA_ENV="" PYTHON_PKG="" CLONE_ENV="" PY_VER="" AUX_INSTALL="" AUX_PROJECTS=""
SINGLE_CLUSTER="" WANT_RALPH=true WANT_CONDA=true DRY_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --gh-repo)        shift; GH_REPO="${1:?--gh-repo requires owner/repo}" ;;
    --gh-repo=*)      GH_REPO="${1#*=}" ;;
    --conda-env)      shift; CONDA_ENV="${1:?}" ;;
    --conda-env=*)    CONDA_ENV="${1#*=}" ;;
    --python-pkg)     shift; PYTHON_PKG="${1:?}" ;;
    --python-pkg=*)   PYTHON_PKG="${1#*=}" ;;
    --clone-env)      shift; CLONE_ENV="${1:?}" ;;
    --clone-env=*)    CLONE_ENV="${1#*=}" ;;
    --python)         shift; PY_VER="${1:?}" ;;
    --python=*)       PY_VER="${1#*=}" ;;
    --no-conda)       WANT_CONDA=false ;;
    --aux-install)    shift; AUX_INSTALL="${1:?}" ;;
    --aux-install=*)  AUX_INSTALL="${1#*=}" ;;
    --aux-projects)   shift; AUX_PROJECTS="${1:?}" ;;
    --aux-projects=*) AUX_PROJECTS="${1#*=}" ;;
    --single-cluster) shift; SINGLE_CLUSTER="${1:?}" ;;
    --single-cluster=*) SINGLE_CLUSTER="${1#*=}" ;;
    --no-ralph)       WANT_RALPH=false ;;
    --dry-run)        DRY_RUN=true ;;
    -h|--help)        sed -n '3,52p' "${BASH_SOURCE[0]}"; exit 0 ;;
    -*)               echo "ERROR: unknown flag '$1'" >&2; exit 1 ;;
    *) [[ -z "$PROJECT_PATH" ]] && PROJECT_PATH="$1" || { echo "ERROR: extra arg '$1'" >&2; exit 1; } ;;
  esac
  shift
done

PROJECT_PATH="${PROJECT_PATH:-$PWD}"
mkdir -p "$PROJECT_PATH"
PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd)"
PROJECT_NAME="$(basename "$PROJECT_PATH")"
CONDA_ENV="${CONDA_ENV:-$PROJECT_NAME}"
PYTHON_PKG="${PYTHON_PKG:-${PROJECT_NAME//-/_}}"
[[ -n "$CLONE_ENV" && -n "$PY_VER" ]] && { echo "ERROR: --clone-env and --python are mutually exclusive" >&2; exit 1; }
PY_VER="${PY_VER:-3.13}"   # ecosystem standard (analytic_signal_sst etc. run 3.13)

[[ -z "$GH_REPO" ]] && { echo "ERROR: --gh-repo <owner/repo> is required" >&2; exit 1; }
[[ -x "${HPC_TOOLKIT}/install.sh" ]] || { echo "ERROR: ${HPC_TOOLKIT}/install.sh not found" >&2; exit 1; }
$WANT_RALPH && [[ -x "${RALPH_TOOLKIT}/install.sh" ]] || $WANT_RALPH || true

say()  { if $DRY_RUN; then echo "WOULD: $*"; else echo "==> $*"; fi; }
run()  { if $DRY_RUN; then echo "WOULD: $*"; else eval "$*"; fi; }

echo "==> bootstrap plan"
echo "    project:   ${PROJECT_PATH}"
echo "    gh-repo:    ${GH_REPO}"
echo "    conda-env:  ${CONDA_ENV}   pkg: ${PYTHON_PKG}"
echo "    ralph:      ${WANT_RALPH}   clusters: ${SINGLE_CLUSTER:-both}"
if $WANT_CONDA; then
  echo "    conda:      $([[ -n "$CLONE_ENV" ]] && echo "clone ${CLONE_ENV}" || echo "fresh python ${PY_VER}")"
else echo "    conda:      skipped (--no-conda)"; fi
echo

# ── Phase B: package skeleton (only if pyproject absent) ──────────────────────
if [[ ! -f "${PROJECT_PATH}/pyproject.toml" ]]; then
  say "skeleton: pyproject.toml + src/${PYTHON_PKG} + tests"
  if ! $DRY_RUN; then
    mkdir -p "${PROJECT_PATH}/src/${PYTHON_PKG}" "${PROJECT_PATH}/tests" "${PROJECT_PATH}/specs/infrastructure"
    cat > "${PROJECT_PATH}/pyproject.toml" <<EOF
[build-system]
requires = ["setuptools>=68", "wheel"]
build-backend = "setuptools.build_meta"

[project]
name = "${PROJECT_NAME}"
version = "0.0.1"
requires-python = ">=${PY_VER}"
dependencies = ["numpy>=1.20"]

[project.optional-dependencies]
dev = ["pytest>=7", "pytest-timeout", "hypothesis>=6", "ruff", "black"]

[tool.setuptools.packages.find]
where = ["src"]

[tool.black]
line-length = 99
target-version = ["py${PY_VER//./}"]

[tool.pytest.ini_options]
addopts = "-ra --tb=short --strict-markers"
testpaths = ["tests"]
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
]
EOF
    printf '"""%s — foundation package."""\n\n__version__ = "0.0.1"\n' "$PROJECT_NAME" \
      > "${PROJECT_PATH}/src/${PYTHON_PKG}/__init__.py"
    cat > "${PROJECT_PATH}/tests/test_smoke.py" <<EOF
import pytest


@pytest.mark.unit
def test_package_imports():
    import ${PYTHON_PKG} as pkg

    assert pkg.__version__ == "0.0.1"
EOF
    printf '__pycache__/\n*.py[cod]\n*.egg-info/\nbuild/\ndist/\n.pytest_cache/\n.hypothesis/\n.ruff_cache/\n.coverage\n.supervisor/\nlogs/\n.DS_Store\n/.%s/\n' \
      "$PROJECT_NAME" > "${PROJECT_PATH}/.gitignore"
  fi
else
  say "skeleton: pyproject.toml present — skip"
fi

# ── Phase C: git init + initial commit ────────────────────────────────────────
if [[ ! -e "${PROJECT_PATH}/.git" ]]; then
  say "git init + initial commit"
  run "git -C '${PROJECT_PATH}' init -b main -q"
  run "git -C '${PROJECT_PATH}' add -A"
  run "git -C '${PROJECT_PATH}' commit -q -m 'chore: package skeleton + marker scheme'"
else
  say "git repo present — skip init"
fi

# ── Phase D: hpc-toolkit (refuses if hpc/ exists → idempotent) ────────────────
if [[ ! -d "${PROJECT_PATH}/hpc" ]]; then
  say "hpc-toolkit install"
  _sc=(); [[ -n "$SINGLE_CLUSTER" ]] && _sc=(--single-cluster "$SINGLE_CLUSTER")
  run "bash '${HPC_TOOLKIT}/install.sh' '${PROJECT_PATH}' --gh-repo '${GH_REPO}' --conda-env '${CONDA_ENV}' --python-pkg '${PYTHON_PKG}' ${_sc[*]:-}"
else
  say "hpc/ present — skip hpc-toolkit install"
fi

# ── Phase E: ralph-toolkit (refuses if supervisor.sh exists → idempotent) ─────
if $WANT_RALPH; then
  if [[ ! -f "${PROJECT_PATH}/supervisor.sh" ]]; then
    say "ralph-toolkit install"
    _ap=(); [[ -n "$AUX_PROJECTS" ]] && _ap=(--aux-projects "$AUX_PROJECTS")
    run "bash '${RALPH_TOOLKIT}/install.sh' '${PROJECT_PATH}' --conda-env '${CONDA_ENV}' ${_ap[*]:-}"
  else
    say "supervisor.sh present — skip ralph-toolkit install"
  fi
fi

# ── Phase F: hooks (core.hooksPath → hooks/) ──────────────────────────────────
if [[ -x "${PROJECT_PATH}/scripts/install_hooks.sh" ]]; then
  say "install hooks"
  run "bash -c 'cd \"${PROJECT_PATH}\" && bash scripts/install_hooks.sh'"
elif [[ -d "${PROJECT_PATH}/hooks" ]]; then
  say "install hooks (core.hooksPath)"
  run "git -C '${PROJECT_PATH}' config core.hooksPath hooks"
fi

# ── Phase G: sandbox bridge (Ralph; host-local bare) ──────────────────────────
if $WANT_RALPH && [[ -x "${PROJECT_PATH}/scripts/setup_sandbox_bridge.sh" ]]; then
  if [[ ! -d "${PROJECT_PATH}/../${PROJECT_NAME}-sandbox.git" ]]; then
    say "sandbox bridge"
    run "bash -c 'cd \"${PROJECT_PATH}\" && bash scripts/setup_sandbox_bridge.sh'"
  else
    say "sandbox bare present — skip bridge"
  fi
fi

# ── Phase H: conda env + editable installs ────────────────────────────────────
if $WANT_CONDA; then
  # shellcheck disable=SC1091
  source "${HOME}/miniforge3/etc/profile.d/conda.sh" 2>/dev/null \
    || source "${HOME}/miniconda3/etc/profile.d/conda.sh" 2>/dev/null || true
  if conda env list 2>/dev/null | awk '{print $1}' | grep -qx "$CONDA_ENV"; then
    say "conda env ${CONDA_ENV} exists — skip create"
  elif [[ -n "$CLONE_ENV" ]]; then
    say "conda create --clone ${CLONE_ENV} (slow)"
    run "conda create -n '${CONDA_ENV}' --clone '${CLONE_ENV}' -y"
  else
    say "conda create fresh (python ${PY_VER})"
    run "conda create -n '${CONDA_ENV}' python='${PY_VER}' -y"
  fi
  for p in $AUX_INSTALL; do
    say "pip install -e ${p}"
    run "conda run -n '${CONDA_ENV}' pip install -e '${p}'"
  done
  say "pip install -e .[dev]"
  run "bash -c 'cd \"${PROJECT_PATH}\" && conda run -n \"${CONDA_ENV}\" pip install -e \".[dev]\"'"
fi

# ── Phase I: sync_manifest scaffold (toolkit ships none) ──────────────────────
if [[ ! -f "${PROJECT_PATH}/hpc/sync_manifest.conf" && -d "${PROJECT_PATH}/hpc" ]]; then
  say "scaffold hpc/sync_manifest.conf"
  if ! $DRY_RUN; then
    cat > "${PROJECT_PATH}/hpc/sync_manifest.conf" <<'EOF'
# hpc/sync_manifest.conf — what this project syncs to HPC.
# Format: TYPE|LOCAL_PATH|REMOTE_PATH|BRANCH
# TYPE ∈ {git, rsync}. See analytic_signal_sst/hpc/sync_manifest.conf for the
# canonical reference. Edit before first `bash hpc/push.sh`.
# git|.|<remote-bare-path>|main
EOF
  fi
fi

# ── Outward-facing checklist (PRINTED, never executed) ────────────────────────
cat <<EOF

==> Local bootstrap complete for ${PROJECT_PATH}

Remaining OUTWARD-FACING steps — run these yourself (credentials / cluster /
sequencing a script must not assume):

  0. Create the GitHub repo (if not done):
       gh repo create ${GH_REPO} --private
  1. Edit hpc/sync_manifest.conf (scaffolded above) for this project.
  2. Wire HPC remotes (needs the cluster bare repos + SSH):
       (cd ${PROJECT_PATH} && bash hpc/setup_remotes.sh)
  3. Install the GitHub PAT on each cluster (CLIPBOARD SECRET — never scripted):
       (cd ${PROJECT_PATH} && pbpaste | bash hpc/install_gh_pat.sh)
EOF
$WANT_RALPH && echo "  4. Build the devcontainer (VS Code → Reopen in Container) for the loop."
cat <<EOF
  5. First gate run, then lock the branch AFTER it goes green:
       (cd ${PROJECT_PATH} && bash hpc/ci_pr.sh main)
       gh api -X PUT repos/${GH_REPO}/branches/main/protection \\
         --input <(jq -n '{required_status_checks:{strict:true,contexts:["hpc-ci"]},
                           required_linear_history:true, enforce_admins:false,
                           required_pull_request_reviews:null, restrictions:null,
                           allow_force_pushes:false, allow_deletions:false}')
  6. Add the conformance YAML profiles (SPEC_hierarchical_testing §14,
     SPEC_development_workflow §13, SPEC_ralph_loop §12) to specs/.

Toolkit lineage stamped: hpc/.hpc_toolkit_version $($WANT_RALPH && echo "+ hpc/.ralph_toolkit_version")
Re-run this script anytime — every phase is idempotent.
EOF
