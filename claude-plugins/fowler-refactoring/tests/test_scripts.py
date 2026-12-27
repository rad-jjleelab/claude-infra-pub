"""Behaviour tests for the plugin's enforcement scripts.

``bar_report``, ``bar_compare``, ``pin_ledger`` and ``public_surface`` are what turn the
skills' rules into checks. Each test here is a case in which a script once reported success
on a run that was not a success (adversarial evaluation, 2026-12-03); the pytest output
used as input was captured from pytest 9, not composed.
"""

from __future__ import annotations

import importlib.util
import io
import sys
from pathlib import Path
from types import ModuleType

import pytest

pytestmark = pytest.mark.unit

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"


def _load(name: str) -> ModuleType:
    """Import ``scripts/<name>.py`` by path (``scripts/`` is not a package)."""
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / f"{name}.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


bar_report = _load("bar_report")
bar_compare = _load("bar_compare")
pin_ledger = _load("pin_ledger")
public_surface = _load("public_surface")


def _write(path: Path, text: str, encoding: str = "utf-8") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding=encoding)
    return path


def _ascii_only(text: str) -> bool:
    return all(ord(ch) < 128 for ch in text)


# -- bar_report ---------------------------------------------------------------------------


def _bar(monkeypatch: pytest.MonkeyPatch, text: str, *argv: str) -> int:
    monkeypatch.setattr(sys, "stdin", io.StringIO(text))
    return bar_report.main(list(argv))


GREEN = "........\n2 passed, 2 xfailed in 0.11s\n"


def test_bar_green_run_passes_the_check(monkeypatch, capsys) -> None:
    """A clean run is reported with all three counts and exits 0."""
    assert _bar(monkeypatch, GREEN, "--check") == 0
    assert "2 passed / 2 xfailed / 0 XPASS" in capsys.readouterr().out


@pytest.mark.parametrize(
    "summary",
    [
        "40 passed, 3 xfailed, 1 error in 1.02s",
        "===== 40 passed, 3 xfailed, 2 errors in 1.02s =====",
        "1 failed, 3 passed in 0.10s",
    ],
)
def test_bar_check_fails_on_errors_and_failures(monkeypatch, summary: str) -> None:
    """A collection or fixture error is not a green bar, whatever the passed count."""
    assert _bar(monkeypatch, summary + "\n", "--check") == 1


@pytest.mark.parametrize("text", ["no tests ran in 0.01s\n", "5 deselected in 0.01s\n"])
def test_bar_check_fails_when_no_test_ran(monkeypatch, text: str) -> None:
    """Zero tests executed proves nothing about behaviour."""
    assert _bar(monkeypatch, text, "--check") == 1


@pytest.mark.parametrize("text", ["", "Traceback (most recent call last):\nImportError: x\n"])
def test_bar_check_rejects_output_with_no_summary_line(monkeypatch, text: str) -> None:
    """Output that is not a pytest run is unusable input (exit 2), not a bar of zeros."""
    assert _bar(monkeypatch, text, "--check") == 2


def test_bar_counts_come_from_the_summary_line_only(monkeypatch, capsys) -> None:
    """Counts echoed inside a failing assertion are not the bar."""
    text = (
        "E   AssertionError: assert '37 passed, 0 failed' == ''\n"
        "FAILED test_e.py::test_fail - AssertionError: assert '37 passed, 0 failed' == ''\n"
        "1 failed, 3 passed in 0.31s\n"
    )
    assert _bar(monkeypatch, text, "--check") == 1
    assert "3 passed / 0 xfailed / 0 XPASS" in capsys.readouterr().out


def test_bar_counts_a_strict_xpass_as_xpass(monkeypatch, capsys) -> None:
    """pytest reports a strict XPASS under ``failed``; the bar must still call it XPASS.

    The pins this plugin mandates are strict, so without this the third count is always 0.
    """
    text = (
        "[XPASS(strict)] RULING_A: x\n"
        "=========================== short test summary info ====================\n"
        "FAILED test_e.py::test_strict_now_passes - [XPASS(strict)] RULING_A: x\n"
        "1 failed, 3 passed, 1 xfailed in 0.31s\n"
    )
    assert _bar(monkeypatch, text, "--check") == 1
    out = capsys.readouterr().out
    assert "3 passed / 1 xfailed / 1 XPASS" in out
    assert "0 FAILED" not in out and "1 FAILED" not in out


def test_bar_reports_skipped_and_deselected(monkeypatch, capsys) -> None:
    """A test that stopped running must be visible in the bar."""
    assert _bar(monkeypatch, "3 passed, 2 skipped, 4 deselected in 0.1s\n") == 0
    out = capsys.readouterr().out
    assert "2 skipped" in out and "4 deselected" in out


def test_bar_output_is_ascii(monkeypatch, capsys) -> None:
    """A cp1252 console must not turn a failure report into a UnicodeEncodeError."""
    _bar(monkeypatch, "[XPASS(strict)] r\n2 failed, 1 passed, 1 xpassed, 1 error in 0.1s\n")
    assert _ascii_only(capsys.readouterr().out)


# -- bar_compare --------------------------------------------------------------------------

