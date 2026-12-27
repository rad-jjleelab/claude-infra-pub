#!/usr/bin/env python3
"""Generate the lean, session-start ``docs/known_issues.md`` index from the
source-of-truth ``docs/known_issues_detail.md``.

Two-tier known-issues layout (2026-08-10). The detail file holds every issue's
full body; this generator emits an index in which:

* an ``active`` issue's **full body** is copied into ``known_issues.md`` (so it
  loads at session start), and
* a ``demoted`` issue contributes only a **one-line pointer** (its body stays in
  the detail file, read on demand).

Detail issue header format::

    ### [KI-<n>] <SEVERITY> · <active|demoted> — <title>

Default policy is HIGH = active, everything else = demoted; flip the one word on a
header to promote/demote a single issue, then regenerate.

Usage::

    python3 scripts/build_known_issues_index.py            # regenerate the index
    python3 scripts/build_known_issues_index.py --check    # exit 1 if index stale
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DETAIL = ROOT / "docs" / "known_issues_detail.md"
INDEX = ROOT / "docs" / "known_issues.md"

# ### [KI-12] HIGH · active — title…    (en-dash allowed inside LOW–MEDIUM)
_HDR = re.compile(
    r"^### \[(KI-\d+)\]\s+([A-Z]+(?:[–-][A-Z]+)?)\s+·\s+(active|demoted)\s+—\s+(.*)$"
)


def _extract_protocol(lines: list[str]) -> list[str]:
    """Return the ``## Pruning protocol`` section verbatim (header → next ``## ``)."""
    out: list[str] = []
    i = 0
    while i < len(lines):
        if lines[i].strip() == "## Pruning protocol":
            out.append(lines[i])
            i += 1
            while i < len(lines) and not lines[i].startswith("## "):
                out.append(lines[i])
                i += 1
            break
        i += 1
    while out and not out[-1].strip():
        out.pop()
    return out


def _parse_issues(lines: list[str]):
    """Yield (kid, severity, status, title, body_lines) for each ``### [KI-n]``."""
    issues: list[list] = []
    cur = None
    for ln in lines:
        m = _HDR.match(ln)
        if m:
            if cur:
                issues.append(cur)
            cur = [m.group(1), m.group(2), m.group(3), m.group(4), []]
        elif cur is not None:
            # a new top-level (## ) section closes the issue stream
            if ln.startswith("## ") and not ln.startswith("### "):
                issues.append(cur)
                cur = None
            else:
                cur[4].append(ln)
    if cur:
        issues.append(cur)
    return issues


def _trim(body: list[str]) -> list[str]:
    while body and not body[0].strip():
        body = body[1:]
    while body and not body[-1].strip():
        body = body[:-1]
    return body


def build(detail_text: str) -> str:
    lines = detail_text.splitlines()
    protocol = _extract_protocol(lines)
    issues = _parse_issues(lines)
    active = [x for x in issues if x[2] == "active"]
    demoted = [x for x in issues if x[2] == "demoted"]

    out: list[str] = [
        "# Known issues — operator follow-ups",
        "",
        "<!-- GENERATED from docs/known_issues_detail.md by "
        "scripts/build_known_issues_index.py — DO NOT EDIT BY HAND. -->",
        "",
    ]
    out.extend(protocol)
    out.append("")
    out.append(f"## \U0001f534 Active ({len(active)}) — full detail, surfaced at session start")
    out.append("")
    for kid, sev, _st, title, body in active:
        out.append(f"### [{kid}] {sev} — {title}")
        out.extend(_trim(body))
        out.append("")
    out.append(
        f"## \U0001f535 Demoted ({len(demoted)}) — one-line index; full detail in "
        "`docs/known_issues_detail.md` (grep the `[KI-n]` tag)"
    )
    out.append("")
    for kid, sev, _st, title, _body in demoted:
        out.append(f"- **[{kid}]** {sev} — {title}")
    while out and out[-1] == "":  # exactly one trailing newline (end-of-file-fixer)
        out.pop()
    return "\n".join(out) + "\n"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true", help="exit 1 if the index is stale")
    args = ap.parse_args()

    if not DETAIL.exists():
        print(f"ERROR: {DETAIL} not found", file=sys.stderr)
        sys.exit(2)
    generated = build(DETAIL.read_text(encoding="utf-8"))

    if args.check:
        current = INDEX.read_text(encoding="utf-8") if INDEX.exists() else ""
        if current != generated:
            print(
                "known_issues.md is STALE vs known_issues_detail.md — run "
                "`python3 scripts/build_known_issues_index.py`",
                file=sys.stderr,
            )
            sys.exit(1)
        print("known_issues.md is up to date.")
        return

    INDEX.write_text(generated, encoding="utf-8")
    n_active = generated.count("\n### [KI-")
    n_demoted = generated.count("\n- **[KI-")
    print(
        f"wrote {INDEX.relative_to(ROOT)}: {n_active} active (full) + {n_demoted} demoted (one-line)."
    )


if __name__ == "__main__":
    main()
