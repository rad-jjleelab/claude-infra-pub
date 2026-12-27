#!/usr/bin/env bash
# install_project_hooks.sh — install fast, local-only pre-commit and pre-push hooks in a project.
#
# Usage:
#   install_project_hooks.sh --repo PATH --python /abs/path/to/env/python[.exe] [options]
#   install_project_hooks.sh --repo PATH --check
#   install_project_hooks.sh --repo PATH --uninstall
#
# Options:
#   --ruff PATH        ruff to call (default: the one beside --python, if there is one)
#   --gitleaks PATH    gitleaks to call (default: the one on PATH now, resolved to a real path)
#   --budget SECONDS   pre-push test budget; default 10, never above 60
#   --on-timeout MODE  allow (default) | block
#   --format           also run `ruff format --check` at commit (off by default)
#   --shadow-existing  proceed although <git dir>/hooks holds hooks that will stop running
#   --override-global  proceed although a global core.hooksPath will stop applying to this repo
#   --check            install nothing; exit 0 only when the install is present and current
#   --uninstall        unset core.hooksPath and the fasthooks.* settings of this clone
#
# What it does, in order:
#   1. Refuses a repository that carries claude-infra's push gate (hooks/claude-infra-pre-push):
#      that gate lives in .git/hooks, and core.hooksPath would switch it off. Use
#      bin/install_claude_infra_hooks.sh there.
#   2. Runs the fast tier of the hooks' own test harness (tests/test_fast_hooks.py, with
#      FAST_HOOKS_TIER=fast) with the --python given, and installs nothing unless it passes.
#      This happens on EVERY install; there is no flag to skip it. The fast tier starts no
#      process and stops itself after a hard 10 s. FAST_HOOKS_TIER=slow adds real git and real
#      tools (hard 60 s); the full harness is for CI. (FAST_HOOKS_IN_SELF_TEST=1 is set by the
#      harness itself so that the installer it tests does not start the harness again.)
#   3. Copies project-hooks/{pre-commit,pre-push,fast_hooks.py} into <git common dir>/fast-hooks
#      (shared by every worktree of the clone, never tracked) and writes a sha256 manifest.
#   4. Sets, in the clone's local git config, core.hooksPath to that directory and the absolute
#      tool paths the hooks call (fasthooks.python, fasthooks.ruff, fasthooks.gitleaks) with the
#      budget. No PATH lookup and no environment activation happens at hook time.
#   5. Runs the installed pre-commit once (nothing staged) and prints how long it took.
#
# The hooks open no connection: no cluster, no job submission, no API call. A project that
# wants cluster CI fires it itself; it is not a hook's job.
#
# Exit: 0 installed / current; 1 the self-test failed, or --check found the install stale;
#       2 unusable arguments or a refused repository.
set -euo pipefail

REPO=""; PY=""; RUFF=""; GITLEAKS=""; BUDGET="10"; ON_TIMEOUT="allow"; FORMAT="false"
CHECK=false; UNINSTALL=false; SHADOW=false; OVERRIDE_GLOBAL=false
_die() { echo "ERROR: $*" >&2; exit 2; }
_need() { [[ -n "${2:-}" ]] || _die "$1 requires an argument"; }
while [[ $# -gt 0 ]]; do
    case "$1" in
        --repo)       _need "$@"; REPO="$2"; shift ;;
        --python)     _need "$@"; PY="$2"; shift ;;
        --ruff)       _need "$@"; RUFF="$2"; shift ;;
        --gitleaks)   _need "$@"; GITLEAKS="$2"; shift ;;
        --budget)     _need "$@"; BUDGET="$2"; shift ;;
        --on-timeout) _need "$@"; ON_TIMEOUT="$2"; shift ;;
        --format)     FORMAT="true" ;;
        --shadow-existing) SHADOW=true ;;
        --override-global) OVERRIDE_GLOBAL=true ;;
        --check)      CHECK=true ;;
        --uninstall)  UNINSTALL=true ;;
        -h|--help)    sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"; exit 0 ;;
        *) _die "unknown argument: $1" ;;
    esac
    shift
done
[[ -n "$REPO" ]] || _die "--repo PATH is required"

_self="${BASH_SOURCE[0]}"
while [[ -L "$_self" ]]; do _self="$(readlink "$_self")"; done
SRC="$(cd "$(dirname "$_self")/.." && pwd -P)"
SRC_HOOKS="$SRC/project-hooks"
FILES="pre-commit pre-push fast_hooks.py"
for f in $FILES; do [[ -f "$SRC_HOOKS/$f" ]] || _die "missing source file: $SRC_HOOKS/$f"; done

