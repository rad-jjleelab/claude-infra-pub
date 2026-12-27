#!/bin/bash
# sync-sandbox.sh — host-side stager for the Path A′ devcontainer sandbox.
#
# Invoked as the devcontainer `initializeCommand`. Builds `.host-configs/`
# from the host's dotfolders + a sanitized conda-env export so the
# read-only `/host-configs/` bind-mount inside the container sees current
# config without baking secrets into the image.
#
# PROJECT-AGNOSTIC (ralph-toolkit): per-project values come from
# hpc/ralph.conf (DOTFOLDER_BASENAME, CONDA_ENV_NAME, AUX_PROJECTS_GLOB,
# PACKAGE_NAME). Project-specific *data* staging (e.g. a reference
# subject's raw inputs) lives in the optional overlay
# `.devcontainer/sync-sandbox-extras.sh`, sourced near the end if the
# operator has pinned it (see step 7) — the toolkit core never hardcodes a
# cohort or subject id.
#
# See ~/.claude/docs/ralph-toolkit-reference.md and
# specs/ralph_wiggum/sandbox.md.
#
# ~/.claude is staged from an ALLOWLIST (2026-11-03). Operator rulings, verbatim:
# "Secrets such as Claude account information and account-related keys must never
# leave this MacBook." / "3. Fix sync-sandbox.sh, the cause of exposure 2." The
# earlier `rsync -a --delete ~/.claude/ .host-configs/.claude/` copied prompt
# history, session transcripts, settings and telemetry into every Ralph project's
# .host-configs/, and a copy reached RIS world-readable. It also staged the
# toolkit entries (CLAUDE.md, commands/, skills/ …) as symlinks to host paths,
# which dangle inside the container. Now: only CLAUDE_STAGE_ITEMS are copied,
# symlinks dereferenced; account state is refused even if an override names it;
# settings.json is reduced to model/theme/permissions; .host-configs/ is mode
# 700 (files 600); and the script refuses unless git itself confirms
# .host-configs/ is ignored, the host is macOS, and the project is not on a
# network or cluster mount (".host-configs should only be used with Ralph Wiggum
# sandboxes in this macOS" — operator, 2026-11-03).
#
# Fix round 2 (adversarial review, 2026-11-04):
#   - D8: the script parses under macOS /bin/bash 3.2 again (its shebang, and what
#     `initializeCommand: ./sync-sandbox.sh` runs). All Python lives in ONE helper
#     written by a top-level quoted heredoc to a private temp file — never inside
#     $(…), where bash 3.2 mis-parses a backtick.
#   - D7: DOTFOLDER_BASENAME (or `.${PROJECT_NAME}`, its default) comes from the
#     agent-authorable hpc/ralph.conf, so it must be one `.name` component that is not
#     .claude/.ssh/.config/.gnupg/.aws/… (case-insensitively) and does not resolve into
#     them, to HOME, or to an ancestor; its tree may not hold a symlink into them.
#   - D11: .devcontainer/sync-sandbox-extras.sh (agent-authorable) is sourced only when
#     the operator has pinned it: a line `<sha256>  <absolute path>` in
#     ~/.config/ralph/overlays.sha256 (outside every project; see
#     docs/ralph-toolkit-reference.md). Unpinned or changed → refuse.
#   - D15: a file in a staged tree that is a HARD LINK to Claude account state refuses.
#   - After every copy step and after the overlay, a scan of ALL of .host-configs
#     refuses (and removes the staging) on account-state names, key files, hard links
#     to account state, or symlinks into ~/.claude, ~/.ssh, ~/.config, ~/.gnupg.
# Tests: claude-infra tests/test_sync_sandbox.sh (run under /bin/bash).

# Exit immediately if any command fails
set -e
umask 077

_refuse() { echo "⛔ sync-sandbox: $*" >&2; echo "REFUSE=$1" >&2; exit 3; }

# ─── the Python helper (one file, one quoted top-level heredoc) ──────────────
_SS_PY="$(mktemp "${TMPDIR:-/tmp}/sync-sandbox-helper.XXXXXX")" \
    || _refuse tmp_failed "could not create a private temp file."
trap 'rm -f "$_SS_PY"' EXIT
cat > "$_SS_PY" <<'PYEOF'
"""sync-sandbox.sh helper. Subcommands: conf, dotfolder, tree, stage-claude, settings, overlay,
scan. Exit 3 = refuse (message on stderr)."""
import hashlib
import json
import os
import re
import shutil
import stat
import sys