_CASE = {
    "passed": '<testcase classname="t" name="{n}" />',
    "xfailed": '<testcase classname="t" name="{n}"><skipped type="pytest.xfail" message="r"/>'
    "</testcase>",
    "skipped": '<testcase classname="t" name="{n}"><skipped type="pytest.skip" message="s"/>'
    "</testcase>",
    "failed": '<testcase classname="t" name="{n}"><failure message="boom">b</failure></testcase>',
    "xpassed": '<testcase classname="t" name="{n}"><failure message="[XPASS(strict)] r">x'
    "</failure></testcase>",
    "error": '<testcase classname="t" name="{n}"><error message="e">e</error></testcase>',
}


def _junit(path: Path, **outcomes: str) -> Path:
    cases = "".join(_CASE[o].format(n=n) for n, o in outcomes.items())
    return _write(path, f'<testsuites><testsuite name="pytest">{cases}</testsuite></testsuites>')


def test_compare_identical_runs_agree(tmp_path: Path) -> None:
    """The same tests with the same outcomes is the only result that exits 0."""
    a = _junit(tmp_path / "a.xml", test_a="passed", test_b="xfailed")
    b = _junit(tmp_path / "b.xml", test_a="passed", test_b="xfailed")
    assert bar_compare.main([str(a), str(b)]) == 0


def test_compare_detects_a_vanished_test(tmp_path: Path, capsys) -> None:
    """A deleted or renamed test leaves the counts plausible and the bar green."""
    a = _junit(tmp_path / "a.xml", test_a="passed", test_b="passed")
    b = _junit(tmp_path / "b.xml", test_a="passed")
    assert bar_compare.main([str(a), str(b)]) == 1
    assert "t::test_b" in capsys.readouterr().out


@pytest.mark.parametrize("after", ["skipped", "xfailed", "failed", "xpassed", "error"])
def test_compare_detects_an_outcome_change(tmp_path: Path, after: str) -> None:
    """A test that newly skips or newly xfails is a behaviour-relevant change."""
    a = _junit(tmp_path / "a.xml", test_a="passed", test_b="passed")
    b = _junit(tmp_path / "b.xml", test_a="passed", test_b=after)
    assert bar_compare.main([str(a), str(b)]) == 1


def test_compare_reports_added_tests_without_failing(tmp_path: Path, capsys) -> None:
    """New tests are listed; they do not hide anything, so they do not fail the check."""
    a = _junit(tmp_path / "a.xml", test_a="passed")
    b = _junit(tmp_path / "b.xml", test_a="passed", test_new="passed")
    assert bar_compare.main([str(a), str(b)]) == 0
    assert "t::test_new" in capsys.readouterr().out


def test_compare_expected_flips_must_match_exactly(tmp_path: Path) -> None:
    """A repair passes only when the observed flips equal the predicted set."""
    a = _junit(tmp_path / "a.xml", test_a="passed", test_d="xfailed", test_c="passed")
    b = _junit(tmp_path / "b.xml", test_a="passed", test_d="passed", test_c="passed")
    assert bar_compare.main([str(a), str(b), "--expect", "t::test_d=passed"]) == 0
    # a surprise: an unpredicted flip
    c = _junit(tmp_path / "c.xml", test_a="passed", test_d="passed", test_c="failed")
    assert bar_compare.main([str(a), str(c), "--expect", "t::test_d=passed"]) == 1
    # a no-show: a predicted flip that did not happen
    assert bar_compare.main([str(a), str(a), "--expect", "t::test_d=passed"]) == 1


def test_compare_rejects_unusable_input(tmp_path: Path) -> None:
    """A missing, malformed or empty report is exit 2, never agreement."""
    a = _junit(tmp_path / "a.xml", test_a="passed")
    assert bar_compare.main([str(a), str(tmp_path / "missing.xml")]) == 2
    assert bar_compare.main([str(a), str(_write(tmp_path / "bad.xml", "<oops"))]) == 2
    empty = _write(tmp_path / "e.xml", "<testsuites><testsuite/></testsuites>")
    assert bar_compare.main([str(empty), str(empty)]) == 2


# -- pin_ledger ---------------------------------------------------------------------------

_PINS = '''\
import pytest

RULING_A = "ruled DEFECT 2026-01-01 (a): empty input should raise"
RULING_B = "ruled DEFECT 2026-01-01 (b)"
RULING_C = "ruled DEFECT 2026-01-01 (c)"
RULING_D = "ruled DEFECT 2026-01-01 (d)"
RULING_E = "ruled DEFECT 2026-01-01 (e)"
STRICT = True
defect = pytest.mark.xfail(strict=True, reason=RULING_C)


def test_pin_as_is():
    assert len('x') == 1, (RULING_A, RULING_B, RULING_C, RULING_D, RULING_E)


@pytest.mark.xfail(strict=True, reason=RULING_A)
def test_plain():
    assert 0


@pytest.mark.parametrize(
    "s", ["1", pytest.param("", marks=pytest.mark.xfail(strict=True, reason=RULING_B))]
)
def test_param(s):
    assert s


@defect
def test_alias():
    assert 0


@pytest.mark.xfail(strict=True, reason=RULING_D)
class TestGroup:
    def test_in_class(self):
        assert 0


@pytest.mark.xfail(strict=STRICT, reason=RULING_E)
def test_named_strict():
    assert 0
'''


