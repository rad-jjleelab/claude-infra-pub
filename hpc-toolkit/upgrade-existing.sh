#!/usr/bin/env bash
################################################################################
# ~/.claude/hpc-toolkit/upgrade-existing.sh
#
# Assess an EXISTING project against the current hpc-toolkit hierarchical-testing
# contract (SPEC_hierarchical_testing), and optionally archive its legacy CI so
# install.sh can run clean. READ-ONLY by default.
#
# install.sh is for projects with NO toolkit infra (it refuses if hpc/ exists);
# sync.sh refreshes a toolkit install. This fills the gap: a project that already
# has its OWN (bespoke or parallel-evolved) hpc/ + hooks + CI and needs to
# CONVERGE onto the shared substrate. The convergence is bidirectional — a mature
# project may be AHEAD of the toolkit (nightly/monthly/launchd/drift extras worth
# promoting UP) and BEHIND in others (missing unit_io, --strict-markers, still on
# GitHub Actions). This tool reports both; the reconciliation stays operator-driven.
#
# Usage:
#   upgrade-existing.sh <project-path> [--archive] [--toolkit <dir>]
#
#   (default)   READ-ONLY assessment → divergence report. exit 0 conformant,
#               3 divergences found, 2 usage error.
#   --archive   MUTATING (§10 "archive, don't delete"): moves existing
#               .github/workflows → .github/workflows-archived/, hpc/ →
#               hpc.pre-toolkit-<ts>/, hooks/ → hooks.pre-toolkit-<ts>/ so a clean
#               install.sh can follow. Does NOT install or reconcile.
################################################################################

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLKIT="$SCRIPT_DIR"
PROJECT=""
ARCHIVE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive)     ARCHIVE=true ;;
    --toolkit)     shift; TOOLKIT="${1:?--toolkit requires a dir}" ;;
    --toolkit=*)   TOOLKIT="${1#*=}" ;;
    -h|--help)     sed -n '3,33p' "${BASH_SOURCE[0]}"; exit 0 ;;
    -*)            echo "ERROR: unknown flag '$1'" >&2; exit 2 ;;
    *)  [[ -z "$PROJECT" ]] && PROJECT="$1" || { echo "ERROR: extra arg '$1'" >&2; exit 2; } ;;
  esac
  shift
done
[[ -n "$PROJECT" && -d "$PROJECT" ]] || { echo "ERROR: <project-path> required and must exist" >&2; exit 2; }
PROJECT="$(cd "$PROJECT" && pwd)"
T_BIN="${TOOLKIT}/bin"; [[ -d "$T_BIN" ]] || T_BIN="$TOOLKIT"

# §3.1 REQUIRED marker core.
CORE_MARKERS=(unit unit_io property integration slow monthly analytical security gpu)

_declared_markers() {
  sed -n '/markers *= *\[/,/^\]/p' "$PROJECT/pyproject.toml" 2>/dev/null \
    | grep -oE '"[a-z_]+:' | tr -d '":'
}

divergences=0
note() { echo "  $*"; }
flag() { echo "  ✗ $*"; divergences=$((divergences+1)); }
ahead() { echo "  ↑ $*"; }   # project ahead of toolkit (promote-up candidate)

echo "════════════════════════════════════════════════════════════════════"
echo "  hpc-toolkit convergence assessment: $(basename "$PROJECT")"
echo "  project: $PROJECT"
echo "  toolkit: $TOOLKIT"
echo "════════════════════════════════════════════════════════════════════"

# ── 1. Markers (SPEC §3.1) ────────────────────────────────────────────────────
echo "── markers (SPEC §3.1 core) ──"
if [[ -f "$PROJECT/pyproject.toml" ]]; then
  declared="$(_declared_markers)"
  missing=""
  for m in "${CORE_MARKERS[@]}"; do grep -qx "$m" <<<"$declared" || missing="$missing $m"; done
  [[ -z "$missing" ]] && note "all 9 core markers declared" || flag "missing core markers:${missing}"
  grep -q 'strict-markers' "$PROJECT/pyproject.toml" 2>/dev/null \
    && note "--strict-markers present" || flag "--strict-markers NOT in addopts (SPEC §3)"
else
  flag "no pyproject.toml"
fi

# ── 2. Hooks (SPEC §4) ────────────────────────────────────────────────────────
echo "── hooks (SPEC §4) ──"
for h in pre-commit pre-push; do
  if [[ -f "$PROJECT/hooks/$h" ]]; then
    if [[ -f "$TOOLKIT/hooks/$h" ]] && cmp -s "$PROJECT/hooks/$h" "$TOOLKIT/hooks/$h"; then
      note "$h matches toolkit base"
    else
      flag "$h is bespoke ($(wc -l <"$PROJECT/hooks/$h" | tr -d ' ') lines) — reconcile onto base + ralph_extras seam"
    fi
  else
    flag "$h missing"
  fi
done
[[ -f "$PROJECT/hooks/ralph_extras.sh" ]] && note "ralph_extras.sh present (Ralph extension seam)" || true