BQ = chr(96)  # a backtick, spelled so no shell parser ever sees one in this file
DENY = re.compile(
    r"^(\.credentials.*|\.claude\.json.*|history.*\.jsonl|projects|sessions|session-env|"
    r"file-history|paste-cache|shell-snapshots|todos|telemetry|statsig|debug|backups|"
    r"remote-settings.*|settings\.local\.json|stats-cache\.json|daemon.*|synced|\.trash|"
    r"__pycache__|\.ds_store|.*\.pyc|.*\.env)$", re.I)
# Anywhere in .host-configs (not only .claude/): names that are account state or keys.
DENY_ALL = re.compile(
    r"^(\.credentials.*|\.claude\.json.*|history.*\.jsonl|remote-settings.*|stats-cache\.json|"
    r"settings\.local\.json|\.claude|\.ssh|\.gnupg|\.aws|\.netrc|\.git-credentials|hosts\.yml|"
    r"id_(rsa|dsa|ecdsa|ed25519)(_sk)?(\.pub)?|.*\.pem|.*\.p12|.*\.key)$", re.I)
TRANSCRIPT = re.compile(r"(^|/)projects/-[^/]+/[^/]+\.jsonl$", re.I)
NEVER_DOT = {".claude", ".ssh", ".config", ".gnupg", ".aws", ".docker", ".netrc", ".kube",
             ".azure", ".gcloud", ".password-store", ".globus", ".local", ".cache", ".git",
             ".gitconfig", ".git-credentials", ".claude.json", ".vscode", ".cursor", ".npmrc",
             ".pypirc", ".subversion", ".mozilla", ".zsh_history", ".bash_history",
             ".host-configs"}
SECRET_DIRS = (".claude", ".ssh", ".config", ".gnupg", ".aws", ".docker", ".kube", ".azure",
               ".password-store", ".globus")
SECRET_FILES = (".claude.json", ".netrc", ".git-credentials", ".gitconfig")


def refuse(msg):
    print(f"⛔ sync-sandbox: {msg}", file=sys.stderr)
    sys.exit(3)


def inside(path, root):
    path, root = path.lower(), root.lower()  # APFS is case-insensitive
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def secret_roots(home):
    out = []
    for d in SECRET_DIRS:
        out += [os.path.join(home, d), os.path.realpath(os.path.join(home, d))]
    for f in SECRET_FILES:
        out += [os.path.join(home, f), os.path.realpath(os.path.join(home, f))]
    out += [p for p in (os.path.join(home, x) for x in os.listdir(home))
            if os.path.basename(p).lower().startswith(".claude.json")] if os.path.isdir(home) else []
    return out


def acct_inodes(home):
    """(st_dev, st_ino) of every Claude-account-state file that has another hard link."""
    out = set()
    c = os.path.join(home, ".claude")
    tops = []
    if os.path.isdir(c):
        tops += [os.path.join(c, n) for n in os.listdir(c) if DENY.match(n) or
                 n.lower() in ("settings.json",)]
    if os.path.isdir(home):
        tops += [os.path.join(home, n) for n in os.listdir(home)
                 if n.lower().startswith(".claude.json")]
    for t in tops:
        if os.path.islink(t):
            continue
        walk = [(t, [], [os.path.basename(t)])] if not os.path.isdir(t) else \
            ((d, ds, fs) for d, ds, fs in os.walk(t))
        for d, _ds, fs in walk:
            for n in fs:
                p = os.path.join(d, n) if os.path.isdir(t) else t
                try:
                    st = os.lstat(p)
                except OSError:
                    continue
                if stat.S_ISREG(st.st_mode) and st.st_nlink > 1:
                    out.add((st.st_dev, st.st_ino))
    return out


def check_tree(home, root, inodes, label):
    """Refuse a symlink into a secret store, or a hard link to account state, under root."""
    roots = secret_roots(home)
    home_real = os.path.realpath(home)
    for d, dirs, files in os.walk(root, followlinks=False):
        for n in dirs + files:
            p = os.path.join(d, n)
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if stat.S_ISLNK(st.st_mode):
                t = os.path.realpath(p)
                if any(inside(t, r) for r in roots) or t == home_real or \
                        inside(home_real, t):
                    refuse(f"{label}: {p} points into a key or account store ({t}).")
            elif stat.S_ISREG(st.st_mode) and st.st_nlink > 1 and \
                    (st.st_dev, st.st_ino) in inodes:
                refuse(f"{label}: {p} is a hard link to Claude account state.")


