"""Check that each characterization pin goes red when the code it pins is broken.

A pin that passes before and after a behaviour change measures nothing, and "green before
and after" is then satisfied for free. Three shapes do this: a pin that mocks or patches its
own target; a pin that computes its expected value with the code under test
(``f(x) == f(x)``); and a pin that only checks that something came back. This script runs
the pins under two mutants of each named symbol, one at a time, and reports what stayed
green:

- **raise** -- the symbol's body is replaced by ``raise PinProbeMutation``;
- **constant** -- the symbol's body is replaced by ``return SENTINEL``, one fixed object
  with identity equality, so the call succeeds and its result and side effects are gone.

Findings (each makes the exit status 1):

- ``SURVIVOR <test>`` -- green under every mutant of every symbol. It exercises none of the
  probed symbols, or replaces them (``mock.patch``, ``monkeypatch``), or the symbol list
  misses what it pins.
- ``INSENSITIVE <symbol>`` -- some pin went red when the symbol raises, but no pin went red
  when it returns a constant: every pin of it depends on the call happening, not on what it
  returns (``f(x) == f(x)``, ``is not None``). Adding a pin that checks the value clears it.
- ``UNPINNED <symbol>`` -- no pin went red under either mutant of it.

Information, not a finding (does not affect the exit status):

- ``[NOTE] <test> <symbol>`` -- this pin is red under the symbol's raise mutant and green
  under its constant mutant, while another pin holds the symbol's value. Usually a setup call
  (``obj.validate()`` before the assertion that matters); sometimes a tautology worth reading.

A test that is skipped or xfailed in the baseline is not probed (an xfail pin states the
repaired behaviour and is expected to fail). The baseline must otherwise be green.

How the mutant is installed: pytest is run in a child process with ``-p pin_mutation_probe``,
so this module is imported as a plugin before any ``conftest.py`` or test module. At that
import it replaces the symbol on its owner (module or class), and also every attribute of an
already-imported module that is the same function object (re-exports). A test module that
later does ``from pkg.mod import f`` therefore receives the mutant, and so do calls inside
``pkg.mod`` that go through its globals.

What this does not see, and does not claim: a reference captured before the plugin loads or
outside module attributes (a default argument, a closure, a registry, a ``functools.partial``,
a decorator that stored the original); a symbol whose module cannot be imported from the
given ``--pythonpath`` without the project's own conftest; a second copy of the module
imported under another name. The granularity is the symbol: a branch inside a symbol that no
pin reaches is not detected, because both mutants replace the whole body. And it proves a
pin bites, not that it pins the right value.

Usage
-----
    python pin_mutation_probe.py --symbol pkg.mod:parse --symbol pkg.mod:Box.double tests/

``--symbol`` is ``module:qualname``: a function, a method, a static or class method, a
property (its setter and deleter are kept), or a wrapped callable (``functools.wraps``
decorators, ``lru_cache``, ``singledispatch``, JIT dispatchers), which is replaced whole by a
plain function. A constructor is ``Class.__init__``. A class or a non-callable value is an
*unsupported symbol kind*, reported as such and distinct from a symbol that does not resolve.
``--pythonpath`` (repeatable, default ``.``) is prepended to the child's ``PYTHONPATH`` so the
symbol's module imports; ``--python`` chooses the interpreter (default: this one). Run it
from the project root.

Exit status: 0 every symbol had at least one pin go red under its constant mutant, and every
probed pin went red under some mutant (no SURVIVOR, INSENSITIVE or UNPINNED line; ``[NOTE]``
lines may remain); 1 there is a finding; 2 usage error, a baseline that is not green or
collects nothing, a symbol that does not resolve or is of an unsupported kind, or a pytest run
that crashed or timed out. Output is ASCII. Standard library only (the child process needs
pytest).
"""

from __future__ import annotations

import argparse
import functools
import importlib
import inspect
import json
import os
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Callable

MUTANT_ENV = "PIN_PROBE_MUTANT"
KINDS = ("raise", "constant")
PLUGIN = Path(__file__).resolve().stem


class PinProbeMutation(Exception):
    """Raised by the ``raise`` mutant in place of the symbol's body."""


class _Sentinel:
    """The single value the ``constant`` mutant returns; equal only to itself."""

    def __repr__(self) -> str:
        return "<pin-probe sentinel>"


SENTINEL = _Sentinel()


class ProbeError(Exception):
    """A condition that makes the probe's answer meaningless (exit status 2)."""


class UnsupportedSymbolKind(TypeError):
    """The symbol resolved, but it is not a kind the probe can replace (a class, a value)."""


# -- child side: install the mutant ----------------------------------------------------------


def _mutant(spec: str, kind: str) -> Callable[..., Any]:
    """Return a callable that replaces the body of ``spec`` for one mutant kind."""
    if kind == "raise":

        def mutant(*args: Any, **kwargs: Any) -> Any:
            raise PinProbeMutation(f"pin probe: {spec} mutated to raise")

    else:

        def mutant(*args: Any, **kwargs: Any) -> Any:
            return SENTINEL

    return mutant


