#!/usr/bin/env python3
"""Marker-count parity check — project-agnostic, stateless.

Asserts that a count documented in a spec/doc file equals the number of
tests pytest collects for a given marker. Promoted into the hpc-toolkit
from analytic_signal_sst's SPEC-SEC §10.1 security-count gate.

Deliberately CHECK-ONLY (it never writes). The stored-counter *auto-bump*
(read-modify-write of a spec file) is the race-prone, project-specific
part SPEC_ralph_loop §8 P-CONC-5 says to avoid; the *parity gate* is the
genuinely-reusable, derive-from-tree-aligned half. A project that wants an
auto-bump keeps that in its OWN hook (per the hpc-toolkit base-hook
contract); this shared tool gives every project the safe verification gate.

Usage
-----
    check_marker_count_parity.py --spec-file specs/governance/SPEC.md \\
        --marker security --label "Security test count" [--conda-env ENV]

Exit codes: 0 parity holds · 1 drift (documented != collected) · 2 usage/IO.

The documented count is the first integer matching ``--pattern`` (default
``<label>...(\\d+)``) in the spec file. The collected count is
``pytest --collect-only -q -m <marker>`` run in ``--conda-env`` if given.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path


def _documented_count(spec_file: Path, pattern: str) -> int | None:
    text = spec_file.read_text(errors="replace")
    m = re.search(pattern, text)
    return int(m.group(1)) if m else None


def _collected_count(marker: str, conda_env: str | None) -> int:
    cmd = ["python", "-m", "pytest", "--collect-only", "-q", "-m", marker]
    if conda_env:
        cmd = ["conda", "run", "--no-capture-output", "-n", conda_env, *cmd]
    out = subprocess.run(cmd, capture_output=True, text=True)
    # pytest -q --collect-only prints one node id per line, then a summary
    # line like "123 tests collected in 4.5s". Prefer the summary integer.
    m = re.search(r"(\d+)\s+tests? collected", out.stdout)
    if m:
        return int(m.group(1))
    # Fallback: count node-id lines (those containing "::").
    return sum(1 for line in out.stdout.splitlines() if "::" in line)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Marker-count parity check (stateless).")
    ap.add_argument("--spec-file", required=True, type=Path)
    ap.add_argument("--marker", required=True)
    ap.add_argument(
        "--label", default=None, help="Text label preceding the count (used to build --pattern)."
    )
    ap.add_argument(
        "--pattern",
        default=None,
        help=r"Regex with one capture group for the integer. " r"Default: '<label>.*?(\d+)'.",
    )
    ap.add_argument("--conda-env", default=None)
    args = ap.parse_args(argv)

    if not args.spec_file.is_file():
        print(f"ERROR: spec file not found: {args.spec_file}", file=sys.stderr)
        return 2
    pattern = args.pattern
    if pattern is None:
        if args.label is None:
            print("ERROR: one of --label or --pattern is required", file=sys.stderr)
            return 2
        pattern = re.escape(args.label) + r".*?(\d+)"

    documented = _documented_count(args.spec_file, pattern)
    if documented is None:
        print(f"ERROR: no count matched /{pattern}/ in {args.spec_file}", file=sys.stderr)
        return 2

    collected = _collected_count(args.marker, args.conda_env)
    if documented != collected:
        print(
            f"✗ count parity FAILED for marker '{args.marker}':\n"
            f"    documented in {args.spec_file}: {documented}\n"
            f"    collected by pytest -m {args.marker}: {collected}\n"
            f"  Update the documented count (or fix the test set) so they agree.",
            file=sys.stderr,
        )
        return 1
    print(f"  ok count parity: {args.marker} = {collected} (matches {args.spec_file})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