def cmd_conf(path, keys):
    keys = set(keys.split())
    scope = dict(os.environ)
    out = {}
    conf_dir = os.path.dirname(os.path.realpath(path))
    var = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::?-((?:[^{}]|\{[^{}]*\})*))?\}"
                     r"|\$([A-Za-z_][A-Za-z0-9_]*)")

    def expand(v, depth=0):
        if depth > 5 or "$(" in v or BQ in v:
            raise ValueError("command substitution")

        def sub(m):
            name = m.group(1) or m.group(3)
            val = scope.get(name, "")
            if m.group(1) and val == "" and m.group(2) is not None:
                return expand(m.group(2), depth + 1)
            return val
        v = var.sub(sub, v)
        return os.path.expanduser(v) if v.startswith("~") else v

    def parse(p, seen):
        real = os.path.realpath(p)
        if real in seen or os.path.dirname(real) != conf_dir:
            return  # only files beside ralph.conf (hpc/project.conf), each once
        seen.add(real)
        scope["_RALPH_CONF_DIR"] = conf_dir
        try:
            text = open(real).read()
        except OSError:
            return
        for line in text.splitlines():
            line = line.strip()
            m = re.match(r'^(?:\.|source)\s+"?\$\{?_RALPH_CONF_DIR\}?/([A-Za-z0-9_.-]+)"?$', line)
            if m:
                parse(os.path.join(conf_dir, m.group(1)), seen)
                continue
            m = re.match(r"^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$", line)
            if not m or m.group(1) == "_RALPH_CONF_DIR":
                continue
            k, raw = m.group(1), m.group(2).strip()
            if len(raw) >= 2 and raw[0] == raw[-1] == "'":
                v = raw[1:-1]  # single quotes: literal
            else:
                if len(raw) >= 2 and raw[0] == raw[-1] == '"':
                    raw = raw[1:-1]
                elif re.search(r"\s", raw):
                    continue  # KEY=a b would run b in a shell: not a plain assignment
                try:
                    v = expand(raw)
                except ValueError:
                    continue
            if "\n" in v or "\t" in v:
                continue
            scope[k] = v
            if k in keys:
                out[k] = v
    parse(path, set())
    for k, v in out.items():
        print(f"{k}\t{v}")


def cmd_dotfolder(home, name):
    if not re.fullmatch(r"\.[A-Za-z0-9_][A-Za-z0-9_.-]*", name):
        refuse(f"DOTFOLDER_BASENAME {name!r} must be one '.name' component under HOME.")
    low = name.lower()
    if low in NEVER_DOT or low.startswith((".claude", ".git", ".ssh")) or DENY.match(name) or \
            DENY_ALL.match(name):
        refuse(f"DOTFOLDER_BASENAME {name!r} names a key, credential or account store.")
    src = os.path.join(home, name)
    if not os.path.lexists(src):
        return
    real = os.path.realpath(src)
    home_real = os.path.realpath(home)
    if real == home_real or inside(home_real, real) or \
            any(inside(real, r) for r in secret_roots(home)):
        refuse(f"~/{name} resolves to {real}, a key/account store, HOME or an ancestor.")
    if os.path.isdir(real):
        check_tree(home, real, acct_inodes(home), f"~/{name}")


def cmd_stage_claude(home, dst_root, items):
    claude_real = os.path.realpath(os.path.join(home, ".claude"))
    home_real = os.path.realpath(home)
    inodes = acct_inodes(home)
    roots = {}
    for it in items.split():
        src = os.path.join(home, ".claude", it)
        if os.path.lexists(src):
            roots[it] = os.path.realpath(src)
    allowed = list(roots.values())

    def check_link(link):
        tgt = os.path.realpath(link)
        if not any(inside(tgt, r) for r in allowed):
            refuse(f"{link} points outside the staged trees ({tgt}).")
        if inside(tgt, claude_real) and not any(inside(tgt, r) for r in allowed
                                               if r != claude_real):
            refuse(f"{link} points into ~/.claude account state ({tgt}).")
        if tgt.lower().startswith(os.path.join(home_real, ".claude.json").lower()):
            refuse(f"{link} points at ~/.claude.json.")
        if any(DENY.match(part) for part in tgt.split(os.sep) if part):
            refuse(f"{link} resolves to account state ({tgt}).")
        if os.path.isdir(tgt) and inside(os.path.realpath(os.path.dirname(link)), tgt):
            refuse(f"{link} is a symlink loop.")

    def check_file(p):
        try:
            st = os.lstat(p)
        except OSError:
            return
        if stat.S_ISREG(st.st_mode) and st.st_nlink > 1 and (st.st_dev, st.st_ino) in inodes:
            refuse(f"{p} is a hard link to Claude account state.")

    for real in roots.values():
        if not os.path.exists(real):
            continue
        if os.path.isdir(real):
            for d, dirs, files in os.walk(real, followlinks=False):
                for n in dirs + files:
                    full = os.path.join(d, n)
                    if DENY.match(n):
                        continue
                    if os.path.islink(full):
                        check_link(full)
                    else:
                        check_file(full)
        else:
            check_file(real)

    def ignore(_dir, names):
        return [n for n in names if DENY.match(n)]

    for it, real in roots.items():
        if not os.path.exists(real):
            continue
        out = os.path.join(dst_root, it)
        if os.path.isdir(real):
            shutil.copytree(real, out, symlinks=False, ignore=ignore)
        else:
            shutil.copyfile(real, out)

    # Post-stage scan: nothing account-shaped and nothing symlinked, at any depth.
    for d, dirs, files in os.walk(dst_root):
        for n in dirs + files:
            full = os.path.join(d, n)
            if os.path.islink(full) or DENY.match(n):
                shutil.rmtree(dst_root, ignore_errors=True)
                refuse(f"post-stage scan found {os.path.relpath(full, dst_root)}; staging removed.")


