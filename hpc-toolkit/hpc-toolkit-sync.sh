#!/usr/bin/env bash
################################################################################
# ⛔ DO NOT RUN AGAINST analytic_signal_sst (or any long-lived project) UNTIL THE
#    TOOLKIT IS RECONCILED.  Measured 2026-08-22, toolkit VERSION 2026.06.09:
#
#      21 of 26 bin/ files have DIVERGED from analytic_signal_sst/hpc/, and the
#      toolkit copy is BEHIND in every case.  This script OVERWRITES, so a sync
#      today would revert months of landed work, e.g.
#        post_pr_status.py  409 -> 202 lines
#        fanout_main.sh     521 -> 370   (loses changelog assembly + checkout repair)
#        push.sh            541 -> 442
#        config.sh          457 -> 325
#        ci_pr.sbatch       369 -> 246
#
#    ⚠️ WORST CASE, because it is SILENT: the toolkit copies of push.sh and
#    fanout_main.sh reference fanout_guard.sh ZERO times.  Syncing installs
#    callers that never invoke the guard, while bin/fanout_guard.sh sits on disk
#    looking installed.  The protection disappears with no error and no diff a
#    reader would notice.
#
#    The toolkit is therefore NOT currently a viable DRY source for bin/.  It is
#    safe only for a FRESH install into a project with no local history.
#    Reconciling it (project -> toolkit, 21 files) is a separate piece of work.
################################################################################
################################################################################
# ~/.claude/hpc-toolkit/hpc-toolkit-sync.sh — Refresh an installed project's
# toolkit files (re-copies bin/* and the PR template; leaves project.conf,
# ci_pr_extras.sh, and hooks alone unless --force-hooks is passed).
#
# Usage:
#   ~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <project-path> [--dry-run] [--force-hooks]
#   ~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <project-path> --only a.sh,b.sh [--dry-run]
#   add --override-fork to overwrite files the provenance marker protects
#
# What it does:
#   - Re-copies bin/* → <project>/hpc/* (OVERWRITES). sbatch templates
#     drop their ".template" suffix.
#   - DOES NOT touch hpc/project.conf (per-project, hand-edited).
#   - DOES NOT touch hpc/ci_pr_extras.sh (per-project Phase-2 extra).
#   - DOES NOT touch hooks/ by default — hooks are typically tailored per
#     project; update them manually with side-by-side review. Pass
#     `--force-hooks` to overwrite <project>/hooks/* from the toolkit
#     baseline (use only when the project's hooks are known to be the
#     toolkit baseline; otherwise diff manually first).
#   - Copies templates/PULL_REQUEST_TEMPLATE.md → .github/ ONLY when the
#     project has none; an existing template that differs is skipped with a
#     warning (operators tailor PR templates).
#
# --dry-run prints `WOULD: cp <src> <dst>` lines and a 1-line diff stat
# per file that would change.
#
# Provenance marker — hpc/.hpc_toolkit_version (parsed by lib/toolkit_marker.sh,
# format in docs/hpc-toolkit-reference.md § Provenance marker). Checked BEFORE
# any copy; every refusal exits 2 (a dry run lists them, then exits 2):
#   - marker unparseable                      → refuse everything
#   - marker absent, or mode=hand-ported      → refuse a full sync and --force-hooks
#   - --only of a file marked forked/declined, or of an existing file the
#     marker does not track                   → refuse that run
#   - --only naming part of a coupled= group  → refuse (sync the group or none)
#   - --only naming part of a group the TOOLKIT couples (lib/intrinsic_couplings.conf,
#     e.g. ci_pr.sh + lib_origin_bind.sh + push.sh + lib_push.sh) → refuse, whatever
#     the marker says; that file missing → refuse every --only (cannot check)
#   - uncommitted changes under hpc/ or hooks/ → refuse (git could not restore them)
# --override-fork lifts the marker and coupling refusals, never the unparseable,
# dirty or cannot-check ones. A full sync copies regular files only (a directory
# such as an ignored bin/__pycache__ is skipped and reported).
# A hand-ported --only copy records file.<name>=toolkit@<ver>:<sha256>; a full
# sync re-stamps the marker only in mode=toolkit.
################################################################################

