#!/usr/bin/env python3
"""Stdlib-only tests for bin/guard_bash_seat.py (no pytest, as claude-infra's other tests).

Run: ``python3 tests/test_guard_bash_seat.py`` → exit 0 on pass, 1 on failure.

WHY (vat2026, 2026-10-26): seats wrote outside their own worktrees. The study-aims seat ran
``P=<primary>; git -C $P cherry-pick …`` twice and ``git remote set-url chpc …`` (remotes are
shared by every worktree); the primary seat wrote two files into the plasma seat's worktree
while that seat's session was live. The session lock (worktree-session-lock.sh) recorded
ownership but only /worktree-commit consulted it. The guard enforces it at tool-call time.
"""

from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GUARD = ROOT / "bin" / "guard_bash_seat.py"
ME = "11111111-me"
OTHER = "22222222-other"
FAILS: list[str] = []


def _check(name: str, want: int, got: int) -> None:
    print(f"  {'ok  ' if want == got else 'FAIL'} {name}" + ("" if want == got else f" (want {want}, got {got})"))
    if want != got:
        FAILS.append(name)


def _git(*args: str, cwd: Path) -> None:
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t.test",
               GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t.test")
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, env=env)


def _dead_pid() -> int:
    p = subprocess.Popen(["true"])
    p.wait()
    return p.pid


def _lock(worktree: Path, session: str, pid: int, host: str | None = None) -> None:
    gitdir = subprocess.run(["git", "rev-parse", "--absolute-git-dir"], cwd=worktree,
                            capture_output=True, text=True, check=True).stdout.strip()
    host = host or socket.gethostname()
    Path(gitdir, "claude-session.lock").write_text(
        f"OWNER={session}\nPID={pid}\nSESSION_ID={session}\nHOSTNAME={host}\n"
        f"WORKTREE={worktree}\n")


def run(tool: str, tool_input: dict, cwd: Path, env: dict | None = None) -> int:
    payload = {"tool_name": tool, "tool_input": tool_input, "cwd": str(cwd), "session_id": ME}
    e = dict(os.environ)
    e.pop("CLAUDE_SEAT_GUARD", None)
    e.update(env or {})
    return subprocess.run([sys.executable, str(GUARD)], input=json.dumps(payload), text=True,
                          capture_output=True, env=e).returncode


def main() -> int:
    if not GUARD.exists():
        print(f"  FAIL guard not found at {GUARD}")
        return 1
    with tempfile.TemporaryDirectory() as t:
        t = Path(os.path.realpath(t))
        prim, seat_a, seat_b = t / "repo", t / "repo-seat-a", t / "repo-seat-b"
        prim.mkdir()
        _git("init", "-q", "-b", "main", cwd=prim)
        _git("commit", "-q", "--allow-empty", "-m", "init", cwd=prim)
        _git("worktree", "add", "-q", str(seat_a), "-b", "fix/a", cwd=prim)
        _git("worktree", "add", "-q", str(seat_b), "-b", "fix/b", cwd=prim)
        live = os.getpid()
        _lock(seat_b, OTHER, live)
        _lock(prim, OTHER, live)

        bash = lambda c, cwd=seat_a, env=None: run("Bash", {"command": c}, cwd, env)  # noqa: E731

        # Git writes aimed at a live foreign seat.
        _check("git -C <foreign seat> commit", 2, bash(f"git -C {seat_b} commit -m x"))
        _check("var-expanded git -C $P cherry-pick", 2, bash(f"P={prim}; git -C $P cherry-pick abc"))
        _check("cd <foreign seat> && git commit", 2, bash(f"cd {seat_b} && git commit -m x"))
        _check("read-only git -C <foreign seat> log", 0, bash(f"git -C {seat_b} log --oneline -3"))
        # 2026-10-27 false positive: a write-looking verb in one git call, a foreign -C in another.
        _check("merge-base is not merge", 0, bash(f"git -C {seat_b} merge-base --is-ancestor a b"))
        _check("own-repo merge-base + foreign status", 0,
               bash(f"git merge-base --is-ancestor a b && git -C {seat_b} status -s"))
        _check("own-repo commit + foreign read", 0,
               bash(f"git commit -m x -- f; git -C {seat_b} log -1"))
        _check("foreign write still caught among reads", 2,
               bash(f"git log -1; git -C {seat_b} cherry-pick abc; git status"))
        _check("cd foreign then later commit", 2, bash(f"cd {seat_b}; git log -1; git commit -m x"))
        _check("git write in own seat", 0, bash("git commit -m x"))
        _check("shell redirect into foreign seat", 2, bash(f"echo hi > {seat_b}/f.txt"))
        _check("tee into foreign seat", 2, bash(f"echo hi | tee {seat_b}/f.txt"))
        _check("opt-out CLAUDE_SEAT_GUARD=off", 0,
               bash(f"git -C {seat_b} commit -m x", env={"CLAUDE_SEAT_GUARD": "off"}))

        # Lock states that are NOT foreign-live.
        _lock(seat_b, ME, live)
        _check("lock owned by this session", 0, bash(f"git -C {seat_b} commit -m x"))
        _lock(seat_b, OTHER, _dead_pid())
        _check("lock with a dead PID", 0, bash(f"git -C {seat_b} commit -m x"))
        (Path(subprocess.run(["git", "rev-parse", "--absolute-git-dir"], cwd=seat_b,
                             capture_output=True, text=True).stdout.strip())
         / "claude-session.lock").unlink()
        _check("unlocked worktree", 0, bash(f"git -C {seat_b} commit -m x"))
        _lock(seat_b, OTHER, live)

        # File-edit tools.
        _check("Edit in foreign seat", 2, run("Edit", {"file_path": str(seat_b / "x.md")}, seat_a))
        _check("Write new nested file in foreign seat", 2,
               run("Write", {"file_path": str(seat_b / "new" / "dir" / "y.md")}, seat_a))
        _check("Edit in own seat", 0, run("Edit", {"file_path": str(seat_a / "x.md")}, seat_a))
        _check("Write outside any repo", 0, run("Write", {"file_path": str(t / "loose.txt")}, seat_a))
        _check("NotebookEdit in foreign seat", 2,
               run("NotebookEdit", {"notebook_path": str(seat_b / "n.ipynb")}, seat_a))

        # Shared config from a secondary seat.
        _check("remote set-url from a secondary", 2, bash("git remote set-url chpc host:x"))
        _check("config write from a secondary", 2, bash("git config core.hooksPath hooks"))
        _check("config --get from a secondary", 0, bash("git config --get remote.origin.url"))
        _check("config --worktree from a secondary", 0, bash("git config --worktree a.b c"))
        _check("remote -v from a secondary", 0, bash("git remote -v"))
        _check("remote set-url from the primary", 0, bash("git remote set-url chpc host:x", cwd=prim))

        # Robustness.
        _check("non-git cwd, harmless command", 0, bash("ls", cwd=t))
        bad = subprocess.run([sys.executable, str(GUARD)], input="not json", text=True,
                             capture_output=True).returncode
        _check("malformed JSON fails open", 0, bad)

    print("PASS test_guard_bash_seat" if not FAILS else f"FAIL test_guard_bash_seat ({len(FAILS)})")
    return 0 if not FAILS else 1


if __name__ == "__main__":
    sys.exit(main())
