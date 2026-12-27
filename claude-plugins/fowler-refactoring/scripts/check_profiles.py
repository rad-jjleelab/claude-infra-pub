"""Validate refactor profiles against ``reference/domain-profile.schema.md``.

Profiles are project data (``<project>/.claude/refactor-profiles/*.md``); the plugin is
tooling. This script is the one place the schema is executable, so the plugin's own suite
(for the built-in ``profiles/``) and every consuming project (for its own profiles) run the
same checks instead of each keeping a copy.

Usage
-----
    python check_profiles.py <project_root>          # checks <root>/.claude/refactor-profiles
    python check_profiles.py --profiles-dir <dir>    # checks <dir>, no invariant-skill lookup

Exit status is 0 when every profile is valid, 1 otherwise (problems on stderr). A missing
profiles directory is a problem unless --allow-absent is given. The optional metric sections
and ``deny_paths`` key are checked by ``smell_metrics.parse_profile``, which owns the metric
names. Standard library only.
"""

from __future__ import annotations

import argparse
import importlib.util
import re
import sys
from pathlib import Path
from types import ModuleType

_FRONTMATTER = re.compile(r"\A---\s*\n(.*?)\n---\s*\n", re.DOTALL)
_SYMBOL = r"`[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*`"
_NO_SKILL = {"", "none", "~", "null"}
_SYMBOL_LIST = re.compile(rf"{_SYMBOL}(?:\s*,\s*{_SYMBOL})*")
_SUBSTRING_LIST = re.compile(r"`[^`|]+`(\s*,\s*`[^`|]+`)*")
_IDS = re.compile(r"[^\s,|]+(?:\s*,\s*[^\s,|]+)*")
_PLACEHOLDER = re.compile(r"\*\(none\b[^)]*\)\*")
_META = re.compile(r"(≥|>=)\s*\d+ other rows? fired|no other rows? fired")
_RULE_CELL = re.compile(r":?-{3,}:?")
_COVERAGE = {"PIN", "PROP", "BOTH", "MISSING"}
_SECTIONS = ("Coverage checklist", "Not smells — intentional design", "Tolerances")


def frontmatter(path: Path) -> dict[str, str]:
    """Parse a Markdown file's YAML frontmatter; see :func:`parse_frontmatter`."""
    return parse_frontmatter(path.read_text(encoding="utf-8"))


def parse_frontmatter(text: str) -> dict[str, str]:
    """Parse Markdown text's YAML frontmatter into a flat ``str -> str`` mapping.

    A deliberately small parser: these files carry only scalar keys and the occasional
    folded ``>`` block, so a YAML dependency would buy nothing.

    Parameters
    ----------
    text : str
        Markdown whose leading ``---`` fenced block is parsed.

    Returns
    -------
    dict[str, str]
        Key/value pairs; empty when the text has no frontmatter block.
    """
    match = _FRONTMATTER.match(text)
    if match is None:
        return {}
    fields: dict[str, str] = {}
    key: str | None = None
    for raw in match.group(1).splitlines():
        if not raw.strip():
            continue
        if raw[:1] not in (" ", "\t") and ":" in raw:
            key, _, value = raw.partition(":")
            key = key.strip()
            fields[key] = value.strip().lstrip(">").strip()
        elif key is not None:
            fields[key] = f"{fields[key]} {raw.strip()}".strip()
    return fields


def frontmatter_problems(profile: Path, skills_root: Path | None) -> list[str]:
    """Problems in one profile's frontmatter.

    Parameters
    ----------
    profile : Path
        The profile file.
    skills_root : Path or None
        Directory holding the project's skills (``<project>/.claude/skills``). ``None``
        means the profile has no project around it (the plugin's built-in profiles), in
        which case naming an ``invariant_skill`` at all is a problem.

    Returns
    -------
    list[str]
        One message per problem; empty when the frontmatter is valid.
    """
    fields = frontmatter(profile)
    if not fields:
        return [f"{profile.name}: no YAML frontmatter"]
    problems: list[str] = []
    if fields.get("profile") != profile.stem:
        problems.append(
            f"{profile.name}: profile {fields.get('profile')!r} != filename stem "
            f"{profile.stem!r}"
        )
    if fields.get("property_tests") not in ("true", "false"):
        problems.append(
            f"{profile.name}: property_tests {fields.get('property_tests')!r} must be "
            "'true' or 'false'"
        )
    skill = fields.get("invariant_skill", "").strip()
    if skill.lower() not in _NO_SKILL:
        if skills_root is None:
            problems.append(
                f"{profile.name}: invariant_skill {skill!r} named, but a built-in profile "
                "has no project skills to resolve it against"
            )
        elif not (skills_root / skill / "SKILL.md").is_file():
            problems.append(
                f"{profile.name}: invariant_skill {skill!r} resolves to no "
                f"{skills_root.name}/{skill}/SKILL.md"
            )
    return problems


