#!/usr/bin/env bash
################################################################################
# ~/.claude/hpc-toolkit/install.sh — Initialize the hpc-toolkit in a project.
#
# Usage:
#   ~/.claude/hpc-toolkit/install.sh <project-path> --gh-repo <owner/repo> [...]
#
# Flags:
#   --gh-repo <owner/repo>          REQUIRED. GitHub repo backing `origin`.
#   --conda-env <name>              Conda env name. Default: basename(project).
#   --single-cluster chpc|ris       Restrict CI to one cluster. Default: both.
#   --default-branch <name>         Default branch. Default: main.
#   --python-pkg <name>             Importable Python package name.
#                                   Default: basename with hyphens → underscores.
#   --dotfolder <path>              Per-project state dir.
#                                   Default: $HOME/.<PROJECT_NAME>
#   --test-cmd <cmd>                pytest invocation for CPU shard.
#                                   Default: pytest -q --timeout=300
#   --allow-primary-off-default     Install even though the clone is not on the
#                                   default branch (Pattern A′ expects it to be).
#   --dry-run                       Print intended actions; mutate nothing.
#   -h, --help                      Show this header.
#
# What it does:
#   1. Validates <project-path> is a git repo and hpc/ does NOT already exist
#      (refuses to overwrite analytic_signal_sst's canonical tree).
#   2. mkdir -p hpc/ hooks/ .github/
#   3. Copies bin/* → hpc/, hooks/* → hooks/, PR template → .github/
#   4. Renders templates/project.conf.template → hpc/project.conf with the
#      flag values substituted in.
#   5. Prints next-step instructions for setup_remotes.sh, install_hooks,
#      and the manual gh-api branch-protection command.
#
# Distribution model: COPY, not symlink. Each project carries real files at
# <project>/hpc/. Reason: CHPC's bare-repo + post-receive checkout puts
# hpc/ onto CHPC during git push; ~/.claude/ doesn't exist on CHPC.
################################################################################

set -euo pipefail

TOOLKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Argument parsing ──────────────────────────────────────────────────────────

PROJECT_PATH=""
GH_REPO=""
CONDA_ENV_FLAG=""
SINGLE_CLUSTER_FLAG=""
DEFAULT_BRANCH_FLAG=""
ALLOW_OFF_DEFAULT=0
PYTHON_PKG_FLAG=""
DOTFOLDER_FLAG=""
TEST_CMD_FLAG=""
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --gh-repo)         shift; GH_REPO="${1:?--gh-repo requires owner/repo}" ;;
    --gh-repo=*)       GH_REPO="${1#*=}" ;;
    --conda-env)       shift; CONDA_ENV_FLAG="${1:?--conda-env requires a value}" ;;
    --conda-env=*)     CONDA_ENV_FLAG="${1#*=}" ;;
    --single-cluster)  shift; SINGLE_CLUSTER_FLAG="${1:?--single-cluster requires chpc|ris}" ;;
    --single-cluster=*) SINGLE_CLUSTER_FLAG="${1#*=}" ;;
    --allow-primary-off-default) ALLOW_OFF_DEFAULT=1 ;;
    --default-branch)  shift; DEFAULT_BRANCH_FLAG="${1:?--default-branch requires a value}" ;;
    --default-branch=*) DEFAULT_BRANCH_FLAG="${1#*=}" ;;
    --python-pkg)      shift; PYTHON_PKG_FLAG="${1:?--python-pkg requires a value}" ;;
    --python-pkg=*)    PYTHON_PKG_FLAG="${1#*=}" ;;
    --dotfolder)       shift; DOTFOLDER_FLAG="${1:?--dotfolder requires a path}" ;;
    --dotfolder=*)     DOTFOLDER_FLAG="${1#*=}" ;;
    --test-cmd)        shift; TEST_CMD_FLAG="${1:?--test-cmd requires a value}" ;;
    --test-cmd=*)      TEST_CMD_FLAG="${1#*=}" ;;
    --dry-run)         DRY_RUN=true ;;
    -h|--help)
      sed -n '3,38p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    -*)
      echo "ERROR: unknown flag '$1'" >&2
      exit 1
      ;;
    *)
      if [[ -z "$PROJECT_PATH" ]]; then
        PROJECT_PATH="$1"
      else
        echo "ERROR: unexpected positional arg '$1'" >&2
        exit 1
      fi
      ;;
  esac
  shift
done

if [[ -z "$PROJECT_PATH" ]]; then
  echo "ERROR: <project-path> is required" >&2
  echo "Usage: $0 <project-path> --gh-repo <owner/repo> [...]" >&2
  exit 1
