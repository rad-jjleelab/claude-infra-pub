#!/usr/bin/env python3
"""smell_metrics.py - count the size and state smells that can be counted.

A deterministic ``ast`` pre-pass: what can be measured is measured here, so a reader never
estimates a length or a parameter count. The output is measurements only. A candidate (a
value over its threshold) is evidence for a finding, never a finding by itself, and never
carries a severity.

Definitions (each is pinned by an exact-count test in ``tests/test_smell_metrics.py``)
--------------------------------------------------------------------------------------
A *code line* is a physical line holding at least one token other than a comment, a newline
or indentation. A token that spans lines (a triple-quoted string, an f-string) makes every
line it spans a code line, a blank line inside it included. A bracketed literal over several
lines counts each line that holds one of its tokens.

``function_lines``
    Code lines from the first body statement to the function's last line, less the
    docstring's lines and less the body of every nested ``def``/``class`` (its decorators
    and signature count to the enclosing function; a one-line nested ``def`` counts as one).
``parameters``
    Positional (positional-only plus ordinary) plus keyword-only parameters. A first
    positional parameter named ``self`` or ``cls`` is not counted; ``*args`` and
    ``**kwargs`` are not counted. ``positional`` and ``keyword_only`` are reported
    separately (text lines, ``--json`` candidates and measurements); the threshold applies
    to the total.
``nesting``
    Maximum depth of compound statements (``if``, ``for``, ``while``, ``try``, ``with``,
    ``match`` and their ``async`` forms): a body with none is 0, ``if: for:`` is 2. An
    ``elif`` is at its ``if``'s depth (``else:`` then ``if`` is one deeper); ``except``,
    ``else``, ``finally`` and ``case`` blocks are at their statement's depth plus one.
``branches``
    +1 per ``if``/``elif`` statement, conditional expression, ``for``/``async for``,
    ``while``, ``except`` clause, ``with``/``async with`` statement and ``case`` clause;
    +(n-1) per boolean operation of n operands (``a and b or c`` is 2); +1 per ``if`` of a
    comprehension. ``else`` and ``finally`` add nothing. Conditionals inside a lambda count
    toward the enclosing function.
``class_methods``
    Distinct names of functions defined directly in the class body (a property's getter
    and setter, or ``@overload`` variants, are one name).
``class_lines``
    Code lines from the first body statement to the class's last line, less the class's
    docstring, the docstrings of every function inside it, and the bodies of nested classes.
``global_statements``
    Distinct names a function declares ``global``.
``module_writes``
    Per module-level object, the write sites from function scope: rebinding a name the
    function declares ``global`` (assignment, augmented assignment, ``del``, loop or ``with``
    target, ``import``, ``def``); a subscript or attribute store or ``del`` whose base is a
    module-level name not shadowed in the function or an enclosing function; a call of a
    mutator method (``MUTATORS``) on such a base. The symbol is the base's dotted name up to
    its first subscript (``sys.path``, ``REGISTRY``). A mutator called directly on a name
    bound only by ``import x`` or ``class`` (``np.sort(x)``, ``Model.update(row)``) is a
    module function or a class method, not a write; a name bound by ``from m import NAME``
    is data, and ``NAME.append(x)`` is a write. A comprehension's target is local to it.
    A module-level assignment alone, or a mutation in module or class scope, is not
    counted.
``param_mutations``
    Distinct parameters mutated in place: a subscript or attribute store or ``del`` on the
    parameter (or on an attribute or item reached from it), or a mutator call on it, at a
    position after no plain rebinding of that name (``xs = list(xs)`` first makes the rest a
    copy). Augmented assignment to the bare name is not a mutation, nor is a mutation of a
    comprehension target that shadows the parameter. Exempt: a first
    ``self``/``cls``, ``*args``/``**kwargs``, and parameters named ``out``, ``buf`` or
    ending in ``_out``.
``accumulate_loops``
    ``for`` loops without ``else`` whose body, ignoring ``pass`` and unwrapping ``if``
    statements without ``else``, is exactly one statement that appends to, adds to or extends
    one name (``n.append(x)``, ``n.add(x)``, ``n.extend(x)``), stores into it by subscript
    (``n[k] = v``), or accumulates into it (``n += x``, ``n[k] += x``), where that name is
    not the loop variable.

Measured: every ``def``/``async def`` and ``class`` at any depth. A nested function's symbol
is ``outer.inner`` (Python's ``outer.<locals>.inner`` does not fit the shared record format);
its body is measured with it, not with ``outer``. Not measured: lambdas; stubs (``@overload``,
``@abstractmethod`` and its variants, bodies that are only ``pass``/``...``/a docstring);
``Protocol`` classes and their members. There is deliberately no Data Class metric.

Thresholds and exemptions
-------------------------
``DEFAULTS`` below is the one table of thresholds; a value strictly over its threshold is a
candidate. A profile (``--profile``) may override a threshold in ``## Smell thresholds``
(``| metric | value | reason |``) and suppress candidates in ``## Metric exemptions``
(``| metric | symbol glob | reason |``; the glob matches the symbol, or ``path:symbol`` when it
contains ``:``). Suppressed candidates are listed as exempted, never dropped. The profile's
frontmatter key ``deny_paths`` (comma-separated globs) is added to ``--deny``. A project
profile must be a ``.md`` file ``read_scope.py`` lists, or it is refused unopened; a problem
in it is named by section and line number, never quoted.

Usage
-----
    python smell_metrics.py TARGET [TARGET ...] [--deny GLOB ...] [--profile FILE]
                            [--all] [--top N] [--json | --jsonl-findings --run-id ID]

Text by default; ``--json`` one JSON document; ``--jsonl-findings`` one shared-format
``finding`` record per candidate (``source`` metric, ``severity`` null). ``--all`` adds every
measured unit. ``--top N`` keeps the N largest margins per metric and says how many were cut.

Exit: 0 measured, whether or not there are candidates (a candidate is not a failure); 2
unusable input (a refused or empty target, a file that does not parse or nests too deeply to
build, named; a bad or unlisted profile; an argument error).

Limits
------
* Files come only from ``read_scope.py``: tracked or untracked-but-not-ignored ``.py`` files.
* Scope analysis is lexical and flow-insensitive except for the copy-then-mutate rule, which
  compares positions only: a rebinding inside one branch hides mutations in another.
* Only names are tracked: mutation through an alias (``y = xs; y.append(1)``), through a
  call's return value, or by a callee is not seen; neither is a mutator not in ``MUTATORS``.
* A parameter mutated only inside a nested function counts toward neither function.
* Accumulation is seen only into a bare name: ``self.out.append(r)`` and ``t = t + r`` are not
  accumulate loops, though ``out.append(r)`` and ``t += r`` are.
* A mutator-named method called on a name bound by ``from m import mod`` where ``mod`` is a
  module is counted as a write; only ``import`` tells this script a name is a module.
* Units are keyed by symbol: in ``--jsonl-findings`` two units with one symbol (a property's
  getter and setter, a conditional redefinition) fold into one record, and so do a
  ``global_statements`` candidate of function ``f`` and a ``module_writes`` candidate of an
  object named ``f`` in the same file; the stderr note counts folds.
* ``nesting`` and ``branches`` carry no smell slug: a deep or branchy function is not a Long
  Function by that fact, and Repeated Switches needs the same selection in several places,
  which one function's count cannot show. They are reported as measurements only.
* ``body_sha`` and ``blob_sha`` are left null; ``findings_log.py add`` computes them.
* Output never holds source text or a literal: paths, qualified names, parameter names and
  numbers only. Output is ASCII.
"""
from __future__ import annotations

