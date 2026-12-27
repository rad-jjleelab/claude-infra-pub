"""Derive a module's public surface by parsing its **real callers**.

The point of the script, stated once: a hand-maintained list of "what this module exports"
goes stale and then passes for the wrong reason. This derives the surface from what callers
actually reference, and reports **dangling references**: names callers use that the module
does not define. That is what breaks when a symbol moves out of a module.

Callers are parsed with ``ast``, not matched as text, so a comment or docstring naming a
removed symbol is not a reference. These caller forms are followed:

- ``from pkg.mod import NAME`` (and the relative forms, resolved against the caller);
- ``import pkg.mod`` or ``import pkg``, then ``pkg.mod.NAME``; ``import pkg.mod as m``;
- ``from pkg import mod`` / ``from pkg import x, mod as m``; a module-level ``M = mod``;
- string targets, of any depth: ``mock.patch("pkg.mod.NAME")``,
  ``mock.patch("pkg.mod.Klass.method")``, ``monkeypatch.setattr("pkg.mod.NAME", v)``;
- ``setattr`` / ``delattr`` / two-argument ``getattr`` / ``patch.object`` taking the module
  and a name string, and ``patch.multiple(module, NAME=...)``.

The module is matched by its **full dotted name**, so ``os.path`` is not mistaken for
``pkg.path``. The name is the longer of two derivations: walking up through the directories
that hold an ``__init__.py``, and the path relative to the scan root that contains the
module (which is what names a namespace package). ``--module-name`` states it outright.
The output prints the name used. A module with a one-component name can only be matched by
basename, and the output says so.

A dotted string counts as a reference only as the target of a patching call (``patch``,
``setattr``, ``delattr``, ``patch.dict``, ``spy``); a logger name is not one. A call with
``raising=False`` or ``create=True`` tolerates a missing name and is not a reference.
Imports made inside a function apply to that function only.

A package facade is audited by naming its ``__init__.py``; the module name is then the
package's. A relative ``from .impl import *`` in the audited module is resolved from the
sibling file as it is in the working tree, also under ``--source-from-git``.

``hasattr`` and three-argument ``getattr`` are feature probes, not references.

What it cannot see is said in the output rather than folded into a clean result: a root
that does not exist, a caller that does not parse, a caller that star-imports the module, a
star import in the module that cannot be resolved. It does not see names reached through
``importlib``, ``__getattr__`` hooks or strings assembled at run time.

Usage
-----
    python public_surface.py src/pkg/mod.py --roots src tools scripts tests
    python public_surface.py src/pkg/__init__.py --roots src tests
    python public_surface.py src/pkg/mod.py --source-from-git <rev>   # audit a past state

Exit status: 0 nothing dangles; 1 dangling references; 2 the audit could not be done (the
module is missing or does not parse, or no root could be scanned). Output is ASCII.
"""

from __future__ import annotations

import argparse
import ast
import subprocess
import sys
import tokenize
from dataclasses import dataclass, field
from pathlib import Path

_DEFAULT_ROOTS = ("src", "tools", "scripts", "tests")
_NAME_STRING_CALLS = ("setattr", "getattr", "delattr", "object")
_TARGET_STRING_CALLS = ("patch", "setattr", "delattr", "dict", "spy")
_SCOPES = (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)


@dataclass
class Definitions:
    """Names a module binds at top level."""

    names: set[str] = field(default_factory=set)
    unresolved_stars: list[str] = field(default_factory=list)


@dataclass
class References:
    """What callers reference in the audited module."""

    hits: dict[str, set[str]] = field(default_factory=dict)
    scanned_roots: list[str] = field(default_factory=list)
    missing_roots: list[str] = field(default_factory=list)
    unparsed: list[str] = field(default_factory=list)
    star_importers: list[str] = field(default_factory=list)
    files: int = 0


def _read(path: Path) -> str:
    """Read Python source honouring a BOM or a coding cookie."""
    with tokenize.open(path) as handle:
        return handle.read()


