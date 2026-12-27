#!/usr/bin/env bash
# backup-claude-infra.sh — write a verified, restore-tested archival bundle of this repo.
#
# Usage: backup-claude-infra.sh [--dry-run] [--dirty-ok] [--bundle-dir DIR]
#                              [--keep N] [--keep-monthly N] [--no-restore-test]
#                              [--repo PATH] [--help]
#
# ── One private remote, and nothing else ─────────────────────────────────────
#
# claude-infra is the operator's private ~/.claude config (~/.claude/CLAUDE.md is a
# symlink INTO this repo), not merely tooling. Until 2026-11-03 it was local-only.
# Operator rulings, 2026-11-03 (verbatim): "Narrow the ban to a single allowlisted
# URL." / "You add the remote yourself with !; Claude may only run git push origin
# main, after checking the configured URLs." The one remote is named in
# bin/claude_infra_remote.conf (ALLOWED_REMOTE_NAME / ALLOWED_REMOTE_URL, a PRIVATE
# GitHub repo). Pushes to it go through the fail-closed gate hooks/claude-infra-pre-push
# (installed by bin/install_claude_infra_hooks.sh) and, for Claude, through
# bin/guard_bash_exfil.py. See docs/claude-infra-remote.md.
#
# This script still does NOT push anywhere, and MUST NOT be extended to: the
# allowlisted remote is reached only by the operator or by the guarded
# `git push origin main`. An earlier revision tried to push to bare repos on RIS
# and CHPC; that stays refused. Backup here means ONE thing: a self-contained bundle
# on physical media you control. A bundle carries ALL refs and history — never use
# one to seed the remote (pre-rewrite bundles contain data purged since).
#
# ── What this checks, and why each check exists ───────────────────────────────
#
# 1. Remote invariant. No remote, or exactly the allowlisted origin with the
#    allowlisted URL (fetch and push), is OK; anything else warns
#    (REMOTE_STATE=none|allowlisted|unexpected).
#
# 2. Never commits. There is no pre-commit hook here, so a human reading a diff is
#    the only thing keeping this repo credential-free; auto-committing would delete
#    that review. Dirty tree => hard refuse (exit 14) listing what is uncovered;
#    --dirty-ok bundles committed refs only. Compare tools/sync_sandbox.sh, which
#    DOES auto-commit — right for a sandbox driver, wrong here.
#
# 3. Secret gate with a baseline (.gitleaksignore). A bundle is a full copy of
#    history bound for portable media, so the review that governs a push governs
#    this. Four permanent, read-and-verified false positives are baselined;
#    without that the gate would fail every run, and a gate that always goes red
#    is one you learn to skip.
#
# 4. Repo integrity BEFORE bundling (git fsck). Otherwise a corrupt repo is
#    faithfully preserved as a corrupt bundle and you find out when you need it.
#
# 5. Bundle, verify, and RESTORE-TEST. `git bundle verify` checks integrity and
#    prerequisites; it does NOT prove a clone works end to end. At this repo's
#    size an actual clone-to-temp costs nothing and converts a hypothesis into a
#    fact. A SHA-256 sidecar is written so bit-rot on idle media is detectable.
#
# 6. Off-disk check. A bundle on the repo's own volume does not survive the
#    failure it exists for, so devices are compared and reported as OFF_DISK.
#
# 7. Retention with TEMPORAL depth. Count-based pruning alone means five runs in
#    one afternoon erase all older history — no defence against silent corruption
#    or an unwanted history rewrite discovered later. Keeps the last N runs PLUS
#    the newest bundle of each of the last M months.
#
# Deliberately NOT scheduled (no launchd/cron). Restore with `git clone <bundle> <dir>`.

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────

DRY_RUN=false
DIRTY_OK=false
RESTORE_TEST=true
REPO=""
# External, FileVault-encrypted, and deliberately NOT a Time Machine destination:
# a bundle stored on a TM target shares a failure domain with the TM history it is
# supposed to be independent of.
BUNDLE_DIR="${CLAUDE_INFRA_BUNDLE_DIR:-}"   # a site value: no default
KEEP=5
KEEP_MONTHLY=12

# ── Helpers ───────────────────────────────────────────────────────────────────

# Bound a command's wall-clock. Same shape as bin/worktree-land.sh:217 (DRY —
# macOS ships neither timeout nor gtimeout, so the no-op fallback is realistic).
_bounded() {
    local _secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then timeout "$_secs" "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$_secs" "$@"
    else "$@"; fi
}

