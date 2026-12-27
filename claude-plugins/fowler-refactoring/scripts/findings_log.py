#!/usr/bin/env python3
"""findings_log.py - the only writer of the smell findings log, and its reader.

Every finding ``smell-detect`` reports, every construct it suppresses, and what became of each
is appended here, so that detector precision can be bounded later. The model never writes
the JSON itself: it calls this script, which validates every field.

Storage
-------
``$FOWLER_FINDINGS_DIR`` if set, else ``<git common dir>/fowler-refactoring/findings/``: inside
no working tree, never tracked, shared by every worktree of a clone. An override inside the
``--repo`` working tree is refused. Several repositories may share one directory: each run
records its ``repo_key``, and ``add``, ``import-metrics`` and ``dispose`` refuse a run of
another repository. One file per run,
``<UTC timestamp>-<random>.jsonl`` (the stem is the run id), created exclusively; later
records of that run are appended to that file only. Nothing is ever updated or deleted: a
later disposition of a key supersedes an earlier one when the log is read.

Usage
-----
    python findings_log.py open --mode session|standalone|eval --model ID [--profile FILE]
                                [--target-commit SHA]
    python findings_log.py add --run RUN --slug SLUG --path PATH --symbol SYM
                               [--severity HIGH|MEDIUM|LOW] [--source model|metric]
                               [--status reported|exempted] [--suppressed-by profile|catalogue]
                               [--metric NAME VALUE THRESHOLD]
    python findings_log.py import-metrics --run RUN FILE
    python findings_log.py missed --run RUN --slug SLUG --path PATH --symbol SYM
    python findings_log.py dispose --key KEY --by operator|inferred
                               [--verdict smell|not_smell|unsure]
                               [--action selected|deferred|declined_cost|rolled_back] [--run RUN]
    python findings_log.py summary [--by-detector]
    python findings_log.py sample --n 5 [--seed S]

Every subcommand takes ``--repo DIR`` (default: the current directory). ``PATH`` is
repository-relative (an absolute path inside the repository is accepted) and must be a file
``read_scope.py`` lists: tracked, or untracked and not ignored. ``SYM`` is a qualified name or
``L<line>`` with a line the file has. ``SLUG`` may be any name of a catalogue entry or its
kebab form; the canonical slug is stored. ``--profile`` is a plugin ``profiles/*.md`` file or a
listed ``.md`` file of the repository; it is hashed over its bytes. ``--target-commit`` must
name a commit of the repository (default HEAD) and is stored in full. ``--metric`` names a
metric of ``smell_metrics.py`` whose slug, if it has one, is the finding's; its numbers are
finite. ``--source metric`` needs one over its threshold; ``--source model`` with
``--metric`` cites the measurement as evidence. ``import-metrics`` adds every record of a
``smell_metrics.py --jsonl-findings`` file as a ``source`` metric finding, skipping keys the
run already holds. ``--by inferred`` may set an action only. ``blob_sha``, ``body_sha`` and
the line range are computed here, never supplied. Keys are printed with non-ASCII characters
escaped; ``dispose --key`` accepts a key as printed.

Exit: 0 done; 2 unusable input (a field refused, an unknown run or key, a run of another
repository, no log, an argument error, an I/O error; ``import-metrics`` when any line was
refused). 1 is not used. Output is ASCII; ``[STOP]`` explains a refusal, ``[NOTE]``
qualifies a result (a symbol not found is recorded without a line range).

Limits
------
* Precision only, and only bounds until the operator has reviewed enough: a rate is printed
  for a slug once 20 findings are reviewed and coverage reaches 0.5. Recall comes only from
  ``missed`` records and a seeded corpus; a smell nobody names is invisible.
* ``selected``/``deferred`` are inferred from the operator's selection and say what was done,
  not whether the finding was right; they never enter the precision figures.
* The key ``<slug>:<path>:<symbol>`` does not follow a rename or move: the renamed site is a
  new key. ``blob_sha``/``body_sha`` let a reader see that the code changed under a key, and
  ``body_sha`` (a hash of ``ast.dump``) is comparable only under one Python minor version.
* A symbol is resolved only through module-level and class-level ``def``/``class`` and
  module- or class-level assignments; anything else is recorded without ``body_sha``.
* Project files are opened only through ``read_scope.py``. The plugin's own catalogue, skill
  and built-in profiles are read directly. Every file hash ignores CR before LF.
* A ``source`` metric finding counts as a detection in ``summary``, like a model finding;
  ``by source`` shows how many of each there are.
"""
from __future__ import annotations

import argparse
import ast
import functools
import hashlib
import importlib.util
import json
import math
import os
import posixpath
import random
import re
import secrets
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from types import ModuleType
from typing import Iterable, Sequence

PLUGIN_ROOT = Path(__file__).resolve().parent.parent
CATALOGUE_PATH = PLUGIN_ROOT / "reference" / "smell-catalog.md"
DETECT_SKILL_PATH = PLUGIN_ROOT / "skills" / "smell-detect" / "SKILL.md"
MANIFEST_PATH = PLUGIN_ROOT / ".claude-plugin" / "plugin.json"
ENV_DIR = "FOWLER_FINDINGS_DIR"
SCHEMA = 1

MODES = ("session", "standalone", "eval")
SEVERITIES = ("HIGH", "MEDIUM", "LOW")
VERDICTS = ("smell", "not_smell", "unsure")
ACTIONS = ("selected", "deferred", "declined_cost", "rolled_back")
SUPPRESSORS = ("profile", "catalogue")
MIN_REVIEWED = 20
MIN_COVERAGE = 0.5