def _vocab(rows: list) -> dict[str, str]:
    return {row.where: row.vocab for row in rows}


def test_ledger_finds_every_form_of_strict_xfail(tmp_path: Path) -> None:
    """Decorator, ``pytest.param`` marks, alias, class decorator and ``strict=<Name>``."""
    _write(tmp_path / "test_forms.py", _PINS)
    result = pin_ledger.collect(tmp_path)
    assert len(result.rows) == 5, [r.where for r in result.rows]
    assert all(r.vocab == "RULING_" and r.strict is True for r in result.rows)
    assert pin_ledger.main([str(tmp_path)]) == 0


def test_ledger_finds_module_pytestmark_and_suffix_named_files(tmp_path: Path) -> None:
    """``pytestmark = ...`` and ``*_test.py`` are both collected by pytest."""
    _write(
        tmp_path / "pins_test.py",
        'import pytest\nRULING_A = "x"\n'
        "pytestmark = pytest.mark.xfail(strict=True, reason=RULING_A)\n"
        "def test_as_is_companion():\n    assert len('x') == 1, RULING_A\n",
    )
    result = pin_ledger.collect(tmp_path)
    assert [r.vocab for r in result.rows] == ["RULING_"]


def test_ledger_reads_bom_and_coding_cookie_files(tmp_path: Path) -> None:
    """A file pytest can import is a file the ledger must read."""
    body = (
        'import pytest\nRULING_A = "x"\n'
        "@pytest.mark.xfail(strict=True, reason=RULING_A)\ndef test_a():\n    assert 0\n"
    )
    _write(tmp_path / "test_bom.py", body, encoding="utf-8-sig")
    _write(tmp_path / "test_latin.py", "# -*- coding: latin-1 -*-\n# caf\xe9\n" + body, "latin-1")
    assert len(pin_ledger.collect(tmp_path).rows) == 2


def test_ledger_rejects_a_missing_root_and_an_unparseable_file(tmp_path: Path) -> None:
    """Neither is the same thing as "no pins"."""
    assert pin_ledger.main([str(tmp_path / "does_not_exist")]) == 2
    _write(tmp_path / "test_broken.py", "def test_a(:\n")
    assert pin_ledger.main([str(tmp_path)]) == 2


def test_ledger_accepts_a_single_file_argument(tmp_path: Path) -> None:
    """Pointing the ledger at one test file reads that file."""
    path = _write(tmp_path / "test_forms.py", _PINS)
    assert len(pin_ledger.collect(path).rows) == 5


def test_ledger_flags_non_strict_and_bare_xfail(tmp_path: Path, capsys) -> None:
    """``strict=True`` is mandatory; a pin without it must not pass as "no pins"."""
    _write(
        tmp_path / "test_loose.py",
        'import pytest\nRULING_A = "x"\n'
        "def test_as_is():\n    assert len('x') == 1, RULING_A\n"
        "@pytest.mark.xfail(reason=RULING_A)\ndef test_a():\n    assert 0\n"
        "@pytest.mark.xfail(strict=False, reason=RULING_A)\ndef test_b():\n    assert 0\n"
        "@pytest.mark.xfail\ndef test_c():\n    assert 0\n",
    )
    result = pin_ledger.collect(tmp_path)
    assert [r.strict for r in result.rows] == [False, False, False]
    assert pin_ledger.main([str(tmp_path)]) == 1
    assert "NOT strict" in capsys.readouterr().out


def test_ledger_honours_xfail_strict_in_the_ini(tmp_path: Path) -> None:
    """With ``xfail_strict = true`` an xfail with no ``strict=`` is strict."""
    _write(tmp_path / "pytest.ini", "[pytest]\nxfail_strict = true\n")
    _write(
        tmp_path / "tests" / "test_ini.py",
        'import pytest\nRULING_A = "x"\n'
        "def test_as_is():\n    assert len('x') == 1, RULING_A\n"
        "@pytest.mark.xfail(reason=RULING_A)\ndef test_a():\n    assert 0\n",
    )
    result = pin_ledger.collect(tmp_path / "tests")
    assert [r.strict for r in result.rows] == [True]


def test_ledger_classifies_by_the_leading_token_not_by_any_substring(tmp_path: Path) -> None:
    """A STRUCTURAL reason that mentions a ruling is still STRUCTURAL (FG-3)."""
    _write(
        tmp_path / "test_s.py",
        "import pytest\n"
        '@pytest.mark.xfail(strict=True, reason="STRUCTURAL: flips at step 3, superseding '
        "RULING_B's workaround\")\n"
        "def test_a():\n    assert 0\n",
    )
    assert [r.vocab for r in pin_ledger.collect(tmp_path).rows] == ["STRUCTURAL"]


