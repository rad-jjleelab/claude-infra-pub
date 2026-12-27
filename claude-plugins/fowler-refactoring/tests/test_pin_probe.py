"""Behaviour tests for ``scripts/pin_mutation_probe.py``.

The probe answers one question before Gate 2: does each pin go red when the code it pins is
broken? Each case below is a pin that passes before and after a behaviour change (a mocked
target, a tautology, an assertion only that something came back) or a symbol no pin
exercises. The probe runs pytest in a child process over a throwaway project.
"""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path
from types import ModuleType

import pytest

pytestmark = pytest.mark.slow  # each case runs pytest several times in a child process

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"


def _load(name: str) -> ModuleType:
    """Import ``scripts/<name>.py`` by path (``scripts/`` is not a package)."""
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / f"{name}.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


probe = _load("pin_mutation_probe")

TARGET = '''\
def _strip(text):
    return text.strip()


def parse(text):
    text = _strip(text)
    if not text:
        return -1
    return int(text)


def unused(x):
    return x * 2


class Box:
    def __init__(self, n):
        self.n = n

    def double(self):
        return self.n * 2

    @staticmethod
    def make(n):
        return Box(n)
'''

GOOD_PINS = '''\
import target


def test_pin_empty_is_minus_one():
    assert target.parse("") == -1


def test_pin_number():
    assert target.parse(" 7 ") == 7


def test_pin_double():
    assert target.Box(3).double() == 6
'''


def _project(tmp_path: Path, pins: str) -> Path:
    """Write a throwaway project holding ``target.py`` and one pin file; return its root."""
    (tmp_path / "pytest.ini").write_text("[pytest]\n", encoding="utf-8")
    (tmp_path / "target.py").write_text(TARGET, encoding="utf-8")
    tests = tmp_path / "tests"
    tests.mkdir()
    (tests / "test_pins.py").write_text(pins, encoding="utf-8")
    return tmp_path


def _run(root: Path, monkeypatch: pytest.MonkeyPatch, *symbols: str) -> int:
    monkeypatch.chdir(root)
    argv: list[str] = []
    for symbol in symbols:
        argv += ["--symbol", symbol]
    return probe.main([*argv, "tests"])


def test_pins_that_bite_pass_the_probe(tmp_path, monkeypatch, capsys) -> None:
    root = _project(tmp_path, GOOD_PINS)
    rc = _run(root, monkeypatch, "target:parse", "target:_strip", "target:Box.double")
    out = capsys.readouterr().out
    assert rc == 0, out
    assert "result: PASS" in out
    assert all(ord(ch) < 128 for ch in out)


def test_a_mocked_pin_survives_every_mutant(tmp_path, monkeypatch, capsys) -> None:
    pins = GOOD_PINS + '''

from unittest import mock


def test_pin_mocked():
    with mock.patch.object(target, "parse", return_value=-1):
        assert target.parse("") == -1
'''
    root = _project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:parse", "target:_strip", "target:Box.double")
    out = capsys.readouterr().out
    assert rc == 1, out
    assert "SURVIVOR" in out and "test_pin_mocked" in out


TAUTOLOGIES = '''

def test_pin_deterministic():
    assert target.parse("") == target.parse("")


def test_pin_returns_something():
    assert target.parse("3") is not None
'''


@pytest.mark.integration  # HPC CI only
def test_a_symbol_held_only_by_tautologies_is_insensitive(tmp_path, monkeypatch, capsys) -> None:
    pins = "import target\n" + TAUTOLOGIES + "\n\ndef test_pin_double():\n" \
        "    assert target.Box(3).double() == 6\n"
    root = _project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:parse", "target:Box.double")
    out = capsys.readouterr().out
    assert rc == 1, out
    lines = [line for line in out.splitlines() if line.startswith("INSENSITIVE")]
    assert len(lines) == 1 and "target:parse" in lines[0], out
    assert "result: FAIL (1 findings)" in out


@pytest.mark.integration  # HPC CI only
def test_an_incidental_call_is_a_note_not_a_finding(tmp_path, monkeypatch, capsys) -> None:
    pins = GOOD_PINS + TAUTOLOGIES + '''

def test_pin_double_after_setup():
    target.parse("1")
    assert target.Box(4).double() == 8
'''
    root = _project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:parse", "target:_strip", "target:Box.double")
    out = capsys.readouterr().out
    assert rc == 0, out
    assert not any(line.startswith("INSENSITIVE") for line in out.splitlines())
    notes = [line for line in out.splitlines() if line.startswith("[NOTE]")]
    assert any("test_pin_deterministic" in line and "target:parse" in line for line in notes)
    assert any("test_pin_double_after_setup" in line for line in notes)
    assert not any("test_pin_number" in line for line in notes)
    assert "result: PASS" in out