# A path git and Windows programs both accept (C:/...), unchanged on macOS and Linux.
_native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
_sha() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
    else shasum -a 256 "$1" | awk '{print $1}'; fi
}

TOP="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" || _die "not a git repository: $REPO"
COMMON="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)"
DEST="$(_native "$COMMON/fast-hooks")"
MANIFEST="$DEST/fast-hooks.sha256"

_manifest() { for f in $FILES; do echo "$(_sha "$1/$f")  $f"; done; }

if $UNINSTALL; then
    cur="$(git -C "$REPO" config --local --get core.hooksPath 2>/dev/null || true)"
    if [[ "$cur" == "$DEST" ]]; then
        git -C "$REPO" config --local --unset core.hooksPath
        echo "   [OK]   core.hooksPath unset"
    elif [[ -n "$cur" ]]; then
        echo "   [NOTE] core.hooksPath=$cur is not this installer's; left alone"
    fi
    git -C "$REPO" config --local --remove-section fasthooks 2>/dev/null || true
    echo "   [OK]   fasthooks.* settings removed; $DEST left in place (delete it by hand if wanted)"
    exit 0
fi

if $CHECK; then
    stale=0
    cur="$(git -C "$REPO" config --local --get core.hooksPath 2>/dev/null || true)"
    if [[ "$cur" != "$DEST" ]]; then echo "   [STALE] core.hooksPath is '${cur}', not $DEST"; stale=1; fi
    for f in $FILES; do
        if [[ -f "$DEST/$f" ]] && cmp -s "$SRC_HOOKS/$f" "$DEST/$f"; then echo "   [OK]   $f is current"
        else echo "   [STALE] $f is missing or differs from project-hooks/$f"; stale=1; fi
    done
    for k in python ruff gitleaks; do
        v="$(git -C "$REPO" config --local --get "fasthooks.$k" 2>/dev/null || true)"
        if [[ -z "$v" ]]; then
            if [[ "$k" == python ]]; then echo "   [STALE] fasthooks.python is unset"; stale=1
            else echo "   [NOTE] fasthooks.$k is unset: that check is skipped at hook time"; fi
        elif [[ ! -f "$v" ]]; then echo "   [STALE] fasthooks.$k=$v does not exist"; stale=1
        else echo "   [OK]   fasthooks.$k=$v"; fi
    done
    exit "$stale"
fi

# ── 1. refusals ───────────────────────────────────────────────────────────────────────────────
if git -C "$REPO" ls-files --error-unmatch hooks/claude-infra-pre-push >/dev/null 2>&1; then
    _die "$TOP carries claude-infra's push gate; core.hooksPath would switch that gate off. Use bin/install_claude_infra_hooks.sh for it."