set -euo pipefail

TOOLKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PROJECT_PATH=""
DRY_RUN=false
FORCE_HOOKS=false
# --only a.sh,b.sh: copy ONLY these bin/ files (no hooks, no PR template, no
# VERSION stamp). The safe way to roll one fix into a project whose other hpc/
# files have diverged from the toolkit (see the warning at the top).
ONLY=""
OVERRIDE_FORK=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)     DRY_RUN=true ;;
    --force-hooks) FORCE_HOOKS=true ;;
    --override-fork) OVERRIDE_FORK=true ;;
    --only=*)      ONLY="${1#*=}" ;;
    --only)        shift; ONLY="${1:?--only requires a comma-separated list of bin/ files}" ;;
    -h|--help)
      awk 'NR > 2 && !/^#/ { exit } NR > 2' "${BASH_SOURCE[0]}"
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
  echo "ERROR: <project-path> required" >&2
  exit 1
fi
PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd)"

if [[ ! -d "${PROJECT_PATH}/hpc" ]]; then
  echo "ERROR: ${PROJECT_PATH}/hpc does not exist — run install.sh first." >&2
  exit 1
fi

# ── Helpers ───────────────────────────────────────────────────────────────────

_diff_stat() {
  # Print "<+adds>/-<dels>" between two files, "(identical)" if equal,
  # or "(new)" if dst missing.
  #
  # NB: `diff` exits 1 when the files differ — which is the case this
  # function exists to summarize. Under the script's `set -euo pipefail`,
  # that exit-1 inside `$(_diff_stat ...)` would propagate and abort the
  # sync. Wrap the pipeline so its failure status is swallowed; the
  # function's textual output is the only thing the caller cares about.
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
      mkdir -p "$(dirname "$dst")"   # e.g. .github/ absent: cp would abort the sync mid-way
      cp "$src" "$dst"
      echo "  updated:   $(basename "$dst")  ${stat}"
    fi
  fi
}

# ── Pre-flight: provenance marker and working tree (before ANY copy) ──────────
# Why: a full sync of a hand-ported hpc/ silently reverts its guards, and the old
# doctor hint pointed straight at it. The marker is the only machine-readable
# statement of which files the toolkit owns.

# shellcheck source=lib/toolkit_marker.sh
source "${TOOLKIT_DIR}/lib/toolkit_marker.sh"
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
MARKER="${PROJECT_PATH}/hpc/.hpc_toolkit_version"
# The toolkit's own couplings: files whose interfaces changed together (derivation in
# the file). Checked on every --only, independent of the project marker (R1 fix round 3).
INTRINSIC="${TOOLKIT_DIR}/lib/intrinsic_couplings.conf"
TK_VERSION="$(cat "${TOOLKIT_DIR}/VERSION" 2>/dev/null || echo unknown)"
tkm_read "$MARKER"

REFUSALS=0
_refuse() { echo "REFUSED: $*" >&2; REFUSALS=$((REFUSALS + 1)); }
_fork_refuse() { $OVERRIDE_FORK && { echo "  override-fork: $*" >&2; return 0; }; _refuse "$* (--override-fork to proceed)"; }

# Absent provenance is treated like a hand port: unknown is not "toolkit".
PROTECTED=false
case "$TKM_STATE" in
  invalid) _refuse "hpc/.hpc_toolkit_version is unparseable: ${TKM_ERROR}" ;;
  absent)  PROTECTED=true ;;
  valid)   [[ "$TKM_MODE" == toolkit ]] || PROTECTED=true ;;
esac

