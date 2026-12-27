#!/usr/bin/env bash
################################################################################
# ~/.claude/ralph-toolkit/ralph-toolkit-sync.sh — Refresh an installed
# project's VERBATIM Ralph files (parallels hpc-toolkit-sync.sh).
#
# Usage:
#   ~/.claude/ralph-toolkit/ralph-toolkit-sync.sh <project-path> [--dry-run]
#   ~/.claude/ralph-toolkit/ralph-toolkit-sync.sh <project-path> --check-specs
#
# Re-copies ONLY the files that are byte-identical across projects:
#   supervisor.sh, supervisor-finalize.sh, sync-sandbox.sh,
#   scripts/setup_sandbox_bridge.sh, scripts/install_hooks.sh,
#   .devcontainer/Dockerfile, .devcontainer/init-firewall.sh,
#   hooks/ralph_extras.sh, hooks/post-commit, hooks/post-checkout
#
# The BASE hooks (hooks/pre-commit, hooks/pre-push) are owned by the
# hpc-toolkit, NOT this toolkit — refresh them with
# `~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <proj> --force-hooks`.
#
# NEVER touched (rendered once at install / operator-owned — same partition
# discipline as hpc/project.conf):
#   hpc/ralph.conf, PROMPT.md, .devcontainer/devcontainer.json,
#   .devcontainer/postCreate.sh, .devcontainer/sync-sandbox-extras.sh,
#   specs/ralph_wiggum/*
#
# --dry-run prints `WOULD: cp ...` + a 1-line +adds/-dels diff stat per file.
#
# --check-specs compares the project's specs/ralph_wiggum/*.md against this
#   toolkit's templates/specs/ralph_wiggum/*.md (the redistributable canonical
#   bundle) and reports identical / DRIFT / MISSING-IN-PROJECT / project-local
#   per file. Exit 0 iff no shared general doc has drifted and none is missing;
#   exit 3 otherwise. The spec bundle is operator-owned and NEVER auto-synced
#   (it intermixes portable contract with per-project prose), so this is a
#   detector, not a fixer — it tells you WHEN to reconcile by hand. A report-only
#   pass also runs automatically at the end of every normal sync.
################################################################################

set -euo pipefail

TOOLKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PROJECT_PATH=""
DRY_RUN=false
CHECK_SPECS=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --check-specs) CHECK_SPECS=true ;;
    -h|--help) sed -n '3,34p' "${BASH_SOURCE[0]}"; exit 0 ;;
    -*) echo "ERROR: unknown flag '$1'" >&2; exit 1 ;;
    *)
      if [[ -z "$PROJECT_PATH" ]]; then PROJECT_PATH="$1"
      else echo "ERROR: unexpected positional arg '$1'" >&2; exit 1; fi ;;
  esac
  shift
done

if [[ -z "$PROJECT_PATH" ]]; then
  echo "ERROR: <project-path> required" >&2; exit 1
fi
PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd)"

if [[ ! -f "${PROJECT_PATH}/supervisor.sh" ]]; then
  echo "ERROR: ${PROJECT_PATH}/supervisor.sh missing — run install.sh first." >&2
  exit 1
fi

# Source → destination map (verbatim files only).
MAP=(
  "bin/supervisor.sh:supervisor.sh"
  "bin/supervisor-finalize.sh:supervisor-finalize.sh"
  "bin/sync-sandbox.sh:sync-sandbox.sh"
  "bin/setup_sandbox_bridge.sh:scripts/setup_sandbox_bridge.sh"
  "bin/install_hooks.sh:scripts/install_hooks.sh"
  "devcontainer/Dockerfile:.devcontainer/Dockerfile"
  "devcontainer/init-firewall.sh:.devcontainer/init-firewall.sh"
  "hooks/ralph_extras.sh:hooks/ralph_extras.sh"
  "hooks/post-commit:hooks/post-commit"
  "hooks/post-checkout:hooks/post-checkout"
)

_diff_stat() {
  local src="$1" dst="$2"
  if [[ ! -f "$dst" ]]; then echo "(new)"; return; fi
  if cmp -s "$src" "$dst"; then echo "(identical)"; return; fi
  { diff "$dst" "$src" 2>/dev/null \
      | grep -E '^[<>]' \
      | awk 'BEGIN{a=0;d=0} /^>/{a++} /^</{d++} END{printf "+%d/-%d", a, d}'
  } || true
}

_action() {
  local src="$1" dst="$2" stat
  stat="$(_diff_stat "$src" "$dst")"
  if $DRY_RUN; then
    echo "WOULD: cp $src → $dst  ${stat}"
  else
    if [[ "$stat" == "(identical)" ]]; then
      echo "  unchanged: $(basename "$dst")"
    else
      cp "$src" "$dst"
      chmod +x "$dst" 2>/dev/null || true
      echo "  updated:   $(basename "$dst")  ${stat}"
    fi
  fi
}

