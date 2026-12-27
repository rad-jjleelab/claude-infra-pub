#!/usr/bin/env python3
"""worktree-merge-pr-changelog.py — auto-resolve Keep-a-Changelog conflicts.

This helper is invoked by ``worktree-merge-pr.sh`` when ``git rebase``
fails with conflicts whose **only** conflicting file is ``CHANGELOG.md``.

The hand-resolved conflict shape from the 2026-05-28 substrate-fix arc
(5 rebases) was always the same: HEAD and the branch each added entries
under the Keep-a-Changelog ``[Unreleased]`` sections (Added / Changed /
Fixed / Deprecated / Removed / Security), git couldn't pick an ordering,
so it emitted a conflict that spanned the entire interleaved block.

This module:

* Locates every ``<<<<<<< ... ======= ... >>>>>>>`` triplet in the file.
* For each one, parses the HEAD-side and branch-side blocks as
  ``[(### Section, [entries])]`` lists, where each entry is one bullet
  ("- ..." possibly with continuation lines).
* If both sides parse cleanly under the Keep-a-Changelog grammar AND
  every section header is one of the recognized six, merges them by:
    - Concatenating both sides' entries per-section.
    - De-duplicating on exact text-match (whitespace-normalized).
    - Emitting sections in the canonical order:
      Added → Changed → Deprecated → Removed → Fixed → Security.
* Otherwise, returns non-zero so the shell wrapper can bail to the
  operator-handoff path.

Exit codes:
    0   resolved (resolved file written in place; conflict markers gone)
    2   no conflict markers found (caller should not have invoked us)
    3   unparseable conflict (operator handoff required)
    4   I/O error reading/writing target file

This script is intentionally dependency-free (stdlib only) so it runs
under any Python ≥ 3.8 the operator has on PATH.
"""
from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass, field
from typing import List, Optional, Tuple

# Canonical Keep-a-Changelog section order (subset; matches the
# project's CHANGELOG.md and the design doc's spec).
SECTION_ORDER = ["Added", "Changed", "Deprecated", "Removed", "Fixed", "Security"]
SECTION_SET = set(SECTION_ORDER)

CONFLICT_BEGIN = "<<<<<<< "
CONFLICT_MID = "======="
CONFLICT_END = ">>>>>>> "
SECTION_HEADER_RE = re.compile(r"^###\s+([A-Za-z]+)\s*$")


@dataclass
class Section:
    """One Keep-a-Changelog subsection inside a conflict block."""

    name: str  # e.g. "Added"
    entries: List[str] = field(default_factory=list)  # one bullet each, multiline OK


@dataclass
class ConflictBlock:
    """A single git-conflict triplet with parsed sides."""

    start_line: int  # 0-indexed line of "<<<<<<<"
    mid_line: int
    end_line: int
    head_label: str
    branch_label: str
    head_raw: List[str]
    branch_raw: List[str]
    head_sections: Optional[List[Section]] = None
    branch_sections: Optional[List[Section]] = None
    parse_error: Optional[str] = None


def find_conflicts(lines: List[str]) -> List[ConflictBlock]:
    """Scan ``lines`` and yield one ``ConflictBlock`` per ``<<< === >>>`` triplet.

    Lines are expected as raw file lines (with newline terminators).
    """
    blocks: List[ConflictBlock] = []
    i = 0
    n = len(lines)
    while i < n:
        line = lines[i].rstrip("\n")
        if line.startswith(CONFLICT_BEGIN):
            start = i
            head_label = line[len(CONFLICT_BEGIN):]
            mid = None
            end = None
            j = i + 1
            while j < n:
                jline = lines[j].rstrip("\n")
                if jline == CONFLICT_MID and mid is None:
                    mid = j
                elif jline.startswith(CONFLICT_END) and mid is not None:
                    end = j
                    break
                elif jline.startswith(CONFLICT_BEGIN):
                    # Nested conflict — bail out cleanly; we don't try.
                    return []
                j += 1
            if mid is None or end is None:
                # Malformed conflict — bail.
                return []
            branch_label = lines[end].rstrip("\n")[len(CONFLICT_END):]
            head_raw = [ln.rstrip("\n") for ln in lines[start + 1:mid]]
            branch_raw = [ln.rstrip("\n") for ln in lines[mid + 1:end]]
            blocks.append(
                ConflictBlock(
                    start_line=start,
                    mid_line=mid,
                    end_line=end,
                    head_label=head_label,
                    branch_label=branch_label,
                    head_raw=head_raw,
                    branch_raw=branch_raw,
                )
            )
            i = end + 1
            continue
        i += 1
    return blocks