def cmd_settings(src, dst):
    s = json.load(open(src))
    out = {k: s[k] for k in ("model", "theme") if k in s}
    perms = {k: v for k, v in (s.get("permissions") or {}).items()
             if k in ("allow", "deny", "ask", "defaultMode")}
    if perms:
        out["permissions"] = perms
    with open(dst, "w") as f:
        json.dump(out, f, indent=2)


def cmd_overlay(home, overlay, copy=None):
    pins_path = os.path.join(home, ".config", "ralph", "overlays.sha256")
    real = os.path.realpath(overlay)
    try:
        lines = open(pins_path).read().splitlines()
    except OSError:
        refuse(f"{overlay} is not pinned: the operator reviews it and adds "
               f"'<sha256>  {real}' to {pins_path}.")
    want = {ln.split("  ", 1)[1]: ln.split("  ", 1)[0] for ln in lines if "  " in ln}
    got = hashlib.sha256(open(copy or real, "rb").read()).hexdigest()
    if want.get(real) != got:
        refuse(f"{real} is unpinned or changed since the operator pinned it in {pins_path} "
               f"(sha256 now {got[:12]}…).")


CONTENT_MIN = 64  # smaller files ("{}", "[]") collide by accident


def acct_content_files(home):
    """Files whose CONTENT is Claude account state: transcripts, prompt history, credentials,
    account and session records. (Not file-history/paste-cache, which hold copies of ordinary
    files and would match the staged toolkit by design.)"""
    c = os.path.join(home, ".claude")
    out = []
    if os.path.isdir(home):
        out += [os.path.join(home, n) for n in os.listdir(home)
                if n.lower().startswith(".claude.json")]
    if not os.path.isdir(c):
        return out
    for n in os.listdir(c):
        low = n.lower()
        p = os.path.join(c, n)
        if re.match(r"^(history.*\.jsonl|\.credentials.*|remote-settings.*|stats-cache\.json)$",
                    low):
            out.append(p)
        elif low in ("projects", "sessions") and os.path.isdir(p) and not os.path.islink(p):
            for d, dirs, files in os.walk(p):
                dirs[:] = [x for x in dirs if x.lower() != "memory"]
                out += [os.path.join(d, f) for f in files]
    return out


def _digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def content_leak(home, staging):
    """A staged file whose bytes equal a Claude-account-state file (renamed or not)."""
    staged = {}
    for d, _dirs, files in os.walk(staging, followlinks=False):
        for n in files:
            p = os.path.join(d, n)
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode) and st.st_size >= CONTENT_MIN:
                staged.setdefault(st.st_size, []).append(p)
    if not staged:
        return None
    digests = set()
    for a in acct_content_files(home):
        try:
            st = os.stat(a)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode) and st.st_size in staged:
            try:
                digests.add(_digest(a))
            except OSError:
                continue
    if not digests:
        return None
    for paths in staged.values():
        for p in paths:
            try:
                if _digest(p) in digests:
                    return os.path.relpath(p, staging)
            except OSError:
                continue
    return None