def install(spec: str, kind: str) -> None:
    """Replace the symbol named by ``spec`` (``module:qualname``) with a mutant of ``kind``.

    Raises
    ------
    ImportError, AttributeError
        The module or an attribute on the qualname path does not exist.
    UnsupportedSymbolKind
        The target resolved but is a class or a non-callable value.
    """
    module_name, _, qualname = spec.partition(":")
    owner: Any = importlib.import_module(module_name)
    parts = qualname.split(".")
    for part in parts[:-1]:
        owner = getattr(owner, part)
    name = parts[-1]
    original = inspect.getattr_static(owner, name)
    mutant = _mutant(spec, kind)
    replacement: Any
    if isinstance(original, staticmethod):
        replacement = staticmethod(mutant)
    elif isinstance(original, classmethod):
        replacement = classmethod(mutant)
    elif isinstance(original, property):
        # Keep the setter and deleter: a pin that assigns the property must not go red
        # for a reason unrelated to the getter.
        replacement = property(mutant, original.fset, original.fdel, original.__doc__)
    elif inspect.isclass(original) or not callable(original):
        raise UnsupportedSymbolKind(
            f"{spec} is a {type(original).__name__}, not a function, method or property"
        )
    else:
        # Plain functions and wrapped callables alike (functools.wraps decorators,
        # lru_cache, singledispatch, JIT wrappers): the whole object is replaced by a plain
        # function, so whatever the wrapper did is gone with the body.
        replacement = mutant
        try:
            functools.update_wrapper(replacement, original)
        except (AttributeError, TypeError):
            pass
        replacement.__dict__.pop("__wrapped__", None)
    setattr(owner, name, replacement)
    if not isinstance(original, (staticmethod, classmethod, property)):
        # Re-exports: ``pkg.parse`` bound by ``from .mod import parse`` before the probe ran.
        for module in list(sys.modules.values()):
            namespace = getattr(module, "__dict__", None)
            if not isinstance(namespace, dict):
                continue
            for attr, value in list(namespace.items()):
                if value is original:
                    setattr(module, attr, replacement)


def _install_from_env() -> None:
    """Install the mutant described by ``PIN_PROBE_MUTANT``; record the outcome in a marker."""
    request = json.loads(os.environ[MUTANT_ENV])
    marker = Path(request["marker"])
    try:
        install(request["symbol"], request["kind"])
    except Exception as exc:  # reported to the parent, then re-raised to stop pytest
        state = {
            "ok": False,
            "unsupported": isinstance(exc, UnsupportedSymbolKind),
            "error": f"{type(exc).__name__}: {exc}",
        }
        marker.write_text(json.dumps(state))
        raise
    marker.write_text(json.dumps({"ok": True}))


if __name__ != "__main__" and os.environ.get(MUTANT_ENV):
    _install_from_env()


# -- parent side: run the pins and compare ---------------------------------------------------


def _ascii(text: str) -> str:
    return text.encode("ascii", "backslashreplace").decode("ascii")


def _outcomes(xml_path: Path) -> dict[str, str]:
    """Map each JUnit test case to ``passed``, ``failed`` or ``skipped``."""
    outcomes: dict[str, str] = {}
    for case in ET.parse(xml_path).iter("testcase"):
        test_id = f"{case.get('classname', '')}::{case.get('name', '')}"
        if case.find("failure") is not None or case.find("error") is not None:
            outcomes[test_id] = "failed"
        elif case.find("skipped") is not None:
            outcomes.setdefault(test_id, "skipped")
        else:
            outcomes.setdefault(test_id, "passed")
    return outcomes


def _tail(text: str, lines: int = 15) -> str:
    return "\n".join(text.strip().splitlines()[-lines:])


def _run_pytest(
    args: argparse.Namespace, workdir: Path, label: str, mutant: dict[str, str] | None
) -> tuple[int, dict[str, str], str]:
    """Run pytest over the pin paths, with or without a mutant; return rc, outcomes, output."""
    xml_path = workdir / f"{label}.xml"
    env = dict(os.environ)
    env.pop(MUTANT_ENV, None)
    paths = [str(Path(__file__).resolve().parent)]
    paths += [str(Path(p).resolve()) for p in args.pythonpath]
    if env.get("PYTHONPATH"):
        paths.append(env["PYTHONPATH"])
    env["PYTHONPATH"] = os.pathsep.join(paths)
    command = [args.python, "-m", "pytest", "-q", "-p", "no:cacheprovider"]
    command += ["--continue-on-collection-errors", f"--junitxml={xml_path}"]
    if mutant is not None:
        env[MUTANT_ENV] = json.dumps(mutant)
        command += ["-p", PLUGIN]
    command += list(args.paths)
    try:
        done = subprocess.run(
            command, env=env, capture_output=True, text=True, timeout=args.timeout,
            encoding="utf-8", errors="replace",
        )
    except subprocess.TimeoutExpired as exc:
        raise ProbeError(f"{label}: pytest did not finish in {args.timeout:g} s") from exc
    output = (done.stdout or "") + (done.stderr or "")
    outcomes = _outcomes(xml_path) if xml_path.is_file() else {}
    return done.returncode, outcomes, output