fi
if [[ -z "$GH_REPO" ]]; then
  echo "ERROR: --gh-repo is required (no sensible default)" >&2
  exit 1
fi

# Resolve to an absolute path early.
if [[ -d "$PROJECT_PATH" ]]; then
  PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd)"
else
  echo "ERROR: <project-path> '$PROJECT_PATH' does not exist or is not a directory" >&2
  exit 1
fi

# ── Validation ────────────────────────────────────────────────────────────────

if [[ ! -d "${PROJECT_PATH}/.git" ]]; then
  echo "ERROR: ${PROJECT_PATH} is not a git repository (no .git/)" >&2
  exit 1
fi
if [[ -d "${PROJECT_PATH}/hpc" ]]; then
  echo "ERROR: ${PROJECT_PATH}/hpc already exists. Refusing to overwrite." >&2
  echo "  To refresh an existing install: ~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <path> --dry-run" >&2
  echo "  (it refuses hand-ported trees; see hpc/.hpc_toolkit_version and the reference § Provenance marker)." >&2
  exit 1
fi

# ── Derive defaults ───────────────────────────────────────────────────────────

PROJECT_NAME="$(basename "$PROJECT_PATH")"
CONDA_ENV_VAL="${CONDA_ENV_FLAG:-$PROJECT_NAME}"
DEFAULT_BRANCH_VAL="${DEFAULT_BRANCH_FLAG:-main}"
PYTHON_PKG_VAL="${PYTHON_PKG_FLAG:-${PROJECT_NAME//-/_}}"
# DOTFOLDER preserves the literal `${HOME}/...` form when the default is
# used, so the rendered project.conf stays portable across hosts (a Mac's
# `/Users/<user>` vs a cluster's `/home/<user>`). Explicit `--dotfolder` always wins
# verbatim — a passed absolute path is treated as the operator's choice.
if [[ -n "$DOTFOLDER_FLAG" ]]; then
  DOTFOLDER_VAL="$DOTFOLDER_FLAG"
else
  DOTFOLDER_VAL='${HOME}/.'"${PROJECT_NAME}"
fi
TEST_CMD_VAL="${TEST_CMD_FLAG:-pytest -q --timeout=300}"
SINGLE_CLUSTER_VAL="${SINGLE_CLUSTER_FLAG:-}"

# FANOUT_REMOTES default: "chpc" if --single-cluster=chpc; else "chpc ris sandbox".
case "$SINGLE_CLUSTER_VAL" in
  chpc) FANOUT_REMOTES_VAL="chpc" ;;
  ris)  FANOUT_REMOTES_VAL="ris" ;;
  "")   FANOUT_REMOTES_VAL="chpc ris sandbox" ;;
  *)
    echo "ERROR: --single-cluster must be chpc or ris (got '${SINGLE_CLUSTER_VAL}')" >&2
    exit 1
    ;;
esac

# ── Pattern A′: the primary clone must be on the default branch ──────────────
# Seats run hooks and hpc/ helpers from the primary's tree; a primary adopted on a
# feature branch stays there and pulls seats into committing into it (vat2026,
# 2026-10-26: adopted on feature/ptac-rederivation; three cross-seat cherry-picks).
CUR_BRANCH="$(git -C "$PROJECT_PATH" branch --show-current 2>/dev/null || true)"
if [[ "$CUR_BRANCH" != "$DEFAULT_BRANCH_VAL" ]]; then
  echo "ERROR: ${PROJECT_PATH} is on '${CUR_BRANCH:-(detached)}', not '${DEFAULT_BRANCH_VAL}'." >&2
  echo "  Pattern A′ keeps the primary clone on the default branch; work happens in worktrees." >&2
  echo "  Move it first:  git -C ${PROJECT_PATH} switch ${DEFAULT_BRANCH_VAL}" >&2
  echo "  then give '${CUR_BRANCH:-<branch>}' a worktree:  git -C ${PROJECT_PATH} worktree add ../$(basename "$PROJECT_PATH")-${CUR_BRANCH//\//-} ${CUR_BRANCH:-<branch>}" >&2
  if [[ "$ALLOW_OFF_DEFAULT" != 1 ]]; then
    echo "  Or install anyway (operator decision): --allow-primary-off-default" >&2
    exit 1
  fi
  echo "  (--allow-primary-off-default given: continuing)" >&2
fi

# ── Plan ──────────────────────────────────────────────────────────────────────

