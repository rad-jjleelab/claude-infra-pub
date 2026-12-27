"""Tests for project-hooks/fast_hooks.py and bin/install_project_hooks.sh.

Written for ``unittest`` so the installer can run this file with any interpreter before it
installs anything (``python -I tests/test_fast_hooks.py``); pytest collects it as well.

The hooks must be fast, must call their tools by absolute path, and must never open a
network or cluster connection. Tests that need a real ``ruff``, ``gitleaks``, ``pytest`` or
``bash`` skip when it is absent, and say so.

Three tiers, chosen by ``FAST_HOOKS_TIER`` (and, under pytest, by the same-named markers):

=========  ==========================================  ==================================
tier       what runs                                   hard limit when run as a script
=========  ==========================================  ==================================
``fast``   the hook logic against a fake git; starts   10 s (the installer runs this
           no process at all                           before every install)
``slow``   fast, plus real git, ruff, gitleaks,        60 s
           pytest and one real install
``all``    everything (the default; HPC CI)            none
=========  ==========================================  ==================================
"""
from __future__ import annotations

import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
HOOKS = ROOT / "project-hooks"
INSTALLER = ROOT / "bin" / "install_project_hooks.sh"

_spec = importlib.util.spec_from_file_location("fast_hooks", HOOKS / "fast_hooks.py")
fast_hooks = importlib.util.module_from_spec(_spec)
sys.modules["fast_hooks"] = fast_hooks
_spec.loader.exec_module(fast_hooks)

ZERO = "0" * 40
# The installer skips its own harness run when the harness is what started it.
IN_HARNESS = dict(os.environ, FAST_HOOKS_IN_SELF_TEST="1")


def _find_ruff() -> str | None:
    """A real ruff: beside this interpreter, or on PATH."""
    here = Path(sys.executable).parent
    for cand in (here / "Scripts" / "ruff.exe", here / "Library" / "bin" / "ruff.exe",
                 here / "ruff.exe", here / "ruff", here / "bin" / "ruff"):
        if cand.is_file():
            return str(cand)
    return shutil.which("ruff")


RUFF = _find_ruff()
GITLEAKS = shutil.which("gitleaks")
BASH = shutil.which("bash")
try:
    import pytest as _pytest
except ImportError:
    _pytest = None
HAVE_PYTEST = _pytest is not None

TIER = os.environ.get("FAST_HOOKS_TIER", "all").lower()
LIMIT_SECONDS = {"fast": 10.0, "slow": 60.0}  # hard, when this file is run as a script
_RUNS_IN = {"slow": ("slow", "all"), "integration": ("all",)}


def tier(name: str):
    """Put a test or a class in the ``slow`` or the ``integration`` tier."""
    def mark(obj):
        if _pytest is not None:
            obj = getattr(_pytest.mark, name)(obj)
        return unittest.skipUnless(TIER in _RUNS_IN[name],
                                   f"{name} tier; FAST_HOOKS_TIER={TIER}")(obj)
    return mark


_IDENT = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@users.noreply.github.com",
          "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@users.noreply.github.com"}
os.environ.update(_IDENT)  # identity for the throwaway repositories, with no config calls


def git(repo: Path, *args: str) -> str:
    done = subprocess.run(["git", "-C", str(repo), "-c", "commit.gpgsign=false", *args],
                          capture_output=True, text=True, encoding="utf-8", check=True)
    return done.stdout.strip()