def test_ledger_requires_an_as_is_pin_for_every_ruled_defect(tmp_path: Path, capsys) -> None:
    """A DEFECT pin states the repaired behaviour; something must pin today's.

    Without a passing companion that cites the ruling, the defective path is unpinned and a
    refactor can change it to a different wrong value with the bar unmoved.
    """
    lonely = (
        'import pytest\nRULING_A = "x"\n'
        "@pytest.mark.xfail(strict=True, reason=RULING_A)\ndef test_a():\n    assert 0\n"
    )
    _write(tmp_path / "test_lonely.py", lonely)
    assert pin_ledger.main([str(tmp_path)]) == 1
    assert "as-is" in capsys.readouterr().out
    _write(tmp_path / "test_lonely.py", lonely + 'RULING_A_AS_IS_WAIVER = "nondeterministic"\n')
    assert pin_ledger.main([str(tmp_path)]) == 0


def test_ledger_output_is_ascii(tmp_path: Path, capsys) -> None:
    """The verdict line must survive a cp1252 console."""
    _write(tmp_path / "test_forms.py", _PINS)
    pin_ledger.main([str(tmp_path)])
    assert _ascii_only(capsys.readouterr().out)


# -- public_surface -----------------------------------------------------------------------


def _surface(repo: Path, module: str, *roots: str) -> int:
    return public_surface.main([module, "--repo", str(repo), "--roots", *roots])


def _pkg(repo: Path, mod_body: str = "def keep():\n    return 1\n") -> None:
    _write(repo / "src" / "pkg" / "__init__.py", "")
    _write(repo / "src" / "pkg" / "mod.py", mod_body)


def test_surface_clean_module_passes(tmp_path: Path) -> None:
    """Callers that reference only defined names leave nothing dangling."""
    _pkg(tmp_path)
    _write(tmp_path / "tests" / "test_a.py", "from pkg.mod import keep\n")
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 0


@pytest.mark.parametrize(
    "caller",
    [
        "from pkg.mod import gone\n",
        "import pkg.mod\npkg.mod.gone()\n",
        "import pkg.mod as m\nm.gone()\n",
        "from pkg import mod\nmod.gone()\n",
        "from pkg import other, mod as m\nm.gone()\n",
        "from unittest import mock\n\ndef test_a():\n    with mock.patch('pkg.mod.gone'):\n"
        "        pass\n",
        "def test_a(monkeypatch):\n    monkeypatch.setattr('pkg.mod.gone', 1)\n",
        "from pkg import mod\n\ndef test_a(monkeypatch):\n"
        "    monkeypatch.setattr(mod, 'gone', 1)\n",
        "from pkg import mod\n\ndef helper():\n    mod = 3\n    return mod\n\n"
        "def test_a():\n    mod.gone()\n",
    ],
)
def test_surface_finds_a_dangling_reference_in_every_caller_form(
    tmp_path: Path, caller: str
) -> None:
    """Each of these breaks at run time once ``gone`` has moved out of ``mod``."""
    _pkg(tmp_path)
    _write(tmp_path / "tests" / "test_a.py", caller)
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 1


def test_surface_ignores_a_local_variable_sharing_the_module_name(tmp_path: Path) -> None:
    """A false positive is a tool one learns to ignore."""
    _pkg(tmp_path)
    _write(
        tmp_path / "tests" / "test_a.py",
        "from pkg.mod import keep\n\ndef test_a():\n    mod = object()\n    mod.anything\n",
    )
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 0


def test_surface_ignores_prose_mentions(tmp_path: Path) -> None:
    """A docstring or comment naming a removed symbol is history, not a reference."""
    _pkg(tmp_path)
    _write(
        tmp_path / "tests" / "test_a.py",
        '"""Once called pkg.mod.gone; see mod.gone in the old tree."""\n'
        "from pkg import mod  # mod.gone was removed\n\nmod.keep()\n",
    )
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 0


def test_surface_checks_a_package_facade(tmp_path: Path) -> None:
    """``pkg/__init__.py`` is audited as ``pkg``, including what it re-exports."""
    _write(tmp_path / "src" / "pkg" / "__init__.py", "from .mod import keep\n")
    _write(tmp_path / "src" / "pkg" / "mod.py", "def keep():\n    return 1\n")
    _write(tmp_path / "tests" / "test_ok.py", "from pkg import keep\n")
    assert _surface(tmp_path, "src/pkg/__init__.py", "src", "tests") == 0
    _write(tmp_path / "tests" / "test_bad.py", "import pkg\npkg.gone()\n")
    assert _surface(tmp_path, "src/pkg/__init__.py", "src", "tests") == 1


def test_surface_resolves_a_relative_star_reexport(tmp_path: Path) -> None:
    """A ``from .impl import *`` facade defines what ``impl`` exports, no more."""
    _write(tmp_path / "src" / "pkg" / "__init__.py", "from .impl import *\n")
    _write(tmp_path / "src" / "pkg" / "impl.py", "def keep():\n    return 1\n_private = 1\n")
    _write(tmp_path / "tests" / "test_ok.py", "from pkg import keep\n")
    assert _surface(tmp_path, "src/pkg/__init__.py", "src", "tests") == 0
    _write(tmp_path / "tests" / "test_bad.py", "from pkg import gone\n")
    assert _surface(tmp_path, "src/pkg/__init__.py", "src", "tests") == 1


def test_surface_sees_conditionally_defined_names(tmp_path: Path) -> None:
    """A name bound inside ``try``/``if`` at module level is defined."""
    _pkg(tmp_path, "try:\n    import json as fast\nexcept ImportError:\n    fast = None\n")
    _write(tmp_path / "tests" / "test_a.py", "from pkg.mod import fast\n")
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 0


