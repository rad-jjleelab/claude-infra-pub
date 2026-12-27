#!/usr/bin/env bash
# install_claude_infra_hooks.sh — install claude-infra's push gate, its pinned policy, and the
# commit-msg hook. OPERATOR STEP: bin/guard_bash_exfil.py refuses to let Claude run this script
# (only --check and --help), because installing is what decides which gate and which waivers the
# one allowed push passes through.
#
# Usage: install_claude_infra_hooks.sh [--repo PATH] [--check] [--help]
#
# Copies (byte-for-byte; never symlinks) into <git-common-dir>/hooks/:
#   hooks/claude-infra-pre-push        → pre-push
#   hooks/claude-infra-commit-msg      → commit-msg
#   hooks/claude-infra-gitleaks.toml   → claude-infra-gitleaks.toml   (the gate's gitleaks config)
#   hooks/claude-infra-gate.allow      → claude-infra-gate.allow      (the gate's reviewed waivers)
#   bin/claude_infra_remote.conf       → claude_infra_remote.conf     (the allowlisted remote)
# and writes claude-infra-gate.sha256, a manifest of `<sha256>  <name>` lines pinning all five, plus
# `dispatcher:_dispatch` / `dispatcher:pre-push` when core.hooksPath is the global dispatcher, plus
# `tool:<name>=<absolute path>` for gh, gitleaks and ssh as found on the operator's PATH at install
# time (realpath). The gate runs only those pinned binaries and refuses if one changes (re-run this
# installer after `brew upgrade gh gitleaks`, having reviewed the new versions).
# The installed gate reads its policy ONLY from that directory and refuses on any pin mismatch;
# the Bash guard allows `git push [-u] origin <allowed branch>` only while every pin still matches. A differing file
# already in place is kept as <name>.bak-<UTC stamp>. Idempotent. --check installs nothing and
# exits 0 only when every file is current and every pin matches.
#
# WHY pinned copies (fix round 1, 2026-11-04): the first build compared the installed gate with
# the TRACKED file and read its waivers from the pushed commit, so ordinary Bash calls (sed -i on
# hooks/claude-infra-pre-push, then this installer; or a pushed `email .*` waiver) neutered the
# gate before the one allowed push. Now tracked edits change nothing that runs until the operator
# re-installs.
#
# Operator rulings, 2026-11-03 (verbatim): "5. Add a pre-push gate that refuses unless the target
# is the one allowlisted private repo and gitleaks passes." / "You add the remote yourself with !;
# Claude may only run git push origin main, after checking the configured URLs."
#
# Hook dispatch on this Mac: the global core.hooksPath (~/.config/git/hooks/_dispatch) chains to
# "$(git rev-parse --git-dir)/hooks/<name>" when that file is executable. From the PRIMARY checkout
# that is .git/hooks, so the gate runs. From a LINKED WORKTREE --git-dir is .git/worktrees/<n>,
# which has no hooks, so a push or commit there skips both hooks. The Bash guard therefore allows
# Claude's push only from the primary checkout; the operator should push from there too.
set -euo pipefail

CHECK=false
REPO=""
_die() { echo "ERROR: $*" >&2; exit 2; }
while [[ $# -gt 0 ]]; do
    case "$1" in
        --check) CHECK=true ;;
        --repo)  [[ -n "${2:-}" ]] || _die "--repo requires an argument"; REPO="$2"; shift ;;
        -h|--help) sed -n '2,/^set -euo/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        *) _die "unknown argument: $1" ;;
    esac
    shift
done

_self="${BASH_SOURCE[0]}"
while [[ -L "$_self" ]]; do _self="$(readlink "$_self")"; done
SRC="$(cd "$(dirname "$_self")/.." && pwd -P)"
[[ -n "$REPO" ]] || REPO="$SRC"
COMMON="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    || _die "not a git repository: $REPO"
HOOKS="$COMMON/hooks"
MANIFEST="$HOOKS/claude-infra-gate.sha256"
_sha() { shasum -a 256 "$1" | awk '{print $1}'; }

pairs=("hooks/claude-infra-pre-push:pre-push" "hooks/claude-infra-commit-msg:commit-msg"
       "hooks/claude-infra-gitleaks.toml:claude-infra-gitleaks.toml"
       "hooks/claude-infra-gate.allow:claude-infra-gate.allow"
       "bin/claude_infra_remote.conf:claude_infra_remote.conf")
stale=0
for p in "${pairs[@]}"; do
    src="$SRC/${p%%:*}"; name="${p##*:}"; dst="$HOOKS/$name"
    [[ -f "$src" ]] || _die "missing tracked file: $src"
    mode=644; case "$name" in pre-push|commit-msg) mode=755 ;; esac
    if [[ -f "$dst" && ! -L "$dst" ]] && cmp -s "$src" "$dst" \
            && { [[ "$mode" != 755 ]] || [[ -x "$dst" ]]; }; then
        echo "   [OK]   $name is current"
        continue
    fi
    stale=1
    if $CHECK; then
        echo "   [STALE] $name is missing or differs from ${p%%:*}"
        continue
    fi
    mkdir -p "$HOOKS"
    if [[ -e "$dst" || -L "$dst" ]]; then
        bak="$dst.bak-$(date -u +%Y%m%dT%H%M%SZ)"
        cp -P -p "$dst" "$bak"
        echo "   [BAK]  previous $name kept as $(basename "$bak")"
    fi
    cp "$src" "$dst.tmp.$$" && chmod "$mode" "$dst.tmp.$$" && mv -f "$dst.tmp.$$" "$dst"
    echo "   [NEW]  installed $name ← ${p%%:*}"