WRAPPED = '''

import functools


@functools.lru_cache(maxsize=None)
def cached(n):
    return n + 1


def _deco(fn):
    @functools.wraps(fn)
    def inner(*a, **k):
        return fn(*a, **k)
    return inner


@_deco
def decorated(n):
    return n * 3


class Temp:
    def __init__(self):
        self._c = 0.0

    @property
    def celsius(self):
        return self._c

    @celsius.setter
    def celsius(self, value):
        self._c = value

    def bump(self):
        return self._c + 1
'''


def _wrapped_project(tmp_path: Path, pins: str) -> Path:
    root = _project(tmp_path, pins)
    (root / "target.py").write_text(TARGET + WRAPPED, encoding="utf-8")
    return root


@pytest.mark.integration  # HPC CI only
def test_wrapped_callables_are_mutated(tmp_path, monkeypatch, capsys) -> None:
    pins = '''import target


def test_pin_cached():
    assert target.cached(1) == 2


def test_pin_decorated():
    assert target.decorated(2) == 6
'''
    root = _wrapped_project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:cached", "target:decorated")
    out = capsys.readouterr().out
    assert rc == 0, out
    assert "result: PASS" in out


@pytest.mark.integration  # HPC CI only
def test_a_property_mutant_keeps_its_setter(tmp_path, monkeypatch, capsys) -> None:
    pins = '''import target


def test_pin_bump_after_set():
    t = target.Temp()
    t.celsius = 2.0
    assert t.bump() == 3.0


def test_pin_celsius():
    t = target.Temp()
    t._c = 5.0
    assert t.celsius == 5.0
'''
    root = _wrapped_project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:Temp.celsius")
    out = capsys.readouterr().out
    assert rc == 1, out
    # Only test_pin_celsius reads the property; the setter still works under the mutant, so
    # test_pin_bump_after_set stays green and is reported as a survivor.
    assert "SURVIVOR tests.test_pins::test_pin_bump_after_set" in out
    assert "test_pin_celsius" not in out.split("SURVIVOR", 1)[1]


def test_an_unsupported_kind_is_named_as_such(tmp_path, monkeypatch, capsys) -> None:
    root = _wrapped_project(tmp_path, GOOD_PINS)
    rc = _run(root, monkeypatch, "target:Box")
    out = capsys.readouterr().out
    assert rc == 2, out
    assert "unsupported symbol kind" in out
    assert "does not resolve" not in out


@pytest.mark.integration  # HPC CI only
def test_a_symbol_no_pin_exercises_is_reported(tmp_path, monkeypatch, capsys) -> None:
    root = _project(tmp_path, GOOD_PINS)
    rc = _run(root, monkeypatch, "target:parse", "target:unused")
    out = capsys.readouterr().out
    assert rc == 1, out
    assert "UNPINNED target:unused" in out
    assert "UNPINNED target:parse" not in out


@pytest.mark.integration  # HPC CI only
def test_a_static_method_is_mutated(tmp_path, monkeypatch, capsys) -> None:
    pins = 'import target\n\n\ndef test_pin_make():\n    assert target.Box.make(2).n == 2\n'
    root = _project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:Box.make")
    out = capsys.readouterr().out
    assert rc == 0, out


def test_a_red_baseline_is_not_probed(tmp_path, monkeypatch, capsys) -> None:
    pins = GOOD_PINS + '\n\ndef test_pin_wrong():\n    assert target.parse("1") == 2\n'
    root = _project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:parse")
    out = capsys.readouterr().out
    assert rc == 2, out
    assert "baseline" in out


@pytest.mark.integration  # HPC CI only
@pytest.mark.parametrize("symbol", ["target:missing", "no_such_module:f", "target", "target:"])
def test_an_unresolvable_symbol_is_an_error(tmp_path, monkeypatch, symbol) -> None:
    root = _project(tmp_path, GOOD_PINS)
    assert _run(root, monkeypatch, symbol) == 2


@pytest.mark.integration  # HPC CI only
def test_xfail_pins_are_not_probed(tmp_path, monkeypatch, capsys) -> None:
    pins = GOOD_PINS + '''
import pytest


@pytest.mark.xfail(strict=True, reason="RULING_A")
def test_pin_repaired():
    assert target.parse("") is None
'''
    root = _project(tmp_path, pins)
    rc = _run(root, monkeypatch, "target:parse", "target:_strip", "target:Box.double")
    out = capsys.readouterr().out
    assert rc == 0, out
    assert "1 not probed" in out