import argparse
import ast
import fnmatch
import importlib.util
import io
import json
import math
import re
import sys
import tokenize
from dataclasses import dataclass, field
from pathlib import Path
from types import ModuleType
from typing import Iterator, Sequence

PLUGIN_ROOT = Path(__file__).resolve().parent.parent


def _sibling(name: str) -> ModuleType:
    """Import ``<name>.py`` from this script's own directory (``scripts/`` is no package)."""
    key = f"_fowler_{name}"
    if key in sys.modules:
        return sys.modules[key]
    spec = importlib.util.spec_from_file_location(key, Path(__file__).with_name(f"{name}.py"))
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[key] = module
    spec.loader.exec_module(module)
    return module


read_scope = _sibling("read_scope")
check_profiles = _sibling("check_profiles")


@dataclass(frozen=True)
class MetricSpec:
    """One metric: its default threshold and the catalogue slug its candidates map to."""

    threshold: float
    slug: str | None


DEFAULTS: dict[str, MetricSpec] = {
    "function_lines": MetricSpec(30, "long-function"),
    "parameters": MetricSpec(5, "long-parameter-list"),
    "nesting": MetricSpec(3, None),
    "branches": MetricSpec(10, None),
    "class_methods": MetricSpec(20, "large-class"),
    "class_lines": MetricSpec(200, "large-class"),
    "global_statements": MetricSpec(0, "global-data"),
    "module_writes": MetricSpec(0, "global-data"),
    "param_mutations": MetricSpec(0, "mutable-data"),
    "accumulate_loops": MetricSpec(0, "loops"),
}

MUTATORS = frozenset({
    "append", "extend", "insert", "remove", "pop", "clear", "sort", "reverse", "update",
    "setdefault", "popitem", "add", "discard", "difference_update", "intersection_update",
    "symmetric_difference_update", "appendleft", "extendleft", "popleft",
})
_SINKS = frozenset({"append", "add", "extend"})
_STUB_DECORATORS = frozenset({
    "overload", "abstractmethod", "abstractproperty", "abstractclassmethod",
    "abstractstaticmethod",
})
_DEFS = (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)
_FUNCS = (ast.FunctionDef, ast.AsyncFunctionDef)
_TRY = tuple(t for t in (ast.Try, getattr(ast, "TryStar", None)) if t is not None)
_MATCH = getattr(ast, "Match", None)
_COMPOUND = tuple(t for t in (ast.If, ast.For, ast.AsyncFor, ast.While, ast.With,
                              ast.AsyncWith, *_TRY, _MATCH) if t is not None)
_BRANCH_NODES = tuple(t for t in (ast.If, ast.IfExp, ast.For, ast.AsyncFor, ast.While,
                                  ast.ExceptHandler, ast.With, ast.AsyncWith,
                                  getattr(ast, "match_case", None)) if t is not None)
_NON_CODE = frozenset({tokenize.COMMENT, tokenize.NL, tokenize.NEWLINE, tokenize.INDENT,
                       tokenize.DEDENT, tokenize.ENDMARKER, tokenize.ENCODING})
_RUN_ID = re.compile(r"[\w.:-]+")


class UsageError(Exception):
    """Input that cannot be measured: exit 2."""


# -- measuring ---------------------------------------------------------------------------


@dataclass
class Unit:
    """The measurements of one function, class, or module-level object.

    Attributes
    ----------
    kind
        ``function``, ``class`` or ``module_name``.
    symbol
        Qualified name, matching ``^[\\w.]+$``.
    line_start, line_end
        Line range, decorators included; for a module-level object, its first binding.
    values
        Metric name to measured value.
    detail
        Breakdown that is not itself thresholded (parameter kinds, mutated parameter names).
    """

    kind: str
    symbol: str
    line_start: int | None
    line_end: int | None
    values: dict[str, int]
    detail: dict[str, object] = field(default_factory=dict)