fi
[[ -n "$PY" ]] || _die "--python /abs/path/to/env/python is required"
[[ -f "$PY" ]] || _die "--python $PY does not exist"
PY="$(_native "$PY")"
case "$PY" in /*|[A-Za-z]:/*) ;; *) _die "--python must be an absolute path: $PY" ;; esac
"$PY" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' \
    || _die "$PY is not a working Python 3.9+"
case "$BUDGET" in ''|*[!0-9]*) _die "--budget must be a whole number of seconds" ;; esac
if [[ "$BUDGET" -gt 60 ]]; then echo "   [NOTE] budget $BUDGET s is above the ceiling; using 60"; BUDGET=60; fi
if [[ "$BUDGET" -lt 1 ]]; then BUDGET=1; fi
case "$ON_TIMEOUT" in allow|block) ;; *) _die "--on-timeout must be allow or block" ;; esac

cur_local="$(git -C "$REPO" config --local --get core.hooksPath 2>/dev/null || true)"
cur_any="$(git -C "$REPO" config --get core.hooksPath 2>/dev/null || true)"
if [[ -n "$cur_local" && "$cur_local" != "$DEST" ]]; then
    _die "this clone already sets core.hooksPath=$cur_local; unset it first if these hooks should replace it"
fi
if [[ -z "$cur_local" && -n "$cur_any" ]] && ! $OVERRIDE_GLOBAL; then
    _die "a global core.hooksPath ($cur_any) applies here and would stop applying to this repository; pass --override-global to accept that"
fi
old_hooks="$(for h in "$COMMON"/hooks/*; do
    [[ -f "$h" ]] || continue
    [[ "$h" == *.sample ]] && continue   # not `case`: bash 3.2 misparses it inside $( )
    basename "$h"
done)"
if [[ -n "$old_hooks" ]] && ! $SHADOW; then
    _die "hooks already in $COMMON/hooks would stop running: $(echo $old_hooks). Pass --shadow-existing to accept that"
fi

# ── tools, by absolute path ───────────────────────────────────────────────────────────────────
if [[ -z "$RUFF" ]]; then
    pydir="$(dirname "$PY")"
    for c in "$pydir/Scripts/ruff.exe" "$pydir/Library/bin/ruff.exe" "$pydir/ruff.exe" \
             "$pydir/ruff" "$pydir/bin/ruff"; do
        if [[ -f "$c" ]]; then RUFF="$c"; break; fi
    done
fi
if [[ -n "$RUFF" ]]; then
    [[ -f "$RUFF" ]] || _die "--ruff $RUFF does not exist"
    RUFF="$(_native "$RUFF")"
fi
if [[ -z "$GITLEAKS" ]]; then
    g="$(command -v gitleaks 2>/dev/null || true)"
    if [[ -n "$g" ]]; then
        GITLEAKS="$("$PY" -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$(_native "$g")")"
        [[ -f "$GITLEAKS" ]] || GITLEAKS="$(_native "$g").exe"
    fi
fi
if [[ -n "$GITLEAKS" ]]; then
    [[ -f "$GITLEAKS" ]] || _die "gitleaks path $GITLEAKS does not exist"
    GITLEAKS="$(_native "$GITLEAKS")"
fi

# ── 2. the harness, before anything is installed ──────────────────────────────────────────────
if [[ "${FAST_HOOKS_IN_SELF_TEST:-}" == "1" ]]; then
    echo "   [NOTE] running inside the harness: self-test not started again"
else
    echo "── self-test: $PY tests/test_fast_hooks.py ──"
    t0=$(date +%s)
    # The fast tier only: the hook logic against a fake git, with a hard 10 s limit that the
    # harness enforces itself. The slow and comprehensive tiers are run on demand and in CI.
    if ! FAST_HOOKS_IN_SELF_TEST=1 FAST_HOOKS_TIER=fast "$PY" -I "$SRC/tests/test_fast_hooks.py"; then
        echo "⛔ self-test FAILED — nothing was installed." >&2
        exit 1
    fi
    echo "   [OK]   self-test passed ($(( $(date +%s) - t0 )) s)"
fi

# ── 3. copy ───────────────────────────────────────────────────────────────────────────────────
mkdir -p "$DEST"
for f in $FILES; do
    cp "$SRC_HOOKS/$f" "$DEST/$f.tmp.$$"
    chmod 755 "$DEST/$f.tmp.$$"
    mv -f "$DEST/$f.tmp.$$" "$DEST/$f"
    echo "   [NEW]  $f ← project-hooks/$f"
done
_manifest "$DEST" > "$MANIFEST.tmp.$$" && mv -f "$MANIFEST.tmp.$$" "$MANIFEST"

# ── 4. settings ───────────────────────────────────────────────────────────────────────────────
_set() { git -C "$REPO" config --local "$1" "$2"; echo "   [SET]  $1=$2"; }
_unset() { git -C "$REPO" config --local --unset "$1" 2>/dev/null || true; }
_set core.hooksPath "$DEST"
_set fasthooks.python "$PY"
if [[ -n "$RUFF" ]]; then _set fasthooks.ruff "$RUFF"
else _unset fasthooks.ruff; echo "   [WARN] no ruff beside $PY and no --ruff: lint will be SKIPPED at commit"; fi
if [[ -n "$GITLEAKS" ]]; then _set fasthooks.gitleaks "$GITLEAKS"
else _unset fasthooks.gitleaks; echo "   [WARN] gitleaks not found: the secret scan will be SKIPPED at commit"; fi
_set fasthooks.budget "$BUDGET"
_set fasthooks.onTimeout "$ON_TIMEOUT"
_set fasthooks.format "$FORMAT"
if [[ -n "$old_hooks" ]]; then echo "   [WARN] no longer run: $COMMON/hooks/{$(echo $old_hooks | tr ' ' ',')}"; fi

# ── 5. smoke ──────────────────────────────────────────────────────────────────────────────────
t0=$(date +%s)
if (cd "$TOP" && sh "$DEST/pre-commit"); then
    echo "   [OK]   installed pre-commit runs ($(( $(date +%s) - t0 )) s with nothing staged)"
else
    echo "⛔ the installed pre-commit failed its first run; see the message above." >&2
    exit 1
fi
echo "✓ fast hooks installed in $DEST"
exit 0
