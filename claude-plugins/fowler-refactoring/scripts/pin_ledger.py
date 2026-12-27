"""Collect every ``xfail`` in a test tree into a ledger table.

The ledger is what Gate 2 rules on and what Gate 4 keys off: phase 4 is entered only when
the ledger holds at least one ``RULING_*`` DEFECT pin. A ledger that misses a pin skips a
gate, so the scan is by expression, not by position: **every** ``<x>.mark.xfail`` in a test
file is a row, wherever it sits (a decorator on a function or class, ``pytest.param(...,
marks=...)``, a ``pytestmark``, a list of cases built at module level, a mark bound to a
name, ``request.node.add_marker(...)``, a bare ``@pytest.mark.xfail``). An imperative
``pytest.xfail(...)`` call is a row too, and is never strict.

Three things are checked as well as listed:

- **strict.** ``strict=True`` is mandatory, given directly, through a module constant, or by
  ``xfail_strict`` in the pytest configuration file pytest itself would pick. ``run=False``
  is refused: a pin that never runs can never XPASS.
- **vocabulary.** Every mark's ``reason=`` carries ``RULING_``, ``STRUCTURAL`` or
  ``PROVENANCE``.
- **as-is pin.** Every ``RULING_*`` DEFECT has, in the same file, a collected test with no
  xfail or skip on it that names the ruling in its code and makes a real check (an
  ``assert`` whose condition calls something, or ``pytest.raises`` / ``pytest.warns``). The xfail states
  only the repaired behaviour and stays xfailed whatever the defective path changes to; the
  as-is pin is what holds today's behaviour still. ``<RULING>_AS_IS_WAIVER = "<why>"`` at
  module level, non-empty, waives it for one ruling.

What a static scan cannot see, and this script does not claim: marks added by a
``conftest.py`` hook or a plugin; test files matched only by a custom ``python_files``;
a ``strict=`` or ``reason=`` computed at run time (reported as unresolved, exit 1);
``xfail_strict`` set through ``addopts = -o ...`` or the command line; a parametrized as-is
pin whose every case is marked; whether the as-is pin's assertion is the right one. The
as-is check proves a link exists, not that the pin is good.

Usage
-----
    python pin_ledger.py tests/
    python pin_ledger.py tests/test_pin_x.py

Exit status: 0 the ledger is complete; 1 a pin is unclassified, not strict, or lacks its
as-is pin; 2 the path does not exist or a test file could not be read (which is not the
same thing as "no pins"). Output is ASCII. Standard library only.
"""

from __future__ import annotations

import argparse
import ast
import configparser
import re
import sys
import tokenize
from dataclasses import dataclass, field
from pathlib import Path

try:  # Python 3.11+
    import tomllib
except ModuleNotFoundError:  # pragma: no cover
    tomllib = None  # type: ignore[assignment]

_VOCABULARIES = ("RULING_", "STRUCTURAL", "PROVENANCE")
_RULING_TOKEN = re.compile(r"\bRULING_\w+")
_WAIVER = "_AS_IS_WAIVER"
_STRICT_KEYS = ("xfail_strict", "strict_xfail", "strict")
_TRUE = {"true", "1", "yes", "on"}


@dataclass(frozen=True)
class Pin:
    """One ``xfail``.

    Attributes
    ----------
    file : str
        Path of the test file.
    where : str
        The enclosing test or class, ``<module>``, or ``<alias NAME>`` for a mark bound to
        a name.
    vocab : str
        ``RULING_``, ``STRUCTURAL``, ``PROVENANCE`` or ``UNCLASSIFIED``.
    reason : str
        The resolved ``reason=`` text.
    strict : bool or None
        Whether the pin is strict; ``None`` when ``strict=`` cannot be resolved statically.
    ruling : str
        The ``RULING_*`` identifier cited, or ``""``.
    note : str
        Why a pin is not acceptable as strict (``run=False``, ``imperative``), or ``""``.
    """

    file: str
    where: str
    vocab: str
    reason: str
    strict: bool | None
    ruling: str
    note: str = ""