if [[ -n "$ONLY" ]]; then
  IFS=',' read -r -a _only <<< "$ONLY"
  for base in "${_only[@]}"; do
    if [[ ! -f "${TOOLKIT_DIR}/bin/${base}" ]]; then
      echo "ERROR: --only: no such toolkit file bin/${base}" >&2
      exit 1
    fi
    if hpc_code_push_is_deprecated "$base" && hpc_code_push_removed; then
      hpc_code_push_install_gate "$base" "hpc-toolkit-sync.sh --only" "${PROJECT_PATH}/hpc/${base%.template}" || true
      echo "ERROR: --only: bin/${base} is no longer installed (deprecated, removed ${HPC_CODE_PUSH_REMOVAL_DATE})" >&2
      exit 1
    fi
  done
  _named=",$(printf '%s,' "${_only[@]%.template}")"
  [[ -f "$INTRINSIC" ]] \
    || _refuse "toolkit ${INTRINSIC#"${TOOLKIT_DIR}/"} is missing: cannot check the toolkit's own couplings, so no --only is safe (restore it, or run a full sync)"
  for base in "${_only[@]}"; do
    name="${base%.template}"
    state="$(tkm_file_state "$MARKER" "$name")"
    if $PROTECTED; then
      case "$state" in
        toolkit@*) ;;
        forked*|declined*) _fork_refuse "hpc/${name} is marked '${state}'" ;;
        "") [[ -e "${PROJECT_PATH}/hpc/${name}" ]] \
              && _fork_refuse "hpc/${name} exists but the marker does not track it" ;;
        *) _refuse "hpc/${name}: unknown marker state '${state}'" ;;
      esac
    fi
    while IFS= read -r partner; do
      [[ -z "$partner" || "$_named" == *",${partner},"* ]] \
        || _fork_refuse "hpc/${name} is coupled to hpc/${partner}; name both in --only"
    done < <(tkm_coupled "$MARKER" "$name")
    while IFS= read -r partner; do
      [[ -z "$partner" || "$_named" == *",${partner},"* ]] \
        || _fork_refuse "hpc/${name} is coupled to hpc/${partner} by the toolkit itself (lib/intrinsic_couplings.conf); name the whole group in --only"
    done < <(tkm_coupled "$INTRINSIC" "$name")
  done
elif $PROTECTED; then
  if [[ "$TKM_STATE" == absent ]]; then
    _fork_refuse "no hpc/.hpc_toolkit_version: provenance unknown, and a full sync overwrites every hpc/ file. Record mode=hand-ported for a hand port, or the installed version for a toolkit install"
  else
    _fork_refuse "hpc/ is mode=hand-ported (${TKM_N_FORKED} forked files): a full sync would overwrite them; use --only per file"
  fi
fi
if $FORCE_HOOKS && [[ -z "$ONLY" ]]; then
  if [[ "$TKM_HOOKS" == forked ]] || { $PROTECTED && [[ "$TKM_HOOKS" != toolkit ]]; }; then
    _fork_refuse "hooks/ are not marked hooks=toolkit; --force-hooks would overwrite project gates"
  fi
fi

if ! $DRY_RUN && git -C "$PROJECT_PATH" rev-parse --git-dir >/dev/null 2>&1; then
  _dirty="$(git -C "$PROJECT_PATH" status --porcelain -- hpc hooks 2>/dev/null || true)"
  [[ -z "$_dirty" ]] || _refuse "uncommitted changes under hpc/ or hooks/ (commit or stash first; a sync cannot be undone for them):
${_dirty}"
fi

if (( REFUSALS > 0 )); then
  if ! $DRY_RUN; then
    echo "==> sync refused (${REFUSALS}); nothing was copied" >&2
    exit 2
  fi
  echo "==> dry-run: a real run would be REFUSED (${REFUSALS}); listing what it would copy anyway" >&2
fi

