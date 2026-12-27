#!/usr/bin/env python3
"""fast_hooks.py - fast, local-only git hooks for a project.

Installed by ``bin/install_project_hooks.sh``, which copies this file and the two wrappers
beside it into ``<git common dir>/fast-hooks`` and points ``core.hooksPath`` there.

What runs
---------
pre-commit
    ``ruff check`` on the staged Python files, then ``gitleaks`` on the staged change.
    ``ruff format --check`` runs too when ``fasthooks.format`` is true.
pre-push
    pytest on the test files the push changes, and on ``test_<name>.py`` for each changed
    ``<name>.py``, inside one hard time budget.

Rules
-----
* Every tool is called by the absolute path recorded at install time (``fasthooks.python``,
  ``fasthooks.ruff``, ``fasthooks.gitleaks``). Nothing is looked up on PATH and no
  environment is activated, so a hook costs one interpreter start plus the tools.
* The hooks open no connection of any kind: no cluster, no job submission, no API call.
  Full test runs and cluster CI are not a hook's job.
* The budget is hard. When it is spent the test run is killed. By default the push then
  goes ahead with a warning (``fasthooks.onTimeout = allow``); ``block`` refuses it. A test
  that fails inside the budget always blocks.

Settings (``git config --local``)
---------------------------------
fasthooks.python      absolute path; required
fasthooks.ruff        absolute path; unset = lint is skipped, and the hook says so
fasthooks.gitleaks    absolute path; unset = secret scan is skipped, and the hook says so
fasthooks.budget      seconds for the pre-push tests; default 10, never above 60
fasthooks.onTimeout   allow (default) | block
fasthooks.format      true | false (default)
fasthooks.tests       test directory; default tests
fasthooks.testMarker  pytest -m expression; default "not slow and not integration"
fasthooks.pytestArgs  extra pytest arguments, space separated

Exit: 0 proceed; 1 refuse.

Limits: ruff reads the working-tree file, not the staged blob, so a file edited after
``git add`` is linted as edited. Test selection is by file name; a change that breaks a test
in another file is found by the full suite, not here.
"""
from __future__ import annotations

import os
import shlex
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import PurePosixPath
from typing import Callable, Sequence

ZERO = "0" * 40
TIMED_OUT = 124
MAX_BUDGET = 60.0
DEFAULT_BUDGET = 10.0
PRE_COMMIT_TOOL_LIMIT = 20.0
DEFAULT_MARKER = "not slow and not integration"

Runner = Callable[..., int]


class HookError(Exception):
    """The hook cannot run as configured."""


@dataclass(frozen=True)
class Settings:
    """What the installer recorded for this clone."""

    python: str
    ruff: str | None
    gitleaks: str | None
    budget: float
    on_timeout: str
    check_format: bool
    tests_dir: str
    marker: str
    pytest_args: tuple[str, ...]


@dataclass(frozen=True)
class Ref:
    """One line git gives a pre-push hook on standard input."""

    local_ref: str
    local_sha: str
    remote_ref: str
    remote_sha: str


def _git(*args: str, check: bool = True) -> str:
    """Run git in the current directory and return its output without the final newline."""
    done = subprocess.run(["git", *args], capture_output=True, text=True, encoding="utf-8",
                          errors="replace", check=False)
    if check and done.returncode != 0:
        raise HookError(f"git {' '.join(args[:2])} failed: {done.stderr.strip()}")
    return done.stdout.rstrip("\n")


_CACHE: dict[str, dict[str, str]] = {}


def _settings_map() -> dict[str, str]:
    """Every ``fasthooks.*`` value of this clone, read with one git call.

    One call matters: each process start costs a noticeable fraction of a second on a
    managed Windows host, and a hook that asks for nine settings one at a time is slow.
    """
    here = os.getcwd()
    if here not in _CACHE:
        out = _git("config", "--null", "--get-regexp", r"^fasthooks\.", check=False)
        found: dict[str, str] = {}
        for item in out.split("\0"):
            key, _, value = item.partition("\n")
            if key:
                found[key.strip().lower()] = value
        _CACHE[here] = found
    return _CACHE[here]


def _setting(name: str) -> str | None:
    """One ``fasthooks.<name>`` value, or ``None`` when it is unset or empty."""
    value = _settings_map().get(f"fasthooks.{name}".lower(), "").strip()
    return value or None


def _tool(name: str, required: bool = False) -> str | None:
    """An installed tool's absolute path; a path that is set but wrong is an error."""
    value = _setting(name)
    if value is None:
        if required:
            raise HookError(f"fasthooks.{name} is not set; run bin/install_project_hooks.sh")
        return None
    if not os.path.isabs(value):
        raise HookError(f"fasthooks.{name} = {value!r} is not an absolute path")
    if not os.path.isfile(value):
        raise HookError(f"fasthooks.{name} = {value!r} does not exist; re-run the installer")
    return value