@dataclass
class Ledger:
    """The result of walking a test tree."""

    rows: list[Pin] = field(default_factory=list)
    unreadable: list[str] = field(default_factory=list)
    missing_as_is: list[tuple[str, str]] = field(default_factory=list)
    files: int = 0
    config: str = ""
    default_strict: bool = False


# -- recognising the mark -----------------------------------------------------------------


@dataclass
class Names:
    """Names one test file binds to pytest's marker machinery.

    Attributes
    ----------
    marks : set[str]
        Names bound to ``pytest.mark`` itself (``mark``, ``m`` after ``import mark as m``).
    bare : set[str]
        Names bound to the uncalled marker, ``xf = pytest.mark.xfail``.
    called : set[str]
        Names bound to a called marker, ``defect = pytest.mark.xfail(...)``.
    skips : set[str]
        Names bound to a skip marker, called or not.
    """

    marks: set[str] = field(default_factory=lambda: {"mark"})
    bare: set[str] = field(default_factory=set)
    called: set[str] = field(default_factory=set)
    skips: set[str] = field(default_factory=set)


def _mark_attr(node: ast.AST, names: Names, attrs: tuple[str, ...]) -> bool:
    """True for ``<mark>.<attr>`` where ``<mark>`` is ``pytest.mark`` or a name bound to it."""
    if not (isinstance(node, ast.Attribute) and node.attr in attrs):
        return False
    value = node.value
    return (isinstance(value, ast.Attribute) and value.attr == "mark") or (
        isinstance(value, ast.Name) and value.id in names.marks
    )


def _is_mark(node: ast.AST, names: Names) -> bool:
    """True for the xfail marker itself: ``pytest.mark.xfail``, ``m.xfail``, or ``xf``."""
    if isinstance(node, ast.Name):
        return node.id in names.bare
    return _mark_attr(node, names, ("xfail",))


def _is_imperative(node: ast.AST, names: Names) -> bool:
    """True for the function ``pytest.xfail`` / ``xfail`` (not the marker)."""
    if isinstance(node, ast.Name):
        return node.id == "xfail" and node.id not in names.bare
    return (
        isinstance(node, ast.Attribute)
        and node.attr == "xfail"
        and not _mark_attr(node, names, ("xfail",))
    )


def _dotted_tail(node: ast.AST) -> str:
    """Last component of a call target: ``param`` for ``pytest.param``."""
    if isinstance(node, ast.Attribute):
        return node.attr
    return node.id if isinstance(node, ast.Name) else ""


def _module_constants(tree: ast.Module) -> dict[str, object]:
    """Map module-level ``NAME = <literal>`` bindings to their value.

    Load-bearing. ``pin-vocabulary.md`` prescribes encoding rulings as **named constants**
    (``RULING_<A..E>``), so a real pin reads ``reason=RULING_A``: an ``ast.Name``, not an
    ``ast.Constant``. Resolving only literals made this script blind to the exact
    convention the plugin mandates and made Phase 4 unreachable (found 2026-08-20).
    """
    consts: dict[str, object] = {}
    for node in tree.body:
        if isinstance(node, ast.Assign) and isinstance(node.value, ast.Constant):
            for target in node.targets:
                if isinstance(target, ast.Name):
                    consts[target.id] = node.value.value
    return consts


def _bound_names(tree: ast.Module) -> Names:
    """Find every name the file binds to ``pytest.mark`` or to an xfail / skip marker."""
    names = Names()
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and node.module == "pytest":
            names.marks.update(a.asname or a.name for a in node.names if a.name == "mark")
    assignments: list[tuple[str, ast.expr]] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign) and len(node.targets) == 1:
            target, value = node.targets[0], node.value
        elif isinstance(node, ast.AnnAssign) and node.value is not None:
            target, value = node.target, node.value
        else:
            continue
        if isinstance(target, ast.Name) and target.id != "pytestmark":
            assignments.append((target.id, value))
    for name, value in assignments:  # `MARK = pytest.mark` first: the others may use it
        if isinstance(value, ast.Attribute) and value.attr == "mark":
            names.marks.add(name)
    for name, value in assignments:
        inner = value.func if isinstance(value, ast.Call) else value
        if _mark_attr(inner, names, ("xfail",)):
            (names.called if isinstance(value, ast.Call) else names.bare).add(name)
        elif _mark_attr(inner, names, ("skip", "skipif")):
            names.skips.add(name)
    return names