def cmd_scan(home, staging, content=False):
    """All of .host-configs: names, transcripts, hard links and symlinks to account state;
    with `content`, also files whose bytes equal account state under any name."""
    inodes = acct_inodes(home)
    roots = secret_roots(home)
    bad = None
    for d, dirs, files in os.walk(staging, followlinks=False):
        for n in dirs + files:
            p = os.path.join(d, n)
            rel = os.path.relpath(p, staging)
            inner = rel.split(os.sep, 1)[1] if rel.startswith(".claude" + os.sep) else rel
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if DENY_ALL.match(n) and rel != ".claude":
                bad = rel
            elif TRANSCRIPT.search(rel):
                bad = rel
            elif rel.startswith(".claude" + os.sep) and any(
                    DENY.match(part) for part in inner.split(os.sep)):
                bad = rel
            elif stat.S_ISLNK(st.st_mode) and any(
                    inside(os.path.realpath(p), r) for r in roots):
                bad = rel
            elif stat.S_ISREG(st.st_mode) and st.st_nlink > 1 and \
                    (st.st_dev, st.st_ino) in inodes:
                bad = rel
            if bad:
                shutil.rmtree(staging, ignore_errors=True)
                refuse(f"scan of .host-configs found {bad} (account state or a key); "
                       "the staging area was removed.")
    if content:
        bad = content_leak(home, staging)
        if bad:
            shutil.rmtree(staging, ignore_errors=True)
            refuse(f"scan of .host-configs found {bad}, a copy of Claude account state; the "
                   "staging area was removed.")


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    if c == "conf":
        cmd_conf(a[0], a[1])
    elif c == "dotfolder":
        cmd_dotfolder(a[0], a[1])
    elif c == "stage-claude":
        cmd_stage_claude(a[0], a[1], a[2])
    elif c == "settings":
        cmd_settings(a[0], a[1])
    elif c == "overlay":
        cmd_overlay(a[0], a[1], a[2] if len(a) > 2 else None)
    elif c == "scan":
        cmd_scan(a[0], a[1], content=a[2:3] == ["--content"])
    else:
        refuse(f"helper: unknown subcommand {c}")
PYEOF
_ss() { python3 -I "$_SS_PY" "$@"; }

# ─── ralph-toolkit: per-project knobs ────────────────────────────────────────
# hpc/ralph.conf is PARSED, never sourced (fix round 1, 2026-11-04): the sandboxed agent can author
# it, and sourcing ran its shell code on the host. Only `KEY=VALUE` lines for the keys below are
# read, with ${VAR}, ${VAR:-default} and ~ expanded from the environment and earlier keys;
# `. "${_RALPH_CONF_DIR}/project.conf"` is followed (same rules); command substitution, and every
# other line, is ignored.
_RALPH_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
_RALPH_KEYS="PROJECT_NAME REPO_BASENAME PACKAGE_NAME PYTHON_PKG CONDA_ENV_NAME CONDA_ENV DOTFOLDER_BASENAME AUX_PROJECTS_GLOB CLAUDE_STAGE_ITEMS"
if [ -f "${_RALPH_ROOT}/hpc/ralph.conf" ]; then
    _ralph_kv="$(_ss conf "${_RALPH_ROOT}/hpc/ralph.conf" "$_RALPH_KEYS")" \
        || _refuse bad_conf "could not parse ${_RALPH_ROOT}/hpc/ralph.conf"
    while IFS=$'\t' read -r _k _v; do
        case " $_RALPH_KEYS " in *" $_k "*) [ -n "$_k" ] && printf -v "$_k" '%s' "$_v" ;; esac
    done <<< "$_ralph_kv"
fi
DOTFOLDER_BASENAME="${DOTFOLDER_BASENAME:-.${PROJECT_NAME:-$(basename "$_RALPH_ROOT")}}"
CONDA_ENV_NAME="${CONDA_ENV_NAME:-${CONDA_ENV:-base}}"
PACKAGE_NAME="${PACKAGE_NAME:-${PYTHON_PKG:-}}"
AUX_PROJECTS_GLOB="${AUX_PROJECTS_GLOB:-}"
# What the container agent needs from ~/.claude: instructions and toolkit, never state.
# A project may narrow or widen this in hpc/ralph.conf; NEVER_STAGE always wins, compared
# case-insensitively (APFS is case-insensitive: `Projects` IS `projects`).
CLAUDE_STAGE_ITEMS="${CLAUDE_STAGE_ITEMS:-CLAUDE.md agents commands skills docs hpc-toolkit prompts workflows statusline-command.sh}"
NEVER_STAGE_RE='^(\.credentials.*|\.claude\.json.*|history.*\.jsonl|projects|sessions|session-env|file-history|paste-cache|shell-snapshots|shell|todos|telemetry|statsig|debug|backups|downloads|remote-settings.*|daemon.*|stats-cache\.json|ide|plugins|cache|settings\.local\.json|settings\.json.*|handoffs|jobs|state|feedback|patches|tasks|plans|memory|\..*)$'