def _exported(source: str) -> set[str]:
    """What ``from <module> import *`` binds: ``__all__`` if literal, else public names."""
    tree = ast.parse(source)
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(
            isinstance(t, ast.Name) and t.id == "__all__" for t in node.targets
        ):
            try:
                return {str(item) for item in ast.literal_eval(node.value)}
            except (ValueError, TypeError):
                break
    return {n for n in defined_names(source).names if not n.startswith("_")}


def defined_names(source: str, module_dir: Path | None = None) -> Definitions:
    """Return every name a module binds at top level.

    Bindings inside module-level ``if`` / ``try`` / ``with`` / ``for`` / ``while`` blocks
    count: a conditional import still defines the name. Function and class bodies do not.

    Parameters
    ----------
    source : str
        Python source text of the module under audit.
    module_dir : Path or None
        Directory holding the module, used to resolve ``from .sibling import *``. ``None``
        leaves every star import unresolved.

    Returns
    -------
    Definitions
        The bound names, and the star imports that could not be resolved.

    Raises
    ------
    SyntaxError
        If the source does not parse.
    """
    result = Definitions()

    def bind(target: ast.AST) -> None:
        if isinstance(target, ast.Name):
            result.names.add(target.id)
        elif isinstance(target, (ast.Tuple, ast.List)):
            for element in target.elts:
                bind(element)
        elif isinstance(target, ast.Starred):
            bind(target.value)

    def star(node: ast.ImportFrom) -> None:
        label = "." * node.level + (node.module or "")
        if module_dir is None or node.level == 0 or not node.module:
            result.unresolved_stars.append(label)
            return
        base = module_dir
        for _ in range(node.level - 1):
            base = base.parent
        stem = base.joinpath(*node.module.split("."))
        for candidate in (stem.with_suffix(".py"), stem / "__init__.py"):
            if candidate.is_file():
                try:
                    result.names |= _exported(_read(candidate))
                except (OSError, SyntaxError, UnicodeDecodeError):
                    break
                return
        result.unresolved_stars.append(label)

    def walk(body: list[ast.stmt]) -> None:
        for node in body:
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                result.names.add(node.name)
            elif isinstance(node, ast.Assign):
                for target in node.targets:
                    bind(target)
            elif isinstance(node, (ast.AnnAssign, ast.AugAssign)):
                bind(node.target)
            elif isinstance(node, ast.Import):
                result.names.update((a.asname or a.name).split(".")[0] for a in node.names)
            elif isinstance(node, ast.ImportFrom):
                for alias in node.names:
                    if alias.name == "*":
                        star(node)
                    else:
                        result.names.add(alias.asname or alias.name)
            elif isinstance(node, (ast.For, ast.AsyncFor)):
                bind(node.target)
                walk(node.body + node.orelse)
            elif isinstance(node, (ast.With, ast.AsyncWith)):
                for item in node.items:
                    if item.optional_vars is not None:
                        bind(item.optional_vars)
                walk(node.body)
            elif isinstance(node, (ast.If, ast.While)):
                walk(node.body + node.orelse)
            elif isinstance(node, ast.Try):
                walk(node.body + node.orelse + node.finalbody)
                for handler in node.handlers:
                    walk(handler.body)

    tree = ast.parse(source)
    walk(tree.body)
    for node in ast.walk(tree):
        if isinstance(node, ast.Global):  # `global X` in a function binds a module name
            result.names.update(node.names)
        elif type(node).__name__ == "TypeAlias":  # `type X = ...`, Python 3.12+
            bind(node.name)  # type: ignore[attr-defined]
    stack: list[ast.AST] = list(tree.body)
    while stack:  # a module-level walrus, outside any function or class body
        node = stack.pop()
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef, ast.Lambda)):
            continue
        if isinstance(node, ast.NamedExpr):
            bind(node.target)
        stack.extend(ast.iter_child_nodes(node))
    return result


def _dotted(node: ast.AST) -> str | None:
    """``a.b.c`` for a pure Name/Attribute chain, else ``None``."""
    parts: list[str] = []
    while isinstance(node, ast.Attribute):
        parts.append(node.attr)
        node = node.value
    if not isinstance(node, ast.Name):
        return None
    return ".".join([node.id, *reversed(parts)])