def section_table(text: str, title: str, header: str) -> tuple[list[list[str]], list[str]]:
    """Split one ``## <title>`` section into piped data rows and non-row lines.

    Parameters
    ----------
    text : str
        The profile's Markdown.
    title : str
        Section heading without ``## ``, compared without regard to case.
    header : str
        First cell of the header row, which is skipped like the separator row.

    Returns
    -------
    tuple[list[list[str]], list[str]]
        The cells of every piped data row, and every other non-blank line that is not the
        ``*(none ...)*`` placeholder. A pipeless GFM table, a bullet list or a paragraph lands
        in the second list: readers take only piped rows, so such content would silently
        never apply.
    """
    rows, stray = section_lines(text, title, header)
    lines = text.splitlines()
    return [cells for _, cells in rows], [lines[n - 1].strip() for n in stray]


def section_lines(text: str, title: str, header: str
                  ) -> tuple[list[tuple[int, list[str]]], list[int]]:
    """``section_table`` by line number: (number, cells) per data row, and stray line numbers.

    For a reader that must name a line without quoting it (``smell_metrics.py`` reading a
    project profile).
    """
    rows: list[tuple[int, list[str]]] = []
    stray: list[int] = []
    in_section = False
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.strip()
        if line.startswith("## "):
            in_section = line[3:].strip().lower() == title.lower()
            continue
        if not in_section or not line or _PLACEHOLDER.fullmatch(line):
            continue
        if not (line.startswith("|") and line.endswith("|")):
            stray.append(number)
            continue
        cells = [c.strip() for c in line.strip("|").split("|")]
        if all(_RULE_CELL.fullmatch(c) for c in cells) or cells[0].lower() == header:
            continue
        rows.append((number, cells))
    return rows, stray


def _checklist_lines(profile: Path) -> tuple[list[list[str]], list[str]]:
    """Split the ``## Coverage checklist`` section into data rows and non-row lines."""
    return section_table(profile.read_text(encoding="utf-8"), "coverage checklist",
                         "target symbol")


def _trigger_ok(trigger: str) -> bool:
    """Whether a trigger cell is one of the three recognised forms."""
    if trigger.startswith("pattern:"):
        return bool(_SUBSTRING_LIST.fullmatch(trigger[len("pattern:"):].strip()))
    if trigger.startswith("meta:"):
        return bool(_META.fullmatch(trigger[len("meta:"):].strip()))
    return bool(_SYMBOL_LIST.fullmatch(trigger))


def dead_rows(profile: Path) -> list[str]:
    """Checklist rows that are malformed or can never fire, for any target.

    Scans every line of the ``## Coverage checklist`` section. Only blank lines, the
    ``*(none ...)*`` placeholder and piped table rows (``| ... |``) are allowed. A row fires on
    backticked dotted identifiers, ``pattern:`` plus backticked substrings, or ``meta:`` plus
    ``>=N other rows fired`` / ``no other row fired``; its invariant-ID cell is one or more
    comma-separated tokens without spaces; its coverage is PIN, PROP, BOTH or MISSING.
    Anything else is prose: its invariants are silently never requested, and the session
    reports "no invariant needed here". That is the false-negative arm, and it does not
    announce itself.

    Limit: symbols are not resolved against the project's source, so a row naming a symbol
    since renamed still passes; that needs the project, not the profile.

    Parameters
    ----------
    profile : Path
        The profile file.

    Returns
    -------
    list[str]
        One message per bad row.
    """
    rows, stray = _checklist_lines(profile)
    bad = [
        f"{profile.name}: checklist line {line[:60]!r} is not a piped table row "
        "('| trigger | IDs | coverage |') or the '*(none ...)*' placeholder"
        for line in stray
    ]
    for cells in rows:
        label = f"{profile.name}: row {' | '.join(cells)[:60]!r}"
        if len(cells) < 3:
            bad.append(f"{label}: needs 3 cells (trigger, invariant IDs, coverage)")
        elif not _trigger_ok(cells[0]):
            bad.append(f"{profile.name}: row can never fire: {cells[1][:28]} <- {cells[0][:44]}")
        elif not cells[1]:
            bad.append(f"{label}: empty invariant IDs")
        elif not _IDS.fullmatch(cells[1]):
            bad.append(f"{label}: invariant IDs {cells[1][:40]!r} must be comma-separated "
                       "tokens without spaces")
        elif cells[2] not in _COVERAGE:
            bad.append(f"{label}: coverage {cells[2]!r} not one of {sorted(_COVERAGE)}")
    return bad