done

# The global dispatcher: git runs it instead of .git/hooks when core.hooksPath points at it, and it
# must chain to <git-dir>/hooks/<name>; a no-op dispatcher would skip the gate silently.
dispatch_lines=""
hp="$(git -C "$REPO" config --get core.hooksPath 2>/dev/null || true)"
if [[ -z "$hp" ]]; then
    echo "   [OK]   no global hooks dispatcher (core.hooksPath unset): git runs .git/hooks directly"
else
    hp_real="$(cd "${hp/#\~/$HOME}" 2>/dev/null && pwd -P || true)"
    gd_real="$(cd "$HOME/.config/git/hooks" 2>/dev/null && pwd -P || true)"
    if [[ -n "$hp_real" && "$hp_real" == "$gd_real" && -f "$hp_real/_dispatch" ]]; then
        if grep -q 'rev-parse --git-dir' "$hp_real/_dispatch"; then
            echo "   [OK]   global dispatcher $hp_real/_dispatch chains to <git-dir>/hooks/<name>"
        else
            echo "   [WARN] global dispatcher $hp_real/_dispatch does not visibly chain to <git-dir>/hooks"
        fi
        pp="$hp_real/pre-push"
        if [[ -L "$pp" ]]; then
            t="$(readlink "$pp")"; [[ "$t" == /* ]] || t="$hp_real/$t"; pp="$t"
        fi
        dispatch_lines="$(_sha "$hp_real/_dispatch")  dispatcher:_dispatch"
        if [[ -f "$pp" ]]; then
            dispatch_lines+=$'\n'"$(_sha "$pp")  dispatcher:pre-push"
        fi
    else
        echo "   [WARN] core.hooksPath=$hp is not the global dispatcher; the Bash guard refuses the push"
    fi
fi

# The programs the installed gate runs (fix round 2, D6): pinned by absolute path and sha256, so a
# shim earlier on PATH (~/.local/bin, a conda env, /opt/homebrew/bin) is never what the gate trusts.
# The gate's interpreter is its absolute shebang (/usr/bin/python3 -I) and git is /usr/bin/git.
tool_lines=""
for t in gh gitleaks ssh; do
    tp="$(command -v "$t" 2>/dev/null || true)"
    if [[ "$tp" == /* ]]; then
        tp="$(/usr/bin/python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$tp")"
        tool_lines+="$(_sha "$tp")  tool:$t=$tp"$'\n'
        echo "   [PIN]  $t → $tp"
    else
        echo "   [WARN] $t not on PATH — not pinned; the installed gate refuses every push"
    fi
done
want_manifest="$(
    for p in "${pairs[@]}"; do
        name="${p##*:}"
        if [[ -f "$HOOKS/$name" ]]; then echo "$(_sha "$HOOKS/$name")  $name"; fi
    done
    if [[ -n "$dispatch_lines" ]]; then printf '%s\n' "$dispatch_lines"; fi
    if [[ -n "$tool_lines" ]]; then printf '%s' "$tool_lines"; fi
)"
if [[ -f "$MANIFEST" ]] && [[ "$(cat "$MANIFEST")" == "$want_manifest" ]] && [[ $stale -eq 0 ]]; then
    echo "   [OK]   manifest claude-infra-gate.sha256 matches"
elif $CHECK; then
    echo "   [STALE] manifest claude-infra-gate.sha256 is missing or does not match the installed files"
    stale=1
else
    printf '%s\n' "$want_manifest" > "$MANIFEST.tmp.$$" && chmod 644 "$MANIFEST.tmp.$$" \
        && mv -f "$MANIFEST.tmp.$$" "$MANIFEST"
    echo "   [NEW]  manifest claude-infra-gate.sha256 written"
fi

if $CHECK; then
    exit "$stale"
fi

# Advisory checks: the gate itself refuses when these are missing, so warn now, not at push time.
[[ -x /usr/bin/python3 ]] || echo "   [WARN] /usr/bin/python3 missing — the gate cannot run (every push refuses)"
command -v gitleaks >/dev/null 2>&1 || echo "   [WARN] gitleaks not on PATH — the gate refuses every push (brew install gitleaks)"
command -v gh       >/dev/null 2>&1 || echo "   [WARN] gh not on PATH — the gate cannot prove the repo is private and refuses"
echo "   [NOTE] hooks live in $HOOKS: a push from a linked worktree does not reach them through"
echo "          the global dispatcher; push claude-infra from its primary checkout only."
exit 0