_run() {
    if $DRY_RUN; then echo "   [DRY-RUN] $*"; return 0; fi
    "$@"
}

_die() { echo "ERROR: $*" >&2; exit 2; }

# ── Argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)          DRY_RUN=true ;;
        --dirty-ok)         DIRTY_OK=true ;;
        --no-restore-test)  RESTORE_TEST=false ;;
        --bundle-dir)       [[ -n "${2:-}" ]] || _die "--bundle-dir requires an argument"
                            BUNDLE_DIR="$2"; shift ;;
        --keep)             [[ -n "${2:-}" ]] || _die "--keep requires an argument"
                            KEEP="$2"; shift ;;
        --keep-monthly)     [[ -n "${2:-}" ]] || _die "--keep-monthly requires an argument"
                            KEEP_MONTHLY="$2"; shift ;;
        --repo)             [[ -n "${2:-}" ]] || _die "--repo requires an argument"
                            REPO="$2"; shift ;;
        -h|--help)          sed -n '2,/^set -euo/s/^# \?//p' "$0"; exit 0 ;;
        *)                  _die "Unknown argument: $1" ;;
    esac
    shift
done

[[ "$KEEP" =~ ^[0-9]+$ ]]         || _die "--keep must be a non-negative integer, got: $KEEP"
[[ "$KEEP_MONTHLY" =~ ^[0-9]+$ ]] || _die "--keep-monthly must be a non-negative integer, got: $KEEP_MONTHLY"

# Default the repo to the one containing this script, so cwd never matters.
if [[ -z "$REPO" ]]; then
    _self="${BASH_SOURCE[0]}"
    while [[ -L "$_self" ]]; do _self="$(readlink "$_self")"; done
    REPO="$(cd "$(dirname "$_self")/.." && pwd)"
fi
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || _die "Not a git repository: $REPO"

BRANCH="$(git -C "$REPO" symbolic-ref --quiet --short HEAD 2>/dev/null || echo DETACHED)"
HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)"
REPO_NAME="$(basename "$REPO")"

# The allowlisted remote: one tracked file, also read by the guard and the pre-push gate.
_me="${BASH_SOURCE[0]}"
while [[ -L "$_me" ]]; do _me="$(readlink "$_me")"; done
REMOTE_CONF="$(cd "$(dirname "$_me")" && pwd)/claude_infra_remote.conf"
ALLOWED_REMOTE_NAME="$(sed -n 's/^ALLOWED_REMOTE_NAME=//p' "$REMOTE_CONF" 2>/dev/null || true)"
ALLOWED_REMOTE_URL="$(sed -n 's/^ALLOWED_REMOTE_URL=//p' "$REMOTE_CONF" 2>/dev/null || true)"

echo "━━ backup: ${REPO_NAME} (bundle, no push) ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "   Repo:    $REPO"
echo "   HEAD:    ${HEAD_SHA:0:8} on ${BRANCH}"
: "${BUNDLE_DIR:?set CLAUDE_INFRA_BUNDLE_DIR or pass --bundle-dir}"
echo "   Bundles: $BUNDLE_DIR (keep $KEEP + ${KEEP_MONTHLY} monthly)"
$DRY_RUN && echo "   Mode:    DRY RUN"
echo ""

# ── Phase 0 — the destination volume must actually be mounted ─────────────────
# macOS footgun: if /Volumes/<X> is NOT mounted, `mkdir -p /Volumes/<X>/…` happily
# creates a real directory on the BOOT disk at the mountpoint path. The bundle then
# looks correctly placed, is not on the external drive at all, and silently blocks
# the volume from mounting there later. Refuse instead.