# Define the staging directory relative to the current project root
STAGING_DIR="$PWD/.host-configs"

echo "🔄 Preparing sandbox staging area at: $STAGING_DIR"

# 0. Refusals — before anything is written.
[ "$(uname -s)" = "Darwin" ] || _refuse not_macos "the sandbox stager runs only on the operator's macOS host."
git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || _refuse not_a_repo "$PWD is not a git work tree, so git cannot confirm .host-configs/ is ignored."
_fs_type() {  # filesystem type and flags of the mount holding $1 (macOS `mount` format)
    local mp; mp="$(/bin/df -P "$1" 2>/dev/null | awk 'NR==2{print $NF}')"
    /sbin/mount | awk -v mp="$mp" 'index($0, " on " mp " (") { sub(/.* \(/, ""); sub(/\)$/, ""); print; exit }'
}
_fs="$(_fs_type "$PWD")"
case "$_fs" in
    *local*) ;;
    *) _refuse network_mount "$PWD is not on a local filesystem (${_fs:-unknown}); host state must not be staged onto a network or cluster mount." ;;
esac
case "$PWD/" in
    "$HOME"/Library/CloudStorage/*|/Volumes/CloudMounter*|/scratch/*|/ceph/*|/storage*/*|/home/*)
        _refuse network_mount "$PWD looks like a cloud/cluster path." ;;
esac
for _p in ${RALPH_SYNC_EXTRA_NETFS_PREFIXES:-}; do  # extra prefixes to refuse (additive only)
    case "$PWD/" in "${_p%/}"/*) _refuse network_mount "$PWD is under $_p." ;; esac
done
for _item in $CLAUDE_STAGE_ITEMS; do
    case "$_item" in */*|.|..|"") _refuse bad_stage_item "CLAUDE_STAGE_ITEMS entry '$_item' must be a top-level name." ;; esac
    printf '%s\n' "$_item" | grep -Eiq "$NEVER_STAGE_RE" \
        && _refuse account_state "CLAUDE_STAGE_ITEMS names '$_item', which is Claude account state."
done
# The project dotfolder is a HOME-relative rsync -aL source named by agent-authorable config
# (fix round 2, D7): `.claude`, `.ssh`, `.`, `..`, `x/../.claude` and symlinks into them refuse.
_ss dotfolder "$HOME" "$DOTFOLDER_BASENAME" \
    || _refuse bad_dotfolder "DOTFOLDER_BASENAME '$DOTFOLDER_BASENAME' is not a safe project dotfolder (see above)."
_OVERLAY=""
if [ -f .devcontainer/sync-sandbox-extras.sh ]; then
    _OVERLAY="$PWD/.devcontainer/sync-sandbox-extras.sh"
    _ss overlay "$HOME" "$_OVERLAY" \
        || _refuse overlay_unpinned "the extras overlay runs host code; the operator must pin it first (see above)."
fi

# 1. Ensure the staging area + supervisor runtime state are ignored by Git
#    (.host-configs/ can leak secrets; .supervisor/ is per-slug runtime
#    ephemera that the supervisor's WIP-net would otherwise commit on top of
#    the agent's clean iteration commit) — then make git prove it.
[ -f .gitignore ] || : > .gitignore
if ! grep -q "^\.host-configs/$" .gitignore; then
    printf '\n# Ignore Dev Container Sandbox Staging\n.host-configs/\n' >> .gitignore
    echo "🔒 Added .host-configs/ to .gitignore"
fi
if ! grep -q "^\.supervisor/$" .gitignore; then
    printf '\n# Ralph supervisor per-slug runtime state (ephemeral)\n.supervisor/\n' >> .gitignore
    echo "🔒 Added .supervisor/ to .gitignore"
fi
git check-ignore -q .host-configs/ && git check-ignore -q .host-configs/.claude/CLAUDE.md \
    || _refuse not_ignored ".host-configs/ is not ignored by git (a negation rule?); refusing to stage host state into a committable path."

# 2. Create the staging directory, private to this user.
mkdir -p "$STAGING_DIR"
chmod 700 "$STAGING_DIR"
_scan() {  # scan ALL of .host-configs; refuses (and removes it) on account state or keys
    _ss scan "$HOME" "$STAGING_DIR" ${2:-} \
        || _refuse account_state "account state or a key reached .host-configs ($1); staging removed."
}