def _keyword(call: ast.Call | None, name: str) -> ast.expr | None:
    if call is None:
        return None
    return next((kw.value for kw in call.keywords if kw.arg == name), None)


def _reason_node(call: ast.Call | None, imperative: bool) -> ast.expr | None:
    value = _keyword(call, "reason")
    if value is None and call is not None:
        position = 0 if imperative else 1  # xfail(reason) vs mark.xfail(condition, reason)
        if len(call.args) > position:
            value = call.args[position]
    return value


def _reason_text(value: ast.expr | None, consts: dict[str, object]) -> str:
    """Best-effort text of a ``reason``: literals, constants, f-strings, ``+`` joins."""
    if isinstance(value, ast.Constant):
        return str(value.value)
    if isinstance(value, ast.Name):
        return str(consts.get(value.id, value.id))
    if isinstance(value, ast.Attribute):
        return value.attr
    if isinstance(value, ast.FormattedValue):
        return _reason_text(value.value, consts)
    if isinstance(value, ast.JoinedStr):
        return "".join(_reason_text(v, consts) for v in value.values)
    if isinstance(value, ast.BinOp) and isinstance(value.op, ast.Add):
        return _reason_text(value.left, consts) + _reason_text(value.right, consts)
    return ""


def _literal_bool(value: ast.expr, consts: dict[str, object]) -> bool | None:
    if isinstance(value, ast.Constant) and isinstance(value.value, bool):
        return value.value
    if isinstance(value, ast.Name) and isinstance(consts.get(value.id), bool):
        return bool(consts[value.id])
    if isinstance(value, ast.UnaryOp) and isinstance(value.op, ast.Not):
        inner = _literal_bool(value.operand, consts)
        return None if inner is None else not inner
    return None


def _classify(value: ast.expr | None, reason: str) -> tuple[str, str]:
    """Return ``(vocabulary, cited ruling)`` for a mark.

    The identifier the mark CITES is the strongest signal, and resolving the name to its
    value throws it away: measured 2026-08-21, ``RULING_B``'s value opens *"ruled DEFECT
    2026-08-19 (b): ..."* and carries no vocabulary token at all. Identifiers are read from
    anywhere in the expression, so ``f"{RULING_A} (see #12)"`` cites ``RULING_A``.

    For literal text the vocabulary is the one that appears FIRST, not the first in a fixed
    order: ``"STRUCTURAL: flips at step 3, superseding RULING_B's workaround"`` is a
    structural pin. Filing it under ``RULING_`` is the FG-3 misfile the vocabulary exists
    to prevent, and it enters Gate 4 spuriously.
    """
    cited = ""
    if value is not None:
        identifiers = [
            n.id if isinstance(n, ast.Name) else n.attr
            for n in ast.walk(value)
            if isinstance(n, (ast.Name, ast.Attribute))
        ]
        cited = " ".join(i for i in identifiers if any(v in i for v in _VOCABULARIES))
    for text in (cited, reason):
        found = [(text.find(v), v) for v in _VOCABULARIES if v in text]
        if found:
            vocab = min(found)[1]
            token = _RULING_TOKEN.search(text) if vocab == "RULING_" else None
            return vocab, token.group(0) if token else ""
    return "UNCLASSIFIED", ""


# -- pytest configuration -----------------------------------------------------------------


def _ini_section(path: Path, section: str) -> dict[str, str] | None:
    parser = configparser.ConfigParser(interpolation=None)
    try:
        parser.read(path, encoding="utf-8")
    except (configparser.Error, OSError, UnicodeDecodeError):
        return None
    return dict(parser[section]) if parser.has_section(section) else None


def _toml(path: Path) -> dict | None:
    if tomllib is None:
        return None
    try:
        return tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError):
        return None