@dataclass
class _Module:
    """Facts about one module shared by every unit measured in it."""

    code: set[int]
    names: set[str]
    call_only: set[str]
    first_line: dict[str, int]
    units: list[Unit] = field(default_factory=list)
    writes: dict[str, int] = field(default_factory=dict)
    roots: dict[str, str] = field(default_factory=dict)


@dataclass(frozen=True)
class _Scope:
    """One function's own nodes (nested definitions and lambdas not entered) and names.

    ``shadow`` maps a node inside a comprehension to the names its comprehensions bind.
    """

    nodes: tuple[ast.AST, ...]
    locals: frozenset[str]
    globals: frozenset[str]
    comp_targets: frozenset[int]
    shadow: dict[int, frozenset[str]] = field(default_factory=dict)


def _code_lines(text: str) -> set[int]:
    """Line numbers that hold code, by the definition in the module docstring."""
    lines: set[int] = set()
    for tok in tokenize.generate_tokens(io.StringIO(text).readline):
        if tok.type not in _NON_CODE:
            lines.update(range(tok.start[0], tok.end[0] + 1))
    return lines


def _blocks(node: ast.AST) -> list[list[ast.stmt]]:
    """The statement blocks directly inside a compound statement."""
    if isinstance(node, (ast.If, ast.For, ast.AsyncFor, ast.While)):
        return [node.body, node.orelse]
    if isinstance(node, (ast.With, ast.AsyncWith)):
        return [node.body]
    if isinstance(node, _TRY):
        return [node.body, *(h.body for h in node.handlers), node.orelse, node.finalbody]
    if _MATCH is not None and isinstance(node, _MATCH):
        return [case.body for case in node.cases]
    return []


def _defs(stmts: Sequence[ast.stmt]) -> Iterator[ast.AST]:
    """Definitions in ``stmts``, through compound statements but not into definitions."""
    for stmt in stmts:
        if isinstance(stmt, _DEFS):
            yield stmt
        else:
            for block in _blocks(stmt):
                yield from _defs(block)


def _own_nodes(stmts: Sequence[ast.stmt], lambdas: bool = False) -> Iterator[ast.AST]:
    """Every node of a scope in source order; a nested definition is yielded, not entered."""
    stack: list[ast.AST] = list(reversed(stmts))
    while stack:
        node = stack.pop()
        yield node
        if isinstance(node, _DEFS) or (isinstance(node, ast.Lambda) and not lambdas):
            continue
        stack.extend(reversed(list(ast.iter_child_nodes(node))))


def _tail(expr: ast.AST) -> str:
    """Last name of a decorator or base expression (``abc.abstractmethod`` -> abstractmethod)."""
    while isinstance(expr, (ast.Call, ast.Subscript)):
        expr = expr.func if isinstance(expr, ast.Call) else expr.value
    if isinstance(expr, ast.Attribute):
        return expr.attr
    return expr.id if isinstance(expr, ast.Name) else ""


def _docstring_lines(node: ast.AST) -> set[int]:
    body = getattr(node, "body", [])
    first = body[0] if body else None
    if (isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant)
            and isinstance(first.value.value, str)):
        return set(range(first.lineno, (first.end_lineno or first.lineno) + 1))
    return set()


def _is_stub(node: ast.AST) -> bool:
    if any(_tail(d) in _STUB_DECORATORS for d in node.decorator_list):
        return True
    body = node.body[1:] if _docstring_lines(node) else node.body
    return all(isinstance(s, ast.Pass) or (isinstance(s, ast.Expr)
               and isinstance(s.value, ast.Constant) and s.value.value is Ellipsis)
               for s in body)


def _header_last(node: ast.AST) -> int:
    """Last line of a definition's header (decorators, signature or bases)."""
    parts: list[ast.AST | None] = list(getattr(node, "type_params", []))
    if isinstance(node, _FUNCS):
        a = node.args
        parts += [*a.posonlyargs, *a.args, *a.kwonlyargs, a.vararg, a.kwarg, *a.defaults,
                  *a.kw_defaults, node.returns]
    else:
        parts += [*node.bases, *node.keywords]
    ends = [p.end_lineno or p.lineno for p in parts if p is not None]
    return max([node.lineno, *ends])


def _nested_body(node: ast.AST) -> set[int]:
    """Lines of a nested definition's body that do not also hold its header."""
    start = max(node.body[0].lineno, _header_last(node) + 1)
    return set(range(start, (node.end_lineno or node.lineno) + 1))


def _span(node: ast.AST, code: set[int]) -> set[int]:
    first, last = node.body[0].lineno, node.end_lineno or node.lineno
    return {line for line in range(first, last + 1) if line in code} - _docstring_lines(node)


def _function_lines(node: ast.AST, code: set[int]) -> int:
    lines = _span(node, code)
    for inner in _defs(node.body):
        lines -= _nested_body(inner)
    return len(lines)


def _class_members(stmts: Sequence[ast.stmt]) -> Iterator[ast.AST]:
    """Functions at any depth inside a class body, and its directly nested classes."""
    for node in _defs(stmts):
        yield node
        if isinstance(node, _FUNCS):
            yield from _class_members(node.body)


def _class_lines(node: ast.ClassDef, code: set[int]) -> int:
    lines = _span(node, code)
    for inner in _class_members(node.body):
        lines -= _nested_body(inner) if isinstance(inner, ast.ClassDef) else (
            _docstring_lines(inner))
    return len(lines)


