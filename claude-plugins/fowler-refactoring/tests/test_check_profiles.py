"""Tests for ``scripts/check_profiles.py``: the schema made executable (F14, F43)."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path

import pytest

pytestmark = pytest.mark.unit

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "check_profiles.py"
_spec = importlib.util.spec_from_file_location("check_profiles", SCRIPT)
assert _spec is not None and _spec.loader is not None
cp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cp)

_BODY_TAIL = "\n## Not smells — intentional design\n\n*(none)*\n\n## Tolerances\n\n*(none)*\n"
_TABLE = "| target symbol | invariant IDs | expected coverage |\n|---|---|---|\n"


def _profile(tmp_path: Path, rows: str = "", prop: str = "false", name: str = "geo",
             tail: str = _BODY_TAIL) -> Path:
    """Write a profile whose checklist holds ``rows`` and return its path."""
    text = f"---\nprofile: {name}\ninvariant_skill: none\nproperty_tests: {prop}\n---\n\n"
    text += "## Coverage checklist\n\n" + (_TABLE + rows if rows else "*(none)*\n") + tail
    path = tmp_path / f"{name}.md"
    path.write_text(text, encoding="utf-8")
    return path


def _problems(path: Path) -> list[str]:
    return cp.check_profiles_dir(path.parent, None)


@pytest.mark.parametrize(
    "row",
    [
        "| any curvature routine | INV-4 | BOTH |",  # prose trigger, non-section ID style
        "|any holonomy routine|INV-5|BOTH|",  # no space after the pipe
        "| pattern: tolerance and threshold | §II | PIN |",  # no backticked substrings
        "| meta: whenever it feels right | §III | PROP |",  # unrecognised condition
        "| `a` | | BOTH |",  # empty invariant IDs
        "| `a` | §I | MAYBE |",  # unknown coverage word
        "| `a` | §I |",  # too few cells
        "any curvature routine | INV-4 | PIN",  # GFM table without outer pipes
        "`a` | §I | BOTH",  # pipeless row with a valid trigger is still not a piped row
        "- `berry_phase` -> §I (BOTH)",  # checklist written as a bullet list
        "Covers every curvature routine.",  # prose inside the section
        "| `any curvature routine whatsoever` | INV-4 | BOTH |",  # backticked prose
        "| `a b` | INV-4 | BOTH |",  # not an identifier
        "| `a` | see the catalogue some day | BOTH |",  # prose in the ID cell
        "| `a` | §I §II | BOTH |",  # IDs not comma-separated
    ],
)
def test_bad_rows_are_reported(tmp_path: Path, row: str) -> None:
    """Every row form the schema rejects is rejected, whatever its ID style."""
    assert _problems(_profile(tmp_path, row + "\n")), row


@pytest.mark.parametrize(
    "body",
    [
        "*(none — this profile carries no invariant catalogue)*\n",
        "\n*(none yet)*\n\n",
    ],
)
def test_a_placeholder_checklist_passes(tmp_path: Path, body: str) -> None:
    """An empty checklist written as the documented placeholder is valid."""
    path = _profile(tmp_path)
    text = path.read_text(encoding="utf-8").replace("*(none)*\n", body, 1)
    path.write_text(text, encoding="utf-8")
    assert _problems(path) == []


@pytest.mark.parametrize(
    "row",
    [
        "| `berry_phase` | §I | BOTH |",
        "| `a`, `b` | INV-4 | PIN |",
        "| `pkg.geometry.berry_phase`, `Holonomy.apply` | §I, §II | BOTH |",
        "| `a` | INV-4,INV-5 | PROP |",
        "| `a` | §I |\tBOTH |",
        "|pattern: `tol`, `threshold`|§II|PROP|",
        "| meta: ≥2 other rows fired | §III | BOTH |",
        "| meta: >=2 other rows fired | §III | MISSING |",
    ],
)
def test_good_rows_pass(tmp_path: Path, row: str) -> None:
    """The three documented trigger forms pass, with any ID style and spacing."""
    assert _problems(_profile(tmp_path, row + "\n")) == []


def test_rows_outside_the_checklist_section_are_ignored(tmp_path: Path) -> None:
    """A table elsewhere in the body is not a trigger table."""
    tail = _BODY_TAIL + "\n| a | b | c |\n|---|---|---|\n| prose | x | y |\n"
    assert _problems(_profile(tmp_path, "| `a` | §I | BOTH |\n", tail=tail)) == []


def test_property_tests_must_be_a_bool(tmp_path: Path) -> None:
    """``property_tests: maybe`` is rejected; true and false pass."""
    assert any("property_tests" in p for p in _problems(_profile(tmp_path, prop="maybe")))
    assert _problems(_profile(tmp_path, prop="true")) == []


def test_required_sections_must_exist(tmp_path: Path) -> None:
    """A profile missing any of the three body sections is reported by name."""
    problems = _problems(_profile(tmp_path, tail=""))
    assert any("Not smells" in p for p in problems), problems
    assert any("Tolerances" in p for p in problems), problems


@pytest.mark.slow  # starts a process
def test_cli_rejects_a_nonexistent_root(tmp_path: Path) -> None:
    """A mistyped project root is an error, not zero profiles."""
    r = subprocess.run([sys.executable, str(SCRIPT), str(tmp_path / "typo")],
                       capture_output=True, text=True)
    assert r.returncode != 0, r.stdout


def test_cli_rejects_an_absent_profiles_dir_unless_allowed(tmp_path: Path) -> None:
    """A root with no profiles directory fails, so a wrong layout cannot pass as valid."""
    assert cp.main(["check_profiles.py", str(tmp_path)]) == 1
    assert cp.main(["check_profiles.py", str(tmp_path), "--allow-absent"]) == 0


def test_cli_rejects_a_nonexistent_profiles_dir(tmp_path: Path) -> None:
    """``--profiles-dir`` naming nothing fails too."""
    assert cp.main(["check_profiles.py", "--profiles-dir", str(tmp_path / "nope")]) == 1


_METRIC_SECTIONS = (
    "\n## Smell thresholds\n\n| metric | value | reason |\n|---|---|---|\n{t}\n"
    "\n## Metric exemptions\n\n| metric | symbol glob | reason |\n|---|---|---|\n{e}\n"
)


def test_metric_sections_are_optional_and_validated_when_present(tmp_path: Path) -> None:
    """Both smell_metrics sections pass when well formed; absent, nothing is required."""
    tail = _BODY_TAIL + _METRIC_SECTIONS.format(
        t="| function_lines | 40 | numerical kernels are long |",
        e="| parameters | api.* | public signatures are frozen |")
    assert _problems(_profile(tmp_path, tail=tail)) == []


@pytest.mark.parametrize(
    "t, e, needle",
    [
        ("| function_length | 40 | typo |", "| parameters | a | b |", "unknown metric"),
        ("| function_lines | forty | why |", "| parameters | a | b |", "not a number"),
        ("| function_lines | 40 |  |", "| parameters | a | b |", "empty reason"),
        ("| function_lines | 40 | why |", "| params | a | b |", "unknown metric"),
        ("| function_lines | 40 | why |", "| parameters | a |  |", "empty reason"),
        ("function_lines: 40", "| parameters | a | b |", "piped"),
    ],
)
def test_bad_metric_rows_are_reported(tmp_path: Path, t: str, e: str, needle: str) -> None:
    """Unknown metric names, non-numeric values and empty reasons are problems."""
    problems = _problems(_profile(tmp_path, tail=_BODY_TAIL + _METRIC_SECTIONS.format(t=t, e=e)))
    assert any(needle in p for p in problems), problems


@pytest.mark.parametrize("value, ok", [("data/**, scratch", True), ("", False), ("a, ,b", False),
                                       ("[data/**]", False)])
def test_deny_paths_key(tmp_path: Path, value: str, ok: bool) -> None:
    """``deny_paths`` is optional; when present it is plain comma-separated globs."""
    path = _profile(tmp_path)
    text = path.read_text(encoding="utf-8").replace(
        "property_tests: false\n", f"property_tests: false\ndeny_paths: {value}\n")
    path.write_text(text, encoding="utf-8")
    problems = _problems(path)
    assert (problems == []) is ok, problems