def load_settings() -> Settings:
    """Read and validate this clone's settings.

    Raises
    ------
    HookError
        When a tool path is relative or missing, so a broken install fails loudly and is
        never mistaken for a clean run.
    """
    _CACHE.pop(os.getcwd(), None)
    raw_budget = _setting("budget")
    try:
        budget = float(raw_budget) if raw_budget is not None else DEFAULT_BUDGET
    except ValueError:
        budget = DEFAULT_BUDGET
    budget = min(MAX_BUDGET, max(1.0, budget))
    on_timeout = (_setting("onTimeout") or "allow").lower()
    if on_timeout not in ("allow", "block"):
        raise HookError(f"fasthooks.onTimeout = {on_timeout!r}; use allow or block")
    marker = _setting("testMarker")
    return Settings(
        python=_tool("python", required=True) or "",
        ruff=_tool("ruff"),
        gitleaks=_tool("gitleaks"),
        budget=budget,
        on_timeout=on_timeout,
        check_format=(_setting("format") or "false").lower() in ("true", "1", "yes", "on"),
        tests_dir=(_setting("tests") or "tests").strip("/"),
        marker=DEFAULT_MARKER if marker is None else marker,
        pytest_args=tuple(shlex.split(_setting("pytestArgs") or "")),
    )


def run_tool(cmd: Sequence[str], timeout: float) -> int:
    """Run one tool and return its exit status, or ``TIMED_OUT`` after killing it.

    The tool runs in its own process group so that the children it starts are killed with
    it; a test runner that outlives the hook would defeat the budget.
    """
    kwargs: dict[str, object] = {}
    if os.name == "nt":
        kwargs["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
    else:
        kwargs["start_new_session"] = True
    try:
        proc = subprocess.Popen(list(cmd), stdin=subprocess.DEVNULL, **kwargs)
    except OSError as exc:
        raise HookError(f"cannot start {cmd[0]}: {exc}") from exc
    try:
        return proc.wait(timeout=max(0.1, timeout))
    except subprocess.TimeoutExpired:
        _kill_tree(proc)
        return TIMED_OUT


def _kill_tree(proc: subprocess.Popen) -> None:
    """Stop a tool and everything it started."""
    if os.name == "nt":
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)],
                       capture_output=True, check=False)
    else:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()


def _has_commit(sha: str) -> bool:
    """True when this clone holds the commit."""
    done = subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"],
                          capture_output=True, check=False)
    return done.returncode == 0


def staged_files() -> list[str]:
    """Paths added, copied, modified or renamed in the index."""
    out = _git("diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR")
    return [name for name in out.split("\0") if name]


def pre_commit(settings: Settings, run: Runner = run_tool) -> int:
    """Lint the staged Python files and scan the staged change for secrets.

    Returns
    -------
    int
        0 to let the commit proceed, 1 to refuse it.
    """
    started = time.monotonic()
    staged = staged_files()
    if not staged:
        return 0
    python_files = [name for name in staged if name.endswith(".py") and os.path.isfile(name)]
    steps: list[tuple[str, list[str]]] = []
    if python_files and settings.ruff:
        steps.append(("ruff check", [settings.ruff, "check", "--force-exclude", "--quiet",
                                     "--", *python_files]))
        if settings.check_format:
            steps.append(("ruff format", [settings.ruff, "format", "--check", "--force-exclude",
                                          "--quiet", "--", *python_files]))
    elif python_files:
        print("pre-commit: [NOTE] fasthooks.ruff is unset; lint skipped")
    if settings.gitleaks:
        steps.append(("gitleaks", [settings.gitleaks, "protect", "--staged", "--no-banner",
                                   "--redact", "--log-level", "error"]))
    else:
        print("pre-commit: [NOTE] fasthooks.gitleaks is unset; secret scan skipped")
    for label, cmd in steps:
        status = run(cmd, timeout=PRE_COMMIT_TOOL_LIMIT)
        if status == TIMED_OUT:
            print(f"pre-commit: [STOP] {label} did not finish in "
                  f"{PRE_COMMIT_TOOL_LIMIT:.0f} s", file=sys.stderr)
            return 1
        if status != 0:
            print(f"pre-commit: [STOP] {label} failed (exit {status}); fix it, or bypass "
                  "once with: git commit --no-verify", file=sys.stderr)
            return 1
    print(f"pre-commit: ok ({len(steps)} check(s), {time.monotonic() - started:.1f} s)")
    return 0


