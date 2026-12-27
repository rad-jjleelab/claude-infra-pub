#!/usr/bin/env python3
"""PreToolUse guard: a Claude seat writes only in its own worktree.

Hook for the Bash, Edit, Write and NotebookEdit tools (exit 2 blocks; reason on stderr).

Why (vat2026, 2026-10-26): seats wrote outside their own worktrees. One seat ran
``P=<primary>; git -C $P cherry-pick …`` twice, and ``git remote set-url chpc …`` (remotes are
shared by every worktree). Another seat wrote two files into a third seat's worktree while that
seat's session was live. ``worktree-session-lock.sh`` records which session owns each worktree,
but only ``/worktree-commit`` consulted it.

Blocks:
  1. Git writes (commit, cherry-pick, merge, rebase, reset, checkout, switch, stash, …) aimed,
     through ``git -C``, ``cd``, ``--git-dir`` or ``--work-tree``, at a worktree owned by ANOTHER
     LIVE session (lock ``<gitdir>/claude-session.lock`` with a different SESSION_ID and a
     same-host PID that is alive).
  2. Shell redirects (``>``, ``>>``) and ``tee`` into such a worktree.
  3. Edit/Write/NotebookEdit of a file inside such a worktree.
  4. From a SECONDARY worktree, writes to the shared git config: ``git remote add|set-url|
     remove|rm|rename|set-head|set-branches`` and ``git config`` writes other than
     ``--worktree``/``--global``/``--system``. Remotes and repo config belong to the operator.
Unlocked worktrees, stale locks and this session's own lock are not blocked. This is a
tripwire, not a sandbox: it parses common command forms only.

Opt-out for a whole session: launch with ``CLAUDE_SEAT_GUARD=off``. Otherwise the operator
can run a blocked command with ``!``.
"""
from __future__ import annotations

import json
import os
import re
import shlex
import socket
import subprocess
import sys
from pathlib import Path

GIT_GLOBAL_OPT = r"(?:\s+(?:-C\s+\S+|-c\s+\S+|--git-dir[=\s]\S+|--work-tree[=\s]\S+|--no-pager|-P))*"
GIT_REMOTE_WRITE = re.compile(
    r"\bgit" + GIT_GLOBAL_OPT + r"\s+remote\s+(add|set-url|remove|rm|rename|set-head|set-branches)\b"
)
GIT_CONFIG = re.compile(r"\bgit" + GIT_GLOBAL_OPT + r"\s+config\b([^;&|]*)")
CONFIG_READ = re.compile(
    r"(^|\s)(--get\S*|--list|-l|--show-\S+|--name-only|--worktree|--global|--system|"
    r"--file|-f|get|list)(\s|=|$)"
)
REDIRECT_TARGETS = [
    re.compile(r"(?<![<>&\d])>>?\s*(\S+)"),
    re.compile(r"\btee\s+(?:-a\s+)?(\S+)"),
]
ASSIGN = re.compile(r"(?:^|[;&|]\s*|\s)([A-Za-z_][A-Za-z0-9_]*)=(\"[^\"]*\"|'[^']*'|[^\s;&|]+)")


def _git_out(cwd: Path, *args: str) -> str | None:
    try:
        r = subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True,
                           timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() if r.returncode == 0 else None


def _existing_dir(p: Path) -> Path | None:
    p = p if p.is_absolute() else Path.cwd() / p
    while not p.exists():
        if p.parent == p:
            return None
        p = p.parent
    return p if p.is_dir() else p.parent


def _worktree(p: Path) -> Path | None:
    d = _existing_dir(p)
    if d is None:
        return None
    top = _git_out(d, "rev-parse", "--show-toplevel")
    return Path(os.path.realpath(top)) if top else None


def _hostname() -> str:
    try:
        return subprocess.run(["hostname"], capture_output=True, text=True,
                              timeout=2).stdout.strip() or socket.gethostname()
    except (OSError, subprocess.SubprocessError):
        return socket.gethostname()


def _foreign_live_owner(worktree: Path, me: str) -> str | None:
    """Return the owning session id when ANOTHER live session holds ``worktree``."""
    gitdir = _git_out(worktree, "rev-parse", "--absolute-git-dir")
    if not gitdir:
        return None
    lock = Path(gitdir) / "claude-session.lock"
    try:
        fields = dict(line.split("=", 1) for line in lock.read_text().splitlines() if "=" in line)
    except OSError:
        return None
    owner = fields.get("SESSION_ID") or fields.get("OWNER") or ""
    if not owner or owner == me:
        return None
    host = fields.get("HOSTNAME", "")
    if host and host not in {_hostname(), socket.gethostname()}:
        return None  # PID not probe-able here; treat as not provably live
    try:
        os.kill(int(fields.get("PID", "")), 0)
    except (ValueError, ProcessLookupError):
        return None
    except PermissionError:
        pass  # exists, owned by someone else: alive
    return owner


def _expand(token: str, env: dict[str, str], cwd: Path) -> Path:
    token = token.strip("\"'")
    token = re.sub(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?",
                   lambda m: env.get(m.group(1), os.environ.get(m.group(1), m.group(0))), token)
    p = Path(os.path.expanduser(token))
    return p if p.is_absolute() else cwd / p