def _is_elif(node: ast.If) -> bool:
    other = node.orelse[0] if len(node.orelse) == 1 else None
    return (isinstance(other, ast.If) and other.col_offset == node.col_offset
            and other.lineno != node.lineno)


def _nesting(stmts: Sequence[ast.stmt]) -> int:
    return max((_depth(s) for s in stmts), default=0)


def _depth(node: ast.stmt) -> int:
    if isinstance(node, ast.If) and _is_elif(node):
        return max(1 + _nesting(node.body), _depth(node.orelse[0]))
    if isinstance(node, _COMPOUND):
        return 1 + max(_nesting(block) for block in _blocks(node))
    return 0


def _branches(stmts: Sequence[ast.stmt]) -> int:
    total = 0
    for node in _own_nodes(stmts, lambdas=True):
        if isinstance(node, _BRANCH_NODES):
            total += 1
        elif isinstance(node, ast.BoolOp):
            total += len(node.values) - 1
        elif isinstance(node, ast.comprehension):
            total += len(node.ifs)
    return total


def _names_in(target: ast.AST) -> set[str]:
    return {n.id for n in ast.walk(target) if isinstance(n, ast.Name)}


def _sink(stmt: ast.stmt) -> str | None:
    """The one name an append/add/extend, subscript store or accumulation writes to."""
    if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call):
        func = stmt.value.func
        if (isinstance(func, ast.Attribute) and func.attr in _SINKS
                and isinstance(func.value, ast.Name) and not stmt.value.keywords):
            return func.value.id
        return None
    target = None
    if isinstance(stmt, ast.AugAssign):
        target = stmt.target
        if isinstance(target, ast.Name):
            return target.id
    elif isinstance(stmt, ast.Assign) and len(stmt.targets) == 1:
        target = stmt.targets[0]
    if isinstance(target, ast.Subscript) and isinstance(target.value, ast.Name):
        return target.value.id
    return None


def _is_accumulate(loop: ast.AST) -> bool:
    if loop.orelse:
        return False
    body = [s for s in loop.body if not isinstance(s, ast.Pass)]
    while len(body) == 1 and isinstance(body[0], ast.If) and not body[0].orelse:
        body = [s for s in body[0].body if not isinstance(s, ast.Pass)]
    if len(body) != 1:
        return False
    name = _sink(body[0])
    return name is not None and name not in _names_in(loop.target)


def _bound_names(node: ast.AST, comp_targets: frozenset[int]) -> list[str]:
    """Names a node binds in its own scope (assignment targets, imports, definitions)."""
    if isinstance(node, ast.Name) and not isinstance(node.ctx, ast.Load):
        return [] if id(node) in comp_targets else [node.id]
    if isinstance(node, _DEFS):
        return [node.name]
    if isinstance(node, (ast.Import, ast.ImportFrom)):
        return [a.asname or a.name.split(".")[0] for a in node.names if a.name != "*"]
    if isinstance(node, ast.ExceptHandler):
        return [node.name] if node.name else []
    for attr in ("rest", "name"):  # MatchMapping.rest, MatchAs.name, MatchStar.name
        value = getattr(node, attr, None) if type(node).__name__.startswith("Match") else None
        if isinstance(value, str):
            return [value]
    return []


_COMPS = (ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)


def _comp_shadow(nodes: Sequence[ast.AST]) -> dict[int, frozenset[str]]:
    """Names each comprehension binds, keyed by every node inside it: those are local there."""
    shadow: dict[int, frozenset[str]] = {}
    for comp in nodes:
        if isinstance(comp, _COMPS):
            bound = frozenset().union(*(_names_in(g.target) for g in comp.generators))
            for sub in ast.walk(comp):
                shadow[id(sub)] = shadow.get(id(sub), frozenset()) | bound
    return shadow


def _comp_targets(nodes: Sequence[ast.AST]) -> frozenset[int]:
    return frozenset(id(n) for c in nodes if isinstance(c, ast.comprehension)
                     for n in ast.walk(c.target) if isinstance(n, ast.Name))


def _params(node: ast.AST) -> tuple[list[str], list[str]]:
    """Counted positional and keyword-only parameter names (a first self/cls dropped)."""
    positional = [a.arg for a in (*node.args.posonlyargs, *node.args.args)]
    if positional and positional[0] in ("self", "cls"):
        positional = positional[1:]
    return positional, [a.arg for a in node.args.kwonlyargs]


def _scope_of(node: ast.AST) -> _Scope:
    nodes = tuple(_own_nodes(node.body))
    comp = _comp_targets(nodes)
    a = node.args
    bound = {p.arg for p in (*a.posonlyargs, *a.args, *a.kwonlyargs, a.vararg, a.kwarg) if p}
    declared: set[str] = set()
    for item in nodes:
        if isinstance(item, ast.Global):
            declared.update(item.names)
        bound.update(_bound_names(item, comp))
    return _Scope(nodes, frozenset(bound - declared), frozenset(declared), comp,
                  _comp_shadow(nodes))


def _root(expr: ast.AST) -> tuple[str, str] | None:
    """Root name and dotted symbol (up to the first subscript) of a mutated object."""
    chain: list[ast.AST] = []
    while isinstance(expr, (ast.Attribute, ast.Subscript)):
        chain.append(expr)
        expr = expr.value
    if not isinstance(expr, ast.Name):
        return None
    parts = [expr.id]
    for link in reversed(chain):
        if isinstance(link, ast.Subscript):
            break
        parts.append(link.attr)
    return expr.id, ".".join(parts)