echo "==> hpc-toolkit install plan"
echo "    target:         ${PROJECT_PATH}"
echo "    PROJECT_NAME:   ${PROJECT_NAME}"
echo "    CONDA_ENV:      ${CONDA_ENV_VAL}"
echo "    DEFAULT_BRANCH: ${DEFAULT_BRANCH_VAL}"
echo "    PYTHON_PKG:     ${PYTHON_PKG_VAL}"
echo "    DOTFOLDER:      ${DOTFOLDER_VAL}"
echo "    GH_REPO:        ${GH_REPO}"
echo "    SINGLE_CLUSTER: ${SINGLE_CLUSTER_VAL:-(both)}"
echo "    TEST_CMD:       ${TEST_CMD_VAL}"
echo "    FANOUT_REMOTES: ${FANOUT_REMOTES_VAL}"
echo

# ── Render project.conf ───────────────────────────────────────────────────────

render_project_conf() {
  local src="${TOOLKIT_DIR}/templates/project.conf.template"
  python3 - "$src" <<PY
import sys
src = open(sys.argv[1]).read()
out = (src
    .replace("__PROJECT_NAME__",  "${PROJECT_NAME}")
    .replace("__CONDA_ENV__",     "${CONDA_ENV_VAL}")
    .replace("__DEFAULT_BRANCH__","${DEFAULT_BRANCH_VAL}")
    .replace("__DOTFOLDER__",     "${DOTFOLDER_VAL}")
    .replace("__PYTHON_PKG__",    "${PYTHON_PKG_VAL}")
    .replace("__GH_REPO__",       "${GH_REPO}")
    .replace("__SINGLE_CLUSTER__","${SINGLE_CLUSTER_VAL}")
    .replace("__TEST_CMD__",      r'''${TEST_CMD_VAL}''')
    .replace("__FANOUT_REMOTES__","${FANOUT_REMOTES_VAL}")
)
print(out, end="")
PY
}

# ── Action / dry-run helpers ──────────────────────────────────────────────────

_say() {
  if $DRY_RUN; then
    echo "WOULD: $*"
  else
    echo "  $*"
  fi
}

_do_mkdir() {
  _say "mkdir -p $1"
  $DRY_RUN || mkdir -p "$1"
}

_do_cp() {
  _say "cp $1 → $2"
  $DRY_RUN || cp "$1" "$2"
}

_do_write_conf() {
  local dst="$1"
  _say "render project.conf → $dst"
  if ! $DRY_RUN; then
    render_project_conf > "$dst"
  fi
}

# ── Execute ───────────────────────────────────────────────────────────────────

_do_mkdir "${PROJECT_PATH}/hpc"
_do_mkdir "${PROJECT_PATH}/hooks"
_do_mkdir "${PROJECT_PATH}/.github"

# Mac-to-cluster code-push deprecation (operator ruling 2026-12-18): warn when installing a
# deprecated script, and stop installing it from the removal date (2027-01-08).
if [ -f "${TOOLKIT_DIR}/bin/lib_deprecation.sh" ]; then
  # shellcheck source=bin/lib_deprecation.sh
  source "${TOOLKIT_DIR}/bin/lib_deprecation.sh"
else  # a toolkit tree without the helper (e.g. a test's fake toolkit): no gate to apply
  echo "  WARNING: ${TOOLKIT_DIR}/bin/lib_deprecation.sh missing; code-push deprecation gate not applied" >&2
  hpc_code_push_is_deprecated() { return 1; }
  hpc_code_push_removed() { return 1; }
  hpc_code_push_install_gate() { return 0; }
fi

# bin/ → hpc/. Strip the ".template" suffix from sbatch templates so they
# land as ci_pr.sbatch / ci_pr_gpu.sbatch in the project.
for src in "${TOOLKIT_DIR}/bin/"*; do
  # Skip directories — notably a stray __pycache__ left by running the bundled
  # *.py gates locally. bin/ ships only files; a dir here is always cruft, and
  # cp would abort the whole install on it.
  [ -d "$src" ] && continue
  base="$(basename "$src")"
  case "$base" in
    *.template) dst="${PROJECT_PATH}/hpc/${base%.template}" ;;
    *)          dst="${PROJECT_PATH}/hpc/${base}" ;;
  esac
  hpc_code_push_install_gate "$base" "install.sh" "$dst" || continue
  _do_cp "$src" "$dst"
done

# hooks/ → hooks/
for src in "${TOOLKIT_DIR}/hooks/"*; do
  base="$(basename "$src")"
  _do_cp "$src" "${PROJECT_PATH}/hooks/${base}"