_SLUG = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
_SYMBOL = re.compile(r"\w+(?:\.\w+)*")
_LINE_SYMBOL = re.compile(r"L([1-9]\d*)")
_RUN_ID = re.compile(r"\d{8}T\d{12}Z-[0-9a-f]{8}")
_TOKEN = re.compile(r"[\w.:@/\[\]+-]{1,100}")
_COMMIT = re.compile(r"[0-9a-f]{7,64}")
_ENTRY = re.compile(r"^- \*\*(?P<names>[^*]+)\*\*")
_SLUGS_LINE = re.compile(r"^\s+Slugs:\s*(?P<items>.*?)\s*$")


def _load_read_scope() -> ModuleType:
    """Import ``read_scope.py`` from this script's own directory (``scripts/`` is no package)."""
    name = "_fowler_read_scope"
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name("read_scope.py"))
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


read_scope = _load_read_scope()


def _load_smell_metrics() -> ModuleType:
    """Import ``smell_metrics.py``, which owns the metric names and the slug each one evidences.

    Loaded on first use under the key ``check_profiles`` uses, so the module is shared.
    """
    name = "_fowler_smell_metrics"
    if name not in sys.modules:
        spec = importlib.util.spec_from_file_location(
            name, Path(__file__).with_name("smell_metrics.py"))
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        sys.modules[name] = module
        spec.loader.exec_module(module)
    return sys.modules[name]


class LogError(Exception):
    """Input the log refuses, or a log that cannot be used."""


# -- catalogue ---------------------------------------------------------------------------


def kebab(name: str) -> str:
    """Return ``name`` in kebab-case: lower case, each run of other characters one hyphen."""
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")


@dataclass(frozen=True)
class Catalogue:
    """The slugs of the smell catalogue.

    Attributes
    ----------
    slugs
        Every canonical slug.
    names
        Kebab form of every entry name mapped to the slugs of its entry.
    """

    slugs: frozenset[str]
    names: dict[str, tuple[str, ...]]

    def canonical(self, name: str) -> str:
        """Return the canonical slug for a slug, an entry name, or an entry name's kebab form.

        Raises
        ------
        LogError
            When the name is unknown, or names an entry with several slugs without being one.
        """
        key = kebab(name)
        if key in self.slugs:
            return key
        slugs = self.names.get(key)
        if slugs is None:
            raise LogError(f"slug '{_ascii(name)}': unknown to the smell catalogue")
        if len(slugs) > 1:
            raise LogError(
                f"slug '{_ascii(name)}': this entry is recorded as one of {', '.join(slugs)}"
            )
        return slugs[0]


def parse_catalogue(text: str) -> Catalogue:
    """Parse the entries of the ``## Smell Catalog`` section.

    An entry is a line ``- **Name / Alias / ...**``; its slug is the first name in kebab-case,
    unless an indented ``Slugs:`` line under it lists its slugs.

    Raises
    ------
    LogError
        On a malformed ``Slugs:`` line, a name or slug claimed twice, or no entry at all.
    """
    entries: list[tuple[list[str], list[str]]] = []
    inside = False
    for line in text.splitlines():
        if line.startswith("## "):
            inside = line.strip() == "## Smell Catalog"
            continue
        if not inside:
            continue
        if match := _ENTRY.match(line):
            names = [n.strip() for n in match.group("names").split(" / ") if n.strip()]
            entries.append((names, []))
        elif match := _SLUGS_LINE.match(line):
            if not entries or entries[-1][1]:
                raise LogError("smell catalogue: a Slugs: line outside an entry, or repeated")
            items = [i.strip().strip("`") for i in match.group("items").rstrip(".").split(",")]
            if not items or not all(_SLUG.fullmatch(i) for i in items):
                raise LogError(f"smell catalogue: malformed Slugs: line under {entries[-1][0]}")
            entries[-1][1].extend(items)
    if not entries:
        raise LogError("smell catalogue: no entries found under '## Smell Catalog'")
    slugs: set[str] = set()
    names: dict[str, tuple[str, ...]] = {}
    for entry_names, listed in entries:
        own = tuple(listed) or (kebab(entry_names[0]),)
        for slug in own:
            if slug in slugs:
                raise LogError(f"smell catalogue: slug '{slug}' is claimed twice")
            slugs.add(slug)
        for name in entry_names:
            key = kebab(name)
            if key in names:
                raise LogError(f"smell catalogue: name '{key}' is claimed twice")
            names[key] = own
    for key, own in names.items():
        if key in slugs and key not in own:
            raise LogError(f"smell catalogue: name '{key}' is another entry's slug")
    return Catalogue(frozenset(slugs), names)


def load_catalogue(path: Path = CATALOGUE_PATH) -> Catalogue:
    """Parse the plugin's smell catalogue."""
    try:
        return parse_catalogue(path.read_text(encoding="utf-8"))
    except OSError as exc:
        raise LogError(f"cannot read the smell catalogue: {exc}") from exc


# -- symbols -----------------------------------------------------------------------------


@dataclass(frozen=True)
class Located:
    """Where a symbol's definition lies, and a position-free hash of it."""

    line_start: int
    line_end: int
    body_sha: str


def _children(node: ast.AST) -> list[ast.stmt]:
    return list(getattr(node, "body", []))


def _named(stmt: ast.stmt, name: str) -> bool:
    if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
        return stmt.name == name
    if isinstance(stmt, ast.Assign):
        return any(isinstance(t, ast.Name) and t.id == name for t in stmt.targets)
    if isinstance(stmt, ast.AnnAssign):
        return isinstance(stmt.target, ast.Name) and stmt.target.id == name
    return False


def locate(text: str, symbol: str) -> Located | None:
    """Find ``symbol`` (a dotted qualified name) in Python source ``text``.

    Parameters
    ----------
    text
        Module source. Only hashed; no part of it is returned.
    symbol
        ``Class.method``, ``function`` or a module- or class-level assigned name.

    Returns
    -------
    Located or None
        The line range (decorators included) and ``sha256(ast.dump(node))``, which ignores
        positions; ``None`` when the source does not parse or the symbol is not found. The
        last definition of a repeated name wins, as at run time.
    """
    try:
        node: ast.AST = ast.parse(text)
    except (SyntaxError, ValueError):
        return None
    for part in symbol.split("."):
        found = [s for s in _children(node) if _named(s, part)]
        if not found:
            return None
        node = found[-1]
    decorators = getattr(node, "decorator_list", [])
    start = min([node.lineno, *(d.lineno for d in decorators)])
    dump = ast.dump(node, include_attributes=False)
    return Located(start, node.end_lineno or node.lineno,
                   hashlib.sha256(dump.encode("utf-8")).hexdigest())