def _pytest_toml_section(path: Path) -> dict[str, str]:
    """``pytest.toml`` is pytest's own file: it wins whether or not it has a table."""
    section = (_toml(path) or {}).get("pytest", {})
    return {k: str(v).lower() for k, v in section.items()} if isinstance(section, dict) else {}


def _pyproject_section(path: Path) -> dict[str, str] | None:
    data = _toml(path)
    if data is None:
        return None
    tool = data.get("tool", {}).get("pytest", {})
    section = tool.get("ini_options", tool if "ini_options" not in tool else None)
    if not isinstance(section, dict) or not tool:
        return None
    return {k: str(v).lower() for k, v in section.items()}


def xfail_strict_default(start: Path) -> tuple[bool, str]:
    """Resolve ``xfail_strict`` the way pytest picks its configuration file.

    The nearest directory at or above ``start`` holding a pytest configuration wins, and
    within a directory the order is ``pytest.toml``, ``.pytest.toml``, ``pytest.ini``,
    ``.pytest.ini``, ``pyproject.toml``
    (with a ``[tool.pytest...]`` table), ``tox.ini`` (``[pytest]``), ``setup.cfg``
    (``[tool:pytest]``). Only that file and that section are read, so a setting in another
    tool's section, or in a file pytest would not use, does not count.

    Parameters
    ----------
    start : Path
        Directory to start from (resolved by the caller).

    Returns
    -------
    tuple[bool, str]
        The default strictness, and the configuration file it came from (``""`` if none).
    """
    for directory in (start, *start.parents):
        candidates = (
            (directory / "pytest.toml", _pytest_toml_section),
            (directory / ".pytest.toml", _pytest_toml_section),
            (directory / "pytest.ini", lambda p: _ini_section(p, "pytest") or {}),
            (directory / ".pytest.ini", lambda p: _ini_section(p, "pytest") or {}),
            (directory / "pyproject.toml", _pyproject_section),
            (directory / "tox.ini", lambda p: _ini_section(p, "pytest")),
            (directory / "setup.cfg", lambda p: _ini_section(p, "tool:pytest")),
        )
        for path, read in candidates:
            if not path.is_file():
                continue
            section = read(path)
            if section is None:
                continue
            strict = any(section.get(k, "").strip().lower() in _TRUE for k in _STRICT_KEYS)
            return strict, str(path)
        if (directory / ".git").exists():
            break
    return False, ""


# -- walking one file ---------------------------------------------------------------------


def _pins_in(
    tree: ast.Module, consts: dict[str, object], default: bool, names: Names
) -> list[tuple]:
    """Every xfail in a module as ``(where, vocab, reason, strict, ruling, note)``."""
    rows: list[tuple] = []
    called: set[int] = {id(n.func) for n in ast.walk(tree) if isinstance(n, ast.Call)}

    def row(where: str, call: ast.Call | None, imperative: bool) -> None:
        value = _reason_node(call, imperative)
        reason = _reason_text(value, consts)
        vocab, ruling = _classify(value, reason)
        note = ""
        strict_node = _keyword(call, "strict")
        strict = default if strict_node is None else _literal_bool(strict_node, consts)
        run_node = _keyword(call, "run")
        if imperative:
            strict, note = False, "imperative pytest.xfail()"
        elif run_node is not None and _literal_bool(run_node, consts) is not True:
            strict, note = False, "run=False"
        rows.append((where, vocab, reason, strict, ruling, note))

    def visit(node: ast.AST, owner: str, binding: ast.AST | None) -> None:
        for child in ast.iter_child_nodes(node):
            label, bound = owner, binding
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                label = child.name
            elif isinstance(child, (ast.Assign, ast.AnnAssign)):
                targets = child.targets if isinstance(child, ast.Assign) else [child.target]
                ids = [t.id for t in targets if isinstance(t, ast.Name)]
                if ids and ids[0] in names.called:
                    label = f"<alias {ids[0]}>"
                elif ids and ids[0] in names.bare:
                    bound = child.value  # `xf = pytest.mark.xfail`: its uses are the rows
            if child is bound:
                continue
            if isinstance(child, ast.Call) and _is_mark(child.func, names):
                row(label, child, imperative=False)
            elif isinstance(child, ast.Call) and _is_imperative(child.func, names):
                row(label, child, imperative=True)
            elif (
                _is_mark(child, names)
                and id(child) not in called
                and isinstance(getattr(child, "ctx", None), ast.Load)
            ):
                row(label, None, imperative=False)
            visit(child, label, bound)

    visit(tree, "<module>", None)
    return rows