done

# PR template → .github/
_do_cp "${TOOLKIT_DIR}/templates/PULL_REQUEST_TEMPLATE.md" \
       "${PROJECT_PATH}/.github/PULL_REQUEST_TEMPLATE.md"

# Canonical ruff.toml → project root, but only if the project does not already
# configure ruff (a [tool.ruff] in pyproject.toml or an existing ruff.toml take
# precedence — never clobber). Single source: ~/.claude/docs/coding-standards.md.
if [ -f "${PROJECT_PATH}/ruff.toml" ] || [ -f "${PROJECT_PATH}/.ruff.toml" ] \
   || grep -q '^\[tool\.ruff\]' "${PROJECT_PATH}/pyproject.toml" 2>/dev/null; then
  _say "skip ruff.toml — project already configures ruff"
else
  _do_cp "${TOOLKIT_DIR}/templates/ruff.toml" "${PROJECT_PATH}/ruff.toml"
fi

# project.conf
_do_write_conf "${PROJECT_PATH}/hpc/project.conf"

# Make the .sh and .sbatch files executable (cp preserves mode but defensive).
if ! $DRY_RUN; then
  chmod +x "${PROJECT_PATH}"/hpc/*.sh "${PROJECT_PATH}"/hpc/*.sbatch \
           "${PROJECT_PATH}/hpc/post_pr_status.py" 2>/dev/null || true
  chmod +x "${PROJECT_PATH}/hooks/pre-commit" "${PROJECT_PATH}/hooks/pre-push"
fi

echo
if $DRY_RUN; then
  echo "==> dry-run complete (no files written)"
  exit 0
fi

# Stamp the installed toolkit version (lineage for sync / drift checks).
if [ -f "${TOOLKIT_DIR}/VERSION" ]; then
  cp "${TOOLKIT_DIR}/VERSION" "${PROJECT_PATH}/hpc/.hpc_toolkit_version"
  echo "  stamped hpc/.hpc_toolkit_version = $(cat "${TOOLKIT_DIR}/VERSION")"
fi

# ── Next steps ────────────────────────────────────────────────────────────────

cat <<EOF
==> hpc-toolkit installed in ${PROJECT_PATH}

Next steps:

 1. Edit hpc/sync_manifest.conf — define what this project syncs to HPC.
    The toolkit does NOT ship a manifest; an existing project's
    hpc/sync_manifest.conf is the reference. Format: TYPE|LOCAL_PATH|REMOTE_PATH|BRANCH.

 1b. Create the site file on this machine AND on each cluster (sbatch jobs source
    hpc/config.sh too): copy ${TOOLKIT_DIR}/templates/site.conf.example to
    ~/.config/claude-infra/site.conf and fill in your account, hosts and paths.
    Keep it private: it is never committed to a project.

 2. Wire up HPC remotes (one-time) — DEPRECATED Mac-to-cluster code push
    (operator ruling 2026-12-18; removed 2027-01-08). Prefer the clusters pulling
    from GitHub: hpc/ci_from_github.sh on a login node (idif2026-ci <PR|branch>).
       bash hpc/setup_remotes.sh

 3. Install hooks (project SHOULD have a scripts/install_hooks.sh that
    symlinks hooks/* into .git/hooks/). If it doesn't:
       for h in hooks/*; do ln -sf "../../\$h" ".git/hooks/\$(basename \$h)"; done
    Or set core.hooksPath:
       git config core.hooksPath "\$PWD/hooks"

 4. Install the GitHub PAT on each cluster (one-time, then on rotation):
       pbpaste | bash hpc/install_gh_pat.sh

 5. After the first green hpc-ci run, lock the branch with branch protection:
       gh api -X PUT repos/${GH_REPO}/branches/${DEFAULT_BRANCH_VAL}/protection \\
         -F required_status_checks[contexts][]=hpc-ci \\
         -F required_status_checks[strict]=false \\
         -F required_linear_history=true \\
         -F enforce_admins=false \\
         -F required_pull_request_reviews[required_approving_review_count]=0

 6. To pick up toolkit updates later (dry-run first; once you hand-edit hpc/,
    set mode=hand-ported in hpc/.hpc_toolkit_version and sync per file with --only):
       ~/.claude/hpc-toolkit/hpc-toolkit-sync.sh ${PROJECT_PATH} --dry-run

See ~/.claude/docs/hpc-toolkit-reference.md for the full reference.
EOF
