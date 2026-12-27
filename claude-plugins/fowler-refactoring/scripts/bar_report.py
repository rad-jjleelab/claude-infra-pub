"""Report a pytest bar as ``N passed / M xfailed / K XPASS``: all three counts, always.

"Tests pass" is not a bar. A step billed behaviour-preserving that turns a ``RULING_*`` pin
green has changed behaviour, and only the third count says so.

Counts are read from pytest's final summary line and from nowhere else, so text echoed by a
failing assertion cannot be mistaken for the bar. pytest files a strict XPASS under
``failed``; this script moves it back under XPASS, because the pins this plugin mandates are
strict and the third count would otherwise always be 0.

The bar is counts. It cannot see a test that was deleted, renamed or newly skipped while the
totals stayed plausible; ``bar_compare.py`` compares two runs by test identity for that.

Whether the run finished is decided by pytest's **exit status**, not by the shape of its
output, so the reliable form lets this script run pytest itself:

    python bar_report.py --check -- pytest -q --junitxml=after.xml tests/

The command after ``--`` is run, its output is echoed, and nothing but exit status 0 is
green. A run cut short (Ctrl-C, ``pytest.exit``, a collection error), or one whose output
merely contains a line shaped like a summary, cannot pass.

Reading a pipe is still supported, and is weaker because the exit status is lost:

    pytest -q tests/... | python bar_report.py --check
    pytest -q tests/... > out.txt; python bar_report.py --check --rc $? < out.txt

Without an exit status the summary must be the last line of the input, pytest's own
interruption banners make the run not green, and a ``[NOTE]`` says the status is unknown.
Text printed after pytest's summary by the test process itself (an ``atexit`` handler) can
still be mistaken for the summary in that mode; the two forms that know the exit status
are not exposed to it.

Exit status with ``--check``: 0 green; 1 not green (a failure, an error, an XPASS, a
non-zero pytest exit status, an interrupted run, or no test executed); 2 no pytest summary
line could be found (``-qq`` output has none). Output is ASCII apart from the echoed run.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys

_KEYS = ("passed", "failed", "errors", "skipped", "deselected", "xfailed", "xpassed")
_COUNT = re.compile(r"(\d+)\s+(passed|failed|errors?|skipped|deselected|xfailed|xpassed)\b")
_SUMMARY = re.compile(
    r"^(?:=+\s)?\s*((?:\d+\s+\w+|no tests ran)(?:,\s*\d+\s+[\w ]+?)*)\s+in\s+[\d.]+s"
    r"(?:\s+\([^)]*\))?(?:\s=+)?\s*$"
)
_BANNER = re.compile(
    r"^!{3,} .*(Interrupted|KeyboardInterrupt|outcomes\.Exit|stopping after|xdist).* !{3,}$"
)
_ANSI = re.compile(r"\x1b\[[0-9;]*m")
_STRICT_BLOCK = re.compile(r"^\[XPASS\(strict\)\]", re.M)
_STRICT_SHORT = re.compile(r"^FAILED\s.*\[XPASS\(strict\)\]", re.M)


def summary_line(text: str, anywhere: bool = False) -> str | None:
    """Return pytest's final summary line, or ``None`` when the text holds none.

    Parameters
    ----------
    text : str
        Captured pytest output.
    anywhere : bool
        Accept the last summary-shaped line wherever it is. Used when pytest's exit status
        is known, so trailing plugin or thread output cannot hide a finished run. When
        False the summary must be the last line, interruption banners aside.

    Returns
    -------
    str or None
        The last line shaped like ``3 passed, 1 xfailed in 0.10s`` (with or without the
        ``=====`` rule), or ``None``.
    """
    for line in reversed(_ANSI.sub("", text).splitlines()):
        line = line.strip()
        if not line or _BANNER.match(line):
            continue  # pytest prints an interruption banner after its summary
        if _SUMMARY.match(line):
            return line
        if not anywhere:
            return None
    return None


def interrupted(text: str) -> bool:
    """True when pytest printed a ``!!!! ... !!!!`` banner: the run did not finish."""
    return any(_BANNER.match(line.strip()) for line in _ANSI.sub("", text).splitlines())


def parse_bar(text: str, anywhere: bool = False) -> dict[str, int] | None:
    """Extract the counts from pytest's summary line.

    Parameters
    ----------
    text : str
        Captured pytest output.
    anywhere : bool
        See :func:`summary_line`.

    Returns
    -------
    dict[str, int] or None
        Counts for ``passed``, ``failed``, ``errors``, ``skipped``, ``deselected``,
        ``xfailed`` and ``xpassed`` (0 when absent). A strict XPASS is counted under
        ``xpassed`` and removed from ``failed``. ``None`` when there is no summary line.
    """
    line = summary_line(text, anywhere)
    if line is None:
        return None
    counts = dict.fromkeys(_KEYS, 0)
    for number, word in _COUNT.findall(line):
        counts["errors" if word.startswith("error") else word] += int(number)
    strict = max(len(_STRICT_BLOCK.findall(text)), len(_STRICT_SHORT.findall(text)))
    strict = min(strict, counts["failed"])
    counts["failed"] -= strict
    counts["xpassed"] += strict
    return counts


def main(argv: list[str] | None = None) -> int:
    """Print the three-count bar; with ``--check``, fail on anything that is not green."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="non-zero exit unless green")
    parser.add_argument("--rc", type=int, default=None, help="pytest's own exit status")
    parser.add_argument(
        "command",
        nargs=argparse.REMAINDER,
        help="after `--`: the pytest command to run; its exit status is then known",
    )
    args = parser.parse_args(argv)

    command = [part for part in args.command if part != "--"] if args.command else []
    if command:
        try:
            done = subprocess.run(
                command,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                check=False,
            )
        except OSError as exc:
            print(f"[STOP] cannot run {command[0]}: {exc}")
            return 2
        text, args.rc = done.stdout, done.returncode
        sys.stdout.write(text.encode("ascii", "replace").decode("ascii"))
    else:
        text = sys.stdin.read()
    counts = parse_bar(text, anywhere=args.rc is not None)
    if counts is None:
        print("[STOP] no pytest summary line at the end of the output: this is not a bar")
        if args.rc not in (None, 0):
            print(f"[STOP] pytest exited {args.rc}, not 0")
        return 2 if args.check else 0
    cut_short = args.rc is None and interrupted(text)
    if args.rc is None:
        print(
            "[NOTE] pytest's exit status is unknown in a pipe. Prefer: "
            "bar_report.py --check -- pytest ..."
        )
    print(f"{counts['passed']} passed / {counts['xfailed']} xfailed / {counts['xpassed']} XPASS")
    quiet = ", ".join(f"{counts[k]} {k}" for k in ("skipped", "deselected") if counts[k])
    if quiet:
        print(f"[NOTE] {quiet}: not run, so not evidence. Compare with the previous bar.")
    if counts["failed"]:
        print(f"[STOP] {counts['failed']} FAILED")
    if counts["errors"]:
        print(
            f"[STOP] {counts['errors']} ERROR: tests that could not run (collection or "
            "fixture error). An extraction that breaks an import shows up here."
        )
    if counts["xpassed"]:
        print(
            "[STOP] XPASS is not good news: a pin marked as a known defect now passes. "
            "Either the fault was repaired (say so, and drop the marker in the repair "
            "commit) or the pin was misclassified. Never silently drop the xfail."
        )
    executed = sum(counts[k] for k in ("passed", "failed", "errors", "xfailed", "xpassed"))
    if not executed:
        print("[STOP] no test executed: an empty run shows nothing about behaviour")
    if cut_short:
        print("[STOP] pytest was interrupted: the tests after that point never ran")
    bad_rc = args.rc not in (None, 0)
    if bad_rc:
        print(f"[STOP] pytest exited {args.rc}, not 0")
    not_green = (
        counts["failed"] or counts["errors"] or counts["xpassed"] or not executed
        or cut_short or bad_rc
    )
    return 1 if args.check and not_green else 0


if __name__ == "__main__":
    sys.exit(main())