def test_surface_rejects_unusable_input(tmp_path: Path, capsys) -> None:
    """No scannable root, or a module that does not parse, is exit 2 — never "clean"."""
    _pkg(tmp_path)
    assert _surface(tmp_path, "src/pkg/mod.py", "srcc", "testz") == 2
    _write(tmp_path / "src" / "pkg" / "bad.py", "def f(:\n")
    assert _surface(tmp_path, "src/pkg/bad.py", "src") == 2
    assert _surface(tmp_path, "src/pkg/missing.py", "src") == 2


def test_surface_reports_a_missing_root_and_an_unparsed_caller(tmp_path: Path, capsys) -> None:
    """What was not checked is said, not folded into a clean result."""
    _pkg(tmp_path)
    _write(tmp_path / "tests" / "test_bad.py", "def f(:\n")
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests", "tools") == 0
    out = capsys.readouterr().out
    assert "tools" in out and "test_bad.py" in out
    assert _ascii_only(out)


# -- second round: cases an independent verifier broke the first fixes with ----------------


def test_bar_interrupted_run_is_not_green(monkeypatch) -> None:
    """Ctrl-C and ``pytest.exit`` leave a summary of the tests that ran before the stop."""
    kbi = "!!!!!!!!!!!!!!!!! KeyboardInterrupt !!!!!!!!!!!!!!!!!\n1 passed in 0.30s\n"
    assert _bar(monkeypatch, kbi, "--check") == 1
    exited = "1 passed in 0.30s\n!!!!!!! _pytest.outcomes.Exit: stopping !!!!!!!\n"
    assert _bar(monkeypatch, exited, "--check") == 1


def test_bar_summary_must_end_the_output(monkeypatch) -> None:
    """Text after the summary means this is not one pytest run."""
    text = "1 failed in 0.10s\n7 passed in 0.10s\nsome trailing line\n"
    assert _bar(monkeypatch, text, "--check") == 2


def test_bar_honours_pytests_exit_status(monkeypatch) -> None:
    """A green-looking summary with a non-zero pytest exit status is not green."""
    assert _bar(monkeypatch, GREEN, "--check", "--rc", "0") == 0
    assert _bar(monkeypatch, GREEN, "--check", "--rc", "1") == 1


def test_bar_reads_coloured_output(monkeypatch) -> None:
    """ANSI colour codes around the summary do not hide it."""
    assert _bar(monkeypatch, "\x1b[32m2 passed\x1b[0m\x1b[32m in 0.11s\x1b[0m\n", "--check") == 0


def test_compare_keeps_every_result_of_one_test_id(tmp_path: Path) -> None:
    """A failing call must not hide behind the teardown error that shares its id."""
    call_ok = _CASE["passed"].format(n="test_a") + _CASE["error"].format(n="test_a")
    call_bad = _CASE["failed"].format(n="test_a") + _CASE["error"].format(n="test_a")
    wrap = "<testsuites><testsuite>{}</testsuite></testsuites>"
    a = _write(tmp_path / "a.xml", wrap.format(call_ok))
    b = _write(tmp_path / "b.xml", wrap.format(call_bad))
    assert bar_compare.main([str(a), str(b)]) == 1
    # two tests sharing an id: one vanishing is a difference
    two = _write(tmp_path / "two.xml", wrap.format(_CASE["passed"].format(n="test_f") * 2))
    one = _write(tmp_path / "one.xml", wrap.format(_CASE["passed"].format(n="test_f")))
    assert bar_compare.main([str(two), str(one)]) == 1


_HEAD_PIN = 'import pytest\nRULING_A = "ruled DEFECT (a)"\n'
_AS_IS = 'def test_as_is():\n    assert len("x") == 1, RULING_A\n'


@pytest.mark.parametrize(
    "body",
    [
        "CASES = [pytest.param(1, marks=pytest.mark.xfail(reason=RULING_A)), 2]\n"
        '@pytest.mark.parametrize("v", CASES)\ndef test_a(v):\n    assert v\n',
        "def test_a():\n    pytest.xfail(RULING_A)\n",
        "def test_a(request):\n"
        "    request.node.add_marker(pytest.mark.xfail(reason=RULING_A))\n    assert 0\n",
        "import sys\nif sys.version_info >= (3,):\n"
        "    @pytest.mark.xfail(reason=RULING_A)\n    def test_a():\n        assert 0\n",
        "defect: pytest.MarkDecorator = pytest.mark.xfail(reason=RULING_A)\n"
        "@defect\ndef test_a():\n    assert 0\n",
        "class TestK:\n    defect = pytest.mark.xfail(reason=RULING_A)\n"
        "    @defect\n    def test_a(self):\n        assert 0\n",
        "@pytest.mark.xfail(run=False, strict=True, reason=RULING_A)\ndef test_a():\n"
        "    assert 0\n",
    ],
)
def test_ledger_sees_xfail_wherever_it_is_written(tmp_path: Path, body: str) -> None:
    """Each form is honoured by pytest; each must be a ledger row, and none is strict."""
    _write(tmp_path / "test_x.py", _HEAD_PIN + _AS_IS + body)
    rows = pin_ledger.collect(tmp_path).rows
    assert [r.vocab for r in rows] == ["RULING_"], rows
    assert rows[0].strict is False
    assert pin_ledger.main([str(tmp_path)]) == 1


