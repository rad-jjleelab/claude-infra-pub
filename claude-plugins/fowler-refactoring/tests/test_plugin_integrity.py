"""Surface net for the ``fowler-refactoring`` plugin.

Five checks: skill frontmatter, referenced assets, profiles, the plugin manifest, and the
marketplace that lists it. The plugin's own instance of the idea it teaches: a
hand-maintained list is the thing that goes stale and then passes for the wrong reason, so
every assertion here derives its expectations from the tree rather than from a literal
roster.

The suite reads nothing outside the plugin directory, with one stated exception: the
marketplace manifest, which by construction lives in the repository that hosts the plugin.
Those two tests skip, visibly, when the plugin is not sitting inside a marketplace (an
installed cache copy, a vendored copy). A project's own profiles are that project's data and
are checked there, with ``scripts/check_profiles.py``; here the same code checks the one
profile the plugin ships.

Marked ``unit`` rather than ``unit_io`` deliberately. The file-walking is a dozen small
reads, and this suite is meant to run **pre-commit**; ``unit_io`` is excluded from the
pre-commit selector in the projects that use these markers.
"""

from __future__ import annotations

import importlib.util
import json
import re
from pathlib import Path
from types import ModuleType

import pytest

pytestmark = pytest.mark.unit

PLUGIN_ROOT = Path(__file__).resolve().parents[1]
SKILLS_DIR = PLUGIN_ROOT / "skills"
BUILTIN_PROFILES_DIR = PLUGIN_ROOT / "profiles"

_ASSET_REF = re.compile(r"\$\{CLAUDE_PLUGIN_ROOT\}/([A-Za-z0-9_./-]+)")


def _load_check_profiles() -> ModuleType:
    """Import ``scripts/check_profiles.py`` by path (``scripts/`` is not a package)."""
    path = PLUGIN_ROOT / "scripts" / "check_profiles.py"
    spec = importlib.util.spec_from_file_location("check_profiles", path)
    assert spec is not None and spec.loader is not None, f"cannot load {path}"
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


check_profiles = _load_check_profiles()


def _skill_files() -> list[Path]:
    """Every ``skills/*/SKILL.md`` in the plugin, sorted for stable test ids."""
    return sorted(SKILLS_DIR.glob("*/SKILL.md"))


def _hosting_marketplace() -> Path | None:
    """The nearest ``.claude-plugin/marketplace.json`` above the plugin, if any."""
    for parent in PLUGIN_ROOT.parents:
        candidate = parent / ".claude-plugin" / "marketplace.json"
        if candidate.is_file():
            return candidate
    return None


def _rel(path: Path) -> str:
    """A path relative to the plugin root, for assertion messages."""
    return path.relative_to(PLUGIN_ROOT).as_posix()


# -- manifests ----------------------------------------------------------------------------


def test_plugin_manifest_has_no_version_key() -> None:
    """⛔ A ``version`` key caches the plugin and makes an edited skill appear unchanged.

    The silent-staleness failure: with no ``version``, Claude Code keys the plugin to the
    git SHA, so every commit is a new version. Reintroducing ``version`` means you edit a
    skill, nothing changes, and you debug the skill instead of the cache.
    """
    plugin = json.loads((PLUGIN_ROOT / ".claude-plugin" / "plugin.json").read_text())
    assert "version" not in plugin, "plugin.json must not carry a version key"


def test_hosting_marketplace_lists_this_plugin() -> None:
    """``plugin.json`` and the hosting ``marketplace.json`` name the same plugin."""
    marketplace = _hosting_marketplace()
    if marketplace is None:
        pytest.skip("plugin is not inside a marketplace repository; nothing to cross-check")
    plugin = json.loads((PLUGIN_ROOT / ".claude-plugin" / "plugin.json").read_text())
    entries = {entry["name"] for entry in json.loads(marketplace.read_text())["plugins"]}
    assert (
        plugin["name"] in entries
    ), f"plugin.json names {plugin['name']!r}, marketplace lists {sorted(entries)!r}"


def test_hosting_marketplace_source_resolves_to_this_plugin() -> None:
    """The marketplace's relative ``source`` for this plugin must point back here."""
    marketplace = _hosting_marketplace()
    if marketplace is None:
        pytest.skip("plugin is not inside a marketplace repository; nothing to cross-check")
    name = json.loads((PLUGIN_ROOT / ".claude-plugin" / "plugin.json").read_text())["name"]
    repo_root = marketplace.parents[1]
    sources = [e["source"] for e in json.loads(marketplace.read_text())["plugins"]
               if e["name"] == name]
    assert sources, f"marketplace has no entry named {name!r}"
    for source in sources:
        assert (repo_root / source).resolve() == PLUGIN_ROOT, (
            f"marketplace source {source!r} does not resolve to {PLUGIN_ROOT}"
        )