def parse_kac_block(block_lines: List[str]) -> Tuple[Optional[List[Section]], Optional[str]]:
    """Parse a conflict-side block as a list of Keep-a-Changelog sections.

    Recognized shape: a contiguous run of zero or more ``### Section``
    headers (each followed by 0+ entries), with optional blank lines
    between sections. The first entry's content must be a bullet
    (``- ...``); continuation lines (indented or starting with non-dash
    characters) are appended to the current entry.

    Returns:
        (sections, None) on successful parse.
        (None, error_msg) on parse failure.

    A block is considered parse-failed if:
        - It contains a non-section heading (e.g. ``## …`` or ``# …``).
        - It has content before the first ``### `` header that isn't blank.
        - A section header names something outside ``SECTION_SET``.
        - A section is empty AND the block contains only that header
          (we allow empty sections — they're stripped on output).
    """
    sections: List[Section] = []
    current: Optional[Section] = None
    seen_header = False

    for raw in block_lines:
        line = raw.rstrip()

        if not line.strip():
            # Blank line — flush current entry continuation, do not start new.
            continue

        # Detect non-### top-level headings — these don't belong in a
        # KaC subsection conflict; bail.
        if line.startswith("# ") or line.startswith("## "):
            return None, f"unrecognized top-level heading: {line!r}"

        m = SECTION_HEADER_RE.match(line)
        if m:
            name = m.group(1)
            if name not in SECTION_SET:
                return None, f"unrecognized section: {name!r}"
            current = Section(name=name)
            sections.append(current)
            seen_header = True
            continue

        # Content line — must belong to a section we've already opened.
        if current is None:
            # Content before any ### header — not a recognized KaC block.
            return None, f"content before first ### header: {line!r}"

        stripped = line.lstrip()
        if stripped.startswith("- ") or stripped.startswith("* "):
            # New bullet entry.
            current.entries.append(line)
        else:
            # Continuation of previous bullet — append to last entry.
            if not current.entries:
                # Non-bullet content under a section with no bullets yet —
                # unusual; bail rather than guess.
                return None, f"continuation without preceding bullet: {line!r}"
            current.entries[-1] = current.entries[-1] + "\n" + line

    if not seen_header:
        # Empty side — that's actually fine; nothing to merge from this side.
        return [], None

    return sections, None


def merge_sections(
    head_sections: List[Section], branch_sections: List[Section]
) -> List[Section]:
    """Concatenate both sides' sections by name; dedupe entries by exact text.

    Output sections appear in canonical ``SECTION_ORDER``. Empty
    sections are dropped.
    """
    merged: dict[str, List[str]] = {name: [] for name in SECTION_ORDER}
    seen: dict[str, set] = {name: set() for name in SECTION_ORDER}

    def absorb(src: List[Section]) -> None:
        for sec in src:
            for entry in sec.entries:
                key = " ".join(entry.split())  # whitespace-normalize
                if key in seen[sec.name]:
                    continue
                seen[sec.name].add(key)
                merged[sec.name].append(entry)

    absorb(head_sections)
    absorb(branch_sections)

    out: List[Section] = []
    for name in SECTION_ORDER:
        if merged[name]:
            out.append(Section(name=name, entries=merged[name]))
    return out


def render_sections(sections: List[Section]) -> List[str]:
    """Render a list of sections back to lines (newline-terminated)."""
    out: List[str] = []
    for idx, sec in enumerate(sections):
        if idx > 0:
            out.append("\n")
        out.append(f"### {sec.name}\n")
        out.append("\n")
        for entry in sec.entries:
            # entry may contain embedded newlines (continuation lines).
            for sub in entry.split("\n"):
                out.append(sub + "\n")
    return out


def resolve_file(path: str, verbose: bool = False) -> int:
    """Read CHANGELOG at ``path``, resolve every conflict, write in place.

    Returns the exit code described in the module docstring.
    """
    try:
        with open(path, encoding="utf-8") as fh:
            lines = fh.readlines()
    except OSError as exc:
        print(f"ERROR: cannot read {path}: {exc}", file=sys.stderr)
        return 4

    blocks = find_conflicts(lines)
    if not blocks:
        print(f"ERROR: no conflict markers in {path}", file=sys.stderr)
        return 2

    # Parse every conflict block first; if ANY fail, bail without
    # modifying the file (atomic-resolution semantics).
    for block in blocks:
        head_sections, head_err = parse_kac_block(block.head_raw)
        if head_err is not None:
            block.parse_error = f"HEAD side: {head_err}"
        else:
            block.head_sections = head_sections

        branch_sections, branch_err = parse_kac_block(block.branch_raw)
        if branch_err is not None:
            block.parse_error = (
                (block.parse_error + "; " if block.parse_error else "")
                + f"branch side: {branch_err}"
            )
        else:
            block.branch_sections = branch_sections

        if block.parse_error:
            print(
                f"ERROR: conflict at line {block.start_line + 1} not auto-resolvable: "
                f"{block.parse_error}",
                file=sys.stderr,
            )
            return 3

    # All blocks parsed; assemble the resolved file.
    out_lines: List[str] = []
    cursor = 0
    for block in blocks:
        # Copy verbatim through the line before "<<<<<<<".
        out_lines.extend(lines[cursor:block.start_line])
        # Merge the two sides and render in place of the conflict.
        head_sections = block.head_sections or []
        branch_sections = block.branch_sections or []
        merged = merge_sections(head_sections, branch_sections)
        rendered = render_sections(merged)
        out_lines.extend(rendered)
        cursor = block.end_line + 1
        if verbose:
            print(
                f"  conflict @ line {block.start_line + 1}: merged "
                f"{sum(len(s.entries) for s in head_sections)} HEAD + "
                f"{sum(len(s.entries) for s in branch_sections)} branch "
                f"entries into {sum(len(s.entries) for s in merged)} total",
                file=sys.stderr,
            )

    out_lines.extend(lines[cursor:])

    try:
        with open(path, "w", encoding="utf-8") as fh:
            fh.writelines(out_lines)
    except OSError as exc:
        print(f"ERROR: cannot write {path}: {exc}", file=sys.stderr)
        return 4

    if verbose:
        print(f"resolved {len(blocks)} conflict block(s) in {path}", file=sys.stderr)
    return 0