def _mutation_sites(scope: _Scope) -> Iterator[tuple[str, str, tuple[int, int], bool]]:
    """(root, symbol, position, mutator called directly on a bare name) per write site."""
    for node in scope.nodes:
        if isinstance(node, (ast.Attribute, ast.Subscript)) and not isinstance(
                node.ctx, ast.Load):
            target, direct = node.value, False
        elif (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
              and node.func.attr in MUTATORS):
            target = node.func.value
            direct = isinstance(target, ast.Name)
        else:
            continue
        found = _root(target)
        if found is not None and found[0] not in scope.shadow.get(id(node), ()):
            yield found[0], found[1], (node.lineno, node.col_offset), direct


def _mutated_params(node: ast.AST, scope: _Scope) -> list[str]:
    positional, keyword_only = _params(node)
    params = {p for p in (*positional, *keyword_only)
              if p not in ("out", "buf") and not p.endswith("_out")}
    aug = {id(n.target) for n in scope.nodes if isinstance(n, ast.AugAssign)}
    rebound: dict[str, tuple[int, int]] = {}
    for n in scope.nodes:
        if (isinstance(n, ast.Name) and isinstance(n.ctx, ast.Store) and n.id in params
                and id(n) not in aug and id(n) not in scope.comp_targets):
            pos = (n.lineno, n.col_offset)
            rebound[n.id] = min(rebound.get(n.id, pos), pos)
    mutated = {root for root, _, pos, _ in _mutation_sites(scope)
               if root in params and (root not in rebound or pos < rebound[root])}
    return sorted(mutated)


def _is_module_name(name: str, scope: _Scope, closure: tuple[frozenset[str], ...],
                    mod: _Module) -> bool:
    if name in scope.globals:
        return True
    if name in scope.locals or any(name in outer for outer in closure):
        return False
    return name in mod.names


def _record_module_writes(scope: _Scope, closure: tuple[frozenset[str], ...],
                          mod: _Module) -> None:
    for node in scope.nodes:
        for name in _bound_names(node, scope.comp_targets):
            if name in scope.globals:
                mod.writes[name] = mod.writes.get(name, 0) + 1
                mod.roots[name] = name
    for root, symbol, _, direct in _mutation_sites(scope):
        if direct and root in mod.call_only and root not in scope.globals:
            continue
        if _is_module_name(root, scope, closure, mod):
            mod.writes[symbol] = mod.writes.get(symbol, 0) + 1
            mod.roots[symbol] = root


def _lines(node: ast.AST) -> tuple[int, int]:
    start = min([node.lineno, *(d.lineno for d in getattr(node, "decorator_list", []))])
    return start, node.end_lineno or node.lineno


def _measure_function(node: ast.AST, qual: str, scope: _Scope,
                      closure: tuple[frozenset[str], ...], mod: _Module) -> Unit:
    positional, keyword_only = _params(node)
    mutated = _mutated_params(node, scope)
    _record_module_writes(scope, closure, mod)
    loops = sum(1 for n in scope.nodes
                if isinstance(n, (ast.For, ast.AsyncFor)) and _is_accumulate(n))
    values = {
        "function_lines": _function_lines(node, mod.code),
        "parameters": len(positional) + len(keyword_only),
        "nesting": _nesting(node.body),
        "branches": _branches(node.body),
        "global_statements": len(scope.globals),
        "param_mutations": len(mutated),
        "accumulate_loops": loops,
    }
    detail = {"positional": len(positional), "keyword_only": len(keyword_only),
              "mutated_params": mutated}
    return Unit("function", qual, *_lines(node), values, detail)


def _measure_class(node: ast.ClassDef, qual: str, mod: _Module) -> Unit:
    methods = {d.name for d in _defs(node.body) if isinstance(d, _FUNCS)}
    values = {"class_methods": len(methods), "class_lines": _class_lines(node, mod.code)}
    return Unit("class", qual, *_lines(node), values)


def _visit(stmts: Sequence[ast.stmt], prefix: str, closure: tuple[frozenset[str], ...],
           mod: _Module) -> None:
    for node in _defs(stmts):
        qual = prefix + node.name
        if isinstance(node, ast.ClassDef):
            if not any(_tail(b) == "Protocol" for b in node.bases):
                mod.units.append(_measure_class(node, qual, mod))
                _visit(node.body, qual + ".", closure, mod)
            continue
        scope = _scope_of(node)
        if not _is_stub(node):
            mod.units.append(_measure_function(node, qual, scope, closure, mod))
        _visit(node.body, qual + ".", (*closure, scope.locals), mod)


def _module_of(tree: ast.Module, text: str) -> _Module:
    nodes = tuple(_own_nodes(tree.body))
    comp = _comp_targets(nodes)
    names: set[str] = set()
    imported: set[str] = set()
    first: dict[str, int] = {}
    others: set[str] = set()
    for node in nodes:
        bound = _bound_names(node, comp)
        names.update(bound)
        # ``import x`` binds a module and ``class C`` a class: a mutator-named call on either
        # is a module function or a class/static method. ``from m import NAME`` binds data.
        (imported if isinstance(node, (ast.Import, ast.ClassDef)) else others).update(bound)
        for name in bound:
            first.setdefault(name, node.lineno)
    return _Module(_code_lines(text), names, imported - others, first)


