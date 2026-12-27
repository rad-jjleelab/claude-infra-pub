#!/usr/bin/env python
"""Shared, doc-vs-spec-agnostic plumbing for the lookup-table generators.

Both ``update_specs_lookup.py`` (frontmatter-driven ``specs/README.md``) and
``update_docs_lookup.py`` (heading-driven ``docs/README.md``) import the
generic helpers defined here so the atomic-write, up-to-date short-circuit,
change-summary, and old-README parsing logic lives in exactly one place (DRY).

This module has no side effects at import time and no dependencies beyond the
standard library.
"""

from __future__ import annotations

import os
import re
import tempfile
from pathlib import Path

# Matches a File Summary table row of the form ``| [name](link) | ...``.
_FILE_ROW_RE = re.compile(r"^\| \[([^\]]+)\]\(")


# ---------------------------------------------------------------------------
# Atomic write / up-to-date short-circuit
# ---------------------------------------------------------------------------

def atomic_write(path: Path, content: str) -> None:
    """Write ``content`` to ``path`` atomically.

    Creates a temporary file in the same directory as ``path`` (so the final
    rename stays on one filesystem) and then ``os.rename`` over the target.

    Parameters
    ----------
    path : Path
        Destination file path.
    content : str
        UTF-8 text to write.
    """
    directory = path.parent
    fd, tmp_path = tempfile.mkstemp(dir=directory, suffix=".md.tmp", prefix=".README")
    try:
        os.write(fd, content.encode("utf-8"))
        os.close(fd)
        os.rename(tmp_path, path)
    except Exception:
        os.close(fd)
        os.unlink(tmp_path)
        raise


def already_current(path: Path, content: str) -> bool:
    """Return ``True`` if ``path`` exists and its content equals ``content``.

    Parameters
    ----------
    path : Path
        Candidate output file.
    content : str
        The content that would be written.

    Returns
    -------
    bool
        ``True`` when a regeneration would be a no-op.
    """
    if not path.exists():
        return False
    return path.read_text(encoding="utf-8") == content


# ---------------------------------------------------------------------------
# Old-README parsing
# ---------------------------------------------------------------------------

def parse_old_readme_files(text: str) -> set[str]:
    """Extract linked file names from any ``| [name](...)`` table rows.

    This is the generic "File Summary" file-name extraction: every Markdown
    table row whose first cell is a link ``[name](...)`` contributes ``name``.
    It is section-agnostic, so callers that only care about the set of listed
    files (e.g. the docs generator, whose tables are grouped by category) can
    use it directly.

    Parameters
    ----------
    text : str
        The full text of an existing README.md.

    Returns
    -------
    set of str
        The linked file names found in table rows.
    """
    files: set[str] = set()
    for line in text.splitlines():
        m = _FILE_ROW_RE.match(line)
        if m:
            files.add(m.group(1))
    return files


# ---------------------------------------------------------------------------
# Change summary
# ---------------------------------------------------------------------------

def print_change_summary(
    old_files: set[str],
    new_files: set[str],
    *,
    old_keywords: set[str] | None = None,
    new_keywords: set[str] | None = None,
    old_topics: set[str] | None = None,
    new_topics: set[str] | None = None,
    keyword_label: str = "keywords",
    topic_label: str = "topics",
) -> None:
    """Print a structured change summary (files, and optional keywords/topics).

    The files delta is always printed. Keyword and topic deltas are printed
    only when their respective ``old_``/``new_`` set pairs are provided, so the
    same helper serves the specs generator (files + keywords + topics) and the
    docs generator (files only).

    Parameters
    ----------
    old_files, new_files : set of str
        File-name sets before and after regeneration.
    old_keywords, new_keywords : set of str, optional
        Keyword sets before and after. Both must be given to print the delta.
    old_topics, new_topics : set of str, optional
        Topic sets before and after. Both must be given to print the delta.
    keyword_label, topic_label : str
        Human-readable labels for the keyword/topic delta lines.
    """
    lines: list[str] = ["Changes:"]

    added_files = sorted(new_files - old_files)
    removed_files = sorted(old_files - new_files)
    if added_files:
        lines.append(f"  Added files: {', '.join(added_files)}")
    if removed_files:
        lines.append(f"  Removed files: {', '.join(removed_files)}")
    if not added_files and not removed_files:
        lines.append("  Files unchanged")

    if old_keywords is not None and new_keywords is not None:
        def _kw_key(s: str) -> str:
            return s.strip("`").lower()

        added_kw = sorted(new_keywords - old_keywords, key=_kw_key)
        removed_kw = sorted(old_keywords - new_keywords, key=_kw_key)
        if added_kw:
            preview = ", ".join(added_kw[:20])
            suffix = ", ..." if len(added_kw) > 20 else ""
            lines.append(f"  New {keyword_label} (+{len(added_kw)}): {preview}{suffix}")
        if removed_kw:
            preview = ", ".join(removed_kw[:20])
            suffix = ", ..." if len(removed_kw) > 20 else ""
            lines.append(f"  Removed {keyword_label} (-{len(removed_kw)}): {preview}{suffix}")
        if not added_kw and not removed_kw:
            lines.append(f"  {keyword_label.capitalize()} unchanged")

    if old_topics is not None and new_topics is not None:
        added_topics = sorted(new_topics - old_topics)
        removed_topics = sorted(old_topics - new_topics)
        if added_topics:
            lines.append(f"  New {topic_label}: {', '.join(added_topics)}")
        if removed_topics:
            lines.append(f"  Removed {topic_label}: {', '.join(removed_topics)}")
        if not added_topics and not removed_topics:
            lines.append(f"  {topic_label.capitalize()} unchanged")

    print("\n".join(lines))