# -- git and paths -----------------------------------------------------------------------


def _git(root: Path, *args: str) -> str:
    """Run git in ``root``; return stripped stdout or raise ``LogError``."""
    try:
        done = subprocess.run(
            ["git", "-C", str(root), *args],
            capture_output=True, text=True, encoding="utf-8", errors="replace", check=False,
        )
    except OSError as exc:
        raise LogError(f"cannot run git: {exc}") from exc
    if done.returncode != 0:
        raise LogError(f"git {' '.join(args[:2])} failed: {_ascii(done.stderr.strip())}")
    return done.stdout.strip()


@dataclass(frozen=True)
class Repo:
    """A repository as one ``git rev-parse`` sees it.

    Attributes
    ----------
    scope
        The ``read_scope.Scope`` of the working tree: the only way a project file is opened.
    common_dir
        The git common directory, shared by every worktree of the clone.
    head
        The commit checked out, or ``None`` in a repository with no commit.
    """

    scope: object
    common_dir: Path
    head: str | None


def repository(start: Path) -> Repo:
    """Describe the repository containing ``start`` with one git process (two if no commit)."""
    here = start if start.is_dir() else start.parent
    if not here.is_dir():
        raise LogError(f"{_ascii(str(start))}: no such directory")
    query = ["rev-parse", "--show-toplevel", "--path-format=absolute", "--git-common-dir"]
    try:
        top, common, head = _git(here, *query, "HEAD").splitlines()[:3]
    except (LogError, ValueError):
        top, common = _git(here, *query).splitlines()[:2]
        head = None
    return Repo(read_scope.Scope(Path(top).resolve()), Path(common), head)


def _override() -> Path | None:
    value = os.environ.get(ENV_DIR)
    return Path(value) if value else None


def log_dir(found: Repo) -> Path:
    """Return the log directory of ``found``: ``$FOWLER_FINDINGS_DIR``, else under the git
    common dir.

    Raises
    ------
    LogError
        When the override lies inside the working tree, where ``git status`` would show the
        log, ``git add -A`` would commit it, and ``read_scope`` would list it.
    """
    override = _override()
    if override is None:
        return found.common_dir / "fowler-refactoring" / "findings"
    resolved = override.resolve()
    root = found.scope.root
    if resolved == root or root in resolved.parents:
        raise LogError(f"{ENV_DIR} lies inside the working tree {_ascii(str(root))}; "
                       "point it outside every working tree")
    return override


def findings_dir(start: Path) -> Path:
    """Return the log directory for the repository containing ``start`` (see ``log_dir``).

    With ``$FOWLER_FINDINGS_DIR`` set and ``start`` in no repository, the override is used.
    """
    try:
        found = repository(start)
    except LogError:
        if _override() is None:
            raise
        return _override()
    return log_dir(found)


def repo_key(found: Repo) -> str:
    """Identify a repository by its root commits, the same in every clone and worktree."""
    return _roots_key(found.scope.root, found.head)


@functools.lru_cache(maxsize=64)
def _roots_key(root: Path, head: str | None) -> str:
    # The root commits of a given HEAD never change, so one git process per HEAD suffices.
    roots: list[str] = []
    if head is not None:
        roots = sorted(_git(root, "rev-list", "--max-parents=0", head).split())
    return hashlib.sha256("\n".join(roots).encode("ascii")).hexdigest()[:16]


def _relative(raw: str) -> str | None:
    """Return a relative ``raw`` as a normalised POSIX path; ``None`` when it is absolute."""
    if os.path.isabs(raw):
        return None
    rel = posixpath.normpath(raw.replace("\\", "/"))
    if rel in (".", "..") or rel.startswith(("../", "/")):
        raise LogError(f"path '{_ascii(raw)}': not a file inside the repository")
    return rel


def _repo_path(scope, raw: str, suffix: str = "") -> str:
    """Return ``raw`` as a repo-relative POSIX path of one file ``read_scope`` lists.

    ``read_scope`` lists tracked files and untracked files that are not ignored; an ignored or
    denied file is refused.
    """
    try:
        rel = _relative(raw) or scope.relative(raw)
        scope.check(rel)
        known = scope.files([scope.root / rel], suffix=suffix)
    except read_scope.ScopeError as exc:
        raise LogError(_ascii(str(exc))) from exc
    if known != [rel]:
        raise LogError(f"path '{_ascii(raw)}': not a single file known to git")
    return rel


def _sha_lf(data: bytes) -> str:
    """sha256 of a file's bytes with CR before LF dropped, so a checkout's line ends agree."""
    return hashlib.sha256(data.replace(b"\r\n", b"\n")).hexdigest()


def _plugin_file_sha(path: Path) -> str:
    try:
        return _sha_lf(path.read_bytes())
    except OSError as exc:
        raise LogError(f"cannot read plugin file {path.name}: {exc}") from exc


def _profile(path_text: str | None, found: Repo) -> tuple[str, str | None]:
    """Return (profile name, sha256 of its bytes) for a profile file.

    A built-in profile is a ``profiles/*.md`` file of the plugin. Any other must be a ``.md``
    file that ``read_scope`` lists in the repository being recorded. Both are hashed by
    ``_sha_lf`` over the bytes as stored.
    """
    if path_text is None:
        return "none", None
    path = Path(path_text).resolve()
    if PLUGIN_ROOT in path.parents:
        if path.parent != PLUGIN_ROOT / "profiles" or path.suffix != ".md":
            raise LogError("profile: a plugin file that is not one of its profiles/*.md")
        return path.stem, _plugin_file_sha(path)
    rel = _repo_path(found.scope, str(path), suffix=".md")
    try:
        data = found.scope.read_bytes(rel)
    except read_scope.ScopeError as exc:
        raise LogError(f"profile: {_ascii(str(exc))}") from exc
    return path.stem, _sha_lf(data)