def measure_source(text: str, path: str = "<source>") -> list[Unit]:
    """Measure one module's functions, classes and function-scope writes to module data.

    Parameters
    ----------
    text
        Module source, already decoded (``read_scope.Scope.read``).
    path
        Name used in a ``SyntaxError``; nothing is opened.

    Returns
    -------
    list of Unit
        Functions and classes in definition order (an enclosing unit before its nested
        ones), then one ``module_name`` unit per written module-level object, by symbol.

    Raises
    ------
    SyntaxError, ValueError, tokenize.TokenError
        When the source does not parse.
    """
    tree = ast.parse(text, filename=path)
    mod = _module_of(tree, text)
    _visit(tree.body, "", (), mod)
    for symbol in sorted(mod.writes):
        line = mod.first_line.get(mod.roots[symbol])
        mod.units.append(Unit("module_name", symbol, line, line,
                              {"module_writes": mod.writes[symbol]}))
    return mod.units


# -- profile -----------------------------------------------------------------------------


@dataclass(frozen=True)
class Exemption:
    """A profile row that suppresses one metric's candidates for matching symbols."""

    metric: str
    glob: str

    def matches(self, path: str, symbol: str, metric: str) -> bool:
        """Whether this row suppresses ``metric`` at ``path``/``symbol``."""
        if metric != self.metric:
            return False
        subject = f"{path}:{symbol}" if ":" in self.glob else symbol
        return fnmatch.fnmatchcase(subject, self.glob)


@dataclass(frozen=True)
class ProfileSettings:
    """What a profile contributes: thresholds, exemptions and extra deny globs."""

    thresholds: dict[str, float]
    exemptions: tuple[Exemption, ...] = ()
    deny: tuple[str, ...] = ()


def _number(cell: str) -> float | None:
    try:
        value = float(cell)
    except ValueError:
        return None
    if not math.isfinite(value) or value < 0:
        return None
    return int(value) if value.is_integer() else value


def _deny_globs(raw: str) -> tuple[tuple[str, ...], list[str]]:
    entries = [e.strip() for e in raw.split(",")]
    if not raw.strip():
        return (), ["deny_paths is empty; omit the key or list globs"]
    if not all(entries):
        return (), ["deny_paths has an empty entry"]
    if any(e[0] in "[\"'" or e[-1] in "]\"'" for e in entries):
        return (), ["deny_paths must be plain comma-separated globs, without brackets or quotes"]
    return tuple(entries), []


def _rows(text: str, title: str, header: str, columns: str
          ) -> tuple[list[tuple[int, list[str]]], list[str]]:
    """Well-formed rows of one section, by line number, and one problem per other line.

    A problem names the line by number and never quotes it: a project profile may hold
    anything, and the message reaches the console.
    """
    rows, stray = check_profiles.section_lines(text, title, header)
    problems = [f"## {title}: line {n} is not a piped table row ({columns})" for n in stray]
    good = []
    for number, cells in rows:
        if len(cells) != 3:
            problems.append(f"## {title}: line {number} needs 3 cells ({columns})")
        elif cells[0] not in DEFAULTS:
            problems.append(f"## {title}: line {number}: unknown metric (known: "
                            f"{', '.join(DEFAULTS)})")
        elif not cells[2]:
            problems.append(f"## {title}: line {number}: {cells[0]}: empty reason")
        else:
            good.append((number, cells))
    return good, problems


def parse_profile(text: str) -> tuple[ProfileSettings, list[str]]:
    """Read the optional metric sections and ``deny_paths`` key of a profile.

    Parameters
    ----------
    text
        The profile's Markdown.

    Returns
    -------
    (ProfileSettings, list of str)
        Settings with ``DEFAULTS`` where the profile is silent, and one message per problem
        (unknown metric, non-numeric value, empty reason, malformed row or key). Absent
        sections and an absent key are not problems.
    """
    fields = check_profiles.parse_frontmatter(text)
    deny, problems = _deny_globs(fields["deny_paths"]) if "deny_paths" in fields else ((), [])
    thresholds = {m: spec.threshold for m, spec in DEFAULTS.items()}
    rows, found = _rows(text, "Smell thresholds", "metric", "metric | value | reason")
    problems += found
    seen: set[str] = set()
    for number, (metric, cell, _) in rows:
        value = _number(cell)
        if value is None:
            problems.append(f"## Smell thresholds: line {number}: {metric}: value is not a "
                            "number >= 0")
        elif metric in seen:
            problems.append(f"## Smell thresholds: line {number}: {metric} is given twice")
        else:
            thresholds[metric] = value
        seen.add(metric)
    rows, found = _rows(text, "Metric exemptions", "metric", "metric | symbol glob | reason")
    problems += found
    exemptions = []
    for number, (metric, glob, _) in rows:
        if not glob or any(c.isspace() for c in glob):
            problems.append(f"## Metric exemptions: line {number}: {metric}: symbol glob must "
                            "be one non-empty glob without spaces")
        else:
            exemptions.append(Exemption(metric, glob))
    return ProfileSettings(thresholds, tuple(exemptions), deny), problems


def _read_profile(raw: str) -> ProfileSettings:
    """Read a profile: the plugin's own directly, a project's only if ``read_scope`` lists it.

    A project profile must be a ``.md`` file that ``read_scope`` lists (tracked, or untracked
    and not ignored); an ignored or unlisted file is refused before it is opened.
    """
    path = Path(raw).resolve()
    try:
        if PLUGIN_ROOT in path.parents:
            text = path.read_text(encoding="utf-8")
        else:
            scope = read_scope.Scope.for_path(path)
            rel = scope.relative(path)
            if scope.files([path], suffix=".md") != [rel]:
                raise read_scope.ScopeError(f"{rel}: not a single .md file read_scope lists")
            text = scope.read(rel)
    except read_scope.ScopeError as exc:
        raise UsageError(f"profile: {exc}") from exc
    except (OSError, SyntaxError, UnicodeDecodeError) as exc:
        raise UsageError(f"profile {raw}: cannot be read ({type(exc).__name__})") from exc
    settings, problems = parse_profile(text)
    if problems:
        raise UsageError(f"profile {path.name}: " + "; ".join(problems))
    return settings