def _unpinned(expr: ast.AST, names: Names) -> bool:
    """True when an expression applies xfail or skip to everything it decorates.

    A mark inside ``pytest.param(...)`` applies to that one case only, so it does not
    disqualify the test's other cases from being an as-is pin.
    """
    stack = [expr]
    while stack:
        node = stack.pop()
        if isinstance(node, ast.Call) and _dotted_tail(node.func) == "param":
            continue
        if _is_mark(node, names) or _mark_attr(node, names, ("skip", "skipif")):
            return True
        if isinstance(node, ast.Name) and node.id in (names.called | names.skips):
            return True
        stack.extend(ast.iter_child_nodes(node))
    return False


def _scope_unpinned(body: list[ast.stmt], names: Names) -> bool:
    """True when a module or class body sets a ``pytestmark`` carrying xfail or skip."""
    for node in body:
        if isinstance(node, (ast.Assign, ast.AnnAssign)) and node.value is not None:
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            if any(isinstance(t, ast.Name) and t.id == "pytestmark" for t in targets):
                if _unpinned(node.value, names):
                    return True
    return False


def _has_call(node: ast.AST) -> bool:
    return any(isinstance(sub, ast.Call) for sub in ast.walk(node))


def _makes_a_check(body: list[ast.stmt]) -> bool:
    """True when the statements check something the code under test computed.

    An ``assert`` counts only if its condition contains a call: ``assert RULING_A`` and
    ``assert 1 == 1`` exercise nothing. ``pytest.raises`` / ``pytest.warns`` count. A body
    that skips or xfails itself imperatively never reaches its check, and does not count.
    """
    module = ast.Module(body=body, type_ignores=[])
    checks = False
    for node in ast.walk(module):
        if isinstance(node, ast.Call) and _dotted_tail(node.func) in (
            "skip",
            "xfail",
            "importorskip",
            "add_marker",
            "applymarker",
        ):
            return False
        if isinstance(node, ast.Assert) and _has_call(node.test):
            checks = True
        if isinstance(node, (ast.With, ast.AsyncWith)):
            for item in node.items:
                call = item.context_expr
                if isinstance(call, ast.Call) and _dotted_tail(call.func) in ("raises", "warns"):
                    checks = True
    return checks


def _as_is_citations(tree: ast.Module, consts: dict[str, object], names: Names) -> set[str]:
    """Rulings named by a collected, unmarked test that makes a real check, plus waivers."""
    cited = {
        name[: -len(_WAIVER)]
        for name, value in consts.items()
        if name.endswith(_WAIVER) and isinstance(value, str) and value.strip()
    }

    def scan(body: list[ast.stmt]) -> None:
        if _scope_unpinned(body, names):
            return
        for node in body:
            if isinstance(node, ast.ClassDef) and node.name.startswith("Test"):
                if not any(_unpinned(d, names) for d in node.decorator_list):
                    scan(node.body)
            elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                if not node.name.startswith("test"):
                    continue
                if any(_unpinned(d, names) for d in node.decorator_list):
                    continue
                statements = node.body
                first = statements[0] if statements else None
                if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant):
                    statements = statements[1:]  # a docstring mention is not a pin
                if statements and _makes_a_check(statements):
                    code = ast.unparse(ast.Module(body=statements, type_ignores=[]))
                    cited.update(_RULING_TOKEN.findall(code))

    scan(tree.body)
    return cited


def _test_files(root: Path) -> list[Path]:
    if root.is_file():
        return [root]
    return sorted({*root.rglob("test_*.py"), *root.rglob("*_test.py")})