def _commit(found: Repo, text: str) -> str:
    """Return the full id of commit ``text`` in ``found``, or raise ``LogError``."""
    if not _COMMIT.fullmatch(text):
        raise LogError("target commit: want a hexadecimal commit id")
    try:
        return _git(found.scope.root, "rev-parse", "--verify", "--quiet", f"{text}^{{commit}}")
    except LogError as exc:
        raise LogError(f"target commit {text}: no such commit in this repository") from exc


def _plugin_version() -> str | None:
    try:
        version = json.loads(MANIFEST_PATH.read_text(encoding="utf-8")).get("version")
    except (OSError, ValueError, AttributeError):
        return None
    return str(version) if version is not None else None


# -- writing -----------------------------------------------------------------------------


def _ascii(text: str) -> str:
    return text.encode("ascii", "backslashreplace").decode("ascii")


def _utc() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def _line(record: dict) -> str:
    """One JSON Lines line; NaN and Infinity are refused, since they are not JSON."""
    return json.dumps(record, ensure_ascii=True, allow_nan=False) + "\n"


def _append(path: Path, record: dict) -> None:
    line = _line(record)
    with open(path, "a", encoding="utf-8", newline="\n") as handle:
        handle.write(line)


def open_run(repo: Path, mode: str, model: str, profile: str | None = None,
             target_commit: str | None = None) -> tuple[str, Path]:
    """Create a run file holding its run record; return the run id and the file.

    Raises
    ------
    LogError
        On a field outside its allowlist, a commit or profile the repository does not hold,
        a log directory inside the working tree, or a repository git cannot read.
    """
    if mode not in MODES:
        raise LogError(f"mode '{_ascii(mode)}': want one of {', '.join(MODES)}")
    if not _TOKEN.fullmatch(model):
        raise LogError("model: want a model id such as claude-opus-4-1, or 'unknown'")
    found = repository(repo)
    directory = log_dir(found)
    profile_name, profile_sha = _profile(profile, found)
    target_commit = _commit(found, target_commit) if target_commit else found.head
    key = repo_key(found)
    directory.mkdir(parents=True, exist_ok=True)
    for _ in range(8):
        run_id = (datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ") + "-"
                  + secrets.token_hex(4))
        path = directory / f"{run_id}.jsonl"
        record = {
            "type": "run", "schema": SCHEMA, "run_id": run_id, "utc": _utc(), "mode": mode,
            "model": model, "repo_key": key, "target_commit": target_commit,
            "detector": {
                "catalogue_sha": _plugin_file_sha(CATALOGUE_PATH),
                "skill_sha": _plugin_file_sha(DETECT_SKILL_PATH),
                "profile": profile_name, "profile_sha": profile_sha,
                "plugin_version": _plugin_version(),
            },
        }
        line = _line(record)
        try:
            with open(path, "x", encoding="utf-8", newline="\n") as handle:
                handle.write(line)
        except FileExistsError:
            continue
        return run_id, path
    raise LogError(f"could not create a new run file in {directory}")


def _run_file(directory: Path, run_id: str) -> Path:
    if not _RUN_ID.fullmatch(run_id):
        raise LogError(f"run '{_ascii(run_id)}': not a run id")
    path = directory / f"{run_id}.jsonl"
    if not path.is_file():
        raise LogError(f"run {run_id}: no such run in {directory}")
    return path


def _run_record(run_path: Path) -> dict:
    """The ``run`` record of a run file (its first valid record)."""
    records, _ = _read_file(run_path)
    run = next((r for r in records if r.get("type") == "run"), None)
    if run is None:
        raise LogError(f"run {run_path.stem}: the file holds no run record")
    return run


def _same_repository(run_path: Path, found: Repo, key: str | None = None) -> None:
    """Refuse a run opened for another repository than ``found``."""
    if _run_record(run_path).get("repo_key") != (key or repo_key(found)):
        raise LogError(f"run {run_path.stem} was opened for another repository than "
                       f"{_ascii(str(found.scope.root))}")


def _metric_record(slug: str, source: str, metric: tuple[str, float, float]) -> dict:
    """Validate ``--metric NAME VALUE THRESHOLD`` against ``smell_metrics.DEFAULTS``.

    The name must be a metric of ``smell_metrics.py`` whose slug, if it has one, is the
    finding's slug; both numbers must be finite; a ``source`` metric finding must be over its
    threshold, as every candidate is.
    """
    name, value, threshold = metric
    defaults = _load_smell_metrics().DEFAULTS
    if name not in defaults:
        raise LogError(f"metric: want one of {', '.join(defaults)}")
    if defaults[name].slug not in (None, slug):
        raise LogError(f"metric {name} is evidence for {defaults[name].slug}, not {slug}")
    if not (math.isfinite(value) and math.isfinite(threshold)):
        raise LogError("metric value and threshold must be finite numbers")
    if source == "metric" and (defaults[name].slug is None or not value > threshold):
        raise LogError("a metric finding needs a metric with a slug, over its threshold")
    return {"name": name, "value": _number(value), "threshold": _number(threshold)}


def _line_count(scope, rel: str) -> int:
    try:
        data = scope.read_bytes(rel)
    except read_scope.ScopeError as exc:
        raise LogError(_ascii(str(exc))) from exc
    return data.count(b"\n") + (1 if data and not data.endswith(b"\n") else 0)