def _locally_bound(func: ast.AST) -> set[str]:
    """Names a function binds itself (parameters and assignments), nested scopes excluded."""
    bound: set[str] = set()
    args = func.args  # type: ignore[attr-defined]
    for arg in (*args.posonlyargs, *args.args, *args.kwonlyargs, args.vararg, args.kwarg):
        if arg is not None:
            bound.add(arg.arg)
    stack = list(ast.iter_child_nodes(func))
    while stack:
        node = stack.pop()
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ClassDef)):
            continue
        if isinstance(node, ast.Name) and isinstance(node.ctx, ast.Store):
            bound.add(node.id)
        stack.extend(ast.iter_child_nodes(node))
    return bound


def dotted_name(path: Path) -> str:
    """The import name of a file: ``pkg.mod`` for ``src/pkg/mod.py``.

    Walks up through every directory that holds an ``__init__.py``. For an ``__init__.py``
    the result is the package's own name.

    Parameters
    ----------
    path : Path
        Path to a ``.py`` file.

    Returns
    -------
    str
        The dotted name; just the basename when the file is in no package.
    """
    parts = [] if path.name == "__init__.py" else [path.stem]
    directory = path.parent
    while (directory / "__init__.py").is_file():
        parts.append(directory.name)
        directory = directory.parent
    return ".".join(reversed(parts))


def _name_in_target(full: str, target: str) -> str | None:
    """The attribute of module ``target`` that the dotted path ``full`` reaches, if any.

    A multi-component target must match from the start of the path. A one-component target
    is unanchored (the module is in no package), so it is also matched as a suffix.
    """
    if full.startswith(target + "."):
        rest = full[len(target) + 1 :]
    elif "." not in target and (marker := f".{target}.") in full:
        rest = full.split(marker, 1)[1]
    else:
        return None
    return rest.split(".")[0] or None


def _tolerant(call: ast.Call) -> bool:
    """True for ``raising=False`` / ``create=True``: the name is allowed to be absent."""
    for keyword in call.keywords:
        value = keyword.value
        if isinstance(value, ast.Constant):
            if (keyword.arg, value.value) in (("raising", False), ("create", True)):
                return True
    return False


