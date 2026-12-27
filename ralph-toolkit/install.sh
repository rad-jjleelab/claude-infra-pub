#!/usr/bin/env bash
################################################################################
# ~/.claude/ralph-toolkit/install.sh — Install Ralph Wiggum infrastructure
# (sandboxed autonomous-coding loop) into a project. Parallels
# ~/.claude/hpc-toolkit/install.sh.
#
# Usage:
#   ~/.claude/ralph-toolkit/install.sh <project-path> [flags]
#
# Flags:
#   --conda-env <name>        Conda env. Default: hpc/project.conf::CONDA_ENV,
#                             else basename(project).
#   --package-name <name>     Importable Python package. Default:
#                             hpc/project.conf::PYTHON_PKG, else basename with
#                             hyphens → underscores.
#   --dotfolder-basename <n>  Per-project dotfolder under $HOME staged into the
#                             sandbox. Default: .<basename(project)>.
#   --aux-projects "<a b c>"  Sibling project basenames to bind-mount as
#                             auxiliary editable installs. Default: none.
#   --devcontainer-mem <g>    Container memory cap. Default: 16g.
#   --devcontainer-shm <g>    Container /dev/shm size. Default: 2g.
#   --editable-extras <x>     `pip install -e ".[<x>]"`. Default: dev.
#   --dry-run                 Print intended actions; mutate nothing.
#   -h, --help                Show this header.
#
# Distribution model: COPY, not symlink (CHPC/RIS bare-repo checkout puts the
# files onto the cluster during git push; ~/.claude/ doesn't exist there).
#
# Destination map (Ralph files live at the PROJECT ROOT, not under hpc/):
#   bin/supervisor.sh            → supervisor.sh            (verbatim, syncable)
#   bin/supervisor-finalize.sh   → supervisor-finalize.sh   (verbatim, syncable)
#   bin/sync-sandbox.sh          → sync-sandbox.sh          (verbatim, syncable)
#   bin/setup_sandbox_bridge.sh  → scripts/setup_sandbox_bridge.sh (verbatim)
#   bin/install_hooks.sh         → scripts/install_hooks.sh (verbatim)
#   devcontainer/Dockerfile      → .devcontainer/Dockerfile (verbatim)
#   devcontainer/init-firewall.sh→ .devcontainer/init-firewall.sh (verbatim)
#   devcontainer/postCreate.sh.template     → .devcontainer/postCreate.sh    (RENDERED once)
#   devcontainer/devcontainer.json.template → .devcontainer/devcontainer.json(RENDERED once)
#   templates/ralph.conf.template→ hpc/ralph.conf            (RENDERED once; never synced)
#   templates/PROMPT.md.template → PROMPT.md                 (RENDERED once; operator-owned)
#   templates/specs/ralph_wiggum/→ specs/ralph_wiggum/       (name-substituted)
#   hooks/ralph_extras.sh        → hooks/ralph_extras.sh     (verbatim, syncable)
#   hooks/post-commit            → hooks/post-commit         (verbatim, syncable)
#   hooks/post-checkout          → hooks/post-checkout       (verbatim, syncable)
#
# HOOKS COMPOSITION (Phase-1 base+extension seam): the BASE hooks
# (pre-commit, pre-push) come from the hpc-toolkit and source
# hooks/ralph_extras.sh when present. This installer drops the EXTENSION
# (ralph_extras.sh + the two standalone Ralph hooks); it does NOT install the
# base hooks. Run the hpc-toolkit install/sync first (or ensure
# hooks/{pre-commit,pre-push} already exist) so the seam has a base to layer
# on. `scripts/install_hooks.sh` then points core.hooksPath at hooks/.
################################################################################

set -euo pipefail

TOOLKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Argument parsing ──────────────────────────────────────────────────────────
PROJECT_PATH=""
CONDA_ENV_FLAG=""
PACKAGE_FLAG=""
DOTFOLDER_FLAG=""
AUX_PROJECTS_FLAG=""
MEM_FLAG=""
SHM_FLAG=""
EXTRAS_FLAG=""
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --conda-env)          shift; CONDA_ENV_FLAG="${1:?--conda-env requires a value}" ;;
    --conda-env=*)        CONDA_ENV_FLAG="${1#*=}" ;;
    --package-name)       shift; PACKAGE_FLAG="${1:?--package-name requires a value}" ;;
    --package-name=*)     PACKAGE_FLAG="${1#*=}" ;;
    --dotfolder-basename) shift; DOTFOLDER_FLAG="${1:?--dotfolder-basename requires a value}" ;;
    --dotfolder-basename=*) DOTFOLDER_FLAG="${1#*=}" ;;
    --aux-projects)       shift; AUX_PROJECTS_FLAG="${1:?--aux-projects requires a value}" ;;
    --aux-projects=*)     AUX_PROJECTS_FLAG="${1#*=}" ;;
    --devcontainer-mem)   shift; MEM_FLAG="${1:?--devcontainer-mem requires a value}" ;;
    --devcontainer-mem=*) MEM_FLAG="${1#*=}" ;;
    --devcontainer-shm)   shift; SHM_FLAG="${1:?--devcontainer-shm requires a value}" ;;
    --devcontainer-shm=*) SHM_FLAG="${1#*=}" ;;
    --editable-extras)    shift; EXTRAS_FLAG="${1:?--editable-extras requires a value}" ;;
    --editable-extras=*)  EXTRAS_FLAG="${1#*=}" ;;
    --dry-run)            DRY_RUN=true ;;
    -h|--help)            sed -n '3,46p' "${BASH_SOURCE[0]}"; exit 0 ;;
    -*)                   echo "ERROR: unknown flag '$1'" >&2; exit 1 ;;
    *)
      if [[ -z "$PROJECT_PATH" ]]; then PROJECT_PATH="$1"
      else echo "ERROR: unexpected positional arg '$1'" >&2; exit 1; fi ;;
  esac
  shift
done

if [[ -z "$PROJECT_PATH" ]]; then
  echo "ERROR: <project-path> is required" >&2
  echo "Usage: $0 <project-path> [flags]" >&2
  exit 1
fi
if [[ -d "$PROJECT_PATH" ]]; then
  PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd)"
else
  echo "ERROR: <project-path> '$PROJECT_PATH' does not exist" >&2
  exit 1
fi

# ── Validation ────────────────────────────────────────────────────────────────
# Accept both a normal clone (.git dir) and a linked worktree (.git file) —
# `rev-parse --is-inside-work-tree` is true for both. The migration plan installs
# the canary in a /worktree-push worktree, so the dir-only check was too strict.
if ! git -C "$PROJECT_PATH" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "ERROR: ${PROJECT_PATH} is not a git repository" >&2
  exit 1
fi
if [[ -f "${PROJECT_PATH}/supervisor.sh" ]]; then
  echo "ERROR: ${PROJECT_PATH}/supervisor.sh already exists. Refusing to overwrite." >&2
  echo "  Use ~/.claude/ralph-toolkit/ralph-toolkit-sync.sh to refresh an existing install." >&2
  exit 1
fi