def _is_secondary(worktree: Path) -> bool:
    gitdir = _git_out(worktree, "rev-parse", "--absolute-git-dir") or ""
    return "/worktrees/" in gitdir.replace(os.sep, "/")


def _block(msg: str) -> int:
    print(f"BLOCKED by guard_bash_seat: {msg}", file=sys.stderr)
    return 2


WRITE_SUBCOMMANDS = {"commit", "cherry-pick", "merge", "rebase", "reset", "checkout", "switch",
                     "stash", "am", "revert", "add", "rm", "mv", "restore", "tag", "apply", "pull",
                     "clean"}
SEGMENT_SPLIT = re.compile(r"\s*(?:;|&&|\|\||\||\n)\s*")


def _git_writes(cmd: str, env: dict[str, str], cwd: Path) -> list[tuple[str, Path]]:
    """Each git write in ``cmd`` with the directory it acts on (per invocation, in order).

    A write verb counts only as the git subcommand itself (``merge-base`` is not ``merge``), and
    its target is that invocation's own -C/--git-dir/--work-tree, else the latest preceding
    ``cd``/``pushd``, else the session cwd. (2026-10-27: the earlier whole-command regex paired a
    verb in one git call with a ``-C`` target in another.)
    """
    out: list[tuple[str, Path]] = []
    cur = cwd
    for seg in SEGMENT_SPLIT.split(cmd):
        try:
            toks = shlex.split(seg)
        except ValueError:
            toks = seg.split()
        while toks and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", toks[0]):
            toks = toks[1:]
        if not toks:
            continue
        prog = os.path.basename(toks[0])
        if prog in ("cd", "pushd") and len(toks) > 1:
            cur = _expand(toks[1], env, cur)
            continue
        if prog != "git":
            continue
        target, i = cur, 1
        while i < len(toks) and toks[i].startswith("-"):
            name, _, val = toks[i].partition("=")
            if name in ("-C", "-c", "--git-dir", "--work-tree") and not val:
                val = toks[i + 1] if i + 1 < len(toks) else ""
                i += 1
            if name == "-C":
                target = _expand(val, env, target)
            elif name in ("--git-dir", "--work-tree"):
                target = _expand(val, env, cur)
            i += 1
        sub = toks[i] if i < len(toks) else ""
        nxt = toks[i + 1] if i + 1 < len(toks) else ""
        if sub in WRITE_SUBCOMMANDS or (sub == "worktree" and nxt in ("add", "remove", "move")):
            out.append((sub, target))
    return out


def check_bash(cmd: str, cwd: Path, me: str) -> int:
    env = {m.group(1): m.group(2).strip("\"'") for m in ASSIGN.finditer(cmd)}
    own = _worktree(cwd)
    for sub, target in _git_writes(cmd, env, cwd):
        wt = _worktree(target)
        if wt and wt != own and (owner := _foreign_live_owner(wt, me)):
            return _block(
                f"git {sub} aimed at {wt}, which live session {owner} owns. Commit on your own "
                "branch and open a PR, or message that session (SendMessage) to do it.")
    for pat in REDIRECT_TARGETS:
        for m in pat.finditer(cmd):
            tok = m.group(1)
            if tok.startswith(("&", "/dev/")):
                continue
            wt = _worktree(_expand(tok, env, cwd))
            if wt and wt != own and (owner := _foreign_live_owner(wt, me)):
                return _block(f"shell write into {wt}, which live session {owner} owns.")
    if own and _is_secondary(own):
        if GIT_REMOTE_WRITE.search(cmd):
            return _block("remotes live in the shared .git/config and change every worktree; "
                          "remote changes belong to the operator (or the primary seat).")
        for m in GIT_CONFIG.finditer(cmd):
            args = m.group(1)
            if not CONFIG_READ.search(args) and len(shlex.split(args or "x", posix=True)) >= 2:
                return _block("`git config` writes go to the shared .git/config and change every "
                              "worktree; use `git config --worktree` for seat-local settings.")
    return 0


def check_file(path: str, cwd: Path, me: str) -> int:
    p = Path(path)
    p = p if p.is_absolute() else cwd / p
    wt = _worktree(p)
    own = _worktree(cwd)
    if wt and wt != own and (owner := _foreign_live_owner(wt, me)):
        return _block(f"{p} is inside {wt}, which live session {owner} owns. Ask that session "
                      "(SendMessage) to make the change, or ask the operator.")
    return 0


def main() -> int:
    if os.environ.get("CLAUDE_SEAT_GUARD", "").lower() == "off":
        return 0
    try:
        payload = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError):
        return 0
    tool = payload.get("tool_name") or ""
    ti = payload.get("tool_input") or {}
    cwd = Path(os.path.realpath(payload.get("cwd") or os.getcwd()))
    me = payload.get("session_id") or os.environ.get("CLAUDE_CODE_SESSION_ID", "")
    try:
        if tool == "Bash":
            return check_bash(ti.get("command") or "", cwd, me)
        if tool in {"Edit", "Write", "MultiEdit"}:
            return check_file(ti.get("file_path") or "", cwd, me) if ti.get("file_path") else 0
        if tool == "NotebookEdit":
            return check_file(ti.get("notebook_path") or "", cwd, me) if ti.get("notebook_path") else 0
    except Exception as exc:  # noqa: BLE001 — a guard bug must never wedge the session
        print(f"guard_bash_seat: internal error ignored: {exc}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