def _caller_references(tree: ast.Module, target: str, package: str) -> tuple[set[str], bool]:
    """Names of module ``target`` that one caller references, and whether it star-imports.

    Parameters
    ----------
    tree : ast.Module
        The parsed caller.
    target : str
        Dotted name of the audited module.
    package : str
        Dotted name of the package the caller lives in, for relative imports.
    """
    found: set[str] = set()
    star = False

    def note(full: str) -> None:
        name = _name_in_target(full, target)
        if name:
            found.add(name)

    def is_target(full: str) -> bool:
        return full == target or ("." not in target and full.endswith("." + target))

    def absolute(node: ast.ImportFrom) -> str:
        if not node.level:
            return node.module or ""
        base = package.split(".") if package else []
        base = base[: len(base) - (node.level - 1)] if node.level > 1 else base
        return ".".join([*base, *((node.module or "").split(".") if node.module else [])])

    def imports_of(scope: ast.AST) -> dict[str, str]:
        """Names the imports written directly in ``scope`` bind (nested scopes excluded)."""
        bound: dict[str, str] = {}
        stack = list(ast.iter_child_nodes(scope))
        while stack:
            node = stack.pop()
            if isinstance(node, _SCOPES):
                continue
            if isinstance(node, ast.Import):
                for alias in node.names:
                    head = alias.name.split(".")[0]
                    bound[alias.asname or head] = alias.name if alias.asname else head
            elif isinstance(node, ast.ImportFrom):
                base = absolute(node)
                for alias in node.names:
                    if alias.name != "*":
                        full = f"{base}.{alias.name}" if base else alias.name
                        bound[alias.asname or alias.name] = full
            stack.extend(ast.iter_child_nodes(node))
        return bound

    for node in ast.walk(tree):  # every from-import is a reference wherever it is written
        if isinstance(node, ast.ImportFrom):
            base = absolute(node)
            for alias in node.names:
                if alias.name == "*":
                    star = star or is_target(base)
                else:
                    note(f"{base}.{alias.name}" if base else alias.name)

    def expand(expr: ast.AST, bindings: dict[str, str]) -> str | None:
        dotted = _dotted(expr)
        if dotted is None:
            return None
        head, _, rest = dotted.partition(".")
        if head not in bindings:
            return None
        return f"{bindings[head]}.{rest}" if rest else bindings[head]

    def module_of(expr: ast.AST, bindings: dict[str, str]) -> str | None:
        if isinstance(expr, ast.Constant) and isinstance(expr.value, str):
            return expr.value
        return expand(expr, bindings)

    module_bindings = imports_of(tree)
    for node in tree.body:  # `M = mod` rebinding a module alias; `mod = 3` unbinding it
        if isinstance(node, ast.Assign):
            value = expand(node.value, module_bindings)
            for assigned in node.targets:
                if isinstance(assigned, ast.Name):
                    if value is not None:
                        module_bindings[assigned.id] = value
                    else:
                        module_bindings.pop(assigned.id, None)

    def visit(node: ast.AST, bindings: dict[str, str]) -> None:
        if isinstance(node, _SCOPES):
            local = _locally_bound(node)
            bindings = {k: v for k, v in bindings.items() if k not in local}
            bindings.update(imports_of(node))  # a local import overrides, here only
        if isinstance(node, ast.Attribute):
            full = expand(node, bindings)
            if full:
                note(full)
        elif isinstance(node, ast.Call) and node.args and not _tolerant(node):
            tail = (_dotted(node.func) or "").split(".")[-1]
            first = node.args[0]
            module = module_of(first, bindings)
            is_string = isinstance(first, ast.Constant) and isinstance(first.value, str)
            if is_string and tail in _TARGET_STRING_CALLS:
                # A patch target: a pure dotted path, so prose never matches.
                parts = first.value.split(".")
                if len(parts) >= 2 and all(part.isidentifier() for part in parts):
                    note(first.value)
            if module and tail == "multiple":
                for keyword in node.keywords:
                    if keyword.arg:
                        note(f"{module}.{keyword.arg}")
            elif module and tail in _NAME_STRING_CALLS and len(node.args) >= 2:
                name = node.args[1]
                probe = tail == "getattr" and len(node.args) > 2
                if isinstance(name, ast.Constant) and isinstance(name.value, str) and not probe:
                    note(f"{module}.{name.value}")
        for child in ast.iter_child_nodes(node):
            visit(child, bindings)

    # Docstrings are prose: drop them so a documented historical path is not a reference.
    for node in ast.walk(tree):
        body = getattr(node, "body", None)
        if (
            isinstance(body, list)
            and body
            and isinstance(body[0], ast.Expr)
            and isinstance(body[0].value, ast.Constant)
            and isinstance(body[0].value.value, str)
        ):
            body[0].value = ast.Constant(value=None)
    visit(tree, module_bindings)
    return found, star


def referenced_names(target: str, roots: tuple[str, ...], repo: Path) -> References:
    """Collect what every caller under ``roots`` references in module ``target``.

    Parameters
    ----------
    target : str
        The audited module's dotted name (see :func:`dotted_name`).
    roots : tuple[str, ...]
        Directories to scan for callers, relative to ``repo``.
    repo : Path
        Repository root.

    Returns
    -------
    References
        ``hits`` maps each referenced name to the callers referencing it; the other fields
        record what could not be scanned.
    """
    result = References()
    for root in roots:
        base = repo / root
        if not base.is_dir():
            result.missing_roots.append(root)
            continue
        result.scanned_roots.append(root)
        for path in sorted(base.rglob("*.py")):
            relative = path.relative_to(repo).as_posix()
            result.files += 1
            try:
                tree = ast.parse(_read(path), filename=str(path))
            except (OSError, SyntaxError, UnicodeDecodeError, ValueError):
                result.unparsed.append(relative)
                continue
            own = dotted_name(path)
            package = own if path.name == "__init__.py" else own.rpartition(".")[0]
            found, star = _caller_references(tree, target, package)
            if star:
                result.star_importers.append(relative)
            for name in found:
                result.hits.setdefault(name, set()).add(relative)
    return result