_STRICT_PIN = "@pytest.mark.xfail(strict=True, reason=RULING_A)\ndef test_d():\n    assert 0\n"


@pytest.mark.parametrize(
    "companion",
    [
        "defect = pytest.mark.xfail(strict=True, reason=RULING_A)\n"
        "@defect\ndef test_v():\n    assert 1 == 2, RULING_A\n",
        "def as_is_test():\n    assert len('x') == 1, RULING_A\n",
        "@pytest.fixture\ndef testdata():\n    return RULING_A\n",
        "@pytest.mark.skip\ndef test_v():\n    assert len('x') == 1, RULING_A\n",
        'def test_v():\n    """Nothing to do with RULING_A."""\n    assert len("x") == 1\n',
        "def test_v():\n    assert True, RULING_A\n",
        "def test_v():\n    return RULING_A\n",
        "class TestV:\n    pytestmark = [pytest.mark.xfail(strict=True, reason=RULING_A)]\n"
        "    def test_v(self):\n        assert 1 == 2, RULING_A\n",
        'RULING_A_AS_IS_WAIVER = ""\n',
        'RULING_A1 = "other"\ndef test_v():\n    assert len("x") == 1, RULING_A1\n',
    ],
)
def test_ledger_as_is_rule_is_not_met_vacuously(tmp_path: Path, companion: str) -> None:
    """None of these is a passing test that checks something and names the ruling."""
    _write(tmp_path / "test_x.py", _HEAD_PIN + _STRICT_PIN + companion)
    assert pin_ledger.collect(tmp_path).missing_as_is, companion


@pytest.mark.parametrize(
    "companion",
    [
        "class TestV:\n    def test_v(self):\n        assert len('x') == 1, RULING_A\n",
        "def test_v():\n    with pytest.raises(ZeroDivisionError):\n        1 / 0\n"
        "    assert RULING_A\n",
        '@pytest.mark.parametrize("v", [1, pytest.param(0, marks=pytest.mark.xfail('
        "strict=True, reason=RULING_A))])\ndef test_v(v):\n    assert int(v), RULING_A\n",
        'RULING_A_AS_IS_WAIVER = "output depends on dict ordering of a C extension"\n',
    ],
)
def test_ledger_as_is_rule_accepts_real_companions(tmp_path: Path, companion: str) -> None:
    """A method, a ``raises`` check, a passing parametrized case, and a stated waiver."""
    _write(tmp_path / "test_x.py", _HEAD_PIN + _STRICT_PIN + companion)
    assert not pin_ledger.collect(tmp_path).missing_as_is


def _strict_from_config(tmp_path: Path, files: dict[str, str]) -> bool | None:
    (tmp_path / ".git").mkdir()
    for name, text in files.items():
        _write(tmp_path / name, text)
    _write(
        tmp_path / "tests" / "test_p.py",
        _HEAD_PIN + _AS_IS + "@pytest.mark.xfail(reason=RULING_A)\ndef test_a():\n    assert 0\n",
    )
    return pin_ledger.collect(tmp_path / "tests").rows[0].strict


@pytest.mark.parametrize(
    ("files", "expected"),
    [
        ({"pyproject.toml": "[tool.pytest.ini_options]\nxfail_strict = true\n"}, True),
        ({"tox.ini": "[pytest]\nxfail_strict = true\n"}, True),
        ({"setup.cfg": "[tool:pytest]\nxfail_strict = true\n"}, True),
        # pytest.ini wins over pyproject.toml in the same directory
        (
            {
                "pytest.ini": "[pytest]\n",
                "pyproject.toml": "[tool.pytest.ini_options]\nxfail_strict = true\n",
            },
            False,
        ),
        # the nearer configuration file wins
        (
            {
                "tests/pytest.ini": "[pytest]\n",
                "pyproject.toml": "[tool.pytest.ini_options]\nxfail_strict = true\n",
            },
            False,
        ),
        # another tool's section is not pytest's
        ({"tox.ini": "[testenv:lint]\nxfail_strict = true\n"}, False),
        ({"setup.cfg": "[flake8]\nxfail_strict = true\n"}, False),
        ({"pytest.ini": "[pytest]\nxfail_strict = false\n"}, False),
    ],
)
def test_ledger_resolves_xfail_strict_as_pytest_does(
    tmp_path: Path, files: dict[str, str], expected: bool
) -> None:
    """Only the file and section pytest itself would read decide the default."""
    assert _strict_from_config(tmp_path, files) is expected


def test_ledger_classifies_an_attribute_reason_and_a_negated_strict(tmp_path: Path) -> None:
    """``reason=rulings.RULING_A`` and ``strict=not False`` are valid strict pins."""
    _write(
        tmp_path / "test_x.py",
        "import pytest\nimport rulings\n"
        "def test_as_is():\n    assert len('x') == 1, rulings.RULING_A\n"
        "@pytest.mark.xfail(strict=not False, reason=rulings.RULING_A)\n"
        "def test_a():\n    assert 0\n",
    )
    assert pin_ledger.main([str(tmp_path)]) == 0