# ── 3. hpc/ substrate (toolkit-core present? project-ahead extras?) ───────────
echo "── hpc/ substrate ──"
if [[ -d "$PROJECT/hpc" ]]; then
  for f in ci_pr.sh config.sh post_pr_status.py push.sh submit.sh queue_depth.sh; do
    # Mac-to-cluster code-push scripts (ci_pr.sh, push.sh) are deprecated (operator ruling
    # 2026-12-18): no longer required, and from 2027-01-08 no longer installed.
    if [[ -f "$T_BIN/lib_deprecation.sh" ]] && ( . "$T_BIN/lib_deprecation.sh"; hpc_code_push_is_deprecated "$f" ); then
      if ( . "$T_BIN/lib_deprecation.sh"; hpc_code_push_removed ); then
        [[ -f "$PROJECT/hpc/$f" ]] && flag "hpc/$f is a deprecated Mac-to-cluster code push, removed 2027-01-08 — delete it; use hpc/ci_from_github.sh on a login node" || true
      else
        [[ -f "$PROJECT/hpc/$f" ]] && note "has $f (DEPRECATED Mac-to-cluster code push; removal 2027-01-08; replacement hpc/ci_from_github.sh)" \
          || note "no hpc/$f (deprecated Mac-to-cluster code push; not required)"
      fi
      continue
    fi
    [[ -f "$PROJECT/hpc/$f" ]] && note "has $f" || flag "missing hpc/$f"
  done
  # project-ahead extras = files in project hpc/ that the toolkit bin/ does not ship
  for f in "$PROJECT"/hpc/*; do
    b="$(basename "$f")"; [[ "$b" == *.pyc || "$b" == __pycache__ ]] && continue
    base="${b%.template}"
    [[ -e "$T_BIN/$b" || -e "$T_BIN/${base}.template" ]] || ahead "hpc/$b not in toolkit (promote-up candidate?)"
  done
else
  flag "no hpc/ — this is a fresh install, use install.sh not upgrade"
fi

# ── 4. CI pattern (A vs A′) ───────────────────────────────────────────────────
echo "── CI pattern ──"
if compgen -G "$PROJECT/.github/workflows/*.y*ml" >/dev/null 2>&1; then
  flag "GitHub Actions still present ($(ls "$PROJECT"/.github/workflows/*.y*ml | xargs -n1 basename | tr '\n' ' ')) — A′ disables Actions; archive to .github/workflows-archived/"
fi
[[ -f "$PROJECT/hpc/ci_pr.sh" ]] && note "hpc/ci_pr.sh present (Pattern A′ driver)" || true

# ── 5. Conformance specs ──────────────────────────────────────────────────────
echo "── conformance ──"
if compgen -G "$PROJECT/specs/infrastructure/SPEC_*.md" >/dev/null 2>&1; then
  note "specs/infrastructure/ present: $(ls "$PROJECT"/specs/infrastructure/SPEC_*.md | xargs -n1 basename | tr '\n' ' ')"
  grep -rqls 'conformance:' "$PROJECT"/specs/infrastructure/ 2>/dev/null \
    && note "carries a conformance: profile" || flag "no conformance: profile (SPEC §14)"
else
  flag "no specs/infrastructure/ instantiation"
fi

echo "════════════════════════════════════════════════════════════════════"
echo "  ${divergences} divergence(s) from the current contract."
echo "════════════════════════════════════════════════════════════════════"

if ! $ARCHIVE; then
  [[ $divergences -eq 0 ]] && { echo "Conformant — nothing to do."; exit 0; }
  cat <<EOF

Read-only assessment. To proceed with the §10 migration:
  1. Re-run with --archive to move legacy CI aside (then install.sh can run clean), OR
  2. Reconcile in place: adopt missing markers/--strict-markers, fold bespoke hooks onto
     base + ralph_extras seam, disable Actions, add a conformance: profile.
  Run a 1–2 week parity window (old + new CI on the same SHAs) before flipping the
  required check to hpc-ci. Promote any '↑' extras UP into the toolkit first so they
  are not lost.
EOF
  exit 3
fi

# ── --archive (MUTATING) ──────────────────────────────────────────────────────
TS="$(date +%Y%m%d-%H%M%S 2>/dev/null || echo manual)"
echo
echo "==> --archive: moving legacy CI aside (§10 archive-don't-delete)"
if compgen -G "$PROJECT/.github/workflows/*" >/dev/null 2>&1; then
  mkdir -p "$PROJECT/.github/workflows-archived"
  git -C "$PROJECT" mv .github/workflows/* .github/workflows-archived/ 2>/dev/null \
    || mv "$PROJECT"/.github/workflows/* "$PROJECT/.github/workflows-archived/"
  echo "  archived .github/workflows/ → .github/workflows-archived/"
fi
for d in hpc hooks; do
  [[ -d "$PROJECT/$d" ]] && { mv "$PROJECT/$d" "$PROJECT/${d}.pre-toolkit-${TS}"; echo "  moved $d/ → ${d}.pre-toolkit-${TS}/"; }
done
cat <<EOF

Archived. Next:
  bash "${T_BIN%/bin}/install.sh" "$PROJECT" --gh-repo <owner/repo> --conda-env <env> --python-pkg <pkg>
  then reconcile: copy forward project-specific logic from the .pre-toolkit-* dirs,
  re-add any '↑' extras, run the parity window. Disable Actions repo-wide once green.
EOF