# Spec-bundle drift detector (the redistributable canonical copies live in the
# toolkit; the project carries an operator-owned working copy that sync never
# overwrites). Classifies each *.md and returns the count of drifted+missing
# shared docs. $1 = "strict" (rc reflects drift) | "report" (always rc 0).
SPEC_SUBDIR="specs/ralph_wiggum"
TOOLKIT_SPECS="${TOOLKIT_DIR}/templates/${SPEC_SUBDIR}"

_check_specs() {
  local mode="${1:-strict}"
  local proj_specs="${PROJECT_PATH}/${SPEC_SUBDIR}"
  if [[ ! -d "$TOOLKIT_SPECS" ]]; then
    echo "WARN: toolkit spec templates absent at ${TOOLKIT_SPECS} — skipping drift check" >&2
    return 0
  fi
  if [[ ! -d "$proj_specs" ]]; then
    echo "ERROR: ${proj_specs} not found — project is not a Ralph install?" >&2
    [[ "$mode" == "report" ]] && return 0 || return 3
  fi
  # Version lineage: compare the toolkit's VERSION to the project's stamp so a
  # bundle that is simply behind (not edited) is distinguishable from real drift.
  local tk_ver="" pr_ver=""
  [[ -f "${TOOLKIT_DIR}/VERSION" ]] && tk_ver="$(cat "${TOOLKIT_DIR}/VERSION")"
  [[ -f "${PROJECT_PATH}/hpc/.ralph_toolkit_version" ]] && pr_ver="$(cat "${PROJECT_PATH}/hpc/.ralph_toolkit_version")"
  if [[ -n "$tk_ver" ]]; then
    if [[ -z "$pr_ver" ]]; then
      echo "==> toolkit version ${tk_ver}; project unstamped (pre-version install) — run sync to stamp"
    elif [[ "$tk_ver" != "$pr_ver" ]]; then
      echo "==> toolkit version ${tk_ver}; project stamped ${pr_ver} — project is behind; sync to refresh"
    else
      echo "==> toolkit version ${tk_ver}; project stamp matches"
    fi
  fi
  echo "==> Spec-bundle drift check"
  echo "    project: ${proj_specs}"
  echo "    toolkit: ${TOOLKIT_SPECS}"
  local f base ok=0 drift=0 missing=0
  for f in "$TOOLKIT_SPECS"/*.md; do
    [[ -e "$f" ]] || continue
    base="$(basename "$f")"
    if [[ ! -f "${proj_specs}/${base}" ]]; then
      echo "  MISSING-IN-PROJECT  ${base}"; missing=$((missing+1))
    elif cmp -s "$f" "${proj_specs}/${base}"; then
      echo "  identical           ${base}"; ok=$((ok+1))
    else
      echo "  *** DRIFT           ${base}  ($(_diff_stat "$f" "${proj_specs}/${base}"))"
      drift=$((drift+1))
    fi
  done
  for f in "$proj_specs"/*.md; do
    [[ -e "$f" ]] || continue
    base="$(basename "$f")"
    [[ -f "${TOOLKIT_SPECS}/${base}" ]] || echo "  project-local       ${base}  (not toolkit-managed)"
  done
  echo "    ${ok} identical, ${drift} drifted, ${missing} missing-in-project"
  if (( drift > 0 || missing > 0 )); then
    {
      echo "  ⚠ spec bundle diverged from the toolkit canonical copies."
      echo "    The bundle is operator-owned; sync never auto-overwrites it. Reconcile"
      echo "    by hand: copy forward genuinely-general edits, keep per-project prose."
    } >&2
    [[ "$mode" == "report" ]] && return 0 || return 3
  fi
  return 0
}

# --check-specs is a standalone verb: run the detector and exit.
if $CHECK_SPECS; then
  if _check_specs strict; then exit 0; else exit 3; fi
fi

echo "==> Sync verbatim Ralph files → ${PROJECT_PATH}/"
for entry in "${MAP[@]}"; do
  src="${TOOLKIT_DIR}/${entry%%:*}"
  dst="${PROJECT_PATH}/${entry##*:}"
  _action "$src" "$dst"
done

echo
if $DRY_RUN; then
  echo "==> dry-run complete"
else
  echo "==> sync complete"
  if [ -f "${TOOLKIT_DIR}/VERSION" ]; then
    cp "${TOOLKIT_DIR}/VERSION" "${PROJECT_PATH}/hpc/.ralph_toolkit_version"
    echo "  stamped hpc/.ralph_toolkit_version = $(cat "${TOOLKIT_DIR}/VERSION")"
  fi
  echo
  echo "Notes:"
  echo "  - hpc/ralph.conf, PROMPT.md, .devcontainer/{devcontainer.json,postCreate.sh},"
  echo "    and specs/ralph_wiggum/* are NEVER touched (operator-owned / rendered once)."
  echo
  # Report-only drift check so a normal sync surfaces a diverged bundle without
  # ever overwriting it. Non-fatal: the sync itself already succeeded.
  _check_specs report || true
fi
