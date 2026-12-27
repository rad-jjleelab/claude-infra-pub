"""Compare two pytest runs by test identity, not by counts.

A count bar stays plausible when a test is deleted, renamed, newly skipped or newly marked
xfail. This script reads two JUnit reports and names every test whose outcome differs or
that is no longer there, so "behaviour-preserving" is checked against the same tests before
and after a step.

Usage
-----
    pytest -q --junitxml=before.xml tests/      # before the step, on a clean tree
    pytest -q --junitxml=after.xml tests/       # after the step
    python bar_compare.py before.xml after.xml

    # a repair: the observed flips must equal the predicted set, exactly
    python bar_compare.py before.xml after.xml --expect "tests.test_x::test_pin_y=passed"

Exit status: 0 the runs agree (or differ exactly as expected); 1 they differ; 2 a report is
missing, malformed or empty. Tests present only in the second run are listed and do not
fail the comparison. Output is ASCII. Standard library only.

A test id can own several results: pytest writes one element for a failing call and another
for an erroring teardown, and two files can share a module name. All of them are kept, in
order, and shown joined with ``+`` (``passed+error``), so one result cannot hide another.

One thing a JUnit report cannot show: a non-strict ``xfail`` newly added to a passing test
is written as a plain pass. ``pin_ledger.py`` refuses non-strict marks for that reason, and
the refactorer may not edit tests, except patch-target strings and import lines in a declared
patch-retarget step.
"""

from __future__ import annotations

import argparse
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

OUTCOMES = ("passed", "failed", "error", "skipped", "xfailed", "xpassed")


def outcomes(report: Path) -> dict[str, str]:
    """Map each test in a JUnit report to its outcome.

    Parameters
    ----------
    report : Path
        A file written by ``pytest --junitxml``.

    Returns
    -------
    dict[str, str]
        ``{"<classname>::<name>": outcome}``, with outcome one of :data:`OUTCOMES`, or
        several joined with ``+`` when the id owns several results. A strict XPASS, which
        pytest writes as a failure, is reported as ``xpassed``.

    Raises
    ------
    ValueError
        If the file is missing, is not XML, or holds no test case.
    """
    try:
        root = ET.parse(report).getroot()
    except (OSError, ET.ParseError) as exc:
        raise ValueError(f"{report}: cannot read JUnit report ({exc})") from exc
    found: dict[str, list[str]] = {}
    for case in root.iter("testcase"):
        test_id = f"{case.get('classname', '')}::{case.get('name', '')}"
        outcome = "passed"
        if (failure := case.find("failure")) is not None:
            strict = "[XPASS(strict)]" in (failure.get("message") or "")
            outcome = "xpassed" if strict else "failed"
        elif case.find("error") is not None:
            outcome = "error"
        elif (skipped := case.find("skipped")) is not None:
            outcome = "xfailed" if skipped.get("type") == "pytest.xfail" else "skipped"
        found.setdefault(test_id, []).append(outcome)
    if not found:
        raise ValueError(f"{report}: no test cases; an empty run is not a baseline")
    return {test_id: "+".join(sorted(results)) for test_id, results in found.items()}


def differences(before: dict[str, str], after: dict[str, str]) -> dict[str, str]:
    """Return every test whose outcome changed, mapped to its new outcome.

    Parameters
    ----------
    before, after : dict[str, str]
        Outcome maps from :func:`outcomes`.

    Returns
    -------
    dict[str, str]
        ``{test_id: new_outcome}``; a test absent from ``after`` maps to ``"missing"``.
        Tests present only in ``after`` are not differences.
    """
    changed = {t: after.get(t, "missing") for t in before if after.get(t) != before[t]}
    return dict(sorted(changed.items()))


def _parse_expect(items: list[str]) -> dict[str, str]:
    """Parse ``ID=outcome`` arguments; the last ``=`` separates, since ids may contain one."""
    expected: dict[str, str] = {}
    for item in items:
        test_id, sep, outcome = item.rpartition("=")
        if not sep or not set(outcome.split("+")) <= {*OUTCOMES, "missing"}:
            raise ValueError(f"--expect {item!r}: want ID=<{'|'.join(OUTCOMES)}|missing>")
        expected[test_id] = "+".join(sorted(outcome.split("+")))
    return expected


def main(argv: list[str] | None = None) -> int:
    """Print the differences between two runs; exit non-zero unless they are as expected."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument(
        "--expect",
        action="append",
        default=[],
        metavar="ID=OUTCOME",
        help="a predicted flip; the observed flips must equal the predicted set",
    )
    args = parser.parse_args(argv)

    try:
        before, after = outcomes(args.before), outcomes(args.after)
        expected = _parse_expect(args.expect)
    except ValueError as exc:
        print(f"[STOP] {exc}")
        return 2

    changed = differences(before, after)
    added = sorted(set(after) - set(before))
    print(f"before: {len(before)} test ids   after: {len(after)} test ids")
    for test_id in added:
        print(f"[NOTE] new test: {test_id} ({after[test_id]})")

    surprises = {t: o for t, o in changed.items() if expected.get(t) != o}
    no_shows = {t: o for t, o in expected.items() if changed.get(t) != o}
    for test_id, outcome in changed.items():
        tag = "[STOP]" if test_id in surprises else "[ok]  "
        print(f"{tag} {test_id}: {before[test_id]} -> {outcome}")
    for test_id, outcome in no_shows.items():
        observed = after.get(test_id, "missing")
        print(f"[STOP] predicted {test_id} -> {outcome}, observed {observed}")

    if surprises or no_shows:
        print(
            f"{len(surprises)} unpredicted change(s), {len(no_shows)} predicted change(s) "
            "that did not happen"
        )
        return 1
    print("runs agree" if not changed else f"{len(changed)} change(s), all predicted")
    return 0


if __name__ == "__main__":
    sys.exit(main())