@pytest.mark.parametrize(
    "caller",
    [
        "from unittest import mock\n\ndef test_a():\n"
        "    with mock.patch('pkg.mod.Gone.method'):\n        pass\n",
        "import pkg\n\ndef test_a():\n    pkg.mod.gone()\n",
        "from unittest import mock\nfrom pkg import mod\n\ndef test_a():\n"
        "    with mock.patch.multiple(mod, gone=mock.DEFAULT):\n        pass\n",
        "from unittest import mock\n\ndef test_a():\n"
        "    with mock.patch.multiple('pkg.mod', gone=mock.DEFAULT):\n        pass\n",
        "from pkg import mod\nM = mod\n\ndef test_a():\n    M.gone()\n",
    ],
)
def test_surface_second_round_caller_forms(tmp_path: Path, caller: str) -> None:
    """Deeper string targets, ``import pkg``, ``patch.multiple`` and an assigned alias."""
    _pkg(tmp_path)
    _write(tmp_path / "tests" / "test_a.py", caller)
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 1


def test_surface_matches_the_full_dotted_name(tmp_path: Path) -> None:
    """``os.path`` and ``other.path`` are not ``pkg.path``."""
    _write(tmp_path / "src" / "pkg" / "__init__.py", "")
    _write(tmp_path / "src" / "pkg" / "path.py", "def keep():\n    return 1\n")
    _write(
        tmp_path / "tests" / "test_os.py",
        "import os.path\nfrom os import path as osp\nfrom unittest import mock\n"
        "from other.path import other_only\nfrom other import path as op\n\n"
        "def test_a():\n    os.path.join('a')\n    osp.exists('a')\n    op.thing\n"
        "    with mock.patch('os.path.isfile'):\n        pass\n",
    )
    assert _surface(tmp_path, "src/pkg/path.py", "src", "tests") == 0


def test_surface_resolves_relative_imports_against_the_caller(tmp_path: Path) -> None:
    """``from .mod import gone`` inside the package is a reference to ``pkg.mod``."""
    _pkg(tmp_path)
    _write(tmp_path / "src" / "pkg" / "user.py", "from .mod import gone\nfrom . import mod\n")
    assert _surface(tmp_path, "src/pkg/mod.py", "src") == 1
    _write(tmp_path / "src" / "pkg" / "user.py", "from .mod import keep\nfrom . import mod\n")
    assert _surface(tmp_path, "src/pkg/mod.py", "src") == 0


def test_surface_definitions_and_probes(tmp_path: Path) -> None:
    """``global`` and walrus bindings are definitions; ``hasattr`` is a probe."""
    _pkg(tmp_path, "def init():\n    global LAZY\n    LAZY = 1\n\nif (W := 3):\n    pass\n")
    _write(
        tmp_path / "tests" / "test_a.py",
        "from pkg import mod\n\ndef test_a():\n    mod.LAZY\n    mod.W\n"
        "    hasattr(mod, 'maybe_later')\n    getattr(mod, 'maybe', None)\n",
    )
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 0


# -- third round ---------------------------------------------------------------------------


