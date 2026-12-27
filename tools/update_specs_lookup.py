#!/usr/bin/env python
"""Regenerate specs/README.md from YAML frontmatter in spec files.

Parses ``title``, ``description``, ``keywords``, ``code_keywords``,
``status``, ``completion``, ``spec_type``, ``about``, and ``related_specs`` from the YAML
frontmatter block at the top of each ``specs/*.md`` file (excluding
``README.md``), then writes a deterministic lookup table to ``specs/README.md``.

Project-specific configuration (controlled vocabulary, relation types, enum
values) is loaded from ``specs/spec_config.yaml`` in the target project.

Usage::

    conda run -n <env> python ~/.claude/tools/update_specs_lookup.py [--project-root /path/to/project]
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import defaultdict
from glob import glob
from pathlib import Path

from _lookup_common import already_current, atomic_write, print_change_summary

try:
    import yaml
except ImportError:
    sys.exit(
        "Missing dependency: pyyaml. "
        "Install it in the project's conda env: conda install pyyaml"
    )

try:
    from pydantic import BaseModel, ValidationError, field_validator
except ImportError:
    sys.exit(
        "Missing dependency: pydantic. "
        "Install it in the project's conda env: conda install pydantic"
    )

_FRONTMATTER_RE = re.compile(r"\A---\n(.+?\n)---\n", re.DOTALL)
_FILE_ROW_RE = re.compile(r"^\| \[([^\]]+)\]\(")
_KEYWORD_ROW_RE = re.compile(r"^\| (.+?) \|")


# ---------------------------------------------------------------------------
# Project configuration
# ---------------------------------------------------------------------------

class SpecConfig(BaseModel):
    """Project-specific configuration loaded from specs/spec_config.yaml."""

    conda_env: str
    recursive: bool = False
    about_terms: list[str] = []
    relation_types: list[str] = [
        "depends_on", "reviews", "reviewed_by", "superseded_by",
    ]
    status_values: list[str] = [
        "draft", "active", "deprecated", "superseded", "complete",
    ]
    completion_values: list[str] = [
        "spec-only", "partial", "complete",
    ]
    spec_type_values: list[str] = [
        "implementation", "reference", "review", "plan", "convention",
    ]


def load_config(specs_dir: Path) -> SpecConfig:
    """Load and validate specs/spec_config.yaml.

    Parameters
    ----------
    specs_dir : Path
        Path to the specs/ directory.

    Returns
    -------
    SpecConfig
        Validated project configuration.

    Raises
    ------
    SystemExit
        If the config file is missing or invalid.
    """
    config_path = specs_dir / "spec_config.yaml"
    if not config_path.exists():
        sys.exit(
            f"ERROR: {config_path} not found.\n"
            "Run the bootstrap script to create it:\n"
            "  python cortical-notebooks/scripts/bootstrap_specs_lookup.py "
            "--project-root <project> --conda-env <env>"
        )
    with open(config_path, encoding="utf-8") as f:
        raw = yaml.safe_load(f)
    if not isinstance(raw, dict):
        sys.exit(f"ERROR: {config_path} must be a YAML mapping, got {type(raw).__name__}")
    try:
        return SpecConfig.model_validate(raw)
    except ValidationError as e:
        sys.exit(f"ERROR: Invalid {config_path}:\n{e}")


# ---------------------------------------------------------------------------
# Spec frontmatter model
# ---------------------------------------------------------------------------

class SpecFrontmatter(BaseModel):
    """Validated frontmatter for a spec file.

    Enum fields use runtime validation against SpecConfig values passed
    via Pydantic's ``context`` parameter.
    """

    title: str
    description: str = ""
    keywords: list[str] = []
    code_keywords: list[str] = []
    status: str = "active"
    completion: str = "spec-only"
    spec_type: str = "implementation"
    about: list[str] = []
    related_specs: list[dict[str, str]] = []

    @field_validator("status")
    @classmethod
    def _check_status(cls, v: str, info) -> str:
        ctx = info.context or {}
        allowed = ctx.get("status_values")
        if allowed and v not in allowed:
            raise ValueError(f"Invalid status '{v}', must be one of {allowed}")
        return v

    @field_validator("completion")
    @classmethod
    def _check_completion(cls, v: str, info) -> str:
        ctx = info.context or {}
        allowed = ctx.get("completion_values")
        if allowed and v not in allowed:
            raise ValueError(f"Invalid completion '{v}', must be one of {allowed}")
        return v

    @field_validator("spec_type")
    @classmethod
    def _check_spec_type(cls, v: str, info) -> str:
        ctx = info.context or {}
        allowed = ctx.get("spec_type_values")
        if allowed and v not in allowed:
            raise ValueError(f"Invalid spec_type '{v}', must be one of {allowed}")
        return v

    @field_validator("related_specs", mode="before")
    @classmethod
    def _validate_related_specs(cls, v: list, info) -> list[dict[str, str]]:
        ctx = info.context or {}
        valid_relations = set(ctx.get("relation_types", [
            "depends_on", "reviews", "reviewed_by", "superseded_by",
        ]))
        for item in v:
            if not isinstance(item, dict) or len(item) != 1:
                raise ValueError(
                    f"Each related_specs entry must be a single-key mapping, got: {item}"
                )
            relation = next(iter(item))
            if relation not in valid_relations:
                raise ValueError(
                    f"Invalid relation '{relation}', must be one of {valid_relations}"
                )
        return v


# ---------------------------------------------------------------------------
# Frontmatter parsing
# ---------------------------------------------------------------------------

def parse_frontmatter(
    path: Path,
    config: SpecConfig,
) -> tuple[SpecFrontmatter | None, list[str]]:
    """Extract and validate YAML frontmatter from a markdown file.

    Parameters
    ----------
    path : Path
        Path to a markdown file.
    config : SpecConfig
        Project configuration for vocabulary validation.

    Returns
    -------
    tuple of (SpecFrontmatter or None, list of str)
        Validated frontmatter model and any warnings.
    """
    warnings: list[str] = []
    text = path.read_text(encoding="utf-8")
    m = _FRONTMATTER_RE.match(text)
    if m is None:
        return None, [f"WARNING: {path.name} — no YAML frontmatter found, skipping"]

    raw = yaml.safe_load(m.group(1))
    if not isinstance(raw, dict):
        return None, [f"WARNING: {path.name} — frontmatter is not a mapping, skipping"]

    missing = [f for f in ("title", "description") if f not in raw]
    if missing:
        warnings.append(f"WARNING: {path.name} — missing fields: {', '.join(missing)}")

    context = {
        "status_values": config.status_values,
        "completion_values": config.completion_values,
        "spec_type_values": config.spec_type_values,
        "relation_types": config.relation_types,
    }
    try:
        fm = SpecFrontmatter.model_validate(raw, context=context)
    except Exception as e:
        return None, [f"WARNING: {path.name} — validation error: {e}"]

    # Warn on about terms not in controlled vocabulary (skip if vocabulary is empty)
    if config.about_terms:
        valid_terms = set(config.about_terms)
        for term in fm.about:
            if term not in valid_terms:
                warnings.append(
                    f"WARNING: {path.name} — about term '{term}' not in controlled vocabulary"
                )

    return fm, warnings


def _validate_related_spec_targets(
    specs: list[tuple[str, SpecFrontmatter]],
) -> list[str]:
    """Warn on related_specs referencing nonexistent files."""
    known = {fname for fname, _ in specs}
    warnings: list[str] = []
    for fname, fm in specs:
        for entry in fm.related_specs:
            target = next(iter(entry.values()))
            if "/" in target:
                continue  # cross-project reference (e.g., "analytic_signal_sst/SPEC-03.md")
            if target not in known:
                warnings.append(
                    f"WARNING: {fname} — related_specs references unknown file: {target}"
                )
    return warnings


# ---------------------------------------------------------------------------
# Markdown table builders
# ---------------------------------------------------------------------------

#: Max characters kept from each spec ``description`` in the File Summary table.
#: The full abstracts made ``specs/README.md`` ~200k tokens — too large to read
#: whole and a poor retrieval front-end. The table is a *locator*: a one-line hint
#: plus the path is enough; open the spec for the full abstract.
DESCRIPTION_MAX_CHARS = 200


def _summarize_description(description: str, max_chars: int = DESCRIPTION_MAX_CHARS) -> str:
    """Collapse a spec ``description`` to a single-line, table-safe locator hint.

    Collapses all internal whitespace (incl. the embedded newlines that otherwise
    break a row across physical lines), escapes the ``|`` cell delimiter, and
    hard-truncates on a word boundary with an ellipsis. Deterministic.
    """
    text = " ".join(description.split()).replace("|", "\\|")
    if len(text) <= max_chars:
        return text
    truncated = text[:max_chars].rsplit(" ", 1)[0].rstrip(" ,;:—-")
    return f"{truncated}…"


def build_file_summary_table(specs: list[tuple[str, SpecFrontmatter]]) -> str:
    """Build the File Summary markdown table with Status and Type columns."""
    lines = [
        "| File | Title | Status | Completion | Type | Description |",
        "|------|-------|--------|------------|------|-------------|",
    ]
    for fname, fm in specs:
        title = fm.title or fname
        lines.append(
            f"| [{fname}]({fname}) | {title} | {fm.status} | {fm.completion} "
            f"| {fm.spec_type} | {_summarize_description(fm.description)} |"
        )
    return "\n".join(lines)


def build_topic_index_table(specs: list[tuple[str, SpecFrontmatter]]) -> str:
    """Build the Topic Index table from ``about`` fields."""
    topic_map: dict[str, list[str]] = defaultdict(list)
    for fname, fm in specs:
        for term in fm.about:
            topic_map[term].append(fname)

    if not topic_map:
        return "_No specs have `about` topics yet._"

    sorted_topics = sorted(topic_map.keys(), key=str.lower)
    lines = [
        "| Topic | Spec file(s) |",
        "|-------|-------------|",
    ]
    for topic in sorted_topics:
        files = topic_map[topic]
        links = ", ".join(f"[{f}]({f})" for f in files)
        lines.append(f"| {topic} | {links} |")
    return "\n".join(lines)


def build_relationship_table(specs: list[tuple[str, SpecFrontmatter]]) -> str:
    """Build the Spec Relationships table from ``related_specs`` fields."""
    rows: list[tuple[str, str, str]] = []
    for fname, fm in specs:
        for entry in fm.related_specs:
            relation = next(iter(entry))
            target = entry[relation]
            rows.append((fname, relation.replace("_", " "), target))

    if not rows:
        return "_No inter-spec relationships declared yet._"

    lines = [
        "| Spec | Relation | Target |",
        "|------|----------|--------|",
    ]
    for spec, relation, target in rows:
        lines.append(f"| [{spec}]({spec}) | {relation} | [{target}]({target}) |")
    return "\n".join(lines)


def build_keyword_index_table(specs: list[tuple[str, SpecFrontmatter]]) -> str:
    """Build the Keyword Index markdown table.

    Merges ``keywords`` (plain text) and ``code_keywords`` (backtick-wrapped)
    from each spec file, then sorts case-insensitively by the raw keyword text
    (stripping backticks for sort key).
    """
    index: dict[str, list[str]] = {}

    for fname, fm in specs:
        for kw in fm.keywords:
            index.setdefault(kw, []).append(fname)
        for kw in fm.code_keywords:
            display = f"`{kw}`"
            index.setdefault(display, []).append(fname)

    def sort_key(keyword: str) -> str:
        return keyword.strip("`").lower()

    sorted_keywords = sorted(index.keys(), key=sort_key)

    lines = [
        "| Keyword | Spec file(s) |",
        "|---------|-------------|",
    ]
    for kw in sorted_keywords:
        files = index[kw]
        links = ", ".join(f"[{f}]({f})" for f in files)
        lines.append(f"| {kw} | {links} |")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Change detection
# ---------------------------------------------------------------------------

def _parse_old_readme(
    text: str,
    files: set[str],
    keywords: set[str],
    topics: set[str],
) -> None:
    """Extract file names, keywords, and topics from an existing README.md."""
    section = ""
    for line in text.splitlines():
        if line.startswith("## "):
            section = line
            continue
        if not line.startswith("| ") or line.startswith("| -") or line.startswith("|--"):
            continue
        if "File Summary" in section:
            m = _FILE_ROW_RE.match(line)
            if m:
                files.add(m.group(1))
        elif "Keyword Index" in section:
            m = _KEYWORD_ROW_RE.match(line)
            if m:
                kw = m.group(1).strip()
                if kw not in ("Keyword", "---"):
                    keywords.add(kw)
        elif "Topic Index" in section:
            m = _KEYWORD_ROW_RE.match(line)
            if m:
                topic = m.group(1).strip()
                if topic not in ("Topic", "---"):
                    topics.add(topic)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main() -> int:
    """Parse all spec files and write specs/README.md.

    Returns
    -------
    int
        Exit code: 0 on success, 1 if no spec files have valid frontmatter.
    """
    parser = argparse.ArgumentParser(
        description="Regenerate specs/README.md from YAML frontmatter in spec files.",
    )
    parser.add_argument(
        "--project-root",
        type=Path,
        default=Path.cwd(),
        help="Project root directory (default: current working directory)",
    )
    parser.add_argument(
        "--allow-dropped",
        action="store_true",
        help=(
            "Regenerate even if some specs fail validation and are omitted from the "
            "table. Default is to REFUSE (exit 2), because a silently dropped spec is "
            "invisible to the keyword search readers rely on."
        ),
    )
    args = parser.parse_args()
    allow_dropped = args.allow_dropped

    specs_dir = args.project_root.resolve() / "specs"
    if not specs_dir.is_dir():
        sys.exit(f"ERROR: {specs_dir} is not a directory")

    config = load_config(specs_dir)

    # Discover spec files
    if config.recursive:
        pattern = str(specs_dir / "**" / "*.md")
        md_files = sorted(glob(pattern, recursive=True))
    else:
        pattern = str(specs_dir / "*.md")
        md_files = sorted(glob(pattern))

    specs: list[tuple[str, SpecFrontmatter]] = []
    all_warnings: list[str] = []
    dropped: list[tuple[str, str]] = []

    for path_str in md_files:
        path = Path(path_str)
        if path.name == "README.md":
            continue
        if path.name == "spec_config.yaml":
            continue

        fm, warnings = parse_frontmatter(path, config)
        all_warnings.extend(warnings)
        if fm is not None:
            # Use relative path from specs_dir for display name
            display_name = str(path.relative_to(specs_dir))
            specs.append((display_name, fm))
        else:
            # DROPPED — tracked separately from the warning stream. A dropped spec is
            # INVISIBLE to specs/README.md, and CLAUDE.md tells sessions to grep that
            # table, so an unindexed spec is operationally a spec that does not exist:
            # a session greps, finds nothing, and concludes nothing governs.
            #
            # Measured 2026-08-15 on analytic_signal_sst: 18 specs were being dropped
            # this way — among them SPEC_coi_calibration.md, which holds the R-HOLDOUT-1
            # prohibition on writing 462unseen, and SPEC_development_workflow.md itself.
            # Each was reported as one WARNING among dozens and the run exited 0.
            reason = next(
                (w.split("—", 1)[1].strip() for w in warnings if "—" in w),
                "failed validation",
            )
            dropped.append((str(path.relative_to(specs_dir)), reason))

    # Validate cross-references
    all_warnings.extend(_validate_related_spec_targets(specs))

    for w in all_warnings:
        print(w, file=sys.stderr)

    if dropped:
        print("", file=sys.stderr)
        print("=" * 72, file=sys.stderr)
        print(
            f"DROPPED {len(dropped)} SPEC(S) — absent from specs/README.md entirely:",
            file=sys.stderr,
        )
        for name, reason in dropped:
            print(f"  DROPPED: {name}", file=sys.stderr)
            print(f"           {reason}", file=sys.stderr)
        print("", file=sys.stderr)
        print(
            "A spec missing from the index is one a keyword search cannot find, so a\n"
            "reader concludes nothing governs. Fix the frontmatter, or extend the\n"
            "controlled vocabulary in specs/spec_config.yaml if the value is a real\n"
            "document class. Re-run with --allow-dropped ONLY to regenerate anyway.",
            file=sys.stderr,
        )
        print("=" * 72, file=sys.stderr)
        if not allow_dropped:
            return 2

    if not specs:
        print("ERROR: No spec files with valid frontmatter found.", file=sys.stderr)
        return 1

    # Count keywords and topics
    all_keywords: set[str] = set()
    all_topics: set[str] = set()
    type_counts: dict[str, int] = defaultdict(int)
    for _, fm in specs:
        for kw in fm.keywords:
            all_keywords.add(kw)
        for kw in fm.code_keywords:
            all_keywords.add(f"`{kw}`")
        for t in fm.about:
            all_topics.add(t)
        type_counts[fm.spec_type] += 1

    file_table = build_file_summary_table(specs)
    topic_table = build_topic_index_table(specs)
    relationship_table = build_relationship_table(specs)
    keyword_table = build_keyword_index_table(specs)

    type_summary = ", ".join(f"{count} {typ}" for typ, count in sorted(type_counts.items()))

    content = (
        "<!-- AUTO-GENERATED by ~/.claude/tools/update_specs_lookup.py — do not edit manually -->\n"
        "# specs/ — Specification Reference\n"
        "\n"
        "Lookup table for all specification documents in this directory. "
        "Use the keyword index to locate the right spec by topic.\n"
        "\n"
        f"**Stats:** {len(specs)} files ({type_summary}), "
        f"{len(all_topics)} topics, {len(all_keywords)} keywords\n"
        "\n"
        "## File Summary\n"
        "\n"
        f"{file_table}\n"
        "\n"
        "## Topic Index\n"
        "\n"
        f"{topic_table}\n"
        "\n"
        "## Spec Relationships\n"
        "\n"
        f"{relationship_table}\n"
        "\n"
        "## Keyword Index\n"
        "\n"
        f"{keyword_table}\n"
    )

    # Read existing README.md for change detection
    readme_path = specs_dir / "README.md"

    if already_current(readme_path, content):
        print(
            f"specs/README.md is already up to date "
            f"({len(specs)} files, {len(all_topics)} topics, {len(all_keywords)} keywords)"
        )
        return 0

    old_content = readme_path.read_text(encoding="utf-8") if readme_path.exists() else None

    # Extract old file names and keywords for diff
    old_files: set[str] = set()
    old_keywords: set[str] = set()
    old_topics: set[str] = set()
    if old_content is not None:
        _parse_old_readme(old_content, old_files, old_keywords, old_topics)

    # Atomic write: tempfile in same directory, then rename
    atomic_write(readme_path, content)

    print(
        f"Updated specs/README.md: {len(specs)} files, "
        f"{len(all_topics)} topics, {len(all_keywords)} keywords"
    )

    # Print change summary
    new_files = {fname for fname, _ in specs}
    print_change_summary(
        old_files,
        new_files,
        old_keywords=old_keywords,
        new_keywords=all_keywords,
        old_topics=old_topics,
        new_topics=all_topics,
    )

    return 0


if __name__ == "__main__":
    sys.exit(main())