# 3. Stage the ~/.claude allowlist (symlinks dereferenced: the container cannot
#    follow host paths). The whole .claude/ is rebuilt so state left by the old
#    full-directory sync is removed. Fix round 1 (2026-11-04): a symlink INSIDE an
#    allowlisted tree is followed only if it stays inside the staged trees and out of
#    ~/.claude account state (else REFUSE); account-state names are excluded at ANY
#    depth, case-insensitively; and a post-stage scan refuses if one got through.
#    Fix round 2 (D15): a hard link to account state refuses too.
echo "📂 Staging ~/.claude allowlist: $CLAUDE_STAGE_ITEMS"
rm -rf "$STAGING_DIR/.claude"
mkdir -p "$STAGING_DIR/.claude"
_stage_rc=0
_ss stage-claude "$HOME" "$STAGING_DIR/.claude" "$CLAUDE_STAGE_ITEMS" || _stage_rc=$?
if [ "$_stage_rc" -ne 0 ]; then
    rm -rf "$STAGING_DIR/.claude"
    _refuse account_state "an allowlisted ~/.claude tree holds a link to account state or outside the staged trees (see above)."
fi
if [ -f "$HOME/.claude/settings.json" ]; then
    # Only what the container needs; hooks/statusLine point at host paths, env may hold tokens,
    # plugin and account-sync keys carry account state.
    _ss settings "$HOME/.claude/settings.json" "$STAGING_DIR/.claude/settings.json"
fi
chmod -R go-rwx "$STAGING_DIR"
_scan "after the ~/.claude allowlist"

# Project dotfolder (configs only; large data subtrees are staged by the
# optional extras overlay, so they are excluded here to keep --delete from
# wiping them). DOTFOLDER_BASENAME was validated in step 0.
if [ -d "$HOME/${DOTFOLDER_BASENAME}" ]; then
    echo "📂 Syncing ~/${DOTFOLDER_BASENAME}/ (configs only, dereferencing symlinks)..."
    rsync -aL --delete --exclude='.DS_Store' \
      --exclude='hcp_raw/' \
      --exclude='hcp_precomputed/' \
      "$HOME/${DOTFOLDER_BASENAME}/" "$STAGING_DIR/${DOTFOLDER_BASENAME}/"
    _scan "after ~/${DOTFOLDER_BASENAME}"
fi

# Shared brainsmash dotfolder (best-effort; present on brainsmash-family hosts).
if [ -d "$HOME/.brainsmash" ]; then
    echo "📂 Syncing ~/.brainsmash/..."
    rsync -a --delete --exclude='.DS_Store' ~/.brainsmash/ "$STAGING_DIR/.brainsmash/"
fi

# Editor config (best-effort).
if [ -d "$HOME/.emacs.d" ]; then
    echo "📂 Syncing ~/.emacs.d/..."
    rsync -a --delete \
        --exclude='.DS_Store' \
        --exclude='elpa/' \
        --exclude='eln-cache/' \
        ~/.emacs.d/ "$STAGING_DIR/.emacs.d/"
fi

# --- 4. Auxiliary Projects: bind-mounted directly (no rsync) -----------------
# Aux projects are bind-mounted into the container at
# /home/node/auxiliary-projects/<name>/ via devcontainer.json. We emit a
# manifest of their names so the conda-yaml filter and Pylance extraPaths
# block below can identify "local" projects to strip from environment.yml.
AUX_MANIFEST="$STAGING_DIR/auxiliary-projects.manifest"
: > "$AUX_MANIFEST"
if [ -n "$AUX_PROJECTS_GLOB" ]; then
    echo "📂 Discovering auxiliary projects (bind-mounted live, not rsync'd)..."
    # AUX_PROJECTS_GLOB is an unquoted, space-separated list of shell globs.
    for proj_path in $AUX_PROJECTS_GLOB; do
        if [ -d "$proj_path" ]; then
            basename "$proj_path" >> "$AUX_MANIFEST"
        fi
    done
    echo "✅ Auxiliary project manifest:"
    sed 's/^/   - /' "$AUX_MANIFEST" 2>/dev/null || true
fi

# --- 5. Sync Conda Environment ---
# Export with --from-history (explicit top-level requests only), NOT
# --no-builds. The host is macOS; the container is Linux. A full pinned
# closure (`--no-builds`) drags in macOS-only packages (pyobjc-*, libintl, …)
# and exact version pins (vtk/proj/eigen/libsqlite) that cannot co-resolve on
# Linux, so `conda env create` fails in the container. --from-history records
# only what was explicitly installed and lets the Linux solver pick compatible
# versions. The project's own dependencies are layered on top by postCreate.sh
# via `pip install -e`. (Projects with pip-only PyPI deps not declared in
# pyproject should add a pip overlay; --from-history does not capture pip.)
echo "🐍 Exporting Conda environment '${CONDA_ENV_NAME}' (--from-history, cross-platform)..."
conda env export -n "${CONDA_ENV_NAME}" --from-history > "$STAGING_DIR/environment.yml"