@pytest.mark.slow  # starts a process
def test_bar_runs_pytest_itself_and_uses_its_exit_status(tmp_path: Path, capsys) -> None:
    """``-- <command>`` runs the command: only exit status 0 is green."""
    good = _write(tmp_path / "good" / "test_g.py", "def test_a():\n    assert True\n")
    bad = _write(
        tmp_path / "bad" / "test_b.py",
        "import atexit\natexit.register(print, '7 passed in 0.10s')\n\n"
        "def test_fail():\n    assert 0\n",
    )
    run = [sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider"]
    assert bar_report.main(["--check", "--", *run, str(good)]) == 0
    assert "1 passed / 0 xfailed / 0 XPASS" in capsys.readouterr().out
    # a fake summary printed at exit does not turn a failing run green
    assert bar_report.main(["--check", "--", *run, str(bad)]) == 1


def test_bar_with_known_exit_status_tolerates_trailing_output(monkeypatch) -> None:
    """Plugin or thread output after the summary does not refuse a finished run."""
    text = "2 passed in 0.11s\nplugin-x: report uploaded\n"
    assert _bar(monkeypatch, text, "--check", "--rc", "0") == 0
    assert _bar(monkeypatch, text, "--check") == 2


def test_bar_captured_output_shaped_like_a_banner_is_not_an_interruption(monkeypatch) -> None:
    """Only pytest's own interruption banners count."""
    text = "---- Captured stdout call ----\n!!! cache miss !!!\n1 passed in 0.01s\n"
    assert _bar(monkeypatch, text, "--check") == 0


def test_compare_expect_accepts_parts_in_any_order(tmp_path: Path) -> None:
    """``failed+error`` and ``error+failed`` are the same prediction."""
    wrap = "<testsuites><testsuite>{}</testsuite></testsuites>"
    ok = _CASE["passed"].format(n="test_a") + _CASE["error"].format(n="test_a")
    bad = _CASE["failed"].format(n="test_a") + _CASE["error"].format(n="test_a")
    a = _write(tmp_path / "a.xml", wrap.format(ok))
    b = _write(tmp_path / "b.xml", wrap.format(bad))
    assert bar_compare.main([str(a), str(b), "--expect", "t::test_a=failed+error"]) == 0


@pytest.mark.parametrize(
    "companion",
    [
        "def test_v():\n    assert RULING_A\n",
        "def test_v():\n    assert 1 == 1, RULING_A\n",
        "later = pytest.mark.skip(reason='later')\n"
        "@later\ndef test_v():\n    assert len('x') == 1, RULING_A\n",
        "def test_v():\n    pytest.skip('later')\n    assert len('x') == 1, RULING_A\n",
    ],
)
def test_ledger_as_is_rule_third_round(tmp_path: Path, companion: str) -> None:
    """An assert on a constant, and a test that skips itself, pin nothing."""
    _write(tmp_path / "test_x.py", _HEAD_PIN + _STRICT_PIN + companion)
    assert pin_ledger.collect(tmp_path).missing_as_is, companion


@pytest.mark.parametrize(
    "mark",
    [
        "from pytest import mark as m\n" + "@m.xfail(strict=True, reason=RULING_A)\n",
        "MARK = pytest.mark\n" + "@MARK.xfail(strict=True, reason=RULING_A)\n",
        "xf = pytest.mark.xfail\n@xf(strict=True, reason=RULING_A)\n",
        '@pytest.mark.xfail(strict=True, reason=f"{RULING_A} (see #12)")\n',
        '@pytest.mark.xfail(strict=True, reason=RULING_A + " (see #12)")\n',
    ],
)
def test_ledger_reads_aliased_marks_and_composed_reasons(tmp_path: Path, mark: str) -> None:
    """Each is one strict ``RULING_`` pin to pytest, and must be one to the ledger."""
    _write(tmp_path / "test_x.py", _HEAD_PIN + _AS_IS + mark + "def test_a():\n    assert 0\n")
    rows = pin_ledger.collect(tmp_path).rows
    assert [(r.vocab, r.strict, r.ruling) for r in rows] == [("RULING_", True, "RULING_A")], rows
    assert pin_ledger.main([str(tmp_path)]) == 0


@pytest.mark.parametrize(
    ("files", "expected"),
    [
        # pytest 9's own file wins over pyproject.toml, with or without a table
        (
            {
                "pytest.toml": "[pytest]\n",
                "pyproject.toml": "[tool.pytest.ini_options]\nxfail_strict = true\n",
            },
            False,
        ),
        ({"pytest.toml": "[pytest]\nstrict_xfail = true\n"}, True),
    ],
)
def test_ledger_reads_pytest_toml(tmp_path: Path, files: dict[str, str], expected: bool) -> None:
    """``pytest.toml`` is first in pytest's own search order."""
    assert _strict_from_config(tmp_path, files) is expected


def test_surface_scopes_a_function_local_import(tmp_path: Path) -> None:
    """A local import of another ``mod`` must not hide a module-level reference."""
    _pkg(tmp_path)
    _write(
        tmp_path / "tests" / "test_a.py",
        "from pkg import mod\n\ndef test_a():\n    mod.gone()\n\n"
        "def test_b():\n    from other.v2 import mod\n    mod.new()\n",
    )
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 1
    _write(
        tmp_path / "tests" / "test_a.py",
        "import json as mod\n\ndef test_a():\n    mod.dumps({})\n\n"
        "def test_b():\n    from pkg import mod\n    mod.keep()\n",
    )
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 0


def test_surface_names_a_namespace_package_by_its_scan_root(tmp_path: Path) -> None:
    """``src/ns/inner/mod.py`` is ``ns.inner.mod`` even though ``ns`` has no ``__init__``."""
    _write(tmp_path / "src" / "ns" / "inner" / "__init__.py", "")
    _write(tmp_path / "src" / "ns" / "inner" / "mod.py", "def keep():\n    return 1\n")
    _write(tmp_path / "src" / "vendor" / "ns" / "inner" / "__init__.py", "")
    _write(tmp_path / "src" / "vendor" / "ns" / "inner" / "mod.py", "vendored_only = 1\n")
    _write(
        tmp_path / "tests" / "test_a.py",
        "import ns.inner.mod\nfrom vendor.ns.inner.mod import vendored_only\n\n"
        "def test_a():\n    ns.inner.mod.keep()\n",
    )
    assert _surface(tmp_path, "src/ns/inner/mod.py", "src", "tests") == 0
    _write(tmp_path / "tests" / "test_b.py", "import ns.inner.mod\nns.inner.mod.gone()\n")
    assert _surface(tmp_path, "src/ns/inner/mod.py", "src", "tests") == 1


def test_surface_ignores_logger_names_and_tolerant_patches(tmp_path: Path) -> None:
    """A dotted string is a reference only as a patch target that must exist."""
    _pkg(tmp_path)
    _write(
        tmp_path / "tests" / "test_a.py",
        "import logging\nfrom pkg import mod\n\nlogging.getLogger('pkg.mod.worker')\n\n"
        "def test_a(monkeypatch):\n"
        "    monkeypatch.setattr(mod, 'optional_hook', None, raising=False)\n",
    )
    assert _surface(tmp_path, "src/pkg/mod.py", "src", "tests") == 0