# -- candidates and output ---------------------------------------------------------------


@dataclass(frozen=True)
class Candidate:
    """One value over its threshold."""

    path: str
    unit: Unit
    metric: str
    value: int
    threshold: float
    exemption: Exemption | None = None

    @property
    def margin(self) -> float:
        """How far over the threshold."""
        return _num(self.value - self.threshold)

    @property
    def slug(self) -> str | None:
        """Catalogue slug of the smell this metric is evidence for, if any."""
        return DEFAULTS[self.metric].slug

    def as_dict(self) -> dict[str, object]:
        """Record for ``--json`` output."""
        out: dict[str, object] = {
            "path": self.path, "symbol": self.unit.symbol, "kind": self.unit.kind,
            "line_start": self.unit.line_start, "line_end": self.unit.line_end,
            "metric": self.metric, "value": self.value, "threshold": _num(self.threshold),
            "margin": self.margin, "slug": self.slug,
        }
        if self.metric == "parameters":
            out.update(_split(self.unit))
        if self.exemption is not None:
            out["exemption"] = {"metric": self.exemption.metric, "glob": self.exemption.glob}
        return out


def _split(unit: Unit) -> dict[str, object]:
    """The positional / keyword-only breakdown of a function's parameter count."""
    return {k: unit.detail[k] for k in ("positional", "keyword_only") if k in unit.detail}


def _num(value: float) -> float:
    return int(value) if float(value).is_integer() else value


def find_candidates(measured: Sequence[tuple[str, Unit]], settings: ProfileSettings
                    ) -> tuple[list[Candidate], list[Candidate]]:
    """Split every over-threshold value into (reported, exempted), each in report order.

    Report order: ``DEFAULTS`` order of metric, then larger margin first, then path, line
    and symbol.
    """
    found = []
    for path, unit in measured:
        for metric, value in unit.values.items():
            threshold = settings.thresholds[metric]
            if value > threshold:
                ex = next((e for e in settings.exemptions
                           if e.matches(path, unit.symbol, metric)), None)
                found.append(Candidate(path, unit, metric, value, threshold, ex))
    order = list(DEFAULTS)
    found.sort(key=lambda c: (order.index(c.metric), -c.margin, c.path,
                              c.unit.line_start or 0, c.unit.symbol))
    return ([c for c in found if c.exemption is None],
            [c for c in found if c.exemption is not None])


def cap(reported: Sequence[Candidate], top: int | None) -> tuple[list[Candidate], dict[str, int]]:
    """Keep the first ``top`` candidates of each metric; count the rest per metric."""
    if top is None:
        return list(reported), {}
    kept, cut, seen = [], {}, {}
    for cand in reported:
        seen[cand.metric] = seen.get(cand.metric, 0) + 1
        if seen[cand.metric] <= top:
            kept.append(cand)
        else:
            cut[cand.metric] = cut.get(cand.metric, 0) + 1
    return kept, cut


def _ascii(text: str) -> str:
    return text.encode("ascii", "backslashreplace").decode("ascii")


def _where(path: str, unit: Unit) -> str:
    if unit.line_start is None:
        return path
    return f"{path}:{unit.line_start}-{unit.line_end}"


def _measurement(path: str, unit: Unit) -> dict[str, object]:
    return {"path": path, "kind": unit.kind, "symbol": unit.symbol,
            "line_start": unit.line_start, "line_end": unit.line_end,
            **unit.values, **unit.detail}


def render_text(reported: Sequence[Candidate], exempted: Sequence[Candidate],
                measured: Sequence[tuple[str, Unit]], show_all: bool) -> str:
    """Plain-text report: one line per candidate, then exempted, then (``--all``) units."""
    def line(c: Candidate) -> str:
        text = (f"{_where(c.path, c.unit)} {c.unit.symbol} {c.metric}={c.value} "
                f"threshold={_num(c.threshold)} margin={c.margin}")
        if c.metric == "parameters":
            text += "".join(f" {k}={v}" for k, v in _split(c.unit).items())
        return text + (f" slug={c.slug}" if c.slug else "")

    out = [line(c) for c in reported]
    if exempted:
        out.append("exempted:")
        out += [f"{line(c)} exemption={c.exemption.metric}|{c.exemption.glob}"
                for c in exempted]
    if show_all:
        out.append("measured:")
        for path, unit in measured:
            values = " ".join(f"{k}={v}" for k, v in
                              (*unit.values.items(), *_split(unit).items()))
            out.append(f"{_where(path, unit)} {unit.kind} {unit.symbol} {values}")
    return "".join(f"{_ascii(text)}\n" for text in out)


def render_json(files: Sequence[str], settings: ProfileSettings,
                reported: Sequence[Candidate], exempted: Sequence[Candidate],
                cut: dict[str, int], measured: Sequence[tuple[str, Unit]] | None) -> str:
    """One JSON document holding thresholds, candidates, exempted and (``--all``) units."""
    doc: dict[str, object] = {
        "schema": 1, "files": list(files),
        "thresholds": {m: _num(v) for m, v in settings.thresholds.items()},
        "candidates": [c.as_dict() for c in reported],
        "exempted": [c.as_dict() for c in exempted],
        "cut": dict(sorted(cut.items())),
    }
    if measured is not None:
        doc["measurements"] = [_measurement(p, u) for p, u in measured]
    return json.dumps(doc, ensure_ascii=True) + "\n"