def add_finding(repo: Path, run_id: str, slug: str, path: str, symbol: str, *,
                severity: str | None = None, source: str = "model", status: str = "reported",
                suppressed_by: str | None = None,
                metric: tuple[str, float, float] | None = None,
                found_repo: Repo | None = None, key_of_repo: str | None = None) -> dict:
    """Validate one finding, compute its hashes and append it to its run's file.

    ``found_repo`` and ``key_of_repo`` let a caller that adds many findings describe the
    repository once.

    Returns
    -------
    dict
        The record written.

    Raises
    ------
    LogError
        On any field outside its allowlist, an unknown run or one of another repository, a
        line past the end of the file, or a key already in the run.
    """
    canonical = load_catalogue().canonical(slug)
    line = _LINE_SYMBOL.fullmatch(symbol)
    if not _SYMBOL.fullmatch(symbol) or (re.fullmatch(r"L\d+", symbol) and not line):
        raise LogError(f"symbol '{_ascii(symbol)}': want a qualified name or L<line>")
    if severity is not None and severity not in SEVERITIES:
        raise LogError(f"severity: want one of {', '.join(SEVERITIES)}")
    if source not in ("model", "metric", "missed"):
        raise LogError("source: want model, metric or missed")
    if status not in ("reported", "exempted"):
        raise LogError("status: want reported or exempted")
    if (status == "exempted") != (suppressed_by is not None):
        raise LogError("--suppressed-by is required with status exempted, and only then")
    if suppressed_by is not None and suppressed_by not in SUPPRESSORS:
        raise LogError(f"suppressed-by: want one of {', '.join(SUPPRESSORS)}")
    if source == "missed" and status != "reported":
        raise LogError("a missed finding cannot be exempted")
    if source == "metric" and metric is None:
        raise LogError("source metric needs --metric NAME VALUE THRESHOLD")
    if source == "missed" and metric is not None:
        raise LogError("a missed finding carries no metric")
    metric_record = None if metric is None else _metric_record(canonical, source, metric)
    _relative(path)  # refuse a path that leaves the repository before any git process
    override = _override()
    if override is not None:
        _run_file(override, run_id)  # an unknown run is refused before any git process
    found_repo = found_repo or repository(repo)
    scope = found_repo.scope
    run_path = _run_file(log_dir(found_repo), run_id)
    _same_repository(run_path, found_repo, key_of_repo)
    rel = _repo_path(scope, path)
    if line and int(line.group(1)) > _line_count(scope, rel):
        raise LogError(f"symbol {symbol}: {_ascii(rel)} has fewer lines")
    key = f"{canonical}:{rel}:{symbol}"
    existing = [r for r in _read_file(run_path)[0] if r.get("type") == "finding"]
    for other in existing:
        # An exemption the operator overturns is recorded again, as missed, under its key.
        overturned = source == "missed" and other.get("status") == "exempted"
        if other.get("key") == key and not overturned:
            raise LogError(f"{_ascii(key)}: already recorded in run {run_id}")
    blob_sha = _git(scope.root, "hash-object", "--", rel)
    line_start = line_end = None
    body_sha = None
    if line:
        line_start = line_end = int(line.group(1))
    elif rel.endswith(".py"):
        try:
            found = locate(scope.read(rel), symbol)
        except (read_scope.ScopeError, SyntaxError, UnicodeDecodeError, OSError):
            found = None
        if found is not None:
            line_start, line_end, body_sha = found.line_start, found.line_end, found.body_sha
    record = {
        "type": "finding", "run_id": run_id, "key": key, "slug": canonical, "path": rel,
        "symbol": symbol, "line_start": line_start, "line_end": line_end,
        "severity": severity, "source": source, "status": status,
        "suppressed_by": suppressed_by, "blob_sha": blob_sha, "body_sha": body_sha,
        "metric": metric_record,
    }
    _append(run_path, record)
    return record


def _number(value: float) -> int | float:
    return int(value) if float(value).is_integer() else float(value)


def dispose(repo: Path, key: str, by: str, verdict: str | None = None,
            action: str | None = None, run_id: str | None = None) -> dict:
    """Append one disposition of an existing finding key of this repository.

    ``key`` may be given as stored or as printed (non-ASCII characters as ``\\x``/``\\u``
    escapes): a key never holds a backslash, so the two forms cannot collide. ``run_id``
    defaults to the run of this repository's latest finding with that key.

    Raises
    ------
    LogError
        On a verdict by ``inferred``, no verdict and no action, an unknown key or run, or a
        run opened for another repository.
    """
    if by not in ("operator", "inferred"):
        raise LogError("by: want operator or inferred")
    if verdict is not None and verdict not in VERDICTS:
        raise LogError(f"verdict: want one of {', '.join(VERDICTS)}")
    if action is not None and action not in ACTIONS:
        raise LogError(f"action: want one of {', '.join(ACTIONS)}")
    if by == "inferred" and verdict is not None:
        raise LogError("only the operator gives a verdict; --by inferred sets an action only")
    if verdict is None and action is None:
        raise LogError("give --verdict, --action, or both")
    found = repository(repo)
    mine = repo_key(found)
    directory = log_dir(found)
    log = read_log(directory)
    wanted = _ascii(key)
    matches = [f for f in log.findings if _ascii(f["key"]) == wanted
               and log.runs.get(f["run_id"], {}).get("repo_key") == mine]
    if not matches:
        raise LogError(f"key '{wanted}': no finding with this key for this repository in "
                       f"{_ascii(str(directory))}")
    run_id = run_id or matches[-1]["run_id"]
    run_path = _run_file(directory, run_id)
    _same_repository(run_path, found, mine)
    record = {"type": "disposition", "run_id": run_id, "key": matches[-1]["key"],
              "verdict": verdict, "action": action, "by": by, "utc": _utc()}
    _append(run_path, record)
    return record