# ── Derive defaults (reuse hpc/project.conf where present) ────────────────────
# Canonical repo name = basename of the MAIN working tree, derived from the
# common git dir — NOT basename($PROJECT_PATH), which for a linked worktree is
# the worktree's own dir (e.g. <repo>-<branch>). This keeps REPO_BASENAME (and
# the sandbox-bridge path / dotfolder) correct when installing from a worktree.
_GIT_COMMON="$(git -C "$PROJECT_PATH" rev-parse --git-common-dir 2>/dev/null)"
case "$_GIT_COMMON" in
  /*) ;;                                   # already absolute
  *)  _GIT_COMMON="$PROJECT_PATH/$_GIT_COMMON" ;;
esac
_PROJECT_CANONICAL="$(cd "$(dirname "$_GIT_COMMON")" && pwd)"
PROJECT_NAME="$(basename "$_PROJECT_CANONICAL")"
# Aux/sandbox siblings live in the project's ACTUAL parent dir, not a hardcoded
# ~/PycharmProjects — so nested layouts work (e.g. ~/PycharmProjects/dynesty/idif2026
# → siblings under ~/PycharmProjects/dynesty/). Render a literal $HOME token when the
# parent is under $HOME (expands at conf-source time); absolute otherwise.
_PROJECT_PARENT="$(dirname "$_PROJECT_CANONICAL")"
case "$_PROJECT_PARENT" in
  "$HOME")   _PROJECT_PARENT_TOKEN="\$HOME" ;;
  "$HOME"/*) _PROJECT_PARENT_TOKEN="\$HOME${_PROJECT_PARENT#"$HOME"}" ;;
  *)         _PROJECT_PARENT_TOKEN="$_PROJECT_PARENT" ;;
esac
CONF_CONDA="" ; CONF_PKG=""
if [[ -f "${PROJECT_PATH}/hpc/project.conf" ]]; then
  # shellcheck disable=SC1090
  CONF_CONDA="$(. "${PROJECT_PATH}/hpc/project.conf" 2>/dev/null; echo "${CONDA_ENV:-}")" || true
  CONF_PKG="$(. "${PROJECT_PATH}/hpc/project.conf" 2>/dev/null; echo "${PYTHON_PKG:-}")" || true
fi

CONDA_ENV_VAL="${CONDA_ENV_FLAG:-${CONF_CONDA:-$PROJECT_NAME}}"
PACKAGE_VAL="${PACKAGE_FLAG:-${CONF_PKG:-${PROJECT_NAME//-/_}}}"
DOTFOLDER_VAL="${DOTFOLDER_FLAG:-.${PROJECT_NAME}}"
AUX_PROJECTS_VAL="${AUX_PROJECTS_FLAG:-}"
MEM_VAL="${MEM_FLAG:-16g}"
SHM_VAL="${SHM_FLAG:-2g}"
EXTRAS_VAL="${EXTRAS_FLAG:-dev}"

# Build derived render values from the aux-projects basename list.
AUX_MOUNTS_VAL=""
AUX_GLOB_VAL=""
for _name in $AUX_PROJECTS_VAL; do
  AUX_MOUNTS_VAL="${AUX_MOUNTS_VAL},
    \"source=\${localWorkspaceFolder}/../${_name},target=/home/node/auxiliary-projects/${_name},type=bind,consistency=cached\""
  AUX_GLOB_VAL="${AUX_GLOB_VAL}${_PROJECT_PARENT_TOKEN}/${_name}/ "
done
AUX_GLOB_VAL="${AUX_GLOB_VAL% }"

# ── Plan ──────────────────────────────────────────────────────────────────────
echo "==> ralph-toolkit install plan"
echo "    target:            ${PROJECT_PATH}"
echo "    PROJECT_NAME:      ${PROJECT_NAME}"
echo "    CONDA_ENV:         ${CONDA_ENV_VAL}"
echo "    PACKAGE_NAME:      ${PACKAGE_VAL}"
echo "    DOTFOLDER_BASENAME:${DOTFOLDER_VAL}"
echo "    AUX_PROJECTS:      ${AUX_PROJECTS_VAL:-(none)}"
echo "    DEVCONTAINER_MEM:  ${MEM_VAL}"
echo "    DEVCONTAINER_SHM:  ${SHM_VAL}"
echo "    EDITABLE_EXTRAS:   ${EXTRAS_VAL}"
echo "    HOST_PROFILE_VAR:  BRAINSMASH_HOST_PROFILE (plan R6, fixed)"
echo

# ── Renderer (token substitution) ─────────────────────────────────────────────
render() {
  # render <src-file>  → stdout with all __TOKENS__ substituted.
  python3 - "$1" <<PY
import sys
src = open(sys.argv[1]).read()
repl = {
    "__PROJECT_NAME__":       "${PROJECT_NAME}",
    "__REPO_BASENAME__":      "${PROJECT_NAME}",
    "__PACKAGE_NAME__":       "${PACKAGE_VAL}",
    "__CONDA_ENV__":          "${CONDA_ENV_VAL}",
    "__DOTFOLDER_BASENAME__": "${DOTFOLDER_VAL}",
    "__AUX_PROJECTS_GLOB__":  r'''${AUX_GLOB_VAL}''',
    "__AUX_MOUNTS__":         r'''${AUX_MOUNTS_VAL}''',
    "__DEVCONTAINER_MEM__":   "${MEM_VAL}",
    "__DEVCONTAINER_SHM__":   "${SHM_VAL}",
    "__EDITABLE_INSTALL_EXTRAS__": "${EXTRAS_VAL}",
}
for k, v in repl.items():
    src = src.replace(k, v)
sys.stdout.write(src)
PY
}

# ── Action helpers ────────────────────────────────────────────────────────────
_say() { if $DRY_RUN; then echo "WOULD: $*"; else echo "  $*"; fi; }
_mkdir() { _say "mkdir -p $1"; $DRY_RUN || mkdir -p "$1"; }
_cp()    { _say "cp $1 → $2"; $DRY_RUN || cp "$1" "$2"; }
_render(){ _say "render $1 → $2"; $DRY_RUN || render "$1" > "$2"; }

# ── Execute ───────────────────────────────────────────────────────────────────
_mkdir "${PROJECT_PATH}/scripts"
_mkdir "${PROJECT_PATH}/.devcontainer"
_mkdir "${PROJECT_PATH}/hpc"
_mkdir "${PROJECT_PATH}/specs/ralph_wiggum"
_mkdir "${PROJECT_PATH}/hooks"

# Verbatim, syncable executables at root.
_cp "${TOOLKIT_DIR}/bin/supervisor.sh"          "${PROJECT_PATH}/supervisor.sh"
_cp "${TOOLKIT_DIR}/bin/supervisor-finalize.sh" "${PROJECT_PATH}/supervisor-finalize.sh"
_cp "${TOOLKIT_DIR}/bin/sync-sandbox.sh"        "${PROJECT_PATH}/sync-sandbox.sh"
_cp "${TOOLKIT_DIR}/bin/setup_sandbox_bridge.sh" "${PROJECT_PATH}/scripts/setup_sandbox_bridge.sh"
_cp "${TOOLKIT_DIR}/bin/install_hooks.sh"       "${PROJECT_PATH}/scripts/install_hooks.sh"

# Devcontainer: verbatim + rendered.
_cp     "${TOOLKIT_DIR}/devcontainer/Dockerfile"        "${PROJECT_PATH}/.devcontainer/Dockerfile"
_cp     "${TOOLKIT_DIR}/devcontainer/init-firewall.sh"  "${PROJECT_PATH}/.devcontainer/init-firewall.sh"
_render "${TOOLKIT_DIR}/devcontainer/postCreate.sh.template"     "${PROJECT_PATH}/.devcontainer/postCreate.sh"
_render "${TOOLKIT_DIR}/devcontainer/devcontainer.json.template" "${PROJECT_PATH}/.devcontainer/devcontainer.json"

# Per-project config + prompt (rendered once; never synced).
_render "${TOOLKIT_DIR}/templates/ralph.conf.template" "${PROJECT_PATH}/hpc/ralph.conf"
_render "${TOOLKIT_DIR}/templates/PROMPT.md.template"  "${PROJECT_PATH}/PROMPT.md"

# Spec bundle (name-substituted; copy verbatim then render the knob literals).
for src in "${TOOLKIT_DIR}/templates/specs/ralph_wiggum/"*.md; do
  _render "$src" "${PROJECT_PATH}/specs/ralph_wiggum/$(basename "$src")"
done

# Extension hooks (verbatim, syncable). The BASE hooks (pre-commit, pre-push)
# come from the hpc-toolkit and source ralph_extras.sh via the seam.
_cp "${TOOLKIT_DIR}/hooks/ralph_extras.sh" "${PROJECT_PATH}/hooks/ralph_extras.sh"
_cp "${TOOLKIT_DIR}/hooks/post-commit"     "${PROJECT_PATH}/hooks/post-commit"
_cp "${TOOLKIT_DIR}/hooks/post-checkout"   "${PROJECT_PATH}/hooks/post-checkout"

# Advisory: warn if the base hooks (the seam carriers) are not present yet.
if ! $DRY_RUN; then
  for _base in pre-commit pre-push; do
    if [ ! -f "${PROJECT_PATH}/hooks/${_base}" ]; then
      echo "  ⚠ base hook hooks/${_base} not found — install/sync the hpc-toolkit"
      echo "    first so the ralph_extras.sh seam has a base to layer on."
    fi
  done
fi

# Executable bits.
if ! $DRY_RUN; then
  chmod +x "${PROJECT_PATH}/supervisor.sh" "${PROJECT_PATH}/supervisor-finalize.sh" \
           "${PROJECT_PATH}/sync-sandbox.sh" \
           "${PROJECT_PATH}/scripts/setup_sandbox_bridge.sh" \
           "${PROJECT_PATH}/scripts/install_hooks.sh" \
           "${PROJECT_PATH}/.devcontainer/init-firewall.sh" \
           "${PROJECT_PATH}/.devcontainer/postCreate.sh" \
           "${PROJECT_PATH}/hooks/post-commit" \
           "${PROJECT_PATH}/hooks/post-checkout" 2>/dev/null || true
fi

echo
if $DRY_RUN; then
  echo "==> dry-run complete (no files written)"
  exit 0
fi

# Stamp the installed toolkit version (lineage for sync / --check-specs).
if [ -f "${TOOLKIT_DIR}/VERSION" ]; then
  cp "${TOOLKIT_DIR}/VERSION" "${PROJECT_PATH}/hpc/.ralph_toolkit_version"
  echo "  stamped hpc/.ralph_toolkit_version = $(cat "${TOOLKIT_DIR}/VERSION")"
fi

# ── Next steps ────────────────────────────────────────────────────────────────
cat <<EOF
==> ralph-toolkit installed in ${PROJECT_PATH}

Next steps:

 1. Review hpc/ralph.conf — it sources hpc/project.conf for CONDA_ENV; adjust
    DOTFOLDER_BASENAME / AUX_PROJECTS_GLOB / DEVCONTAINER_MEM as needed.

 2. Tailor PROMPT.md (the supervisor prompt body) and your first
    specs/<slug>.md for this project.

 3. Wire the sandbox bridge (one-time, host):
       bash scripts/setup_sandbox_bridge.sh

 4. Install the hooks. This installer dropped the EXTENSION
    (hooks/ralph_extras.sh + post-commit + post-checkout). Ensure the BASE
    hooks (hooks/pre-commit, hooks/pre-push) are present from the hpc-toolkit
    (they source ralph_extras.sh via the seam), then point core.hooksPath at
    them:  bash scripts/install_hooks.sh
    NOTE: the seam is not yet proven against asst (migration plan Phase 2);
    validate before relying on it in anger.

 5. Optional data overlay: if the sandbox needs reference data staged, add
    .devcontainer/sync-sandbox-extras.sh (sourced by sync-sandbox.sh).

 6. Build the devcontainer (VS Code → Reopen in Container) and run a first
    supervisor iteration per specs/ralph_wiggum/porting.md §3.5.

 7. To pick up toolkit updates later (verbatim files only — ralph.conf,
    PROMPT.md, devcontainer.json, postCreate.sh are operator-owned):
       ~/.claude/ralph-toolkit/ralph-toolkit-sync.sh ${PROJECT_PATH}

See ~/.claude/docs/ralph-toolkit-reference.md for the full reference.
EOF