def collect(root: Path) -> Ledger:
    """Walk ``root`` (a directory or one test file) and build the ledger.

    Parameters
    ----------
    root : Path
        Directory searched for ``test_*.py`` and ``*_test.py``, or a single file.

    Returns
    -------
    Ledger
        The pins found, the files that could not be read, and the ruled defects that have
        no as-is pin.

    Raises
    ------
    FileNotFoundError
        If ``root`` does not exist.
    """
    if not root.exists():
        raise FileNotFoundError(root)
    resolved = root.resolve()
    ledger = Ledger()
    ledger.default_strict, ledger.config = xfail_strict_default(
        resolved if resolved.is_dir() else resolved.parent
    )
    for path in _test_files(root):
        ledger.files += 1
        try:
            with tokenize.open(path) as handle:  # honours a BOM and a coding cookie
                tree = ast.parse(handle.read(), filename=str(path))
        except (OSError, SyntaxError, UnicodeDecodeError, ValueError) as exc:
            ledger.unreadable.append(f"{path}: {type(exc).__name__}: {exc}")
            continue
        consts = _module_constants(tree)
        names = _bound_names(tree)
        rulings: set[str] = set()
        for where, vocab, reason, strict, ruling, note in _pins_in(
            tree, consts, ledger.default_strict, names
        ):
            ledger.rows.append(Pin(str(path), where, vocab, reason, strict, ruling, note))
            if vocab == "RULING_" and ruling:
                rulings.add(ruling)
        as_is = _as_is_citations(tree, consts, names)
        ledger.missing_as_is += [(str(path), r) for r in sorted(rulings - as_is)]
    return ledger


def _ascii(text: str) -> str:
    return text.encode("ascii", "replace").decode("ascii")


def main(argv: list[str] | None = None) -> int:
    """Print the ledger; exit non-zero unless it is complete and readable."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("root", type=Path, nargs="?", default=Path("tests"))
    args = parser.parse_args(argv)

    try:
        ledger = collect(args.root)
    except FileNotFoundError:
        print(f"[STOP] {_ascii(str(args.root))}: no such file or directory. Not 'no pins'.")
        return 2

    rows = ledger.rows
    if rows:
        print(f"{'vocabulary':<14} {'strict':<7} {'where':<40} reason")
        print("-" * 100)
        for pin in rows:
            strict = {True: "yes", False: "NO", None: "?"}[pin.strict]
            extra = f" [{pin.note}]" if pin.note else ""
            print(f"{pin.vocab:<14} {strict:<7} {_ascii(pin.where[:38]):<40} "
                  f"{_ascii(pin.reason[:40])}{extra}")
    defects = [p for p in rows if p.vocab == "RULING_"]
    source = _ascii(ledger.config) if ledger.config else "no pytest configuration file found"
    print(
        f"\n{ledger.files} test file(s); {len(rows)} xfail(s); {len(defects)} RULING_* DEFECT "
        f"=> Gate 4 {'IS' if defects else 'is NOT'} entered"
    )
    print(f"xfail_strict default: {ledger.default_strict} ({source})")

    status = 0
    if not_strict := [p for p in rows if p.strict is not True]:
        print(
            f"[STOP] {len(not_strict)} xfail(s) NOT strict (or strict= not resolvable "
            "statically): strict=True is mandatory, because a non-strict xfail lets a "
            "completed repair pass unnoticed: "
            + _ascii(", ".join(sorted({p.where for p in not_strict})))
        )
        status = 1
    if unclassified := [p for p in rows if p.vocab == "UNCLASSIFIED"]:
        print(
            f"[STOP] {len(unclassified)} xfail(s) carry no vocabulary in reason=: attribution "
            "is not decoration; see reference/pin-vocabulary.md"
        )
        status = 1
    for file, ruling in ledger.missing_as_is:
        print(
            f"[STOP] {ruling} in {_ascii(file)} has no as-is pin: no unmarked test in that "
            "file names it and makes a real check, so what the code does today on that path "
            f"is unpinned. Add one, or set {ruling}{_WAIVER} = '<why it cannot be pinned>'."
        )
        status = 1
    for line in ledger.unreadable:
        print(f"[STOP] not read: {_ascii(line)}")
        status = 2
    return status


if __name__ == "__main__":
    sys.exit(main())