# ── Coupling check: ci_pr.sh origin binding needs the matching hooks/pre-push ──
# hooks/ are copied only with --force-hooks, so a default sync can install a
# ci_pr.sh that supports --await-origin while the project's pre-push still fires
# a bare --sha: the auto-fire then never waits for the push to land on origin
# (audit 2026-11-02 item (c); R1 fix round 2). --await-origin alone is not enough
# (fix round 3): without --origin-was and CI_PR_AWAIT_PUSH_PID the gate polls while
# the pack is still uploading, so a push slower than the await window ends NOT
# OBSERVED (exit 6) and no gate fires. Warn, naming what is missing; never edit the hook.
_warn_prepush_coupling() {
  $FORCE_HOOKS && return 0
  hpc_code_push_removed && return 0   # ci_pr.sh is no longer installed from 2027-01-08
  local _tk="${TOOLKIT_DIR}/bin/ci_pr.sh" _hook="${PROJECT_PATH}/hooks/pre-push" _tok _missing=""
  [[ -f "$_tk" && -f "$_hook" ]] || return 0
  grep -q -- '--await-origin' "$_tk" || return 0
  for _tok in --await-origin --origin-was CI_PR_AWAIT_PUSH_PID; do
    grep -q -- "$_tok" "$_hook" || _missing="${_missing:+${_missing}, }${_tok}"
  done
  [[ -n "$_missing" ]] || return 0
  echo "  ⚠️  COUPLING: hpc/ci_pr.sh binds the gate to origin, but hooks/pre-push lacks: ${_missing}." >&2
  if [[ "$_missing" == *--await-origin* ]]; then
    echo "     The pre-push auto-fire will gate a sha without waiting for it to land on origin." >&2
  else
    echo "     The auto-fire polls origin while the pack may still be uploading: a push slower" >&2
    echo "     than the await window ends NOT OBSERVED (exit 6) and no gate fires." >&2
  fi
  echo "     Port the toolkit hook's auto-fire block (hooks/pre-push: CI_PR_AWAIT_PUSH_PID=\$PPID" >&2
  echo "     … --sha … --await-origin --origin-was …), or re-run with --force-hooks if the" >&2
  echo "     project's hooks are the toolkit baseline." >&2
}

# ── --only: copy just the named bin/ files, then stop ─────────────────────────

if [[ -n "$ONLY" ]]; then
  echo "==> Sync ONLY ${ONLY} → ${PROJECT_PATH}/hpc/"
  for base in "${_only[@]}"; do
    hpc_code_push_install_gate "$base" "hpc-toolkit-sync.sh" || continue
    _action "${TOOLKIT_DIR}/bin/${base}" "${PROJECT_PATH}/hpc/${base%.template}"
    if ! $DRY_RUN && $PROTECTED && [[ "$TKM_STATE" == valid ]]; then
      name="${base%.template}"
      tkm_set_file "$MARKER" "$name" "toolkit@${TK_VERSION}:$(tkm_sha256 "${PROJECT_PATH}/hpc/${name}")"
      echo "  marker:    file.${name}=toolkit@${TK_VERSION}"
    fi
  done
  echo "==> partial sync complete (hooks and PR template untouched)"
  if [[ ",${ONLY}," == *",ci_pr.sh,"* ]]; then _warn_prepush_coupling; fi
  if (( REFUSALS > 0 )); then exit 2; fi
  exit 0
fi

# ── Sync bin/* → hpc/* ────────────────────────────────────────────────────────