# -- skill frontmatter --------------------------------------------------------------------


def test_every_skill_has_name_and_description_matching_its_directory() -> None:
    """Each ``SKILL.md`` parses, carries ``name`` + ``description``, and ``name`` == dirname."""
    for skill in _skill_files():
        fields = check_profiles.frontmatter(skill)
        assert fields, f"{_rel(skill)}: no YAML frontmatter"
        assert fields.get("name"), f"{_rel(skill)}: missing 'name'"
        assert fields.get("description"), (
            f"{_rel(skill)}: missing 'description' — without it the skill "
            "is never triggered, which fails silently rather than loudly"
        )
        assert fields["name"] == skill.parent.name, (
            f"{_rel(skill)}: name {fields['name']!r} != directory {skill.parent.name!r}"
        )


def test_every_skill_directory_contains_a_skill_file() -> None:
    """An empty ``skills/<name>/`` directory is invisible to every other check here.

    The glob-driven checks iterate ``skills/*/SKILL.md``; a directory with no ``SKILL.md``
    simply does not appear, so a half-added skill passes silently.
    """
    empty = [
        d.name
        for d in sorted(SKILLS_DIR.iterdir())
        if d.is_dir() and not (d / "SKILL.md").is_file()
    ]
    assert not empty, f"skill directories with no SKILL.md: {empty}"


# -- asset paths --------------------------------------------------------------------------


def test_every_referenced_plugin_asset_exists() -> None:
    """Every ``${CLAUDE_PLUGIN_ROOT}/...`` path named in a skill or reference file resolves.

    This is the check that catches a renamed reference file or a brief template that was
    specified but never written — the failure mode where a skill reads correctly and then
    cannot execute.
    """
    missing: list[str] = []
    documents = _skill_files() + sorted((PLUGIN_ROOT / "reference").glob("*.md"))
    for document in documents:
        for ref in _ASSET_REF.findall(document.read_text(encoding="utf-8")):
            if not (PLUGIN_ROOT / ref).exists():
                missing.append(f"{_rel(document)} -> {ref}")
    assert not missing, "references to non-existent plugin assets: " + "; ".join(missing)


# -- profiles -----------------------------------------------------------------------------


def test_the_builtin_default_profile_exists() -> None:
    """``refactor`` falls back to the built-in ``default`` when a project defines none.

    Without it the no-argument path — the most common invocation — stops in every project
    that has not written profiles of its own, which is every project but the first.
    """
    assert (BUILTIN_PROFILES_DIR / "default.md").is_file(), "built-in default profile missing"


def test_only_the_general_profile_ships_with_the_plugin() -> None:
    """Domain profiles name a project's symbols and skills, so they live in that project.

    A second built-in profile would be searched for by no rule in the orchestrator (typed
    names resolve in the project only) and would couple the plugin to one project's domain.
    """
    shipped = sorted(p.name for p in BUILTIN_PROFILES_DIR.glob("*.md"))
    assert shipped == ["default.md"], f"unexpected built-in profiles: {shipped}"


def test_builtin_profiles_validate() -> None:
    """The shipped profile passes the same checker consuming projects run on theirs."""
    problems = check_profiles.check_profiles_dir(BUILTIN_PROFILES_DIR, skills_root=None)
    assert not problems, "\n  ".join(problems)


def test_the_orchestrator_states_the_profile_resolution_rules() -> None:
    """The orchestrator must *state* the loud refusal and the limits of the fallback.

    ⚠️ This is a **proxy**. The real falsifier is a live session (invoke
    ``--profile nonesuch``, observe a refusal), which no file-level assertion can stand in
    for. This only pins that the instructions have not been silently deleted — a wrong
    default does not fail, it produces well-formed output for the wrong convention.
    """
    body = (SKILLS_DIR / "refactor" / "SKILL.md").read_text(encoding="utf-8")
    assert "does not exist, STOP" in body, "the unknown-profile refusal is no longer stated"
    assert "Never fall back to `default` for a name the user typed" in body
    assert "${CLAUDE_PLUGIN_ROOT}/profiles/default.md" in body, "built-in fallback not stated"
    assert "never searched for a typed name" in body, "the fallback's limit is no longer stated"


# -- the profile checker itself -----------------------------------------------------------