def _self_test() -> int:
    """Smoke tests; run with ``--self-test``. Returns 0 on pass."""
    import tempfile

    fixture = (
        "# Changelog\n"
        "\n"
        "## [Unreleased]\n"
        "\n"
        "<<<<<<< HEAD\n"
        "### Added\n"
        "\n"
        "- Feature X from main.\n"
        "\n"
        "### Fixed\n"
        "\n"
        "- Bug A fixed on main.\n"
        "=======\n"
        "### Added\n"
        "\n"
        "- Feature Y from branch.\n"
        "\n"
        "### Changed\n"
        "\n"
        "- Behavior Z on branch.\n"
        ">>>>>>> branch-tip\n"
        "\n"
        "## [1.0.0] — 2025-01-01\n"
    )
    expected_must_contain = [
        "### Added",
        "- Feature X from main.",
        "- Feature Y from branch.",
        "### Changed",
        "- Behavior Z on branch.",
        "### Fixed",
        "- Bug A fixed on main.",
    ]
    # Order check: Added before Changed before Fixed.
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as fh:
        fh.write(fixture)
        path = fh.name
    rc = resolve_file(path, verbose=False)
    if rc != 0:
        print(f"FAIL: resolve_file returned {rc}", file=sys.stderr)
        return 1
    with open(path, encoding="utf-8") as fh:
        out = fh.read()
    # No conflict markers remain.
    if "<<<<<<<" in out or "=======" in out or ">>>>>>>" in out:
        print("FAIL: conflict markers remain after resolve", file=sys.stderr)
        print(out, file=sys.stderr)
        return 1
    # Each expected substring is present.
    for needle in expected_must_contain:
        if needle not in out:
            print(f"FAIL: missing expected line: {needle!r}", file=sys.stderr)
            print(out, file=sys.stderr)
            return 1
    # Section ordering: Added precedes Changed precedes Fixed.
    pos = {name: out.find(f"### {name}") for name in ("Added", "Changed", "Fixed")}
    if not (pos["Added"] < pos["Changed"] < pos["Fixed"]):
        print(f"FAIL: bad ordering: {pos}", file=sys.stderr)
        return 1
    # Bail-case test.
    bail = (
        "<<<<<<< HEAD\n"
        "## Some other heading\n"
        "random text\n"
        "=======\n"
        "more random text\n"
        ">>>>>>> branch\n"
    )
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as fh:
        fh.write(bail)
        bail_path = fh.name
    rc = resolve_file(bail_path, verbose=False)
    if rc != 3:
        print(f"FAIL: bail-case expected rc=3, got {rc}", file=sys.stderr)
        return 1
    # Empty-side test (one side added entries, the other side empty).
    empty_side = (
        "## [Unreleased]\n"
        "<<<<<<< HEAD\n"
        "=======\n"
        "### Added\n"
        "\n"
        "- Only branch added something.\n"
        ">>>>>>> branch\n"
    )
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as fh:
        fh.write(empty_side)
        empty_path = fh.name
    rc = resolve_file(empty_path, verbose=False)
    if rc != 0:
        print(f"FAIL: empty-side case rc={rc}", file=sys.stderr)
        return 1
    with open(empty_path, encoding="utf-8") as fh:
        out2 = fh.read()
    if "- Only branch added something." not in out2:
        print("FAIL: empty-side entry lost", file=sys.stderr)
        return 1
    print("PASS: self-test", file=sys.stderr)
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    p = argparse.ArgumentParser(
        description="Auto-resolve Keep-a-Changelog conflict in CHANGELOG.md."
    )
    p.add_argument("path", nargs="?", help="path to CHANGELOG.md")
    p.add_argument("-v", "--verbose", action="store_true", help="emit progress on stderr")
    p.add_argument(
        "--self-test",
        action="store_true",
        help="run built-in smoke tests and exit",
    )
    args = p.parse_args(argv)

    if args.self_test:
        return _self_test()

    if not args.path:
        p.error("path is required (or pass --self-test)")
    return resolve_file(args.path, verbose=args.verbose)


if __name__ == "__main__":
    sys.exit(main())
