#!/usr/bin/env python
"""Regenerate docs/README.md from the docs/ Markdown tree.

Unlike ``specs/*.md`` files (which carry YAML frontmatter), ``docs/*.md`` files
have no structured metadata. This generator therefore derives each file's
category, title, date, and description heuristically from its path, its first
Markdown heading, and its filename, then writes a deterministic lookup table to
``docs/README.md`` grouped by category.

Derivation rules
----------------
category
    POSIX-relative directory of the file under ``docs/`` (e.g.
    ``docs/science/findings/X.md`` -> ``science/findings``). A top-level file
    -> ``""`` (rendered as ``(top level)``).
title
    Text of the first Markdown ``# `` heading (leading ``# `` and surrounding
    backticks stripped); falls back to the filename stem.
date
    First ``\\d{4}-\\d{2}-\\d{2}`` match found in the *filename*, else ``""``.
description
    Prefers a ``> summary: ...`` blockquote or a ``**Summary:**`` line near the
    top; otherwise the first non-blank line after the first heading that is not
    itself a heading, a blockquote, or an HTML comment. Whitespace is collapsed
    and the result truncated to ~200 characters with an ellipsis.

Usage::

    conda run -n <env> python ~/.claude/tools/update_docs_lookup.py [--project-root /path/to/project]
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import defaultdict
from glob import glob
from pathlib import Path

from _lookup_common import already_current, atomic_write, parse_old_readme_files, print_change_summary

_HEADING_RE = re.compile(r"^#\s+(.*\S)\s*$")
_ANY_HEADING_RE = re.compile(r"^#{1,6}\s")
_DATE_RE = re.compile(r"\d{4}-\d{2}-\d{2}")
_SUMMARY_BLOCKQUOTE_RE = re.compile(r"^>\s*summary:\s*(.*\S)\s*$", re.IGNORECASE)
_SUMMARY_BOLD_RE = re.compile(r"^\*\*summary:?\*\*:?\s*(.*\S)\s*$", re.IGNORECASE)

_TOP_LEVEL_LABEL = "(top level)"
_DESC_MAX_CHARS = 200
# How many leading lines to scan when looking for an explicit summary marker.
_SUMMARY_SCAN_LINES = 15


# ---------------------------------------------------------------------------
# Metadata extraction
# ---------------------------------------------------------------------------

class DocEntry:
    """Derived metadata for a single ``docs/**/*.md`` file.

    Attributes
    ----------
    relpath : str
        POSIX path of the file relative to ``docs/`` (used for links + sort).
    name : str
        Filename (basename) of the file.
    category : str
        POSIX-relative directory under ``docs/``; ``""`` for a top-level file.
    title : str
        Display title (first ``# `` heading, or filename stem fallback).
    date : str
        ``YYYY-MM-DD`` extracted from the filename, or ``""``.
    description : str
        Collapsed, truncated one-line description.
    """

    __slots__ = ("relpath", "name", "category", "title", "date", "description")

    def __init__(
        self,
        relpath: str,
        name: str,
        category: str,
        title: str,
        date: str,
        description: str,
    ) -> None:
        self.relpath = relpath
        self.name = name
        self.category = category
        self.title = title
        self.date = date
        self.description = description


def _collapse(text: str) -> str:
    """Collapse all runs of whitespace to single spaces and strip."""
    return re.sub(r"\s+", " ", text).strip()


def _truncate(text: str, limit: int = _DESC_MAX_CHARS) -> str:
    """Truncate ``text`` to ``limit`` characters, appending an ellipsis."""
    if len(text) <= limit:
        return text
    return text[:limit].rstrip() + "…"


def _extract_title(lines: list[str], fallback: str) -> tuple[str, int]:
    """Return ``(title, heading_index)`` from the first ``# `` heading.

    Parameters
    ----------
    lines : list of str
        The file split into lines.
    fallback : str
        Title to use when no ``# `` heading is present (the filename stem).

    Returns
    -------
    tuple of (str, int)
        The derived title and the index of the heading line (``-1`` if none).
    """
    for i, line in enumerate(lines):
        m = _HEADING_RE.match(line)
        if m:
            return m.group(1).strip().strip("`").strip(), i
    return fallback, -1


def _extract_description(lines: list[str], heading_index: int) -> str:
    """Derive a one-line description for the file.

    An explicit ``> summary: ...`` or ``**Summary:** ...`` marker within the
    first few lines wins; otherwise the first substantive line after the first
    heading is used.

    Parameters
    ----------
    lines : list of str
        The file split into lines.
    heading_index : int
        Index of the first ``# `` heading (``-1`` if none).

    Returns
    -------
    str
        Collapsed, truncated description (possibly empty).
    """
    # Prefer an explicit summary marker near the top of the file.
    for line in lines[:_SUMMARY_SCAN_LINES]:
        m = _SUMMARY_BLOCKQUOTE_RE.match(line.strip())
        if m:
            return _truncate(_collapse(m.group(1)))
        m = _SUMMARY_BOLD_RE.match(line.strip())
        if m:
            return _truncate(_collapse(m.group(1)))

    # Fallback: first substantive line after the first heading.
    start = heading_index + 1 if heading_index >= 0 else 0
    for line in lines[start:]:
        stripped = line.strip()
        if not stripped:
            continue
        if _ANY_HEADING_RE.match(stripped):
            continue
        if stripped.startswith(">"):
            continue
        if stripped.startswith("<!--"):
            continue
        return _truncate(_collapse(stripped))
    return ""


def build_doc_entry(path: Path, docs_dir: Path) -> DocEntry:
    """Build a :class:`DocEntry` from a docs Markdown file.

    Parameters
    ----------
    path : Path
        Path to the ``.md`` file.
    docs_dir : Path
        The ``docs/`` root, used to compute relative paths.

    Returns
    -------
    DocEntry
        Derived metadata for the file.
    """
    rel = path.relative_to(docs_dir)
    relpath = rel.as_posix()
    category = rel.parent.as_posix()
    if category == ".":
        category = ""

    stem = path.stem
    text = path.read_text(encoding="utf-8")
    lines = text.splitlines()

    title, heading_index = _extract_title(lines, stem)
    description = _extract_description(lines, heading_index)

    date_match = _DATE_RE.search(path.name)
    date = date_match.group(0) if date_match else ""

    return DocEntry(
        relpath=relpath,
        name=path.name,
        category=category,
        title=title,
        date=date,
        description=description,
    )


# ---------------------------------------------------------------------------
# Table builder
# ---------------------------------------------------------------------------

def build_category_section(category: str, entries: list[DocEntry]) -> str:
    """Build one ``## <category>`` section with a File/Title/Date table.

    Parameters
    ----------
    category : str
        Category key (``""`` renders as ``(top level)``).
    entries : list of DocEntry
        Entries in this category (sorted by ``name`` by the caller).

    Returns
    -------
    str
        The rendered section (heading + table).
    """
    label = category if category else _TOP_LEVEL_LABEL
    lines = [
        f"## {label}",
        "",
        "| File | Title | Date |",
        "|------|-------|------|",
    ]
    for e in entries:
        title = e.title or e.name
        lines.append(f"| [{e.relpath}]({e.relpath}) | {title} | {e.date} |")
    return "\n".join(lines)


def build_content(entries: list[DocEntry]) -> str:
    """Assemble the full docs/README.md content string.

    Parameters
    ----------
    entries : list of DocEntry
        All discovered doc entries.

    Returns
    -------
    str
        Deterministic Markdown content.
    """
    by_category: dict[str, list[DocEntry]] = defaultdict(list)
    for e in entries:
        by_category[e.category].append(e)

    n_categories = len(by_category)
    sorted_categories = sorted(by_category.keys(), key=str.lower)

    sections = []
    for category in sorted_categories:
        cat_entries = sorted(by_category[category], key=lambda e: e.name)
        sections.append(build_category_section(category, cat_entries))

    body = "\n\n".join(sections)

    content = (
        "<!-- AUTO-GENERATED by ~/.claude/tools/update_docs_lookup.py — do not edit manually -->\n"
        "# docs/ — Documentation Reference\n"
        "\n"
        "Lookup table for all documentation files in this directory, grouped by "
        "sub-directory. Titles and descriptions are derived from each file's first "
        "heading; dates from the filename.\n"
        "\n"
        f"**Stats:** {len(entries)} files across {n_categories} categories\n"
        "\n"
        f"{body}\n"
    )
    return content


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main() -> int:
    """Walk docs/, derive metadata, and write docs/README.md.

    Returns
    -------
    int
        Exit code: 0 on success, 1 if no doc files were found.
    """
    parser = argparse.ArgumentParser(
        description="Regenerate docs/README.md from the docs/ Markdown tree.",
    )
    parser.add_argument(
        "--project-root",
        type=Path,
        default=Path.cwd(),
        help="Project root directory (default: current working directory)",
    )
    args = parser.parse_args()

    docs_dir = args.project_root.resolve() / "docs"
    if not docs_dir.is_dir():
        sys.exit(f"ERROR: {docs_dir} is not a directory")

    pattern = str(docs_dir / "**" / "*.md")
    md_files = sorted(glob(pattern, recursive=True))

    entries: list[DocEntry] = []
    for path_str in md_files:
        path = Path(path_str)
        if path.name == "README.md":
            continue
        entries.append(build_doc_entry(path, docs_dir))

    if not entries:
        print("ERROR: No docs/*.md files found.", file=sys.stderr)
        return 1

    content = build_content(entries)

    readme_path = docs_dir / "README.md"
    n_categories = len({e.category for e in entries})

    if already_current(readme_path, content):
        print(
            f"docs/README.md is already up to date "
            f"({len(entries)} files across {n_categories} categories)"
        )
        return 0

    old_files = (
        parse_old_readme_files(readme_path.read_text(encoding="utf-8"))
        if readme_path.exists()
        else set()
    )

    atomic_write(readme_path, content)

    print(
        f"Updated docs/README.md: {len(entries)} files across {n_categories} categories"
    )

    new_files = {e.relpath for e in entries}
    print_change_summary(old_files, new_files)

    return 0


if __name__ == "__main__":
    sys.exit(main())