def read_refs(lines: Sequence[str]) -> list[Ref]:
    """Parse the lines git writes to a pre-push hook."""
    refs = []
    for line in lines:
        parts = line.split()
        if len(parts) == 4:
            refs.append(Ref(*parts))
    return refs


def pushed_files(remote: str, refs: Sequence[Ref]) -> list[str]:
    """Files touched by the commits this push would add to the remote.

    A commit counts as new when it is reachable from a pushed ref and from neither the
    remote's current value of that ref nor any ref already fetched from that remote.
    """
    found: set[str] = set()
    for ref in refs:
        if ref.local_sha == ZERO:
            continue
        args = ["log", "--no-merges", "--name-only", "--format=", "-z", ref.local_sha,
                "--not", f"--remotes={remote}"]
        if ref.remote_sha != ZERO and _has_commit(ref.remote_sha):
            args.append(ref.remote_sha)
        out = _git(*args)
        found.update(name for name in out.replace("\n", "\0").split("\0") if name)
    return sorted(found)


def _is_test_name(name: str) -> bool:
    return name.endswith(".py") and (name.startswith("test_") or name.endswith("_test.py"))


def select_tests(changed: Sequence[str], tests_dir: str) -> list[str]:
    """Choose the test files for a set of changed paths.

    A changed test file under ``tests_dir`` is chosen if it still exists. A changed source
    file ``<name>.py`` chooses every tracked ``test_<name>.py`` under ``tests_dir``.
    """
    prefix = tests_dir.rstrip("/") + "/"
    tracked = [name for name in _git("ls-files", "-z", "--", tests_dir).split("\0") if name]
    by_base: dict[str, list[str]] = {}
    for name in tracked:
        by_base.setdefault(PurePosixPath(name).name, []).append(name)
    chosen: set[str] = set()
    for path in changed:
        base = PurePosixPath(path).name
        if not base.endswith(".py"):
            continue
        if path.startswith(prefix):
            if _is_test_name(base) and os.path.isfile(path):
                chosen.add(path)
            continue
        stem = base[:-3]
        if stem.startswith("_"):
            continue
        chosen.update(by_base.get(f"test_{stem}.py", []))
    return sorted(chosen)


def pre_push(settings: Settings, remote: str, refs: Sequence[Ref],
             run: Runner = run_tool) -> int:
    """Run the changed tests inside the time budget.

    Returns
    -------
    int
        0 to let the push proceed, 1 to refuse it.
    """
    started = time.monotonic()
    tests = select_tests(pushed_files(remote, refs), settings.tests_dir)
    if not tests:
        print("pre-push: ok (no changed test to run)")
        return 0
    cmd = [settings.python, "-m", "pytest", "-q", "-x", "--no-header", "-p",
           "no:cacheprovider"]
    if settings.marker:
        cmd += ["-m", settings.marker]
    cmd += [*settings.pytest_args, "--", *tests]
    remaining = settings.budget - (time.monotonic() - started)
    print(f"pre-push: {len(tests)} test file(s), budget {settings.budget:.0f} s")
    status = run(cmd, timeout=remaining)
    took = time.monotonic() - started
    if status == TIMED_OUT:
        if settings.on_timeout == "block":
            print(f"pre-push: [STOP] tests did not finish in {settings.budget:.0f} s "
                  "(fasthooks.onTimeout = block)", file=sys.stderr)
            return 1
        print(f"pre-push: [NOTE] tests did not finish in {settings.budget:.0f} s and were "
              "stopped; the push goes ahead UNTESTED by this hook. Run the suite yourself.",
              file=sys.stderr)
        return 0
    if status in (0, 5):  # 5: pytest collected nothing
        print(f"pre-push: ok ({took:.1f} s)")
        return 0
    print(f"pre-push: [STOP] tests failed (pytest exit {status}, {took:.1f} s); fix them, "
          "or bypass once with: git push --no-verify", file=sys.stderr)
    return 1


def main(argv: Sequence[str] | None = None) -> int:
    """Entry point for the two wrappers: ``fast_hooks.py pre-commit|pre-push [args]``."""
    args = list(sys.argv[1:] if argv is None else argv)
    if not args or args[0] not in ("pre-commit", "pre-push"):
        print("usage: fast_hooks.py pre-commit | pre-push <remote> <url>", file=sys.stderr)
        return 1
    try:
        top = _git("rev-parse", "--show-toplevel")
        os.chdir(top)
        settings = load_settings()
        if args[0] == "pre-commit":
            return pre_commit(settings)
        remote = args[1] if len(args) > 1 else "origin"
        return pre_push(settings, remote, read_refs(sys.stdin.read().splitlines()))
    except HookError as exc:
        print(f"{args[0]}: [STOP] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