def main(argv: list[str] | None = None) -> int:
    """Print the derived surface and any dangling references."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("module", type=Path, help="repo-relative path to the module")
    parser.add_argument("--roots", nargs="*", default=list(_DEFAULT_ROOTS))
    parser.add_argument(
        "--source-from-git",
        default=None,
        metavar="REV",
        help="audit the module as it existed at REV (callers are still read from the tree)",
    )
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument(
        "--module-name",
        default=None,
        help="the module's dotted import name, when it cannot be derived (namespace packages)",
    )
    args = parser.parse_args(argv)

    repo = args.repo.resolve()
    module_path = repo / args.module
    try:
        if args.source_from_git:
            source = subprocess.run(
                ["git", "-C", str(repo), "show", f"{args.source_from_git}:./{args.module.as_posix()}"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=True,
            ).stdout
        else:
            source = _read(module_path)
        defined = defined_names(source, module_path.parent)
    except (OSError, SyntaxError, UnicodeDecodeError, subprocess.CalledProcessError) as exc:
        print(f"[STOP] cannot audit {args.module}: {type(exc).__name__}: {exc}")
        return 2

    is_package = args.module.name == "__init__.py"
    stem = dotted_name(module_path)
    for root in args.roots:  # a namespace package is named by its path under a scan root
        try:
            relative = module_path.resolve().relative_to((repo / root).resolve())
        except ValueError:
            continue
        parts = relative.with_suffix("").parts
        candidate = ".".join(parts[:-1] if parts[-1] == "__init__" else parts)
        if candidate.count(".") > stem.count("."):
            stem = candidate
    stem = args.module_name or stem
    refs = referenced_names(stem, tuple(args.roots), repo)
    own = args.module.as_posix()
    dangling = {
        name: callers - {own}
        for name, callers in refs.hits.items()
        if name not in defined.names and not name.startswith("__") and callers - {own}
    }
    if is_package:  # `pkg.sub` is a submodule, not a missing attribute
        dangling = {
            name: callers
            for name, callers in dangling.items()
            if not (module_path.parent / f"{name}.py").is_file()
            and not (module_path.parent / name / "__init__.py").is_file()
        }

    rev = f"  @ {args.source_from_git}" if args.source_from_git else ""
    print(f"module            : {args.module.as_posix()} (imported as '{stem}'){rev}")
    print(f"defined names     : {len(defined.names)}")
    print(
        f"callers scanned   : {refs.files} file(s) under {len(refs.scanned_roots)} of "
        f"{len(args.roots)} root(s)"
    )
    print(f"referenced names  : {len(refs.hits)}")
    print(f"public surface    : {len(refs.hits) - len(dangling)} names actually resolvable")
    if "." not in stem:
        print(
            "[NOTE] the module is in no package (no __init__.py beside it): callers are "
            f"matched by the basename '{stem}' alone, which can over-report"
        )
    for root in refs.missing_roots:
        print(f"[NOTE] root not found, NOT scanned: {root}")
    for caller in refs.unparsed:
        print(f"[NOTE] caller does not parse, NOT checked: {caller}")
    for caller in refs.star_importers:
        print(f"[NOTE] star-imports the module, names NOT checked: {caller}")
    for label in defined.unresolved_stars:
        print(f"[NOTE] module has 'from {label} import *' that could not be resolved")

    if not refs.scanned_roots:
        print("[STOP] no root could be scanned: nothing was checked")
        return 2
    if dangling:
        if defined.unresolved_stars:
            print("[NOTE] some of these may be supplied by the unresolved star import above")
        print(f"\n[STOP] DANGLING REFERENCES ({len(dangling)}): referenced but NOT defined:")
        for name in sorted(dangling):
            for caller in sorted(dangling[name]):
                print(f"    {name:<34} <- {caller}")
        return 1
    print("\n[ok] no dangling references")
    return 0


if __name__ == "__main__":
    sys.exit(main())
