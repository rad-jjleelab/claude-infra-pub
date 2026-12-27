"""Tests for scripts/smell_metrics.py: size and state smells counted, not estimated.

Each metric has one planted positive and one near-miss negative with exact counts, so a
change to a definition shows up here. Their names say what they hold: they are exact-count
fixtures, never given to a model (the model corpus is ``eval/smell-corpus/``).
"""
from __future__ import annotations

import ast
import builtins
import importlib.util
import io
import json
import subprocess
import sys
import textwrap
import tokenize
from pathlib import Path

import pytest

_SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"
PLUGIN_ROOT = _SCRIPTS.parent


def _load(name: str):
    spec = importlib.util.spec_from_file_location(name, _SCRIPTS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


sm = _load("smell_metrics")


def _measure(src: str) -> list:
    return sm.measure_source(textwrap.dedent(src), "m.py")


def _unit(src: str, symbol: str, kind: str = "function"):
    found = [u for u in _measure(src) if u.symbol == symbol and u.kind == kind]
    assert len(found) == 1, [(u.kind, u.symbol) for u in _measure(src)]
    return found[0]


def _value(src: str, symbol: str, metric: str, kind: str = "function") -> int:
    return _unit(src, symbol, kind).values[metric]


def _symbols(src: str, kind: str = "function") -> list[str]:
    return [u.symbol for u in _measure(src) if u.kind == kind]


def _is_candidate(value: int, metric: str) -> bool:
    return value > sm.DEFAULTS[metric].threshold


# -- function length ---------------------------------------------------------------------

LENGTH = '''
def f(a):
    """Doc
    spanning three lines.
    """
    x = 1

    # a comment
    y = [
        1,
        2,
    ]
    s = """first

    last"""
    def inner(b):
        return b
    return x, y, s, inner
'''


def test_function_length_counts_code_lines_and_literal_lines_once_each() -> None:
    """Docstring, blank and comment lines are out; a literal counts every line it spans
    (a blank line inside it too); a nested def's header counts to the outer, its body not."""
    assert _value(LENGTH, "f", "function_lines") == 10
    assert _value(LENGTH, "f.inner", "function_lines") == 1


def _lines_function(n: int) -> str:
    return "def g():\n" + "".join(f"    v{i} = {i}\n" for i in range(n))


def test_function_exactly_at_the_threshold_is_not_a_candidate() -> None:
    limit = sm.DEFAULTS["function_lines"].threshold
    at = _value(_lines_function(limit), "g", "function_lines")
    over = _value(_lines_function(limit + 1), "g", "function_lines")
    assert (at, over) == (limit, limit + 1)
    assert not _is_candidate(at, "function_lines") and _is_candidate(over, "function_lines")


def test_a_function_long_only_by_its_docstring_is_short() -> None:
    doc = "".join(f"    line {i}\n" for i in range(40))
    src = f'def g(a):\n    """Summary.\n\n{doc}    """\n    b = a\n    return b\n'
    assert _value(src, "g", "function_lines") == 2


def test_crlf_source_measures_as_lf() -> None:
    lf = textwrap.dedent(LENGTH)
    crlf = lf.replace("\n", "\r\n")
    assert [u.values for u in sm.measure_source(crlf, "m.py")] == [
        u.values for u in sm.measure_source(lf, "m.py")]


# -- parameters --------------------------------------------------------------------------

PARAMS = '''
class C:
    def wide(self, a, b, /, c, d, *args, e, f, **kw):
        return a
    def narrow(self, a, b, c, d, e):
        return a
    @classmethod
    def make(cls, a):
        return a
def star(*args, **kwargs):
    return args
'''


def test_parameters_exclude_self_cls_and_star_args_and_split_by_kind() -> None:
    wide = _unit(PARAMS, "C.wide")
    assert wide.values["parameters"] == 6
    assert (wide.detail["positional"], wide.detail["keyword_only"]) == (4, 2)
    assert _is_candidate(6, "parameters")
    narrow = _value(PARAMS, "C.narrow", "parameters")
    assert narrow == 5 and not _is_candidate(narrow, "parameters")
    assert _value(PARAMS, "C.make", "parameters") == 1
    assert _value(PARAMS, "star", "parameters") == 0


# -- nesting -----------------------------------------------------------------------------

NESTING = '''
def deep(x):
    if x:
        for i in x:
            while i:
                with i:
                    pass
    elif x is None:
        pass
def chain(x):
    if x == 1:
        pass
    elif x == 2:
        pass
    elif x == 3:
        pass
    elif x == 4:
        pass
    else:
        pass
def handlers(x):
    try:
        if x:
            pass
    except ValueError:
        for i in x:
            pass
def matcher(x):
    match x:
        case 1:
            if x:
                pass
def outer(x):
    def inner(y):
        if y:
            if y:
                pass
    return inner
'''


def test_nesting_depth_counts_compound_statements_not_elif_or_handlers() -> None:
    assert _value(NESTING, "deep", "nesting") == 4
    assert _is_candidate(4, "nesting")
    assert _value(NESTING, "chain", "nesting") == 1
    assert _value(NESTING, "handlers", "nesting") == 2
    assert _value(NESTING, "matcher", "nesting") == 2
    assert _value(NESTING, "outer", "nesting") == 0
    assert _value(NESTING, "outer.inner", "nesting") == 2


def test_else_then_if_is_one_level_deeper_than_elif() -> None:
    src = "def e(x):\n    if x:\n        pass\n    else:\n        if x:\n            pass\n"
    assert _value(src, "e", "nesting") == 2


# -- branches ----------------------------------------------------------------------------

BRANCHES = '''
def b(x, ys, ctx):
    if x and x > 1 or x < -1:
        pass
    elif x:
        pass
    for y in ys:
        pass
    while x:
        break
    try:
        pass
    except ValueError:
        pass
    except TypeError:
        pass
    with ctx:
        pass
    z = [y for y in ys if y if y > 0]
    w = 1 if x else 2
    match x:
        case 1:
            pass
        case _:
            pass
    def inner():
        if x:
            pass
    return lambda: 1 if x else 0
'''


def test_branch_count_follows_the_stated_definition() -> None:
    """if 2 (if, elif) + bool ops 2 + for + while + except 2 + with + comp-ifs 2 + ternary
    + cases 2 + the lambda's ternary = 15; the nested def is not counted."""
    assert _value(BRANCHES, "b", "branches") == 15


def test_branches_at_the_threshold_are_not_a_candidate() -> None:
    limit = sm.DEFAULTS["branches"].threshold
    body = "".join("    if x:\n        pass\n" for _ in range(limit))
    at = _value("def g(x):\n" + body, "g", "branches")
    assert at == limit and not _is_candidate(at, "branches")
    over = _value("def g(x):\n" + body + "    if x:\n        pass\n", "g", "branches")
    assert _is_candidate(over, "branches")


# -- class size --------------------------------------------------------------------------

CLASS = '''
class K:
    """Doc."""
    a = 1

    def m(self):
        """Doc
        two."""
        return 1
    class Inner:
        b = 2
'''


def test_class_lines_and_methods() -> None:
    k = _unit(CLASS, "K", "class")
    assert (k.values["class_lines"], k.values["class_methods"]) == (4, 1)
    assert _value(CLASS, "K.Inner", "class_lines", "class") == 1


def _methods(n: int, prop: bool = False) -> str:
    src = "class W:\n" + "".join(f"    def m{i}(self):\n        return {i}\n" for i in range(n))
    if prop:
        src += ("    @property\n    def p(self):\n        return 1\n"
                "    @p.setter\n    def p(self, v):\n        self._p = v\n")
    return src


def test_class_methods_count_distinct_names() -> None:
    limit = sm.DEFAULTS["class_methods"].threshold
    near = _value(_methods(limit - 1, prop=True), "W", "class_methods", "class")
    assert near == limit and not _is_candidate(near, "class_methods")
    assert _is_candidate(_value(_methods(limit + 1), "W", "class_methods", "class"),
                         "class_methods")


def test_class_lines_at_and_over_the_threshold() -> None:
    limit = sm.DEFAULTS["class_lines"].threshold

    def cls(n: int) -> str:
        return "class D:\n" + "".join(f"    a{i} = {i}\n" for i in range(n))

    assert _value(cls(limit), "D", "class_lines", "class") == limit
    assert _is_candidate(_value(cls(limit + 1), "D", "class_lines", "class"), "class_lines")


def test_a_dataclass_is_measured_and_no_data_class_metric_exists() -> None:
    src = "from dataclasses import dataclass\n@dataclass\nclass P:\n    x: int\n    y: int\n"
    assert _value(src, "P", "class_lines", "class") == 2
    assert not [m for m in sm.DEFAULTS if "data" in m]


# -- global data -------------------------------------------------------------------------

GLOBALS = '''
import json
import sys
COUNT = 0
CONSTANT = {"a": 1}
REGISTRY = {}
ITEMS = []
cache = {}
ITEMS.append(0)
def bump():
    global COUNT
    COUNT += 1
def register(name, fn):
    REGISTRY[name] = fn
    ITEMS.append(name)
    sys.path.append(name)
def shadow():
    ITEMS = []
    ITEMS.append(1)
def reader():
    return CONSTANT.get("a"), json.loads("1"), sorted(ITEMS)
def outer():
    cache = {}
    def inner(k):
        cache[k] = 1
    return inner
def sorter(xs):
    return json.sort(xs)
'''


def test_global_statements_per_function() -> None:
    assert _value(GLOBALS, "bump", "global_statements") == 1
    assert _value(GLOBALS, "register", "global_statements") == 0


def test_module_level_names_written_from_function_scope() -> None:
    writes = {u.symbol: u.values["module_writes"] for u in _measure(GLOBALS)
              if u.kind == "module_name"}
    assert writes == {"COUNT": 1, "REGISTRY": 1, "ITEMS": 1, "sys.path": 1}


def test_a_name_bound_by_from_import_is_module_data() -> None:
    """Only ``import x`` binds a module whose functions are calls, not writes."""
    src = ("from .reg import REGISTRY\nimport numpy as np\n"
           "def register(fn):\n    REGISTRY.append(fn)\n    np.sort(fn)\n    return fn\n")
    writes = {u.symbol: u.values["module_writes"] for u in _measure(src)
              if u.kind == "module_name"}
    assert writes == {"REGISTRY": 1}


def test_comprehension_targets_and_class_names_are_not_module_writes() -> None:
    src = ("x = []\nclass Model:\n    pass\n"
           "def comp(lists):\n    return [x.append(1) for x in lists]\n"
           "def save(obj):\n    Model.update(obj)\n"
           "def shadowed(xs, x):\n    return [x.append(1) for x in xs]\n")
    assert _symbols(src, "module_name") == []
    assert _value(src, "shadowed", "param_mutations") == 0


def test_a_constant_never_mutated_and_a_module_level_mutation_are_not_evidence() -> None:
    src = "TABLE = {'a': 1}\nTABLE['b'] = 2\nTABLE.update(c=3)\ndef f():\n    return TABLE\n"
    assert _symbols(src, "module_name") == []


# -- mutable data (parameters) -----------------------------------------------------------

PARAM_MUT = '''
def mutates(xs, d, cfg):
    xs.append(1)
    d["k"] = 2
    cfg.level = 3
    cfg.level = 4
def copies(xs):
    xs = list(xs)
    xs.append(1)
def counter(n):
    n += 1
    return n
def fill(a, out, buf, res_out):
    out[:] = a
    buf.append(1)
    res_out[0] = 1
class Builder:
    def add(self, x):
        self.items.append(x)
        return self
def kw(**kwargs):
    kwargs.pop("a", None)
'''


def test_parameters_mutated_in_place() -> None:
    unit = _unit(PARAM_MUT, "mutates")
    assert unit.values["param_mutations"] == 3
    assert unit.detail["mutated_params"] == ["cfg", "d", "xs"]


@pytest.mark.parametrize("symbol", ["copies", "counter", "fill", "Builder.add", "kw"])
def test_param_mutation_near_misses(symbol: str) -> None:
    """Copy-then-mutate, AugAssign on a bare name, out=/buf/*_out, self, **kwargs."""
    assert _value(PARAM_MUT, symbol, "param_mutations") == 0


# -- loops -------------------------------------------------------------------------------

LOOPS = '''
def mapped(xs):
    out = []
    for x in xs:
        out.append(x * 2)
    return out
def filtered(xs):
    out = []
    for x in xs:
        if x:
            out.append(x)
    return out
def total(xs):
    t = 0
    for x in xs:
        t += x
    return t
def keyed(xs):
    d = {}
    for x in xs:
        d[x] = 1
    return d
def comp(xs):
    return [x * 2 for x in xs]
def two(xs):
    out = []
    for x in xs:
        out.append(x)
        print(x)
    return out
def split(xs):
    a, b = [], []
    for x in xs:
        if x:
            a.append(x)
        else:
            b.append(x)
    return a, b
def each(xs):
    for x in xs:
        x.append(1)
'''


@pytest.mark.parametrize("symbol, expected", [
    ("mapped", 1), ("filtered", 1), ("total", 1), ("keyed", 1),
    ("comp", 0), ("two", 0), ("split", 0), ("each", 0),
])
def test_accumulate_loops(symbol: str, expected: int) -> None:
    assert _value(LOOPS, symbol, "accumulate_loops") == expected


# -- what is and is not measured ---------------------------------------------------------

STUBS = '''
from abc import abstractmethod
from typing import Protocol, overload
class P(Protocol):
    def m(self, a, b, c, d, e, f): ...
class A:
    @abstractmethod
    def run(self, a, b, c, d, e, f):
        raise NotImplementedError
    @overload
    def g(self, a: int) -> int: ...
    def g(self, a):
        return a
def stub(a, b, c, d, e, f):
    """Only a docstring."""
def stub2():
    pass
async def co(a):
    await a
    return 1
lam = lambda a, b, c, d, e, f, g: 1
class Outer:
    def m(self):
        def helper():
            return 1
        return helper
'''


def test_stubs_protocols_and_lambdas_are_not_measured() -> None:
    assert _symbols(STUBS) == ["A.g", "co", "Outer.m", "Outer.m.helper"]
    assert _symbols(STUBS, "class") == ["A", "Outer"]
    assert _value(STUBS, "A", "class_methods", "class") == 2
    assert _value(STUBS, "co", "function_lines") == 2


def test_line_range_includes_decorators() -> None:
    unit = _unit("import functools\n" + "@functools.cache\ndef f():\n    return 1\n", "f")
    assert (unit.line_start, unit.line_end) == (2, 4)


def test_a_non_ascii_identifier_is_measured() -> None:
    src = "def gr\u00fc\u00dfe(\u03b1):\n    return \u03b1\n"
    assert _symbols(src) == ["gr\u00fc\u00dfe"]


def test_symbols_match_the_shared_record_pattern() -> None:
    import re
    for src in (LENGTH, PARAMS, NESTING, GLOBALS, STUBS):
        for unit in _measure(src):
            assert re.fullmatch(r"[\w.]+", unit.symbol), unit.symbol


# -- profile sections --------------------------------------------------------------------

PROFILE = """---
profile: p
invariant_skill: none
property_tests: false
deny_paths: */private/*, scratch/*.py
---

## Coverage checklist

*(none)*

## Not smells — intentional design

*(none)*

## Tolerances

*(none)*

## Smell thresholds

| metric | value | reason |
|---|---|---|
| function_lines | 3 | short functions in this codebase |
| branches | 2.5 | strict |

## Metric exemptions

| metric | symbol glob | reason |
|---|---|---|
| parameters | C.* | public API kept for compatibility |
| function_lines | src/a.py:keep_* | generated |
"""


def test_profile_sections_parse() -> None:
    settings, problems = sm.parse_profile(PROFILE)
    assert problems == []
    assert settings.thresholds["function_lines"] == 3
    assert settings.thresholds["branches"] == 2.5
    assert settings.thresholds["parameters"] == sm.DEFAULTS["parameters"].threshold
    assert settings.deny == ("*/private/*", "scratch/*.py")
    assert [(e.metric, e.glob) for e in settings.exemptions] == [
        ("parameters", "C.*"), ("function_lines", "src/a.py:keep_*")]


@pytest.mark.parametrize("row, needle", [
    ("| function_length | 3 | why |", "unknown metric"),
    ("| function_lines | many | why |", "not a number"),
    ("| function_lines | -1 | why |", "not a number"),
    ("| function_lines | 3 |  |", "empty reason"),
    ("| function_lines | 3 |", "3 cells"),
    ("function_lines | 3 | why", "piped"),
])
def test_bad_threshold_rows_are_problems(row: str, needle: str) -> None:
    text = PROFILE.replace("| branches | 2.5 | strict |", row)
    _, problems = sm.parse_profile(text)
    assert any(needle in p for p in problems), problems


@pytest.mark.parametrize("row, needle", [
    ("| nope | C.* | why |", "unknown metric"),
    ("| parameters | C.* |  |", "empty reason"),
    ("| parameters |  | why |", "symbol glob"),
])
def test_bad_exemption_rows_are_problems(row: str, needle: str) -> None:
    text = PROFILE.replace("| parameters | C.* | public API kept for compatibility |", row)
    _, problems = sm.parse_profile(text)
    assert any(needle in p for p in problems), problems


def test_bad_deny_paths_are_problems() -> None:
    _, problems = sm.parse_profile(PROFILE.replace("*/private/*, scratch/*.py", "a/**, , b"))
    assert any("deny_paths" in p for p in problems), problems


def test_profile_without_the_sections_uses_defaults() -> None:
    text = (PLUGIN_ROOT / "profiles" / "default.md").read_text(encoding="utf-8")
    settings, problems = sm.parse_profile(text)
    assert problems == [] and settings.exemptions == () and settings.deny == ()
    assert settings.thresholds == {m: s.threshold for m, s in sm.DEFAULTS.items()}


# -- command line ------------------------------------------------------------------------

A_SRC = '''
def wide(a, b, c, d, e, f):
    return a
def keep_long(a):
    x = 1
    y = 2
    z = 3
    return x + y + z
class C:
    def wider(self, a, b, c, d, e, f):
        return a
'''

B_SRC = '''
ITEMS = []
def add(x):
    ITEMS.append(x)
def grow(xs):
    xs.append(1)
def mapped(xs):
    out = []
    for x in xs:
        out.append(x)
    return out
def gr\u00fc\u00dfe(a, b, c, d, e, f, g):
    return a
'''


def _write(path: Path, text: str, newline: str = "\n") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(text.replace("\n", newline).encode("utf-8"))
    return path


@pytest.fixture(scope="module")
def repo(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """One untracked-but-not-ignored git working tree shared by the command-line tests."""
    root = tmp_path_factory.mktemp("metrics") / "repo"
    _write(root / "src" / "a.py", textwrap.dedent(A_SRC))
    _write(root / "src" / "b.py", textwrap.dedent(B_SRC))
    _write(root / "crlf" / "lf.py", textwrap.dedent(LENGTH))
    _write(root / "crlf" / "crlf.py", textwrap.dedent(LENGTH), newline="\r\n")
    _write(root / "broken" / "bad.py", "def (:\n")
    _write(root / "forbidden" / "REDCap_pull" / "x.py", "def f(a, b, c, d, e, f, g):\n    pass\n")
    _write(root / "forbidden" / "private" / "p.py", "def f(a, b, c, d, e, f, g):\n    pass\n")
    _write(root / "forbidden" / "ok.py", "def f(a):\n    return a\n")
    _write(root / "prof" / "p.md", PROFILE)
    _write(root / "prof" / "bad.md", PROFILE.replace("| branches | 2.5 |", "| branches | x |"))
    _write(root / "prof" / "leak.md", PROFILE.replace("| branches | 2.5 | strict |",
                                                      "SECRET_TOKEN=abc123"))
    _write(root / "ignored" / "p.md", PROFILE)
    _write(root / ".gitignore", "ignored/\n")
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    return root


_GIT_CACHE: dict[tuple[str, tuple[str, ...]], str] = {}


@pytest.fixture(autouse=True)
def _git_once(monkeypatch: pytest.MonkeyPatch) -> None:
    """The fixture repository never changes, so each git query runs once per module.

    A git process costs ~0.1 s on Windows; uncached, the command-line tests take seconds.
    """
    real = sm.read_scope._git

    def cached(root: Path, *args: str) -> str:
        key = (str(root), args)
        if key not in _GIT_CACHE:
            _GIT_CACHE[key] = real(root, *args)
        return _GIT_CACHE[key]

    monkeypatch.setattr(sm.read_scope, "_git", cached)


def _run(capsys: pytest.CaptureFixture[str], *argv: str) -> tuple[int, str, str]:
    code = sm.main(list(argv))
    out, err = capsys.readouterr()
    return code, out, err


@pytest.mark.slow  # starts a process
def test_cli_text_reports_candidates_and_exits_0(repo: Path, capsys) -> None:
    code, out, err = _run(capsys, str(repo / "src"))
    assert code == 0 and out.isascii() and err.isascii()
    assert "src/a.py" in out and "wide" in out and "parameters=6" in out
    assert "threshold=5" in out and "margin=1" in out
    assert "gr\\xfc\\xdfe" in out
    assert "HIGH" not in out and "MEDIUM" not in out and "severity" not in out


@pytest.mark.slow  # starts a process
def test_cli_json_all_and_candidates(repo: Path, capsys) -> None:
    code, out, _ = _run(capsys, str(repo / "src"), "--json", "--all")
    assert code == 0
    data = json.loads(out)
    names = {(c["path"], c["symbol"], c["metric"]) for c in data["candidates"]}
    assert ("src/a.py", "wide", "parameters") in names
    assert ("src/b.py", "ITEMS", "module_writes") in names
    assert ("src/b.py", "grow", "param_mutations") in names
    assert ("src/b.py", "mapped", "accumulate_loops") in names
    assert {m["symbol"] for m in data["measurements"]} >= {"wide", "keep_long", "C", "C.wider"}
    for cand in data["candidates"]:
        assert cand["margin"] == cand["value"] - cand["threshold"]
        assert "severity" not in cand


@pytest.mark.slow  # starts a process
def test_cli_crlf_file_measures_like_lf(repo: Path, capsys) -> None:
    _, out, _ = _run(capsys, str(repo / "crlf"), "--json", "--all")
    rows = json.loads(out)["measurements"]
    by_path = {}
    for row in rows:
        by_path.setdefault(row["path"], []).append(
            {k: v for k, v in row.items() if k != "path"})
    assert by_path["crlf/crlf.py"] == by_path["crlf/lf.py"]


@pytest.mark.slow  # starts a process
def test_cli_jsonl_findings(repo: Path, capsys) -> None:
    code, out, _ = _run(capsys, str(repo / "src"), "--jsonl-findings", "--run-id", "r1")
    assert code == 0 and out.isascii() and "\r" not in out
    records = [json.loads(line) for line in out.splitlines()]
    assert records and all(r["type"] == "finding" for r in records)
    keys = [r["key"] for r in records]
    assert len(keys) == len(set(keys))
    by_key = {r["key"]: r for r in records}
    wide = by_key["long-parameter-list:src/a.py:wide"]
    assert wide["metric"] == {"name": "parameters", "value": 6, "threshold": 5}
    assert (wide["severity"], wide["source"], wide["status"]) == (None, "metric", "reported")
    assert wide["suppressed_by"] is None and wide["run_id"] == "r1"
    assert set(wide) == {"type", "run_id", "key", "slug", "path", "symbol", "line_start",
                         "line_end", "severity", "source", "status", "suppressed_by",
                         "blob_sha", "body_sha", "metric"}
    assert "global-data:src/b.py:ITEMS" in by_key
    assert "mutable-data:src/b.py:grow" in by_key
    assert "loops:src/b.py:mapped" in by_key
    assert "long-parameter-list:src/b.py:gr\u00fc\u00dfe" in by_key
    assert not [r for r in records if r["metric"]["name"] in ("nesting", "branches")]


@pytest.mark.slow  # starts a process
def test_cli_jsonl_needs_a_run_id(repo: Path, capsys) -> None:
    with pytest.raises(SystemExit) as exc:
        sm.main([str(repo / "src"), "--jsonl-findings"])
    assert exc.value.code == 2
    capsys.readouterr()


@pytest.mark.slow  # starts a process
def test_cli_profile_thresholds_exemptions_and_deny(repo: Path, capsys) -> None:
    code, out, err = _run(capsys, str(repo / "src"), "--json",
                          "--profile", str(repo / "prof" / "p.md"))
    assert code == 0, err
    data = json.loads(out)
    reported = {(c["symbol"], c["metric"]) for c in data["candidates"]}
    exempted = {(c["symbol"], c["metric"]) for c in data["exempted"]}
    assert ("C.wider", "parameters") in exempted and ("C.wider", "parameters") not in reported
    assert ("keep_long", "function_lines") in exempted
    assert ("wide", "function_lines") not in reported  # 1 line, threshold 3
    assert all(c["threshold"] == 3 for c in data["candidates"]
               if c["metric"] == "function_lines")
    _, out, _ = _run(capsys, str(repo / "src"), "--jsonl-findings", "--run-id", "r1",
                     "--profile", str(repo / "prof" / "p.md"))
    records = {json.loads(line)["key"]: json.loads(line) for line in out.splitlines()}
    ex = records["long-parameter-list:src/a.py:C.wider"]
    assert (ex["status"], ex["suppressed_by"]) == ("exempted", "profile")


@pytest.mark.slow  # starts a process
def test_cli_profile_deny_paths_feed_the_scope(repo: Path, capsys) -> None:
    code, out, _ = _run(capsys, str(repo / "forbidden"), "--json", "--all",
                        "--profile", str(repo / "prof" / "p.md"))
    assert code == 0
    paths = {m["path"] for m in json.loads(out)["measurements"]}
    assert paths == {"forbidden/ok.py"}


@pytest.mark.slow  # starts a process
def test_cli_a_bad_profile_is_unusable_input(repo: Path, capsys) -> None:
    code, _, err = _run(capsys, str(repo / "src"), "--profile", str(repo / "prof" / "bad.md"))
    assert code == 2 and "[STOP]" in err and "not a number" in err


@pytest.mark.slow  # starts a process
def test_cli_profile_problems_name_lines_and_never_echo_them(repo: Path, capsys) -> None:
    code, _, err = _run(capsys, str(repo / "src"), "--profile", str(repo / "prof" / "leak.md"))
    assert code == 2 and "line 25" in err
    assert "SECRET" not in err and "abc123" not in err


@pytest.mark.slow  # starts a process
def test_cli_profile_must_be_listed_by_read_scope(repo: Path, capsys, monkeypatch) -> None:
    opened: list[str] = []
    real = tokenize.open

    def spy(file, *args, **kwargs):
        opened.append(str(file))
        return real(file, *args, **kwargs)

    monkeypatch.setattr(tokenize, "open", spy)
    code, _, err = _run(capsys, str(repo / "src"), "--profile", str(repo / "ignored" / "p.md"))
    assert code == 2 and "[STOP]" in err
    assert not [n for n in opened if "ignored" in n]


@pytest.mark.slow  # starts a process
@pytest.mark.parametrize("error", [RecursionError, MemoryError])
def test_cli_an_unbuildable_file_exits_2_naming_it(repo: Path, capsys, monkeypatch,
                                                    error: type) -> None:
    def explode(text: str, path: str = "<source>") -> list:
        raise error("too deep")

    monkeypatch.setattr(sm, "measure_source", explode)
    code, out, err = _run(capsys, str(repo / "src" / "a.py"))
    assert code == 2 and "src/a.py" in err and "[STOP]" in err and out == ""


@pytest.mark.slow  # starts a process
def test_cli_parameter_split_is_shown_in_text_and_candidates(repo: Path, capsys) -> None:
    _, out, _ = _run(capsys, str(repo / "src"))
    wide = next(line for line in out.splitlines() if " wide parameters=" in line)
    assert "positional=6 keyword_only=0" in wide
    _, out, _ = _run(capsys, str(repo / "src"), "--all")
    measured = out.split("measured:", 1)[1]
    assert "positional=6 keyword_only=0" in measured
    _, out, _ = _run(capsys, str(repo / "src"), "--json")
    cand = next(c for c in json.loads(out)["candidates"] if c["symbol"] == "wide"
                and c["metric"] == "parameters")
    assert (cand["positional"], cand["keyword_only"]) == (6, 0)


@pytest.mark.slow  # starts a process
def test_cli_top_caps_each_metric_and_says_so(repo: Path, capsys) -> None:
    _, out, err = _run(capsys, str(repo / "src"), "--json", "--top", "1")
    data = json.loads(out)
    params = [c for c in data["candidates"] if c["metric"] == "parameters"]
    assert len(params) == 1 and params[0]["symbol"] == "gr\u00fc\u00dfe"
    assert data["cut"]["parameters"] == 2
    assert "cut" in err


@pytest.mark.slow  # starts a process
def test_cli_parse_failure_names_the_file(repo: Path, capsys) -> None:
    code, out, err = _run(capsys, str(repo / "broken"))
    assert code == 2 and "broken/bad.py" in err and "[STOP]" in err and out == ""


@pytest.mark.slow  # starts a process
def test_cli_refused_target_and_empty_target(repo: Path, capsys) -> None:
    assert _run(capsys, str(repo / "forbidden" / "REDCap_pull"))[0] == 2
    assert _run(capsys, str(repo / "nowhere"))[0] == 2
    assert _run(capsys, str(repo / "forbidden" / "private"), "--deny", "forbidden/private")[0] == 2


@pytest.mark.slow  # starts a process
def test_forbidden_paths_are_never_opened(repo: Path, capsys, monkeypatch) -> None:
    opened: list[str] = []
    for owner, name in ((tokenize, "open"), (builtins, "open"), (io, "open")):
        real = getattr(owner, name)

        def spy(file, *args, _real=real, **kwargs):
            opened.append(str(file))
            return _real(file, *args, **kwargs)

        monkeypatch.setattr(owner, name, spy)
    code, _, _ = _run(capsys, str(repo / "forbidden"), "--deny", "forbidden/private/**")
    monkeypatch.undo()
    assert code == 0
    assert any(n.endswith("ok.py") for n in opened)
    posix = [n.replace("\\", "/") for n in opened]
    assert not [n for n in posix if "redcap" in n.lower() or "forbidden/private" in n]


@pytest.mark.slow  # starts a process
def test_output_is_deterministic(repo: Path, capsys) -> None:
    for extra in ([], ["--json", "--all"], ["--jsonl-findings", "--run-id", "r1"]):
        first = _run(capsys, str(repo / "src"), *extra)[1]
        second = _run(capsys, str(repo / "src"), *extra)[1]
        assert first.encode() == second.encode() and first


def test_script_imports_only_the_standard_library_and_siblings() -> None:
    tree = ast.parse((_SCRIPTS / "smell_metrics.py").read_text(encoding="utf-8"))
    names = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            names |= {a.name.split(".")[0] for a in node.names}
        elif isinstance(node, ast.ImportFrom) and node.module:
            names.add(node.module.split(".")[0])
    assert names <= set(sys.stdlib_module_names), names - set(sys.stdlib_module_names)
    assert "subprocess" not in names


def test_the_schema_lists_exactly_the_metric_names() -> None:
    """The profile schema names the metrics a profile may set; it must not drift."""
    import re
    text = (PLUGIN_ROOT / "reference" / "domain-profile.schema.md").read_text(encoding="utf-8")
    row = next(line for line in text.splitlines() if line.startswith("| `metric` | a metric"))
    assert re.findall(r"`(\w+)`", row.split("(", 1)[1]) == list(sm.DEFAULTS)


def test_every_slug_is_a_canonical_catalogue_slug() -> None:
    """First entry name in kebab-case, or a listed ``Slugs:`` value (the shared rule)."""
    import re
    text = (PLUGIN_ROOT / "reference" / "smell-catalog.md").read_text(encoding="utf-8")
    slugs = set()
    for line in text.splitlines():
        entry = re.match(r"^- \*\*([^*/]+)", line)
        if entry:
            slugs.add(re.sub(r"[^a-z0-9]+", "-", entry.group(1).strip().lower()).strip("-"))
        listed = re.match(r"^\s+Slugs:(.*)$", line)
        if listed:
            slugs |= set(re.findall(r"`([a-z0-9-]+)`", listed.group(1)))
    wanted = {spec.slug for spec in sm.DEFAULTS.values() if spec.slug}
    assert wanted <= slugs, wanted - slugs