def section_problems(profile: Path) -> list[str]:
    """Required body sections that are absent from a profile."""
    text = profile.read_text(encoding="utf-8")
    return [
        f"{profile.name}: missing section '## {name}'"
        for name in _SECTIONS
        if not re.search(rf"^## {re.escape(name)}\s*$", text, re.MULTILINE)
    ]


def _smell_metrics() -> ModuleType:
    """Import ``smell_metrics.py`` from this directory; it owns the metric names.

    Imported on first use, not at load: ``smell_metrics`` imports this module at load.
    """
    key = "_fowler_smell_metrics"
    if key not in sys.modules:
        spec = importlib.util.spec_from_file_location(
            key, Path(__file__).with_name("smell_metrics.py"))
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        sys.modules[key] = module
        spec.loader.exec_module(module)
    return sys.modules[key]


def metric_problems(profile: Path) -> list[str]:
    """Problems in the optional ``## Smell thresholds`` and ``## Metric exemptions``
    sections and the optional ``deny_paths`` key, as ``smell_metrics.py`` reads them."""
    _, problems = _smell_metrics().parse_profile(profile.read_text(encoding="utf-8"))
    return [f"{profile.name}: {problem}" for problem in problems]


def check_profiles_dir(profiles_dir: Path, skills_root: Path | None = None) -> list[str]:
    """Every problem in every ``*.md`` profile of a directory.

    Parameters
    ----------
    profiles_dir : Path
        Directory of profiles. An absent directory is valid: a project need not define any.
    skills_root : Path or None
        See :func:`frontmatter_problems`.

    Returns
    -------
    list[str]
        One message per problem; empty when all profiles are valid.
    """
    problems: list[str] = []
    for profile in sorted(profiles_dir.glob("*.md")):
        problems += frontmatter_problems(profile, skills_root)
        problems += dead_rows(profile)
        problems += section_problems(profile)
        problems += metric_problems(profile)
    return problems


def main(argv: list[str]) -> int:
    """Command-line entry point; returns the process exit status."""
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("project_root", nargs="?", type=Path, help="project to check")
    ap.add_argument("--profiles-dir", type=Path, help="check this directory instead")
    ap.add_argument("--allow-absent", action="store_true",
                    help="exit 0 when the profiles directory does not exist")
    args = ap.parse_args(argv[1:])
    if (args.project_root is None) == (args.profiles_dir is None):
        ap.error("give exactly one of <project_root> or --profiles-dir")
    if args.profiles_dir is not None:
        profiles_dir, skills_root = args.profiles_dir, None
    else:
        profiles_dir = args.project_root / ".claude" / "refactor-profiles"
        skills_root = args.project_root / ".claude" / "skills"
    if not profiles_dir.is_dir():
        print(f"{profiles_dir}: no such profiles directory", file=sys.stderr)
        return 0 if args.allow_absent else 1
    problems = check_profiles_dir(profiles_dir, skills_root)
    for problem in problems:
        # Profile text may hold non-ASCII (section signs, the em dash); output stays ASCII.
        print(problem.encode("ascii", "backslashreplace").decode("ascii"), file=sys.stderr)
    n = len(list(profiles_dir.glob("*.md")))
    print(f"{n} profile(s) in {profiles_dir}: {len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