def render_findings(run_id: str, reported: Sequence[Candidate],
                    exempted: Sequence[Candidate]) -> tuple[str, int, int]:
    """Shared-format ``finding`` records, one per key.

    Returns
    -------
    (str, int, int)
        The JSON Lines, the number of candidates folded into another of the same key (the
        reported one wins over an exempted one, then the larger margin relative to the
        threshold, then ``DEFAULTS`` order), and the number without a slug (not emitted).
    """
    best: dict[str, Candidate] = {}
    folded = slugless = 0
    for cand in (*reported, *exempted):
        if cand.slug is None:
            slugless += 1
            continue
        key = f"{cand.slug}:{cand.path}:{cand.unit.symbol}"
        held = best.get(key)
        if held is None:
            best[key] = cand
            continue
        folded += 1
        if held.exemption is None and cand.exemption is not None:
            continue
        if (cand.margin / max(cand.threshold, 1)) > (held.margin / max(held.threshold, 1)):
            best[key] = cand
    lines = []
    for key, c in best.items():
        lines.append(json.dumps({
            "type": "finding", "run_id": run_id, "key": key, "slug": c.slug, "path": c.path,
            "symbol": c.unit.symbol, "line_start": c.unit.line_start,
            "line_end": c.unit.line_end, "severity": None, "source": "metric",
            "status": "reported" if c.exemption is None else "exempted",
            "suppressed_by": None if c.exemption is None else "profile",
            "blob_sha": None, "body_sha": None,
            "metric": {"name": c.metric, "value": c.value, "threshold": _num(c.threshold)},
        }, ensure_ascii=True))
    return "".join(f"{line}\n" for line in lines), folded, slugless


def _emit(text: str) -> None:
    """Write ASCII with LF line ends whatever the platform's text-mode newline."""
    data = _ascii(text).encode("ascii")
    stream = getattr(sys.stdout, "buffer", None)
    if stream is None:
        sys.stdout.write(data.decode("ascii"))
        return
    sys.stdout.flush()
    stream.write(data)
    stream.flush()


def _note(text: str) -> None:
    print(_ascii(text), file=sys.stderr)


def _measure_files(scope: object, files: Sequence[str]) -> list[tuple[str, Unit]]:
    measured = []
    for rel in files:
        try:
            units = measure_source(scope.read(rel), rel)
        except (SyntaxError, ValueError, UnicodeDecodeError, tokenize.TokenError) as exc:
            line = getattr(exc, "lineno", None)
            where = f" (line {line})" if line else ""
            raise UsageError(f"{rel}: does not parse{where}; nothing measured") from exc
        except (RecursionError, MemoryError) as exc:
            raise UsageError(f"{rel}: cannot be measured ({type(exc).__name__}: nested too "
                             "deeply or too large); nothing measured") from exc
        measured += [(rel, unit) for unit in units]
    measured.sort(key=lambda pu: (pu[0], pu[1].line_start or 0, pu[1].kind, pu[1].symbol))
    return measured


def main(argv: Sequence[str] | None = None) -> int:
    """Measure the targets and print candidates (or every unit with ``--all``)."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("targets", nargs="+", help="files or directories")
    parser.add_argument("--deny", action="append", default=[], metavar="GLOB")
    parser.add_argument("--profile", metavar="FILE", help="profile with metric sections")
    parser.add_argument("--all", action="store_true", help="also list every measured unit")
    parser.add_argument("--top", type=int, metavar="N", help="keep N candidates per metric")
    form = parser.add_mutually_exclusive_group()
    form.add_argument("--json", action="store_true")
    form.add_argument("--jsonl-findings", action="store_true")
    parser.add_argument("--run-id", metavar="ID", help="run id for --jsonl-findings records")
    args = parser.parse_args(argv)
    if args.jsonl_findings and not (args.run_id and _RUN_ID.fullmatch(args.run_id)):
        parser.error("--jsonl-findings needs --run-id ID (letters, digits, . : _ -)")
    if args.top is not None and args.top < 1:
        parser.error("--top must be at least 1")
    try:
        settings = (_read_profile(args.profile) if args.profile
                    else ProfileSettings({m: s.threshold for m, s in DEFAULTS.items()}))
        scope = read_scope.Scope.for_path(Path(args.targets[0]), [*args.deny, *settings.deny])
        files = scope.files(args.targets)
        refused = scope.refused(args.targets)
        measured = _measure_files(scope, files)
    except (read_scope.ScopeError, UsageError) as exc:
        _note(f"[STOP] {exc}")
        return 2
    reported, exempted = find_candidates(measured, settings)
    reported, cut = cap(reported, args.top)
    if args.jsonl_findings:
        text, folded, slugless = render_findings(args.run_id, reported, exempted)
        if folded:
            _note(f"[NOTE] {folded} candidate(s) share a key with another and were folded")
        if slugless:
            _note(f"[NOTE] {slugless} nesting/branches candidate(s) have no slug and are "
                  "not finding records; use --json to see them")
    elif args.json:
        text = render_json(files, settings, reported, exempted, cut,
                           measured if args.all else None)
    else:
        text = render_text(reported, exempted, measured, args.all)
    _emit(text)
    if refused:
        _note(f"[NOTE] {len(refused)} file(s) refused by the deny rules and not measured")
    for metric, count in sorted(cut.items()):
        _note(f"[NOTE] {metric}: {count} candidate(s) cut by --top {args.top}")
    _note(f"[NOTE] {len(files)} file(s) measured: {len(reported)} candidate(s), "
          f"{len(exempted)} exempted")
    return 0


if __name__ == "__main__":
    sys.exit(main())