def _write(path: Path, text: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    return path


_HEAD = "---\nprofile: {name}\ninvariant_skill: {skill}\nproperty_tests: false\n---\n\n"
_SECTIONS = "\n## Not smells — intentional design\n\n*(none)*\n\n## Tolerances\n\n*(none)*\n"
_TABLE = (
    "## Coverage checklist\n\n"
    "| target symbol | invariant IDs | expected coverage |\n|---|---|---|\n"
)


def test_checker_accepts_an_absent_profiles_directory(tmp_path: Path) -> None:
    """A project need not define any profile; the built-in default covers it."""
    assert check_profiles.check_profiles_dir(tmp_path / "nope", tmp_path / "skills") == []


def test_checker_rejects_a_stem_mismatch_and_an_unresolved_skill(tmp_path: Path) -> None:
    """A wrong ``profile`` key and a dangling ``invariant_skill`` are both reported."""
    profiles = tmp_path / ".claude" / "refactor-profiles"
    _write(profiles / "geo.md", _HEAD.format(name="other", skill="no-such-skill"))
    problems = check_profiles.check_profiles_dir(profiles, tmp_path / ".claude" / "skills")
    assert any("filename stem" in p for p in problems), problems
    assert any("no-such-skill" in p for p in problems), problems


def test_checker_resolves_an_invariant_skill_that_exists(tmp_path: Path) -> None:
    """A named skill present under the project's skills directory is accepted."""
    profiles = tmp_path / ".claude" / "refactor-profiles"
    skills = tmp_path / ".claude" / "skills"
    _write(skills / "inv" / "SKILL.md", "---\nname: inv\n---\n")
    _write(profiles / "geo.md", _HEAD.format(name="geo", skill="inv") + _TABLE + _SECTIONS)
    assert check_profiles.check_profiles_dir(profiles, skills) == []


def test_checker_rejects_a_row_that_can_never_fire(tmp_path: Path) -> None:
    """Prose in the trigger cell is dead; symbol, ``pattern:`` and ``meta:`` rows are live.

    This is the FALSE-NEGATIVE arm, and it is why the check exists. A row that over-fires is
    visible in the output; a row that cannot fire says nothing at all. Measured 2026-08-20
    in the project where the plugin was built: three dead rows across two profiles, none of
    which announced itself.
    """
    rows = (
        "| `berry_phase` | §I | BOTH |\n"
        "| pattern: `tol` | §II | PIN |\n"
        "| meta: ≥2 other rows fired | §III | PROP |\n"
        "| any curvature routine | §IV | BOTH |\n"
    )
    profile = _write(tmp_path / "geo.md", _HEAD.format(name="geo", skill="none") + _TABLE + rows)
    dead = check_profiles.dead_rows(profile)
    assert len(dead) == 1 and "§IV" in dead[0], dead


def test_every_bare_script_name_and_scripts_path_resolves() -> None:
    """A backticked bare ``name.py`` or a ``scripts/name.py`` path must name a shipped script.

    ``_ASSET_REF`` only sees ``${CLAUDE_PLUGIN_ROOT}/`` references; the skills also name
    scripts bare (``pin_ledger.py``), so a rename would otherwise strand them silently. The
    allowlist is the few non-plugin ``.py`` names used as examples or Python facts.
    """
    allowed = {"fs_metrics.py", "__init__.py"}
    shipped = {p.name for p in (PLUGIN_ROOT / "scripts").glob("*.py")}
    bare = re.compile(r"`([A-Za-z0-9_]+\.py)(?:[ `])")
    pathref = re.compile(r"scripts/([A-Za-z0-9_]+\.py)")
    unresolved: list[str] = []
    documents = _skill_files() + sorted((PLUGIN_ROOT / "reference").glob("*.md"))
    for document in documents:
        text = document.read_text(encoding="utf-8")
        for name in bare.findall(text) + pathref.findall(text):
            if name not in shipped and name not in allowed:
                unresolved.append(f"{_rel(document)} -> {name}")
    assert not unresolved, "script names that match no scripts/*.py: " + "; ".join(unresolved)


def test_checker_cli_exit_status(tmp_path: Path) -> None:
    """Exit 0 on a valid project, 1 on an invalid one."""
    profiles = tmp_path / ".claude" / "refactor-profiles"
    _write(profiles / "default.md",
           _HEAD.format(name="default", skill="none") + _TABLE + _SECTIONS)
    assert check_profiles.main(["check_profiles.py", str(tmp_path)]) == 0
    _write(profiles / "bad.md", "no frontmatter here\n")
    assert check_profiles.main(["check_profiles.py", str(tmp_path)]) == 1