echo "==> Sync bin/* → ${PROJECT_PATH}/hpc/"
for src in "${TOOLKIT_DIR}/bin/"*; do
  base="$(basename "$src")"
  # Regular files only: a directory (an ignored __pycache__) made cp fail and the
  # sync exit 1 half-way (R1 fix round 3).
  if [[ ! -f "$src" ]]; then
    echo "  skipped:   ${base} (not a regular file)"
    continue
  fi
  case "$base" in
    *.template) dst="${PROJECT_PATH}/hpc/${base%.template}" ;;
    *)          dst="${PROJECT_PATH}/hpc/${base}" ;;
  esac
  if ! hpc_code_push_install_gate "$base" "hpc-toolkit-sync.sh" "$dst"; then
    echo "  skipped:   ${base} (deprecated Mac-to-cluster code push; removed ${HPC_CODE_PUSH_REMOVAL_DATE})"
    continue
  fi
  _action "$src" "$dst"
done
_warn_prepush_coupling

# ── Sync hooks/* → hooks/* (opt-in via --force-hooks) ─────────────────────────

if $FORCE_HOOKS; then
  echo
  echo "==> Sync hooks/* → ${PROJECT_PATH}/hooks/  (--force-hooks)"
  if [[ ! -d "${PROJECT_PATH}/hooks" ]]; then
    if $DRY_RUN; then
      echo "WOULD: mkdir -p ${PROJECT_PATH}/hooks"
    else
      mkdir -p "${PROJECT_PATH}/hooks"
    fi
  fi
  for src in "${TOOLKIT_DIR}/hooks/"*; do
    base="$(basename "$src")"
    dst="${PROJECT_PATH}/hooks/${base}"
    _action "$src" "$dst"
    if ! $DRY_RUN; then
      chmod +x "$dst" 2>/dev/null || true
    fi
  done
fi

# ── Sync PR template (only if currently byte-identical to prior version) ──────

PR_SRC="${TOOLKIT_DIR}/templates/PULL_REQUEST_TEMPLATE.md"
PR_DST="${PROJECT_PATH}/.github/PULL_REQUEST_TEMPLATE.md"

echo
echo "==> PR template"
if [[ ! -f "$PR_DST" ]]; then
  _action "$PR_SRC" "$PR_DST"
elif cmp -s "$PR_SRC" "$PR_DST"; then
  echo "  unchanged: PULL_REQUEST_TEMPLATE.md"
elif diff -q "$PR_SRC" "$PR_DST" >/dev/null 2>&1; then
  echo "  unchanged: PULL_REQUEST_TEMPLATE.md"
else
  echo "  SKIPPED:   PULL_REQUEST_TEMPLATE.md differs from toolkit baseline"
  echo "             (operator-tailored; update manually if desired)"
fi

echo
if $DRY_RUN; then
  echo "==> dry-run complete"
  if (( REFUSALS > 0 )); then exit 2; fi
else
  echo "==> sync complete"
  if $PROTECTED; then
    echo "  ⚠️  hpc/.hpc_toolkit_version NOT re-stamped: this was an --override-fork sync of a"
    echo "     protected tree. Update its file.* entries by hand to match what was copied."
  elif [ -f "${TOOLKIT_DIR}/VERSION" ]; then
    if [[ "$TKM_FORMAT" == kv ]]; then
      _tmp="${MARKER}.tmp.$$"
      awk -v v="$TK_VERSION" '/^version=/ { print "version=" v; done = 1; next } { print } END { if (!done) print "version=" v }' "$MARKER" > "$_tmp" && mv "$_tmp" "$MARKER"
    else
      cp "${TOOLKIT_DIR}/VERSION" "$MARKER"
    fi
    echo "  stamped hpc/.hpc_toolkit_version = ${TK_VERSION}"
  fi
  echo
  echo "Notes:"
  echo "  - hpc/project.conf is NEVER touched by sync (per-project config)."
  echo "  - hpc/ci_pr_extras.sh is NEVER touched (per-project extras hook)."
  if $FORCE_HOOKS; then
    echo "  - hooks/ were overwritten via --force-hooks."
  else
    echo "  - hooks/ were NOT touched (pass --force-hooks to overwrite from toolkit baseline)."
    echo "  - For hook updates, diff against ~/.claude/hpc-toolkit/hooks/ manually."
  fi
fi