def _mutant_run(
    args: argparse.Namespace, workdir: Path, symbol: str, kind: str, probed: set[str]
) -> set[str]:
    """Return the probed tests that went red (or vanished) under one mutant."""
    label = f"{len(list(workdir.iterdir()))}-{kind}"
    marker = workdir / f"{label}.marker"
    request = {"symbol": symbol, "kind": kind, "marker": str(marker)}
    rc, outcomes, output = _run_pytest(args, workdir, label, request)
    if not marker.is_file():
        raise ProbeError(f"{symbol}: the mutant was not installed\n{_tail(output)}")
    state = json.loads(marker.read_text())
    if state.get("unsupported"):
        raise ProbeError(f"{symbol}: unsupported symbol kind: {state.get('error')}")
    if not state.get("ok"):
        raise ProbeError(f"{symbol}: does not resolve: {state.get('error')}")
    if rc not in (0, 1):
        raise ProbeError(f"{symbol} ({kind}): pytest exited {rc}\n{_tail(output)}")
    return {test for test in probed if outcomes.get(test) != "passed"}


def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Report pins that stay green when the symbols they pin are broken."
    )
    parser.add_argument("--symbol", action="append", required=True, help="module:qualname")
    parser.add_argument("--pythonpath", action="append", default=None)
    parser.add_argument("--python", default=sys.executable)
    parser.add_argument("--timeout", type=float, default=900.0, help="seconds per pytest run")
    parser.add_argument("paths", nargs="+", help="pin files or directories")
    args = parser.parse_args(argv)
    if args.pythonpath is None:
        args.pythonpath = ["."]
    return args


def probe(args: argparse.Namespace) -> list[str]:
    """Run the baseline and every mutant; return the report lines, findings last.

    Raises
    ------
    ProbeError
        The baseline is not green, collects nothing, or a mutant could not be run.
    """
    for symbol in args.symbol:
        module_name, sep, qualname = symbol.partition(":")
        if not (module_name and sep and qualname):
            raise ProbeError(f"--symbol {symbol!r}: expected module:qualname")
    with tempfile.TemporaryDirectory(prefix="pin-probe-") as tmp:
        workdir = Path(tmp)
        rc, outcomes, output = _run_pytest(args, workdir, "baseline", None)
        if rc != 0:
            raise ProbeError(f"baseline is not green (pytest exited {rc})\n{_tail(output)}")
        probed = {test for test, outcome in outcomes.items() if outcome == "passed"}
        if not probed:
            raise ProbeError("baseline: no passing test to probe")
        not_probed = len(outcomes) - len(probed)
        red: dict[tuple[str, str], set[str]] = {}
        for symbol in args.symbol:
            for kind in KINDS:
                red[symbol, kind] = _mutant_run(args, workdir, symbol, kind, probed)

    lines = [f"pin_mutation_probe: {len(probed)} pins probed, {not_probed} not probed "
             "(skipped or xfail in the baseline)"]
    width = max(len(symbol) for symbol in args.symbol)
    for symbol in args.symbol:
        counts = "   ".join(f"{kind}: {len(red[symbol, kind])} red" for kind in KINDS)
        lines.append(f"  {symbol:<{width}}   {counts}")
    findings: list[str] = []
    for symbol in args.symbol:
        if not (red[symbol, "raise"] or red[symbol, "constant"]):
            findings.append(f"UNPINNED {symbol}  no pin went red under either mutant")
        elif not red[symbol, "constant"]:
            findings.append(f"INSENSITIVE {symbol}  no pin went red under its constant mutant: "
                            "the pins depend on the call happening, not on what it returns")
    killed = set().union(*red.values())
    for test in sorted(probed - killed):
        findings.append(f"SURVIVOR {test}  green under every mutant: it exercises none of the "
                        "probed symbols, or replaces them (mock, monkeypatch)")
    notes: list[str] = []
    for test in sorted(probed):
        for symbol in args.symbol:
            if red[symbol, "constant"] and test in red[symbol, "raise"] \
                    and test not in red[symbol, "constant"]:
                notes.append(f"[NOTE] {test}  {symbol}  red when the symbol raises, green when "
                             "it returns a constant (a setup call, or a tautology)")
    lines += notes + findings
    lines.append(f"result: FAIL ({len(findings)} findings)" if findings else "result: PASS")
    return lines


def main(argv: list[str] | None = None) -> int:
    """Command-line entry point; see the module docstring for the exit status."""
    try:
        args = _parse_args(argv)
    except SystemExit as exc:
        return 2 if exc.code else 0
    try:
        lines = probe(args)
    except ProbeError as exc:
        print(_ascii(f"pin_mutation_probe: {exc}"))
        return 2
    for line in lines:
        print(_ascii(line))
    return 1 if lines[-1].startswith("result: FAIL") else 0


if __name__ == "__main__":
    sys.exit(main())
