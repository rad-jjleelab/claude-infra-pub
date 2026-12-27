"""Score smell-detection runs against the seeded corpus's labels, by script.

The corpus (``eval/smell-corpus/``) is a set of small synthetic fixtures and a manifest that
labels every smell in them. A run is one detector pass over a copy of the fixtures, written
as a findings file. This script compares runs with the labels; no model judges a match.

What a score means: fixtures written by a model and detected by a model of the same family
measure self-consistency and regression, NOT recall on real research code.

Usage
-----
    python corpus_score.py RUN.jsonl [RUN.jsonl ...]
    python corpus_score.py --json --min-recall 0.8 --max-false-positives 1 r1 r2 r3
    python corpus_score.py --manifest other/manifest.json --subset held_out r1 r2 r3

Inputs
------
The manifest (default: the corpus's ``labels/manifest.json``) maps each fixture file name to
its subset (``tuning`` or ``held_out``) and three label lists. Each label is a canonical slug,
optional ``aliases`` (other canonical slugs under which a report also names it: the two slugs
of the Speculative Generality entry), and one or more qualified symbols, any of which
identifies it:

- ``positives``: every smell present. Labels are complete, so a report that matches none is
  an unlabelled extra and counts as a false positive.
- ``negatives``: near misses that must not be reported. ``allowed_severity`` (optional)
  lists severities at which a report is permitted instead, e.g. ``["LOW"]`` for an exported
  symbol with no in-repo callers, which ``smell-detect`` reporting rule 2 says to report LOW;
  a report with no severity is never permitted. This is the one place a label depends on
  severity.
- ``tolerated``: readings the labeller judged defensible either way; neither credited nor
  penalised, counted separately.

Run files are JSON Lines (UTF-8, a byte order mark allowed) in the shared findings record
format. Only ``finding`` records with ``status`` ``reported`` are scored; ``exempted`` ones are
counted, ``disposition`` records are ignored. Every finding's ``run_id`` needs a ``run``
record. A finding holds names only: its slug is lower-case kebab-case, its path a bare fixture
file name (``m01.py``, as ``findings_log.py`` records it for the copied corpus), its symbol an
ASCII qualified name or ``L<line>``; anything else makes the file unusable.

Matching rule
-------------
A finding matches a label when its slug is the label's slug or one of its aliases, its path
is the label's fixture name, and the symbols match. Two symbols
match when they are equal or one is a dotted prefix of the other (``Report`` matches
``Report.total``; ``Rep`` does not match ``Report``). ``L<line>`` symbols match only when
equal. A finding is checked against positives, then negatives, then tolerated labels. A
positive counts once however many findings hit it; the rest are duplicates (not false
positives). Extras are counted once per distinct (file, slug, symbol).

Per run: positives, true positives, misses, near-miss false positives, unlabelled extras,
recall = TP / positives, precision = TP / (TP + near-miss FP + extras), each for all
fixtures, the tuning subset, the held-out subset, the semantic block (labels and extras
whose slug is in ``SEMANTIC_SLUGS``: the smells no metric can find), and per slug.
Undefined ratios print n/a.

Across runs (at least 3): mean pairwise Jaccard over (fixture, slug, symbol) cells, and
Fleiss' kappa with two categories (reported, not reported). A finding that matches a label
is counted as that label's cell, so prefix variants agree; an extra is its own cell. The
items are every positive and negative label plus every other cell some run reported. Two
empty runs have Jaccard 1. Kappa is undefined when every item is rated alike.

Runs whose ``run`` records differ in model, profile or detector hashes are refused unless
``--allow-mixed``.

Exit status: 0 scored; 1 a ``--min-recall`` or ``--max-false-positives`` threshold missed
by some run (on the ``--subset`` block, default all; a block with no positives has recall
n/a, which is noted, not failed); 2 unusable input (missing or malformed manifest or run
file, a finding that is not names only, a finding without its run, a run given twice, mixed
runs, a threshold out of range, a denied path: one whose name carries a word
``read_scope.py`` always refuses) and any unexpected error, so a crash never reads as a
missed threshold. Output is ASCII: anything else is escaped. Standard library only.

Limits: matching is by name, not location or evidence, so a report on the right symbol for
the wrong reason scores as a hit, and the prefix rule credits a class-level report for a
method's label. Severity is ignored except for ``allowed_severity``. The labels are one
labeller's reading; ``tolerated`` marks where that reading is weakest. ``CANONICAL_SLUGS``
is read from the catalogue by ``findings_log.py``'s parser (an entry's first name, or its
``Slugs:`` line); a run's unknown slug scores as an extra. In
kappa, labelled cells that no run reports count as agreement, so kappa depends on how many
labels the corpus holds and compares only runs over the same manifest. Thresholds are
checked per run, not on the mean.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import re
import sys
from dataclasses import dataclass, field
from itertools import combinations
from pathlib import Path
from typing import Any, Sequence


def _sibling(name: str):
    """Import ``<name>.py`` from this script's directory (``scripts/`` is no package)."""
    key = f"_fowler_{name}"
    if key in sys.modules:
        return sys.modules[key]
    path = Path(__file__).resolve().parent / f"{name}.py"
    spec = importlib.util.spec_from_file_location(key, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[key] = module  # dataclasses resolves annotations through sys.modules
    spec.loader.exec_module(module)
    return module


# The one catalogue parser is findings_log.py's; the slugs are read from the catalogue.
CANONICAL_SLUGS: tuple[str, ...] = tuple(sorted(_sibling("findings_log").load_catalogue().slugs))
SEMANTIC_SLUGS: tuple[str, ...] = (
    "feature-envy", "mysterious-name", "speculative-generality", "zero-production-callers",
    "repeated-switches-selection", "repeated-switches-ownership", "message-chains",
    "duplicated-code", "temporary-field", "middle-man", "primitive-obsession", "data-clumps",
)
SUBSETS: tuple[str, ...] = ("tuning", "held_out")
BLOCKS: tuple[str, ...] = ("all", *SUBSETS, "semantic")
SEVERITIES: tuple[str, ...] = ("HIGH", "MEDIUM", "LOW")
LABEL_KINDS: dict[str, str] = {
    "positives": "positive", "negatives": "negative", "tolerated": "tolerated",
}
DEFAULT_MANIFEST = (
    Path(__file__).resolve().parent.parent / "eval" / "smell-corpus" / "labels" / "manifest.json"
)
_SYMBOL = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*")
_LINE_SYMBOL = re.compile(r"L\d+")
_SLUG = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*")
_FILE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*\.py")


class CorpusError(Exception):
    """The manifest or a run file cannot be used."""


_denied_by = _sibling("read_scope").denied_by


def _ascii(text: object) -> str:
    """``text`` with every non-ASCII character escaped, so any console can print it."""
    return str(text).encode("ascii", "backslashreplace").decode("ascii")


def _say(text: object) -> None:
    print(_ascii(text))


def _open_text(path: Path) -> str:
    """Read an input file unless its path carries a denied word."""
    reason = _denied_by(Path(path).resolve().as_posix())
    if reason:
        raise CorpusError(f"{path}: refused ({reason})")
    try:
        return Path(path).read_text(encoding="utf-8-sig")
    except (OSError, UnicodeDecodeError) as exc:
        raise CorpusError(f"{path}: cannot read ({type(exc).__name__})") from exc


def symbol_matches(a: str, b: str) -> bool:
    """True when ``a`` and ``b`` are equal or one is a dotted prefix of the other.

    Parameters
    ----------
    a, b : str
        Qualified names (``Cls.method``) or ``L<line>`` locators.

    Returns
    -------
    bool
        ``Report`` matches ``Report.total``; ``Rep`` matches neither. A ``L<line>``
        locator matches only itself.
    """
    if a == b:
        return True
    if _LINE_SYMBOL.fullmatch(a) or _LINE_SYMBOL.fullmatch(b):
        return False
    return a.startswith(b + ".") or b.startswith(a + ".")


@dataclass(frozen=True)
class Label:
    """One labelled cell of the corpus.

    Attributes
    ----------
    fixture : str
        Fixture file name, e.g. ``m01.py``.
    kind : str
        ``positive``, ``negative`` or ``tolerated``.
    slug : str
        Canonical smell slug.
    aliases : tuple of str
        Other canonical slugs under which a report also names this label (the two slugs of
        one catalogue entry, e.g. ``speculative-generality`` for ``zero-production-callers``).
    symbols : tuple of str
        Qualified names, any of which identifies the label; the first is its cell name.
    allowed_severity : tuple of str
        For a negative: severities at which a report is permitted.
    """

    fixture: str
    kind: str
    slug: str
    symbols: tuple[str, ...]
    allowed_severity: tuple[str, ...] = ()
    aliases: tuple[str, ...] = ()

    @property
    def cell(self) -> str:
        """The label's identity as ``file:slug:symbol``."""
        return f"{self.fixture}:{self.slug}:{self.symbols[0]}"

    def matches(self, finding: Finding) -> bool:
        """True when ``finding`` names this label (see the module's matching rule)."""
        return (
            finding.slug in (self.slug, *self.aliases)
            and finding.file == self.fixture
            and any(symbol_matches(finding.symbol, s) for s in self.symbols)
        )


@dataclass(frozen=True)
class Manifest:
    """The corpus labels: each fixture's subset, and every label."""

    subsets: dict[str, str]
    labels: tuple[Label, ...]


@dataclass(frozen=True)
class Finding:
    """One reported or exempted finding, reduced to what scoring needs."""

    slug: str
    file: str
    symbol: str
    severity: str | None
    status: str

    @property
    def cell(self) -> str:
        """The finding's identity as ``file:slug:symbol``."""
        return f"{self.file}:{self.slug}:{self.symbol}"


@dataclass
class Run:
    """One detector run: its ``run`` record and its findings."""

    run_id: str
    record: dict[str, Any]
    source: str
    findings: list[Finding] = field(default_factory=list)

    @property
    def identity(self) -> tuple[Any, ...]:
        """Model and detector fields that must agree across the runs scored together."""
        det = self.record.get("detector") or {}
        return (
            self.record.get("model"), det.get("catalogue_sha"), det.get("skill_sha"),
            det.get("profile"), det.get("profile_sha"),
        )


def _str_list(value: Any, where: str) -> tuple[str, ...]:
    """Validate a non-empty list of strings."""
    if not isinstance(value, list) or not value or not all(isinstance(v, str) for v in value):
        raise CorpusError(f"{where}: want a non-empty list of strings")
    return tuple(value)


def load_manifest(path: Path) -> Manifest:
    """Read and validate a corpus manifest.

    Parameters
    ----------
    path : Path
        ``labels/manifest.json``.

    Returns
    -------
    Manifest

    Raises
    ------
    CorpusError
        If the file is missing, is not JSON, or breaks the schema in the module docstring.
    """
    try:
        data = json.loads(_open_text(path))
    except json.JSONDecodeError as exc:
        raise CorpusError(f"{path}: not JSON ({exc})") from exc
    if not isinstance(data, dict) or data.get("schema") != 1:
        raise CorpusError(f"{path}: want an object with schema 1")
    fixtures = data.get("fixtures")
    if not isinstance(fixtures, dict) or not fixtures:
        raise CorpusError(f"{path}: 'fixtures' must be a non-empty object")
    subsets: dict[str, str] = {}
    labels: list[Label] = []
    for name, entry in fixtures.items():
        where = f"{path}: {name}"
        if not isinstance(entry, dict) or entry.get("subset") not in SUBSETS:
            raise CorpusError(f"{where}: 'subset' must be one of {', '.join(SUBSETS)}")
        subsets[name] = entry["subset"]
        for key, kind in LABEL_KINDS.items():
            items = entry.get(key)
            if not isinstance(items, list):
                raise CorpusError(f"{where}: '{key}' must be a list")
            for item in items:
                if not isinstance(item, dict) or item.get("slug") not in CANONICAL_SLUGS:
                    raise CorpusError(f"{where}: {key} entry has no canonical slug: {item}")
                symbols = _str_list(item.get("symbols"), f"{where}: {item['slug']} symbols")
                if not all(_SYMBOL.fullmatch(s) or _LINE_SYMBOL.fullmatch(s) for s in symbols):
                    raise CorpusError(f"{where}: {item['slug']}: bad symbol in {symbols}")
                aliases: tuple[str, ...] = ()
                if "aliases" in item:
                    aliases = _str_list(item["aliases"], f"{where}: aliases")
                    if not set(aliases) <= set(CANONICAL_SLUGS) or item["slug"] in aliases:
                        raise CorpusError(f"{where}: aliases must be other canonical slugs")
                allowed: tuple[str, ...] = ()
                if "allowed_severity" in item:
                    allowed = _str_list(item["allowed_severity"], f"{where}: allowed_severity")
                    if kind != "negative" or not set(allowed) <= set(SEVERITIES):
                        raise CorpusError(f"{where}: allowed_severity only on negatives, "
                                          f"from {', '.join(SEVERITIES)}")
                labels.append(Label(name, kind, item["slug"], symbols, allowed, aliases))
    return Manifest(subsets, tuple(labels))


def _finding(obj: dict[str, Any], where: str) -> Finding:
    """Validate one ``finding`` record."""
    for key in ("slug", "path", "symbol", "status"):
        if not isinstance(obj.get(key), str) or not obj[key]:
            raise CorpusError(f"{where}: finding needs a string '{key}'")
    # Names only: a record never holds source text or a literal, and none is printed.
    if not _SLUG.fullmatch(obj["slug"]):
        raise CorpusError(f"{where}: slug is not a lower-case kebab-case name")
    if not _FILE.fullmatch(obj["path"]):
        raise CorpusError(f"{where}: path is not a bare fixture file name (mNN.py)")
    if not (_SYMBOL.fullmatch(obj["symbol"]) or _LINE_SYMBOL.fullmatch(obj["symbol"])):
        raise CorpusError(f"{where}: symbol is not an ASCII qualified name or L<line>")
    if obj["status"] not in ("reported", "exempted"):
        raise CorpusError(f"{where}: status must be reported or exempted")
    severity = obj.get("severity")
    if severity is not None and severity not in SEVERITIES:
        raise CorpusError(f"{where}: severity must be one of {', '.join(SEVERITIES)} or null")
    return Finding(obj["slug"], obj["path"], obj["symbol"], severity, obj["status"])


def load_runs(paths: Sequence[Path]) -> list[Run]:
    """Read run files and group their findings by run.

    Parameters
    ----------
    paths : sequence of Path
        Findings files (JSON Lines). One file may hold several runs.

    Returns
    -------
    list of Run
        In the order their ``run`` records appear.

    Raises
    ------
    CorpusError
        On a line that is not a JSON object, an unknown record type, a run given twice, a
        finding whose run has no ``run`` record, or no run at all.
    """
    runs: dict[str, Run] = {}
    pending: list[tuple[str, Finding]] = []
    for path in paths:
        for number, line in enumerate(_open_text(path).splitlines(), start=1):
            where = f"{path}:{number}"
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError as exc:
                raise CorpusError(f"{where}: not JSON ({exc.msg})") from exc
            if not isinstance(obj, dict) or not isinstance(obj.get("run_id", ""), str):
                raise CorpusError(f"{where}: not a record object")
            kind = obj.get("type")
            if kind == "run":
                run_id = obj.get("run_id")
                if not run_id or not isinstance(obj.get("detector"), dict):
                    raise CorpusError(f"{where}: run record needs run_id and detector")
                if run_id in runs:
                    raise CorpusError(f"{where}: run {run_id} given twice")
                runs[run_id] = Run(run_id, obj, str(path))
            elif kind == "finding":
                pending.append((obj.get("run_id", ""), _finding(obj, where)))
            elif kind != "disposition":
                raise CorpusError(f"{where}: unknown record type {kind!r}")
    for run_id, finding in pending:
        if run_id not in runs:
            raise CorpusError(f"finding for run {run_id!r} has no run record")
        runs[run_id].findings.append(finding)
    if not runs:
        raise CorpusError("no run records in the run files")
    return list(runs.values())


def _ratio(num: int, den: int) -> float | None:
    return num / den if den else None


def _counts() -> dict[str, Any]:
    return dict.fromkeys(
        ("positives", "true_positives", "misses", "near_miss_fp", "extras", "duplicates",
         "tolerated", "permitted"), 0)


def _finish(c: dict[str, Any]) -> dict[str, Any]:
    c["false_positives"] = c["near_miss_fp"] + c["extras"]
    c["recall"] = _ratio(c["true_positives"], c["positives"])
    c["precision"] = _ratio(c["true_positives"], c["true_positives"] + c["false_positives"])
    return c


def classify(manifest: Manifest, run: Run) -> dict[str, Any]:
    """Assign each reported finding of ``run`` to a label or to the extras.

    Returns
    -------
    dict
        ``hit`` (labels hit, with the findings that hit them), ``permitted`` (negatives
        reported at an allowed severity), ``tolerated``, ``duplicates`` (findings beyond the
        first on a positive), ``extras`` (distinct unlabelled cells), ``exempted`` count.
    """
    hit: dict[Label, list[Finding]] = {}
    permitted: set[Label] = set()
    tolerated: set[Label] = set()
    extras: dict[str, Finding] = {}
    exempted = 0
    order = {"positive": 0, "negative": 1, "tolerated": 2}
    labels = sorted(manifest.labels, key=lambda lab: order[lab.kind])
    for finding in run.findings:
        if finding.status != "reported":
            exempted += 1
            continue
        label = next((lab for lab in labels if lab.matches(finding)), None)
        if label is None:
            extras.setdefault(finding.cell, finding)
        elif label.kind == "tolerated":
            tolerated.add(label)
        elif label.kind == "negative" and finding.severity in label.allowed_severity:
            permitted.add(label)
        else:
            hit.setdefault(label, []).append(finding)
    return {"hit": hit, "permitted": permitted, "tolerated": tolerated, "extras": extras,
            "exempted": exempted}


def score_run(manifest: Manifest, run: Run) -> dict[str, Any]:
    """Score one run: counts and ratios for all fixtures, each subset and each slug.

    Parameters
    ----------
    manifest : Manifest
    run : Run

    Returns
    -------
    dict
        ``run_id``, ``model``, ``mode``, ``exempted``, ``subsets`` (``all``, ``tuning``,
        ``held_out``, ``semantic``; each a counts dict with ``recall`` and ``precision``),
        ``per_slug``,
        and the cell lists ``missed_cells``, ``near_miss_cells``, ``extra_cells``.
    """
    sorted_out = classify(manifest, run)
    subsets = {name: _counts() for name in BLOCKS}
    per_slug: dict[str, dict[str, Any]] = {}

    def bump(fixture: str, slug: str, key: str, amount: int = 1) -> None:
        targets = [subsets["all"], per_slug.setdefault(slug, _counts())]
        if fixture in manifest.subsets:
            targets.append(subsets[manifest.subsets[fixture]])
        if slug in SEMANTIC_SLUGS:
            targets.append(subsets["semantic"])
        for counts in targets:
            counts[key] += amount

    missed, near = [], []
    for label in manifest.labels:
        found = sorted_out["hit"].get(label)
        if label.kind == "positive":
            bump(label.fixture, label.slug, "positives")
            if found:
                bump(label.fixture, label.slug, "true_positives")
                bump(label.fixture, label.slug, "duplicates", len(found) - 1)
            else:
                bump(label.fixture, label.slug, "misses")
                missed.append(label.cell)
        elif label.kind == "negative" and found:
            bump(label.fixture, label.slug, "near_miss_fp")
            near.append(label.cell)
    for label in sorted_out["permitted"]:
        bump(label.fixture, label.slug, "permitted")
    for label in sorted_out["tolerated"]:
        bump(label.fixture, label.slug, "tolerated")
    for finding in sorted_out["extras"].values():
        bump(finding.file, finding.slug, "extras")
    return {
        "run_id": run.run_id,
        "model": run.record.get("model"),
        "mode": run.record.get("mode"),
        "source": run.source,
        "exempted": sorted_out["exempted"],
        "subsets": {name: _finish(c) for name, c in subsets.items()},
        "per_slug": {slug: _finish(per_slug[slug]) for slug in sorted(per_slug)},
        "missed_cells": sorted(missed),
        "near_miss_cells": sorted(near),
        "extra_cells": sorted(sorted_out["extras"]),
        "unknown_files": sorted({f.file for f in sorted_out["extras"].values()
                                 if f.file not in manifest.subsets}),
    }


def _run_cells(manifest: Manifest, run: Run) -> set[str]:
    """Cells a run reported, a finding on a label counted as that label's cell."""
    sorted_out = classify(manifest, run)
    cells = {label.cell for label in sorted_out["hit"]}
    cells |= {label.cell for label in sorted_out["permitted"] | sorted_out["tolerated"]}
    return cells | set(sorted_out["extras"])


def agreement(manifest: Manifest, runs: Sequence[Run]) -> dict[str, Any] | None:
    """Agreement across runs: mean pairwise Jaccard and Fleiss' kappa.

    Parameters
    ----------
    manifest : Manifest
    runs : sequence of Run
        At least 3, else ``None``.

    Returns
    -------
    dict or None
        ``runs``, ``mean_jaccard``, ``pairs``, ``fleiss_kappa`` (``None`` when undefined),
        ``items``, ``raters``, ``cell_reports`` (cells reported, summed over runs),
        ``p_observed`` and ``p_expected``.
    """
    if len(runs) < 3:
        return None
    per_run = [_run_cells(manifest, run) for run in runs]
    jaccards = []
    for a, b in combinations(per_run, 2):
        union = a | b
        jaccards.append(len(a & b) / len(union) if union else 1.0)
    items = {lab.cell for lab in manifest.labels if lab.kind != "tolerated"}
    items |= set().union(*per_run)
    n = len(runs)
    reported = [sum(cell in cells for cells in per_run) for cell in sorted(items)]
    p_i = [(k * (k - 1) + (n - k) * (n - k - 1)) / (n * (n - 1)) for k in reported]
    p_bar = sum(p_i) / len(p_i)
    p_yes = sum(reported) / (n * len(items))
    p_e = p_yes**2 + (1 - p_yes) ** 2
    kappa = None if p_e >= 1.0 else (p_bar - p_e) / (1 - p_e)
    return {
        "runs": n,
        "pairs": len(jaccards),
        "mean_jaccard": sum(jaccards) / len(jaccards),
        "fleiss_kappa": kappa,
        "items": len(items),
        "raters": n,
        "cell_reports": sum(reported),
        "p_observed": p_bar,
        "p_expected": p_e,
    }


def _fmt(value: float | None) -> str:
    return "n/a" if value is None else f"{value:.3f}"


def _line(name: str, c: dict[str, Any]) -> str:
    return (
        f"  {name:<46} recall {_fmt(c['recall'])} ({c['true_positives']}/{c['positives']})"
        f"  precision {_fmt(c['precision'])} ({c['true_positives']}/"
        f"{c['true_positives'] + c['false_positives']})  misses {c['misses']}"
        f"  near-miss FP {c['near_miss_fp']}  extras {c['extras']}"
        f"  tolerated {c['tolerated']}  permitted {c['permitted']}  dup {c['duplicates']}"
    )


def _print_text(scores: list[dict[str, Any]], agree: dict[str, Any] | None) -> None:
    for score in scores:
        _say(f"run {score['run_id']}  model {score['model']}  mode {score['mode']}"
             f"  exempted {score['exempted']}")
        for name, counts in score["subsets"].items():
            _say(_line(name, counts))
        for slug, counts in score["per_slug"].items():
            _say(_line(f"slug {slug}", counts))
        for key, tag in (("missed_cells", "miss"), ("near_miss_cells", "near-miss FP"),
                         ("extra_cells", "extra")):
            for cell in score[key]:
                _say(f"  [{tag}] {cell}")
    if agree is None:
        _say("agreement needs 3 runs")
    else:
        _say(
            f"agreement over {agree['runs']} runs: mean pairwise Jaccard "
            f"{_fmt(agree['mean_jaccard'])} ({agree['pairs']} pairs); Fleiss kappa "
            f"{_fmt(agree['fleiss_kappa'])} ({agree['items']} items x {agree['raters']} "
            f"raters, {agree['cell_reports']} cell reports, P_o {_fmt(agree['p_observed'])}"
            f", P_e {_fmt(agree['p_expected'])})"
        )


def _thresholds(scores: list[dict[str, Any]], subset: str, min_recall: float | None,
                max_fp: int | None) -> tuple[list[str], list[str]]:
    """(failures, notes) of the threshold flags; an undefined recall is noted, not failed."""
    failures: list[str] = []
    notes: list[str] = []
    for score in scores:
        counts = score["subsets"][subset]
        recall = counts["recall"]
        if min_recall is not None and recall is None:
            notes.append(f"run {score['run_id']}: {subset} recall n/a (no positives), "
                         "--min-recall not applicable")
        elif min_recall is not None and recall < min_recall:
            failures.append(f"run {score['run_id']}: {subset} recall {recall:.3f} "
                            f"< {min_recall}")
        fps = counts["false_positives"]
        if max_fp is not None and fps > max_fp:
            failures.append(f"run {score['run_id']}: {subset} false positives {fps} > {max_fp}")
    return failures, notes


def _score(args: argparse.Namespace) -> int:
    """Everything ``main`` does after parsing; returns the exit status."""
    if args.min_recall is not None and not 0.0 <= args.min_recall <= 1.0:
        _say("[STOP] --min-recall must lie in [0, 1]")
        return 2
    if args.max_false_positives is not None and args.max_false_positives < 0:
        _say("[STOP] --max-false-positives must be 0 or more")
        return 2
    try:
        manifest = load_manifest(args.manifest)
        runs = load_runs(args.runs)
    except CorpusError as exc:
        _say(f"[STOP] {exc}")
        return 2
    identities = {run.identity for run in runs}
    if len(identities) > 1 and not args.allow_mixed:
        _say("[STOP] runs differ in model, profile or detector hashes "
             "(model, catalogue_sha, skill_sha, profile, profile_sha):")
        for run in runs:
            _say(f"  {run.run_id}: {run.identity}")
        _say("Score them separately, or pass --allow-mixed.")
        return 2

    scores = [score_run(manifest, run) for run in runs]
    agree = agreement(manifest, runs)
    failures, notes = _thresholds(scores, args.subset, args.min_recall,
                                  args.max_false_positives)
    code = 1 if failures else 0
    notes += [f"run {s['run_id']}: mode {s['mode']!r}, not 'eval'" for s in scores
              if s["mode"] != "eval"]
    notes += [f"run {s['run_id']}: findings on files not in the manifest: "
              f"{', '.join(s['unknown_files'])}" for s in scores if s["unknown_files"]]
    if len(identities) > 1:
        notes.append("mixed runs scored together (--allow-mixed)")

    if args.json:
        doc = {"runs": scores, "agreement": agree, "notes": notes, "failures": failures,
               "exit": code}
        if agree is None:
            doc["agreement_note"] = "agreement needs 3 runs"
        _say(json.dumps(doc, ensure_ascii=True, indent=1, sort_keys=True))
        return code
    _print_text(scores, agree)
    for note in notes:
        _say(f"[NOTE] {note}")
    for failure in failures:
        _say(f"[STOP] {failure}")
    return code


def main(argv: Sequence[str] | None = None) -> int:
    """Score run files against the corpus manifest; see the module docstring.

    Exit 1 means only that a threshold was missed: any unexpected error is reported as
    ``[STOP]`` and exits 2, so a crash never reads as a regression.
    """
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("runs", nargs="+", type=Path, metavar="RUN")
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--json", action="store_true", help="print one JSON document")
    parser.add_argument("--allow-mixed", action="store_true",
                        help="score runs whose model or detector hashes differ")
    parser.add_argument("--min-recall", type=float, metavar="X")
    parser.add_argument("--max-false-positives", type=int, metavar="N")
    parser.add_argument("--subset", choices=BLOCKS, default="all",
                        help="block the thresholds apply to")
    args = parser.parse_args(argv)
    try:
        return _score(args)
    except Exception as exc:  # noqa: BLE001 - exit 1 is reserved for a missed threshold
        _say(f"[STOP] unexpected {type(exc).__name__}: {exc}")
        return 2


if __name__ == "__main__":
    sys.exit(main())