def write(path: Path, text: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


class RepoCase(unittest.TestCase):
    """A throwaway git repository with one commit."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="fast-hooks-")
        self.addCleanup(self._tmp.cleanup)
        self.repo = Path(self._tmp.name) / "proj"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "main")
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "init")
        self._cwd = os.getcwd()
        os.chdir(self.repo)
        self.addCleanup(os.chdir, self._cwd)

    def settings(self, **over: object) -> "fast_hooks.Settings":
        base = dict(python=sys.executable, ruff=RUFF, gitleaks=None, budget=10.0,
                    on_timeout="allow", check_format=False, tests_dir="tests",
                    marker="", pytest_args=())
        base.update(over)
        return fast_hooks.Settings(**base)

    def commit(self, rel: str, text: str, message: str = "c") -> str:
        write(self.repo / rel, text)
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-q", "-m", message)
        return git(self.repo, "rev-parse", "HEAD")


# ── fast tier: the logic, against a fake git ────────────────────────────────────────────────


class FastCase(unittest.TestCase):
    """The hook logic with git replaced by canned output; starting a process fails the test."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="fast-hooks-")
        self.addCleanup(self._tmp.cleanup)
        self.here = Path(self._tmp.name)
        self._cwd = os.getcwd()
        os.chdir(self.here)
        self.addCleanup(os.chdir, self._cwd)
        self.git_out: dict[str, str] = {}
        self.git_calls: list[tuple[str, ...]] = []
        fast_hooks._CACHE.clear()
        for target, new in (("_git", self._fake_git), ("_has_commit", lambda sha: True)):
            patcher = mock.patch.object(fast_hooks, target, new)
            patcher.start()
            self.addCleanup(patcher.stop)
        popen = mock.patch.object(subprocess, "Popen", side_effect=AssertionError(
            "a fast-tier test started a process; put it in the slow tier"))
        popen.start()
        self.addCleanup(popen.stop)

    def _fake_git(self, *args: str, check: bool = True) -> str:
        self.git_calls.append(args)
        return self.git_out.get(args[0], "")

    def config(self, **values: str) -> None:
        """Canned ``git config --null --get-regexp`` output for ``fasthooks.*``."""
        values.setdefault("python", sys.executable)
        self.git_out["config"] = "".join(f"fasthooks.{k.lower()}\n{v}\0"
                                         for k, v in values.items())

    def settings(self, **over: object) -> "fast_hooks.Settings":
        base = dict(python="/abs/python", ruff=None, gitleaks=None, budget=10.0,
                    on_timeout="allow", check_format=False, tests_dir="tests",
                    marker="", pytest_args=())
        base.update(over)
        return fast_hooks.Settings(**base)

    def stage(self, *names: str) -> None:
        for name in names:
            write(self.here / name, "x = 1\n")
        self.git_out["diff"] = "".join(f"{n}\0" for n in names)


class TestSettingsLogic(FastCase):
    def test_budget_is_clamped_to_sixty_seconds(self) -> None:
        for raw, want in (("600", 60.0), ("0", 1.0), ("-3", 1.0), ("junk", 10.0), ("25", 25.0)):
            self.config(budget=raw)
            self.assertEqual(fast_hooks.load_settings().budget, want, raw)

    def test_defaults_and_one_git_call(self) -> None:
        self.config()
        s = fast_hooks.load_settings()
        self.assertEqual((s.budget, s.on_timeout, s.check_format), (10.0, "allow", False))
        self.assertEqual((s.ruff, s.gitleaks, s.tests_dir), (None, None, "tests"))
        self.assertEqual(s.marker, "not slow and not integration")
        self.assertEqual(len(self.git_calls), 1)

    def test_values_are_read_whatever_the_key_case(self) -> None:
        self.config(onTimeout="BLOCK", format="true", tests="spec/", testMarker="",
                    pytestArgs="-o addopts= --maxfail 2")
        s = fast_hooks.load_settings()
        self.assertEqual((s.on_timeout, s.check_format, s.tests_dir), ("block", True, "spec"))
        self.assertEqual(s.pytest_args, ("-o", "addopts=", "--maxfail", "2"))

    def test_an_unknown_timeout_policy_is_an_error(self) -> None:
        self.config(onTimeout="maybe")
        with self.assertRaises(fast_hooks.HookError):
            fast_hooks.load_settings()

    def test_python_is_required(self) -> None:
        self.git_out["config"] = ""
        with self.assertRaises(fast_hooks.HookError):
            fast_hooks.load_settings()

    def test_a_tool_path_that_does_not_exist_is_an_error_not_a_skip(self) -> None:
        self.config(ruff=str(self.here / "no" / "ruff.exe"))
        with self.assertRaises(fast_hooks.HookError):
            fast_hooks.load_settings()

    def test_tools_must_be_absolute_paths(self) -> None:
        self.config(ruff="ruff")
        with self.assertRaises(fast_hooks.HookError):
            fast_hooks.load_settings()


class TestPreCommitLogic(FastCase):
    def run_hook(self, status: int = 0, **over: object) -> tuple[int, list[list[str]]]:
        calls: list[list[str]] = []
        rc = fast_hooks.pre_commit(self.settings(**over),
                                   run=lambda cmd, **k: calls.append(cmd) or status)
        return rc, calls

    def test_nothing_staged_passes_without_running_a_tool(self) -> None:
        self.assertEqual(self.run_hook(ruff="/abs/ruff", gitleaks="/abs/gitleaks"), (0, []))

    def test_only_staged_python_files_reach_ruff(self) -> None:
        self.stage("a.py", "notes.txt")
        write(self.here / "b.py", "y = 1\n")
        self.git_out["diff"] += "gone.py\0"  # staged, but no longer a file
        rc, calls = self.run_hook(ruff="/abs/ruff")
        self.assertEqual((rc, len(calls)), (0, 1))
        self.assertEqual(calls[0][:2], ["/abs/ruff", "check"])
        self.assertEqual(calls[0][calls[0].index("--") + 1:], ["a.py"])

    def test_format_check_runs_only_when_switched_on(self) -> None:
        self.stage("a.py")
        self.assertEqual([c[1] for c in self.run_hook(ruff="/abs/ruff")[1]], ["check"])
        calls = self.run_hook(ruff="/abs/ruff", check_format=True)[1]
        self.assertEqual([c[1] for c in calls], ["check", "format"])

    def test_gitleaks_runs_on_any_staged_change_by_absolute_path(self) -> None:
        self.stage("notes.txt")
        rc, calls = self.run_hook(gitleaks="/abs/gitleaks")
        self.assertEqual((rc, len(calls)), (0, 1))
        self.assertEqual(calls[0][0], "/abs/gitleaks")
        self.assertIn("--staged", calls[0])

    def test_a_failing_tool_or_one_that_times_out_blocks_the_commit(self) -> None:
        self.stage("a.py")
        self.assertEqual(self.run_hook(status=1, ruff="/abs/ruff")[0], 1)
        self.assertEqual(self.run_hook(status=fast_hooks.TIMED_OUT, ruff="/abs/ruff")[0], 1)

    def test_the_commit_hook_runs_no_tests(self) -> None:
        self.stage("tests/test_a.py")
        calls = self.run_hook(ruff="/abs/ruff", gitleaks="/abs/gitleaks")[1]
        self.assertFalse([c for c in calls if "pytest" in c])


class TestPrePushLogic(FastCase):
    REF = fast_hooks.Ref("refs/heads/main", "b" * 40, "refs/heads/main", "a" * 40)

    def push(self, status: int = 0, **over: object) -> tuple[int, list[tuple[list[str], float]]]:
        calls: list[tuple[list[str], float]] = []

        def run(cmd: list[str], timeout: float) -> int:
            calls.append((cmd, timeout))
            return status

        return fast_hooks.pre_push(self.settings(**over), "origin", [self.REF], run=run), calls

    def changed(self, *names: str) -> None:
        """Canned ``git log`` (files pushed) and ``git ls-files`` (tracked tests)."""
        self.git_out["log"] = "".join(f"{n}\0" for n in names)
        tests = [n for n in names if n.startswith("tests/")]
        for name in tests:
            write(self.here / name, "def test_a():\n    assert True\n")
        self.git_out["ls-files"] = "".join(f"{n}\0" for n in tests)

    def test_refs_are_parsed_and_malformed_lines_dropped(self) -> None:
        refs = fast_hooks.read_refs([f"refs/heads/x {'b' * 40} refs/heads/x {ZERO}", "junk", ""])
        self.assertEqual(refs, [fast_hooks.Ref("refs/heads/x", "b" * 40, "refs/heads/x", ZERO)])

    def test_deletions_and_empty_input_select_nothing(self) -> None:
        self.assertEqual(fast_hooks.pushed_files("origin", []), [])
        refs = [fast_hooks.Ref("(delete)", ZERO, "refs/heads/x", "a" * 40)]
        self.assertEqual(fast_hooks.pushed_files("origin", refs), [])
        self.assertEqual(self.git_calls, [])

    def test_pushed_files_asks_only_for_commits_the_remote_lacks(self) -> None:
        self.git_out["log"] = "src/a.py\0\ntests/test_b.py\0src/a.py\0"
        self.assertEqual(fast_hooks.pushed_files("origin", [self.REF]),
                         ["src/a.py", "tests/test_b.py"])
        args = self.git_calls[-1]
        self.assertIn("--remotes=origin", args)
        self.assertEqual((args[args.index("--not") - 1], args[-1]), ("b" * 40, "a" * 40))

    def test_tests_are_chosen_by_changed_test_file_and_by_mirrored_source_name(self) -> None:
        write(self.here / "tests" / "test_other.py", "")
        self.git_out["ls-files"] = ("tests/test_alpha.py\0tests/unit/test_gamma.py\0"
                                    "tests/test_other.py\0")
        chosen = fast_hooks.select_tests(
            ["src/pkg/alpha.py", "src/pkg/gamma.py", "tests/test_beta_gone.py", "docs/x.md",
             "src/pkg/__init__.py", "tests/test_other.py", "tests/conftest.py"], "tests")
        self.assertEqual(chosen, ["tests/test_alpha.py", "tests/test_other.py",
                                  "tests/unit/test_gamma.py"])

    def test_no_changed_test_runs_nothing(self) -> None:
        self.changed("docs/x.md")
        self.assertEqual(self.push(), (0, []))

    def test_the_tests_run_by_the_recorded_python_inside_the_budget(self) -> None:
        self.changed("tests/test_a.py")
        rc, calls = self.push(python="/abs/python", budget=7.0, marker="not slow",
                              pytest_args=("-o", "addopts="))
        cmd, timeout = calls[0]
        self.assertEqual((rc, len(calls)), (0, 1))
        self.assertEqual(cmd[:3], ["/abs/python", "-m", "pytest"])
        self.assertEqual(cmd[cmd.index("-m", 2) + 1], "not slow")
        self.assertEqual(cmd[cmd.index("--") + 1:], ["tests/test_a.py"])
        self.assertTrue(0.0 < timeout <= 7.0)

    def test_exit_status_decides_and_nothing_collected_is_not_a_failure(self) -> None:
        self.changed("tests/test_a.py")
        self.assertEqual([self.push(status=s)[0] for s in (0, 5, 1, 2)], [0, 0, 1, 1])

    def test_a_timeout_allows_by_default_and_blocks_when_configured_to(self) -> None:
        self.changed("tests/test_a.py")
        self.assertEqual(self.push(status=fast_hooks.TIMED_OUT)[0], 0)
        self.assertEqual(self.push(status=fast_hooks.TIMED_OUT, on_timeout="block")[0], 1)


class TestEntryPoint(FastCase):
    def test_an_unknown_hook_name_is_refused(self) -> None:
        self.assertEqual(fast_hooks.main([]), 1)
        self.assertEqual(fast_hooks.main(["post-merge"]), 1)

    def test_a_broken_install_stops_the_hook_instead_of_passing(self) -> None:
        self.git_out["rev-parse"] = str(self.here)
        self.git_out["config"] = ""
        self.assertEqual(fast_hooks.main(["pre-commit"]), 1)


class TestNoRemoteWork(unittest.TestCase):
    def test_hook_sources_name_no_cluster_or_network_program(self) -> None:
        """The hooks are local only: no ssh, no job submission, no API client."""
        banned = ("ssh", "sbatch", "srun", "rsync", "scp", "curl", "wget", "ci_pr",
                  "urllib", "socket", "http.client", "requests")
        for name in ("fast_hooks.py", "pre-commit", "pre-push"):
            text = (HOOKS / name).read_text(encoding="utf-8")
            code = "\n".join(line for line in text.splitlines()
                             if not line.lstrip().startswith("#"))
            if name.endswith(".py"):
                code = code.split('"""', 2)[-1]
            for word in banned:
                self.assertNotIn(word, code, f"{name} mentions {word}")
        self.assertNotIn('"gh"', (HOOKS / "fast_hooks.py").read_text(encoding="utf-8"))


# ── slow tier: real git and real tools ──────────────────────────────────────────────────────


@tier("slow")
class TestRealGit(RepoCase):
    def test_settings_come_from_the_git_config_of_this_clone(self) -> None:
        git(self.repo, "config", "fasthooks.python", sys.executable)
        git(self.repo, "config", "fasthooks.budget", "600")
        s = fast_hooks.load_settings()
        self.assertEqual((s.budget, s.on_timeout, s.ruff), (60.0, "allow", None))

    def test_only_staged_python_files_reach_ruff(self) -> None:
        write(self.repo / "a.py", "x = 1\n")
        write(self.repo / "b.py", "y = 1\n")
        write(self.repo / "notes.txt", "n\n")
        git(self.repo, "add", "a.py", "notes.txt")
        calls: list[list[str]] = []
        rc = fast_hooks.pre_commit(self.settings(ruff="/abs/ruff"),
                                   run=lambda cmd, **k: calls.append(cmd) or 0)
        self.assertEqual((rc, len(calls)), (0, 1))
        self.assertIn("a.py", calls[0])
        self.assertNotIn("b.py", calls[0])
        self.assertNotIn("notes.txt", calls[0])

    def test_files_and_tests_of_commits_the_remote_does_not_have(self) -> None:
        base = git(self.repo, "rev-parse", "HEAD")
        self.commit("tests/test_alpha.py", "def test_a():\n    assert True\n")
        self.commit("src/pkg/alpha.py", "a = 1\n")
        head = self.commit("tests/test_beta.py", "def test_b():\n    assert True\n")
        refs = [fast_hooks.Ref("refs/heads/main", head, "refs/heads/main", base)]
        pushed = fast_hooks.pushed_files("origin", refs)
        self.assertEqual(pushed, ["src/pkg/alpha.py", "tests/test_alpha.py",
                                  "tests/test_beta.py"])
        self.assertEqual(fast_hooks.select_tests(["src/pkg/alpha.py"], "tests"),
                         ["tests/test_alpha.py"])


@tier("slow")
class TestRealTools(RepoCase):
    @unittest.skipUnless(RUFF, "no ruff beside this interpreter or on PATH")
    def test_real_ruff_blocks_a_lint_error_and_passes_clean_code(self) -> None:
        write(self.repo / "ruff.toml", '[lint]\nselect = ["E", "F"]\n')
        write(self.repo / "bad.py", "import os\nx = undefined_name\n")
        git(self.repo, "add", "bad.py")
        self.assertEqual(fast_hooks.pre_commit(self.settings()), 1)
        git(self.repo, "rm", "-q", "--cached", "bad.py")
        write(self.repo / "good.py", "x = 1\n")
        git(self.repo, "add", "good.py")
        self.assertEqual(fast_hooks.pre_commit(self.settings()), 0)

    @unittest.skipUnless(GITLEAKS, "gitleaks is not on PATH")
    def test_real_gitleaks_blocks_a_staged_secret(self) -> None:
        key = "-----BEGIN RSA PRIVATE " + "KEY-----\n" + "MIIEpAIBAAKCAQEA" + "x7Q2" * 12 + "\n"
        write(self.repo / "k.txt", key + "-----END RSA PRIVATE " + "KEY-----\n")
        git(self.repo, "add", "k.txt")
        rc = fast_hooks.pre_commit(self.settings(ruff=None, gitleaks=os.path.realpath(GITLEAKS)))
        self.assertEqual(rc, 1)


@unittest.skipUnless(HAVE_PYTEST, "pytest is not installed for this interpreter")
class TestPrePushRun(RepoCase):
    def _push(self, text: str, **over: object) -> tuple[int, float]:
        base = git(self.repo, "rev-parse", "HEAD")
        head = self.commit("tests/test_it.py", text)
        refs = [fast_hooks.Ref("refs/heads/main", head, "refs/heads/main", base)]
        t0 = time.monotonic()
        rc = fast_hooks.pre_push(self.settings(**over), "origin", refs)
        return rc, time.monotonic() - t0

    @tier("slow")
    def test_passing_tests_allow_the_push(self) -> None:
        self.assertEqual(self._push("def test_ok():\n    assert True\n")[0], 0)

    @tier("slow")
    def test_a_failing_test_blocks_the_push(self) -> None:
        self.assertEqual(self._push("def test_no():\n    assert False\n")[0], 1)

    @tier("integration")
    def test_no_test_collected_is_not_a_failure(self) -> None:
        self.assertEqual(self._push("x = 1\n")[0], 0)

    @tier("slow")
    def test_the_budget_is_hard_and_a_timeout_allows_by_default(self) -> None:
        rc, took = self._push("import time\n\ndef test_slow():\n    time.sleep(60)\n", budget=2.0)
        self.assertEqual(rc, 0)
        self.assertLess(took, 12.0)

    @tier("integration")
    def test_a_timeout_blocks_when_configured_to(self) -> None:
        rc, took = self._push("import time\n\ndef test_slow():\n    time.sleep(60)\n",
                              budget=2.0, on_timeout="block")
        self.assertEqual(rc, 1)
        self.assertLess(took, 12.0)


@unittest.skipUnless(BASH, "bash is not on PATH")
class TestInstaller(RepoCase):
    def _install(self, *args: str, repo: Path | None = None) -> subprocess.CompletedProcess:
        cmd = [BASH, str(INSTALLER), "--repo", str(repo or self.repo),
               "--python", sys.executable, *args]
        return subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8",
                              errors="replace", env=IN_HARNESS)

    def _hooks_path(self) -> Path:
        return Path(git(self.repo, "config", "--local", "--get", "core.hooksPath"))

    @tier("slow")
    def test_install_sets_hooks_path_and_tool_paths_and_the_hooks_run(self) -> None:
        done = self._install()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        dest = self._hooks_path()
        self.assertTrue(dest.is_absolute())
        for name in ("pre-commit", "pre-push", "fast_hooks.py"):
            self.assertTrue((dest / name).is_file(), name)
        self.assertEqual(Path(git(self.repo, "config", "--get", "fasthooks.python")),
                         Path(sys.executable))
        self.assertEqual(self._install("--check").returncode, 0)
        # a real commit goes through the installed hook
        write(self.repo / "ok.txt", "ok\n")
        git(self.repo, "add", "ok.txt")
        git(self.repo, "commit", "-q", "-m", "through the hook")

    @tier("integration")
    def test_check_reports_a_missing_or_stale_install_and_installs_nothing(self) -> None:
        self.assertEqual(self._install("--check").returncode, 1)
        self.assertEqual(self._install().returncode, 0)
        (self._hooks_path() / "fast_hooks.py").write_text("# edited\n", encoding="utf-8")
        self.assertEqual(self._install("--check").returncode, 1)

    @tier("integration")
    def test_refuses_a_repository_that_carries_the_claude_infra_gate(self) -> None:
        write(self.repo / "hooks" / "claude-infra-pre-push", "#!/bin/sh\n")
        git(self.repo, "add", "hooks/claude-infra-pre-push")
        git(self.repo, "commit", "-q", "-m", "gate")
        done = self._install()
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("gate", done.stderr)

    @tier("integration")
    def test_refuses_to_shadow_existing_hooks_unless_told(self) -> None:
        hook = Path(git(self.repo, "rev-parse", "--git-path", "hooks")) / "pre-commit"
        hook = hook if hook.is_absolute() else self.repo / hook
        write(hook, "#!/bin/sh\nexit 0\n")
        self.assertEqual(self._install().returncode, 2)
        self.assertEqual(self._install("--shadow-existing").returncode, 0)

    @tier("integration")
    def test_refuses_a_python_that_does_not_exist(self) -> None:
        cmd = [BASH, str(INSTALLER), "--repo", str(self.repo), "--python",
               str(self.repo / "nope" / "python.exe")]
        done = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8",
                              errors="replace", env=IN_HARNESS)
        self.assertEqual(done.returncode, 2)

    @tier("integration")
    def test_uninstall_removes_the_setting(self) -> None:
        self.assertEqual(self._install().returncode, 0)
        self.assertEqual(self._install("--uninstall").returncode, 0)
        done = subprocess.run(["git", "-C", str(self.repo), "config", "--local", "--get",
                               "core.hooksPath"], capture_output=True, text=True)
        self.assertNotEqual(done.returncode, 0)

    @tier("integration")
    def test_a_failing_self_test_stops_the_install(self) -> None:
        """A copy of the installer whose harness fails installs nothing."""
        src = Path(self._tmp.name) / "src"
        shutil.copytree(HOOKS, src / "project-hooks")
        write(src / "bin" / "install_project_hooks.sh", INSTALLER.read_text(encoding="utf-8"))
        write(src / "tests" / "test_fast_hooks.py", "import sys\nsys.exit(1)\n")
        env = {k: v for k, v in os.environ.items() if k != "FAST_HOOKS_IN_SELF_TEST"}
        cmd = [BASH, str(src / "bin" / "install_project_hooks.sh"), "--repo", str(self.repo),
               "--python", sys.executable]
        done = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8",
                              errors="replace", env=env)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        probe = subprocess.run(["git", "-C", str(self.repo), "config", "--local", "--get",
                                "core.hooksPath"], capture_output=True, text=True)
        self.assertNotEqual(probe.returncode, 0)
        self.assertFalse((Path(git(self.repo, "rev-parse", "--path-format=absolute",
                                   "--git-common-dir")) / "fast-hooks").exists())


def _watchdog() -> None:
    """Stop a ``fast`` or ``slow`` run that outlives its hard limit."""
    limit = LIMIT_SECONDS.get(TIER)
    if limit is None:
        return

    def stop() -> None:
        print(f"\n[STOP] the {TIER} tier did not finish in {limit:.0f} s; that limit is hard. "
              "Move the slow test to the next tier.", file=sys.stderr, flush=True)
        os._exit(124)

    timer = threading.Timer(limit, stop)
    timer.daemon = True
    timer.start()


if __name__ == "__main__":
    _watchdog()
    unittest.main(verbosity=1)