@dataclass
class Imported:
    """What ``import_metrics`` did: counts, and one reason per refused line."""

    imported: int = 0
    already: int = 0
    refused: list[str] = field(default_factory=list)


def import_metrics(repo: Path, run_id: str, source: Path) -> Imported:
    """Add each ``smell_metrics.py --jsonl-findings`` record of ``source`` to an open run.

    Each record is re-validated and re-hashed by ``add_finding`` with ``source`` metric; its
    own ``run_id``, hashes and line range are ignored. A key the run already holds (the model
    reported it, citing the measurement) is left as it is. A refused line is named by number,
    never quoted, and the other lines are still imported.

    Raises
    ------
    LogError
        When ``source`` cannot be read or the run cannot be used at all.
    """
    reason = read_scope.denied_by(source.resolve().as_posix())
    if reason:
        raise LogError(f"metrics file refused ({reason})")
    try:
        lines = source.read_text(encoding="utf-8-sig").splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        raise LogError(f"cannot read the metrics file: {type(exc).__name__}") from exc
    found = repository(repo)
    key = repo_key(found)
    run_path = _run_file(log_dir(found), run_id)
    _same_repository(run_path, found, key)
    held = {r.get("key") for r in _read_file(run_path)[0] if r.get("type") == "finding"}
    done = Imported()
    for number, text in enumerate(lines, start=1):
        if not text.strip():
            continue
        try:
            rec = json.loads(text)
            if not isinstance(rec, dict) or rec.get("type") != "finding":
                raise LogError("not a finding record")
            if rec.get("source") != "metric":
                raise LogError("not a metric finding")
            metric = rec.get("metric") or {}
            fields = (rec.get("slug"), rec.get("path"), rec.get("symbol"), metric.get("name"))
            if not all(isinstance(f, str) for f in fields):
                raise LogError("a field is missing")
            numbers = (metric.get("value"), metric.get("threshold"))
            if not all(isinstance(n, (int, float)) and not isinstance(n, bool)
                       for n in numbers):
                raise LogError("metric value and threshold must be numbers")
            slug = load_catalogue().canonical(rec["slug"])
            rel = _relative(rec["path"]) or rec["path"]
            if f"{slug}:{rel}:{rec['symbol']}" in held:
                done.already += 1
                continue
            record = add_finding(
                repo, run_id, slug, rec["path"], rec["symbol"], source="metric",
                status=rec.get("status", "reported"), suppressed_by=rec.get("suppressed_by"),
                metric=(metric["name"], float(numbers[0]), float(numbers[1])),
                found_repo=found, key_of_repo=key)
        except (LogError, ValueError) as exc:
            reason = str(exc) if isinstance(exc, LogError) else "not JSON"
            done.refused.append(f"line {number}: {reason}")
            continue
        held.add(record["key"])
        done.imported += 1
    return done


# -- reading -----------------------------------------------------------------------------

_REQUIRED = {
    "run": {"run_id": str, "model": str, "repo_key": str, "detector": dict},
    "finding": {"run_id": str, "key": str, "slug": str, "path": str, "symbol": str,
                "source": str, "status": str},
    "disposition": {"run_id": str, "key": str, "by": str, "utc": str},
}


def _valid(record: object) -> bool:
    if not isinstance(record, dict):
        return False
    required = _REQUIRED.get(str(record.get("type")))
    if required is None:
        return False
    return all(isinstance(record.get(k), t) for k, t in required.items())


def _read_file(path: Path) -> tuple[list[dict], int]:
    records: list[dict] = []
    skipped = 0
    with open(path, encoding="utf-8", errors="replace", newline="\n") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except ValueError:
                skipped += 1
                continue
            if _valid(record):
                records.append(record)
            else:
                skipped += 1
    return records, skipped


@dataclass
class Log:
    """Every record in a log directory, in write order."""

    directory: Path
    files: int = 0
    skipped: int = 0
    runs: dict[str, dict] = field(default_factory=dict)
    findings: list[dict] = field(default_factory=list)
    dispositions: list[dict] = field(default_factory=list)


def read_log(directory: Path) -> Log:
    """Read every ``*.jsonl`` file of ``directory``; malformed lines are skipped and counted.

    Raises
    ------
    LogError
        When the directory does not exist.
    """
    if not directory.is_dir():
        raise LogError(f"no findings log at {directory}")
    log = Log(directory)
    ordered: list[tuple[str, str, int, dict]] = []
    for path in sorted(directory.glob("*.jsonl")):
        log.files += 1
        records, skipped = _read_file(path)
        log.skipped += skipped
        for index, record in enumerate(records):
            if record["type"] == "run":
                log.runs[record["run_id"]] = record
            ordered.append((str(record.get("utc", "")), path.stem, index, record))
    findings = [o for o in ordered if o[3]["type"] == "finding"]
    log.findings = [o[3] for o in sorted(findings, key=lambda o: (o[1], o[2]))]
    dispositions = [o for o in ordered if o[3]["type"] == "disposition"]
    log.dispositions = [o[3] for o in sorted(dispositions, key=lambda o: o[:3])]
    return log


def _detector_id(run: dict | None) -> str:
    if run is None:
        return "unknown"
    det = run.get("detector", {})
    text = f"{det.get('catalogue_sha')}|{det.get('skill_sha')}|{run.get('model')}"
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:12]


@dataclass
class KeyState:
    """What the log says about one finding key, latest record first."""

    slug: str
    path: str
    symbol: str
    line_start: int | None = None
    line_end: int | None = None
    seen: dict[str, set[str]] = field(default_factory=dict)
    verdict: str | None = None
    action: str | None = None

    def tags(self, detector: str | None = None) -> set[str]:
        """``source:<s>`` and ``exempted:<by>`` tags, from one detector's runs or from all."""
        if detector is not None:
            return self.seen.get(detector, set())
        return set().union(*self.seen.values())

    def detected(self, detector: str | None = None) -> bool:
        """True when a detector run reported the key (not missed, not exempted)."""
        return bool(self.tags(detector) & {"source:model", "source:metric"})