echo "==> Phase 0: destination volume"
case "$BUNDLE_DIR" in
    /Volumes/*)
        _vol="${BUNDLE_DIR#/Volumes/}"; _vol="/Volumes/${_vol%%/*}"
        if /sbin/mount | grep -q " on ${_vol} "; then
            echo "   [OK] ${_vol} is mounted"
        else
            echo "   [FAIL] ${_vol} is NOT mounted." >&2
            echo "          Writing there would silently create a directory on the BOOT" >&2
            echo "          disk at the mountpoint path — a bundle that looks right and" >&2
            echo "          is not on the drive. Mount the volume and re-run, or pass" >&2
            echo "          --bundle-dir <path>." >&2
            echo "" >&2
            echo "RESULT=refused"; echo "REFUSE=volume_not_mounted"; echo "VOLUME=${_vol}"
            exit 15
        fi ;;
    *)  echo "   [OK] not a /Volumes path — no mount check needed" ;;
esac
echo ""

# ── Phase 1 — the remote invariant ────────────────────────────────────────────
# None, or exactly the allowlisted remote with the allowlisted URL for fetch AND
# push (pushurl / pushInsteadOf rewrites show up in `get-url --push --all`).

echo "==> Phase 1: remote invariant (allowlist: ${ALLOWED_REMOTE_NAME:-?} → ${ALLOWED_REMOTE_URL:-?})"
REMOTE_COUNT="$(git -C "$REPO" remote | grep -c . || true)"
REMOTE_STATE=unexpected
if [[ "$REMOTE_COUNT" -eq 0 ]]; then
    REMOTE_STATE=none
    echo "   [OK] no remotes configured"
elif [[ "$REMOTE_COUNT" -eq 1 && -n "$ALLOWED_REMOTE_URL" ]] \
     && [[ "$(git -C "$REPO" remote)" == "$ALLOWED_REMOTE_NAME" ]] \
     && [[ "$(git -C "$REPO" remote get-url --all "$ALLOWED_REMOTE_NAME" 2>/dev/null)" == "$ALLOWED_REMOTE_URL" ]] \
     && [[ "$(git -C "$REPO" remote get-url --push --all "$ALLOWED_REMOTE_NAME" 2>/dev/null)" == "$ALLOWED_REMOTE_URL" ]]; then
    REMOTE_STATE=allowlisted
    echo "   [OK] only the allowlisted remote is configured"
else
    echo "   [WARN] remotes differ from the allowlist in $REMOTE_CONF:" >&2
    git -C "$REPO" remote -v | sed 's/^/      /' >&2
    echo "      Only the operator changes remotes (with \`!\`); review before any push." >&2
fi
echo ""

# ── Phase 2 — refuse to back up an unreviewed tree ────────────────────────────

echo "==> Phase 2: working tree"
DIRTY_COUNT="$(git -C "$REPO" status --porcelain | wc -l | tr -d ' ')"
if [[ "$DIRTY_COUNT" -gt 0 ]]; then
    echo "   [WARN] $DIRTY_COUNT uncommitted path(s) — these are NOT in the bundle:" >&2
    git -C "$REPO" status --porcelain | sed 's/^/      /' >&2
    if ! $DIRTY_OK; then
        echo "" >&2
        echo "   REFUSING. This script never commits: there is no pre-commit hook here," >&2
        echo "   so a human reading the diff is the only thing keeping this repo" >&2
        echo "   credential-free. Commit or stash, then re-run. To bundle committed" >&2
        echo "   history anyway and accept the gap, pass --dirty-ok." >&2
        echo "" >&2
        echo "RESULT=refused"; echo "REFUSE=dirty"; echo "DIRTY_COUNT=$DIRTY_COUNT"
        exit 14
    fi
    echo "   [OK] --dirty-ok: bundling committed refs only"
else
    echo "   [OK] clean"
fi
echo ""

# ── Phase 3 — secret gate ─────────────────────────────────────────────────────

echo "==> Phase 3: secret scan"
SECRET_SCAN=unavailable
if command -v gitleaks >/dev/null 2>&1; then
    if _bounded 120 gitleaks detect --source "$REPO" --redact --no-banner >/dev/null 2>&1; then
        SECRET_SCAN=clean
        echo "   [OK] gitleaks clean (baseline: .gitleaksignore)"
    else
        SECRET_SCAN=dirty
        echo "   [FAIL] gitleaks reported findings not in the baseline." >&2
        echo "          Read them first:  gitleaks detect --source $REPO --redact" >&2
        echo "          A bundle is a full copy of history bound for portable media." >&2
        echo "          If a finding is real, do not create it. If it is a reviewed" >&2
        echo "          false positive, add its fingerprint to .gitleaksignore." >&2
        echo "" >&2
        echo "RESULT=refused"; echo "REFUSE=secret_detected"
        exit 23
    fi
else
    echo "   [WARN] gitleaks not installed — proceeding unscanned (brew install gitleaks)"
fi
echo ""

# ── Phase 4 — repo integrity before bundling ──────────────────────────────────

echo "==> Phase 4: repo integrity"
FSCK_RESULT=skipped
if $DRY_RUN; then
    echo "   [DRY-RUN] git fsck --no-dangling"
elif _bounded 300 git -C "$REPO" fsck --no-dangling --no-progress >/dev/null 2>&1; then
    FSCK_RESULT=clean
    echo "   [OK] git fsck clean"
else
    FSCK_RESULT=dirty
    echo "   [FAIL] git fsck reported problems — REFUSING to bundle a corrupt repo." >&2
    echo "          Inspect with:  git -C $REPO fsck --no-dangling" >&2
    echo "          Bundling now would faithfully preserve the corruption." >&2
    echo "" >&2
    echo "RESULT=refused"; echo "REFUSE=fsck_failed"
    exit 24
fi
echo ""

# ── Phase 5 — bundle, verify, restore-test, checksum ──────────────────────────

echo "==> Phase 5: archival bundle"
BUNDLE_RESULT=skipped
RESTORE_RESULT=skipped
_stamp="$(date -u +%Y%m%dT%H%M%SZ)"
BUNDLE_PATH="$BUNDLE_DIR/${REPO_NAME}-${_stamp}.bundle"
case "$BUNDLE_PATH" in
    "$REPO"/*) _die "refusing to write the bundle inside the repo it backs up: $BUNDLE_PATH" ;;
esac
_run mkdir -p "$BUNDLE_DIR"

# Same-volume check: compare devices, not paths.
OFF_DISK=unknown
if [[ -d "$BUNDLE_DIR" ]]; then
    _dev_repo="$(df -P "$REPO" 2>/dev/null | awk 'NR==2{print $1}')"
    _dev_bdir="$(df -P "$BUNDLE_DIR" 2>/dev/null | awk 'NR==2{print $1}')"
    if [[ -n "$_dev_repo" && -n "$_dev_bdir" ]]; then
        if [[ "$_dev_repo" == "$_dev_bdir" ]]; then OFF_DISK=no; else OFF_DISK=yes; fi
    fi
fi

if _run git -C "$REPO" bundle create "$BUNDLE_PATH" --all; then
    if $DRY_RUN; then
        BUNDLE_RESULT=dry-run
    elif _bounded 120 git -C "$REPO" bundle verify "$BUNDLE_PATH" >/dev/null 2>&1; then
        BUNDLE_RESULT=verified
        echo "   [OK] $BUNDLE_PATH ($(du -h "$BUNDLE_PATH" | cut -f1)) — verified"
    else
        BUNDLE_RESULT=unverified
        echo "   [FAIL] bundle written but FAILED verification — do not rely on it." >&2
    fi
fi

# Restore test: `verify` is not proof that a clone works. Clone to a temp dir and
# require the restored HEAD to equal this repo's HEAD.
if [[ "$BUNDLE_RESULT" == "verified" ]] && $RESTORE_TEST; then
    _tmp="$(mktemp -d)"
    trap 'rm -rf "$_tmp"' EXIT
    if _bounded 180 git clone --quiet "$BUNDLE_PATH" "$_tmp/restore" >/dev/null 2>&1; then
        _restored="$(git -C "$_tmp/restore" rev-parse HEAD 2>/dev/null || echo none)"
        if [[ "$_restored" == "$HEAD_SHA" ]]; then
            RESTORE_RESULT=passed
            echo "   [OK] restore test: clone reproduces HEAD ${HEAD_SHA:0:8}"
        else
            RESTORE_RESULT=head_mismatch
            echo "   [FAIL] restore test: clone HEAD ${_restored:0:8} != repo ${HEAD_SHA:0:8}" >&2
        fi
    else
        RESTORE_RESULT=clone_failed
        echo "   [FAIL] restore test: the bundle verified but would NOT clone." >&2
    fi
    rm -rf "$_tmp"; trap - EXIT
fi

# SHA-256 sidecar so bit-rot on idle media is detectable later.
CHECKSUM=none
if [[ "$BUNDLE_RESULT" == "verified" ]] && command -v shasum >/dev/null 2>&1; then
    if (cd "$BUNDLE_DIR" && shasum -a 256 "$(basename "$BUNDLE_PATH")" > "$(basename "$BUNDLE_PATH").sha256"); then
        CHECKSUM="$(cut -d' ' -f1 < "${BUNDLE_PATH}.sha256")"
        echo "   [OK] sha256 recorded: ${CHECKSUM:0:16}…"
    fi
fi

if [[ "$OFF_DISK" == "no" && "$BUNDLE_RESULT" == "verified" ]]; then
    echo "   [WARN] bundle is on the SAME VOLUME as the repo — it will not survive" >&2
    echo "          the disk failure it exists for. Use --bundle-dir on external media." >&2
fi
echo ""

# ── Phase 6 — retention: recent runs AND temporal depth ───────────────────────
# Newest-first (ISO-8601 stamps sort lexically == chronologically, so a touched
# mtime cannot mislead the prune; also avoids parsing `ls`, SC2012). Keeps the
# last KEEP runs, plus the newest bundle of each of the last KEEP_MONTHLY months.

echo "==> Phase 6: retention"
PRUNED=0
KEPT=0
if [[ "$BUNDLE_RESULT" == "verified" ]]; then
    _all=()
    for _b in "$BUNDLE_DIR/${REPO_NAME}"-*.bundle; do
        [[ -f "$_b" ]] && _all+=("$_b")
    done
    if [[ "${#_all[@]}" -gt 0 ]]; then
        IFS=$'\n' read -r -d '' -a _sorted < <(printf '%s\n' "${_all[@]}" | sort -r && printf '\0')
        _months_kept=" "
        _n_months=0
        _i=0
        for _b in "${_sorted[@]}"; do
            _base="${_b##*/}"; _st="${_base#"${REPO_NAME}"-}"; _st="${_st%.bundle}"
            _month="${_st:0:6}"
            _keep_this=false
            if [[ "$_i" -lt "$KEEP" ]]; then
                _keep_this=true
            elif [[ "$_months_kept" != *" $_month "* && "$_n_months" -lt "$KEEP_MONTHLY" ]]; then
                _keep_this=true   # newest surviving bundle of this month
            fi
            if $_keep_this; then
                KEPT=$((KEPT + 1))
                if [[ "$_months_kept" != *" $_month "* ]]; then
                    _months_kept="${_months_kept}${_month} "
                    _n_months=$((_n_months + 1))
                fi
            else
                _run rm -f "$_b" "${_b}.sha256"
                PRUNED=$((PRUNED + 1))
            fi
            _i=$((_i + 1))
        done
    fi
    echo "   [OK] kept $KEPT, pruned $PRUNED (last $KEEP runs + newest of up to $KEEP_MONTHLY months)"
else
    echo "   [SKIP] no verified bundle — nothing pruned"
fi
echo ""

# ── Summary ───────────────────────────────────────────────────────────────────

echo "━━ summary ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "REPO=$REPO"
echo "HEAD_SHA=$HEAD_SHA"
echo "BRANCH=$BRANCH"
echo "REMOTE_COUNT=$REMOTE_COUNT"
echo "REMOTE_STATE=$REMOTE_STATE"
echo "DIRTY_COUNT=$DIRTY_COUNT"
echo "SECRET_SCAN=$SECRET_SCAN"
echo "FSCK_RESULT=$FSCK_RESULT"
echo "BUNDLE_RESULT=$BUNDLE_RESULT"
echo "BUNDLE_PATH=$BUNDLE_PATH"
echo "RESTORE_RESULT=$RESTORE_RESULT"
echo "SHA256=$CHECKSUM"
echo "OFF_DISK=$OFF_DISK"
echo "BUNDLES_KEPT=$KEPT"
echo "BUNDLES_PRUNED=$PRUNED"

if $DRY_RUN; then echo "RESULT=dry_run"; exit 0; fi
if [[ "$BUNDLE_RESULT" != "verified" ]]; then
    echo "RESULT=failed"; echo "DETAIL=no verified bundle was written"; exit 1
fi
if $RESTORE_TEST && [[ "$RESTORE_RESULT" != "passed" ]]; then
    echo "RESULT=failed"
    echo "DETAIL=bundle verified but the restore test did not pass ($RESTORE_RESULT)"
    exit 1
fi
if [[ "$OFF_DISK" != "yes" ]]; then
    echo "RESULT=same_disk"
    echo "DETAIL=bundle verified, but on the repo's own volume — use external media"
    exit 0
fi
echo "RESULT=success"
exit 0