PACKAGE_NAME="$PACKAGE_NAME" python3 -c '
import sys, os, re

yaml_path = ".host-configs/environment.yml"
manifest = ".host-configs/auxiliary-projects.manifest"

local_projects = []
pkg = os.environ.get("PACKAGE_NAME", "").strip()
if pkg:
    local_projects.append(pkg.lower())
    local_projects.append(pkg.lower().replace("_", "-"))
if os.path.exists(manifest):
    with open(manifest) as f:
        for line in f:
            d = line.strip()
            if d:
                local_projects.append(d.lower())
                local_projects.append(d.lower().replace("_", "-"))

macos_drops = ["appnope", "libcxx", "python_abi"]

with open(yaml_path, "r") as f:
    lines = f.readlines()

with open(yaml_path, "w") as f:
    for line in lines:
        stripped = line.strip()

        if stripped.startswith("prefix:"):
            continue

        if any(stripped.startswith("- " + drop + "=") for drop in macos_drops):
            continue

        is_local = False
        for proj in local_projects:
            if re.match(r"^-\s+" + re.escape(proj) + r"(==|>=|<=| @|\s|$)", stripped, re.IGNORECASE):
                is_local = True
                break

        if is_local:
            continue

        f.write(line)
'
echo "✅ Conda environment YAML exported and cross-platform sanitized!"

# --- 6. Auto-Update VS Code Settings ---
echo "⚙️ Updating VS Code settings.json for Pylance..."
python3 -c '
import json, os

settings_path = ".vscode/settings.json"
os.makedirs(".vscode", exist_ok=True)

try:
    with open(settings_path, "r") as f:
        settings = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    settings = {}

manifest = ".host-configs/auxiliary-projects.manifest"
if os.path.exists(manifest):
    with open(manifest) as f:
        names = [ln.strip() for ln in f if ln.strip()]
    settings["python.analysis.extraPaths"] = [f"../{n}" for n in names]

settings["python.analysis.enableEditableInstalls"] = True

with open(settings_path, "w") as f:
    json.dump(settings, f, indent=4)
'
echo "✅ Pylance paths configured!"

# --- 7. Project-specific data staging (optional overlay) ---------------------
# A project that needs reference *data* (e.g. one subject's raw inputs)
# staged into .host-configs/ provides .devcontainer/sync-sandbox-extras.sh.
# It is sourced here with STAGING_DIR and DOTFOLDER_BASENAME in scope. The
# toolkit core never hardcodes a cohort or subject id (security/DRY split).
# Fix round 2 (D11): the overlay is host code the sandboxed agent can author, so it
# runs only when the operator has pinned it (step 0 checked the pin); a private copy
# is re-verified and sourced (no swap between check and use), and ALL of
# .host-configs is scanned afterwards.
if [ -n "$_OVERLAY" ]; then
    echo "📂 Running the pinned project data-staging overlay (.devcontainer/sync-sandbox-extras.sh)..."
    _ov_copy="$(mktemp "${TMPDIR:-/tmp}/sync-sandbox-overlay.XXXXXX")" \
        || _refuse tmp_failed "could not create a private temp file."
    trap 'rm -f "$_SS_PY" "$_ov_copy"' EXIT
    cp "$_OVERLAY" "$_ov_copy"
    _ss overlay "$HOME" "$_OVERLAY" "$_ov_copy" \
        || _refuse overlay_unpinned "the extras overlay changed after it was checked."
    . "$_ov_copy"
    _scan "after the extras overlay"
fi

# --- 8. Stage the canonical postCreate.sh for the container's read-only mount -
# devcontainer.json invokes `bash /host-configs/postCreate.sh`, but the
# canonical source lives at .devcontainer/postCreate.sh. Copy it into the
# staging area so the read-only /host-configs/ bind-mount sees the latest.
if [ -f .devcontainer/postCreate.sh ]; then
    echo "📂 Staging .devcontainer/postCreate.sh -> .host-configs/postCreate.sh ..."
    cp .devcontainer/postCreate.sh "$STAGING_DIR/postCreate.sh"
    chmod +x "$STAGING_DIR/postCreate.sh"
fi
chmod -R go-rwx "$STAGING_DIR"
_scan "final" --content

# --- Final Success Message ---
echo "--------------------------------------------------------"
echo "✅ Sandbox staging area is fully synced and ready!"
echo "🚀 You can now open VS Code and 'Rebuild Container Without Cache'."