def key_states(log: Log) -> dict[tuple[str, str], KeyState]:
    """Fold the log into one state per (repository, key).

    Findings are deduplicated by key across runs. Verdict and action are superseded
    separately: the latest operator verdict stands until a later operator verdict, and an
    inferred action never clears it.
    """
    states: dict[tuple[str, str], KeyState] = {}

    def repo_of(record: dict) -> str:
        run = log.runs.get(record["run_id"])
        return run.get("repo_key", "?") if run else "?"

    for rec in log.findings:
        ident = (repo_of(rec), rec["key"])
        state = states.setdefault(ident, KeyState(rec["slug"], rec["path"], rec["symbol"]))
        state.slug, state.path, state.symbol = rec["slug"], rec["path"], rec["symbol"]
        state.line_start, state.line_end = rec.get("line_start"), rec.get("line_end")
        tag = (f"exempted:{rec.get('suppressed_by')}" if rec["status"] == "exempted"
               else f"source:{rec['source']}")
        state.seen.setdefault(_detector_id(log.runs.get(rec["run_id"])), set()).add(tag)
    for rec in log.dispositions:
        state = states.get((repo_of(rec), rec["key"]))
        if state is None:
            continue
        if rec.get("by") == "operator" and rec.get("verdict") in VERDICTS:
            state.verdict = rec["verdict"]
        if rec.get("action") in ACTIONS:
            state.action = rec["action"]
    return states


@dataclass(frozen=True)
class Precision:
    """Precision bounds over N detector findings.

    ``lower = smell/N``; ``upper = 1 - not_smell/N``; ``rate = smell/reviewed`` or ``None``
    when fewer than 20 are reviewed or coverage is below 0.5.
    """

    n: int
    smell: int
    not_smell: int

    @property
    def reviewed(self) -> int:
        return self.smell + self.not_smell

    @property
    def lower(self) -> float:
        return self.smell / self.n if self.n else 0.0

    @property
    def upper(self) -> float:
        return 1 - self.not_smell / self.n if self.n else 1.0

    @property
    def coverage(self) -> float:
        return self.reviewed / self.n if self.n else 0.0

    @property
    def rate(self) -> float | None:
        if self.reviewed < MIN_REVIEWED or self.coverage < MIN_COVERAGE:
            return None
        return self.smell / self.reviewed


def _precision(pool: list[KeyState]) -> Precision:
    return Precision(len(pool), sum(s.verdict == "smell" for s in pool),
                     sum(s.verdict == "not_smell" for s in pool))


@dataclass
class Summary:
    """Everything ``summary`` prints."""

    by_slug: dict[str, Precision]
    overall: Precision
    sources: dict[str, int]
    exempted: dict[str, int]
    missed: dict[str, int]
    actions: dict[str, int]


def _count(values: Iterable[str]) -> dict[str, int]:
    out: dict[str, int] = {}
    for value in values:
        out[value] = out.get(value, 0) + 1
    return dict(sorted(out.items()))


def summarize(log: Log, detector: str | None = None) -> Summary:
    """Summarise the latest state of every key, optionally for one detector id."""
    states = list(key_states(log).values())
    tags = [(s, s.tags(detector)) for s in states]
    detected = [s for s in states if s.detected(detector)]
    slugs = sorted({s.slug for s in detected})
    return Summary(
        by_slug={slug: _precision([s for s in detected if s.slug == slug]) for slug in slugs},
        overall=_precision(detected),
        sources=_count(t[7:] for _, ts in tags for t in ts if t.startswith("source:")),
        exempted=_count(t[9:] for _, ts in tags for t in ts if t.startswith("exempted:")),
        missed=_count(s.slug for s, ts in tags if "source:missed" in ts),
        actions=_count(s.action for s in detected if s.action),
    )


def _row(label: str, p: Precision) -> str:
    rate = "insufficient data" if p.rate is None else f"{p.rate:.2f} (n={p.reviewed})"
    return (f"{label:<38} {p.n:>5} {p.reviewed:>5} {p.smell:>5} {p.not_smell:>5} "
            f"{p.lower:>6.2f} {p.upper:>6.2f} {p.coverage:>6.2f}  {rate}")


def _print_summary(summary: Summary) -> None:
    def counts(d: dict[str, int]) -> str:
        return " ".join(f"{k}={v}" for k, v in d.items()) or "none"

    print(f"{'slug':<38} {'N':>5} {'rev':>5} {'smell':>5} {'not':>5} "
          f"{'lower':>6} {'upper':>6} {'cover':>6}  rate among reviewed")
    for slug, p in summary.by_slug.items():
        print(_row(slug, p))
    print(_row("overall", summary.overall))
    print(f"by source: {counts(summary.sources)}")
    print(f"exempted (not reported): {counts(summary.exempted)}")
    print(f"missed (named by the operator, not reported): {counts(summary.missed)}")
    print(f"actions (what was done, not whether the finding was right): "
          f"{counts(summary.actions)}")


def sample(log: Log, n: int, seed: int | None = None) -> list[KeyState]:
    """Draw up to ``n`` unreviewed detector findings, round-robin over slugs.

    Unreviewed means no operator verdict ``smell`` or ``not_smell``. Deterministic for a seed.
    """
    rng = random.Random(seed)
    pools: dict[str, list[KeyState]] = {}
    for (_, key), state in sorted(key_states(log).items()):
        if state.detected() and state.verdict not in ("smell", "not_smell"):
            pools.setdefault(state.slug, []).append(state)
    order = sorted(pools)
    rng.shuffle(order)
    for slug in order:
        rng.shuffle(pools[slug])
    picked: list[KeyState] = []
    while len(picked) < n and any(pools.values()):
        for slug in order:
            if pools[slug] and len(picked) < n:
                picked.append(pools[slug].pop())
    return picked


# -- command line ------------------------------------------------------------------------


class _Parser(argparse.ArgumentParser):
    """An argument parser whose refusals use the script's ``[STOP]`` form, exit 2."""

    def error(self, message: str) -> None:  # type: ignore[override]
        self.print_usage(sys.stderr)
        print(f"[STOP] {self.prog}: {_ascii(message)}", file=sys.stderr)
        sys.exit(2)


def _parser() -> argparse.ArgumentParser:
    common = _Parser(add_help=False)
    common.add_argument("--repo", type=Path, default=Path("."))
    parser = _Parser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("open", parents=[common])
    p.add_argument("--mode", required=True, choices=MODES)
    p.add_argument("--model", required=True)
    p.add_argument("--profile")
    p.add_argument("--target-commit")

    for name in ("add", "missed"):
        p = sub.add_parser(name, parents=[common])
        p.add_argument("--run", required=True)
        p.add_argument("--slug", required=True)
        p.add_argument("--path", required=True)
        p.add_argument("--symbol", required=True)
        p.add_argument("--severity", choices=SEVERITIES)
        if name == "add":
            p.add_argument("--source", choices=("model", "metric"), default="model")
            p.add_argument("--status", choices=("reported", "exempted"), default="reported")
            p.add_argument("--suppressed-by", choices=SUPPRESSORS)
            p.add_argument("--metric", nargs=3, metavar=("NAME", "VALUE", "THRESHOLD"))

    p = sub.add_parser("import-metrics", parents=[common])
    p.add_argument("--run", required=True)
    p.add_argument("file", type=Path, help="smell_metrics.py --jsonl-findings output")

    p = sub.add_parser("dispose", parents=[common])
    p.add_argument("--key", required=True)
    p.add_argument("--by", required=True, choices=("operator", "inferred"))
    p.add_argument("--verdict", choices=VERDICTS)
    p.add_argument("--action", choices=ACTIONS)
    p.add_argument("--run")

    p = sub.add_parser("summary", parents=[common])
    p.add_argument("--by-detector", action="store_true")

    p = sub.add_parser("sample", parents=[common])
    p.add_argument("--n", type=int, default=5)
    p.add_argument("--seed", type=int)
    return parser


def _run_command(args: argparse.Namespace) -> int:
    if args.command == "open":
        run_id, path = open_run(args.repo, args.mode, args.model, args.profile,
                                args.target_commit)
        print(f"run_id: {run_id}")
        print(f"file: {_ascii(str(path))}")
    elif args.command in ("add", "missed"):
        metric = None
        if getattr(args, "metric", None):
            name, value, threshold = args.metric
            try:
                metric = (name, float(value), float(threshold))
            except ValueError as exc:
                raise LogError("metric value and threshold must be numbers") from exc
        record = add_finding(
            args.repo, args.run, args.slug, args.path, args.symbol, severity=args.severity,
            source="missed" if args.command == "missed" else args.source,
            status=getattr(args, "status", "reported"),
            suppressed_by=getattr(args, "suppressed_by", None), metric=metric,
        )
        print(f"recorded {_ascii(record['key'])}")
        if (record["path"].endswith(".py") and record["body_sha"] is None
                and not _LINE_SYMBOL.fullmatch(record["symbol"])):
            print(f"[NOTE] symbol {_ascii(record['symbol'])} was not found in "
                  f"{_ascii(record['path'])}; recorded without a line range")
    elif args.command == "import-metrics":
        done = import_metrics(args.repo, args.run, args.file)
        print(f"imported {done.imported}; already recorded {done.already}; "
              f"refused {len(done.refused)}")
        for reason in done.refused:
            print(f"[STOP] {reason}", file=sys.stderr)
        return 2 if done.refused else 0
    elif args.command == "dispose":
        record = dispose(args.repo, args.key, args.by, args.verdict, args.action, args.run)
        print(f"recorded disposition of {_ascii(record['key'])} in run {record['run_id']}")
    elif args.command == "summary":
        log = read_log(findings_dir(args.repo))
        print(f"findings log: {_ascii(str(log.directory))}  files: {log.files}")
        if log.skipped:
            print(f"[NOTE] skipped {log.skipped} malformed line(s)")
        print("[NOTE] latest disposition per key; only operator verdicts count as reviewed;"
              f" a rate needs >= {MIN_REVIEWED} reviewed and coverage >= {MIN_COVERAGE}")
        if not args.by_detector:
            _print_summary(summarize(log))
            return 0
        detectors = {_detector_id(r): r for r in log.runs.values()}
        for ident, run in sorted(detectors.items()):
            det = run["detector"]
            print(f"\ndetector {ident}: model={_ascii(run['model'])} "
                  f"catalogue={str(det.get('catalogue_sha'))[:12]} "
                  f"skill={str(det.get('skill_sha'))[:12]}")
            _print_summary(summarize(log, ident))
    elif args.command == "sample":
        if args.n < 1:
            raise LogError("--n must be at least 1")
        log = read_log(findings_dir(args.repo))
        if log.skipped:
            print(f"[NOTE] skipped {log.skipped} malformed line(s)")
        picked = sample(log, args.n, args.seed)
        for state in picked:
            lines = (f"L{state.line_start}-{state.line_end}" if state.line_start is not None
                     else "lines unknown")
            print(_ascii(f"{state.slug}:{state.path}:{state.symbol}  {lines}"))
        if len(picked) < args.n:
            print(f"[NOTE] only {len(picked)} unreviewed finding(s) to draw from")
        print("[NOTE] record each verdict with: dispose --key KEY --by operator --verdict ...")
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    """Run one subcommand; return the exit status."""
    args = _parser().parse_args(argv)
    try:
        return _run_command(args)
    except LogError as exc:
        print(f"[STOP] {_ascii(str(exc))}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"[STOP] {type(exc).__name__}: {_ascii(str(exc))}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
