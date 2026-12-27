"""Tests for scripts/corpus_score.py and the seeded smell corpus it scores against.

The scorer tests use small manifests and run files written under ``tmp_path``; only the last
group reads the real corpus, and only to check that its labels are internally consistent.
"""
from __future__ import annotations

import ast
import importlib.util
import io
import json
import re
import sys
import tokenize
from itertools import combinations
from pathlib import Path

import pytest

_PLUGIN = Path(__file__).resolve().parent.parent
_SCRIPTS = _PLUGIN / "scripts"
_CORPUS = _PLUGIN / "eval" / "smell-corpus"


def _load(name: str):
    spec = importlib.util.spec_from_file_location(name, _SCRIPTS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


corpus_score = _load("corpus_score")


# -- helpers ------------------------------------------------------------------------------


def _manifest(tmp_path: Path) -> Path:
    """Two tuning fixtures and one held-out fixture, every label kind present."""
    data = {
        "schema": 1,
        "fixtures": {
            "a.py": {
                "subset": "tuning",
                "positives": [
                    {"slug": "feature-envy", "symbols": ["Report.total"]},
                    {"slug": "middle-man", "symbols": ["Proxy"]},
                ],
                "negatives": [],
                "tolerated": [{"slug": "data-class", "symbols": ["Item"]}],
            },
            "b.py": {
                "subset": "tuning",
                "positives": [],
                "negatives": [
                    {"slug": "global-data", "symbols": ["LIMIT"]},
                    {
                        "slug": "speculative-generality",
                        "symbols": ["Client"],
                        "allowed_severity": ["LOW"],
                    },
                ],
                "tolerated": [],
            },
            "c.py": {
                "subset": "held_out",
                "positives": [{"slug": "duplicated-code", "symbols": ["load_a", "load_b"]}],
                "negatives": [],
                "tolerated": [],
            },
        },
    }
    path = tmp_path / "manifest.json"
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


def _run_record(run_id: str, model: str = "m-1", catalogue: str = "c1") -> dict:
    return {
        "type": "run", "schema": 1, "run_id": run_id, "utc": "2000-01-01T00:00:00Z",
        "mode": "eval", "model": model, "repo_key": "k", "target_commit": None,
        "detector": {
            "catalogue_sha": catalogue, "skill_sha": "s1", "profile": "default",
            "profile_sha": None, "plugin_version": None,
        },
    }


def _finding(run_id: str, slug: str, path: str, symbol: str, severity: str | None = None,
             status: str = "reported") -> dict:
    return {
        "type": "finding", "run_id": run_id, "key": f"{slug}:{path}:{symbol}", "slug": slug,
        "path": path, "symbol": symbol, "line_start": None, "line_end": None,
        "severity": severity, "source": "model", "status": status, "suppressed_by": None,
        "blob_sha": None, "body_sha": None, "metric": None,
    }


def _run_file(tmp_path: Path, name: str, records: list[dict]) -> Path:
    path = tmp_path / name
    text = "".join(json.dumps(r, ensure_ascii=True) + "\n" for r in records)
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


def _cells(run_id: str, cells: list[tuple[str, str, str]], **kw) -> list[dict]:
    return [_run_record(run_id, **kw)] + [_finding(run_id, s, p, y) for p, s, y in cells]


# -- symbol matching ----------------------------------------------------------------------


@pytest.mark.parametrize(
    ("a", "b", "expected"),
    [
        ("Report.total", "Report.total", True),
        ("Report", "Report.total", True),
        ("Report.total", "Report", True),
        ("Rep", "Report", False),
        ("Report.tot", "Report.total", False),
        ("Other.total", "Report.total", False),
        ("L12", "L12", True),
        ("L12", "L13", False),
    ],
)
def test_symbols_match_when_equal_or_one_is_a_dotted_prefix(a: str, b: str, expected: bool):
    assert corpus_score.symbol_matches(a, b) is expected


# -- scoring one run ----------------------------------------------------------------------


def test_scores_true_positives_misses_near_miss_false_positives_and_extras(tmp_path: Path):
    manifest = corpus_score.load_manifest(_manifest(tmp_path))
    records = [
        _run_record("r1"),
        _finding("r1", "feature-envy", "a.py", "Report"),            # TP by prefix
        _finding("r1", "feature-envy", "a.py", "Report.total"),      # duplicate of the TP
        _finding("r1", "global-data", "b.py", "LIMIT"),              # near-miss FP
        _finding("r1", "data-class", "a.py", "Item"),                # tolerated
        _finding("r1", "loops", "a.py", "Report.total"),             # unlabelled extra
        _finding("r1", "middle-man", "a.py", "Proxy", status="exempted"),  # not reported
    ]
    runs = corpus_score.load_runs([_run_file(tmp_path, "r1.jsonl", records)])
    score = corpus_score.score_run(manifest, runs[0])
    every = score["subsets"]["all"]
    assert every["positives"] == 3
    assert every["true_positives"] == 1
    assert every["misses"] == 2
    assert every["near_miss_fp"] == 1
    assert every["extras"] == 1
    assert every["false_positives"] == 2
    assert every["duplicates"] == 1
    assert every["tolerated"] == 1
    assert every["recall"] == pytest.approx(1 / 3)
    assert every["precision"] == pytest.approx(1 / 3)
    assert score["exempted"] == 1
    assert score["subsets"]["held_out"]["positives"] == 1
    assert score["subsets"]["held_out"]["true_positives"] == 0
    assert score["subsets"]["tuning"]["true_positives"] == 1
    assert score["per_slug"]["feature-envy"]["true_positives"] == 1
    assert score["per_slug"]["middle-man"]["misses"] == 1
    assert score["per_slug"]["loops"]["false_positives"] == 1
    assert "a.py:loops:Report.total" in score["extra_cells"]
    assert "b.py:global-data:LIMIT" in score["near_miss_cells"]
    assert "a.py:middle-man:Proxy" in score["missed_cells"]


def test_a_positive_with_several_symbols_is_hit_by_any_of_them(tmp_path: Path):
    manifest = corpus_score.load_manifest(_manifest(tmp_path))
    records = _cells("r1", [("c.py", "duplicated-code", "load_b")])
    run = corpus_score.load_runs([_run_file(tmp_path, "r.jsonl", records)])[0]
    score = corpus_score.score_run(manifest, run)
    assert score["subsets"]["held_out"]["true_positives"] == 1
    assert score["subsets"]["held_out"]["recall"] == 1.0


@pytest.mark.parametrize(("severity", "near_miss", "permitted"),
                         [("LOW", 0, 1), ("MEDIUM", 1, 0), (None, 1, 0)])
def test_a_conditional_negative_is_permitted_only_at_its_allowed_severity(
    tmp_path: Path, severity: str | None, near_miss: int, permitted: int
):
    manifest = corpus_score.load_manifest(_manifest(tmp_path))
    records = [_run_record("r1"),
               _finding("r1", "speculative-generality", "b.py", "Client", severity)]
    run = corpus_score.load_runs([_run_file(tmp_path, "r.jsonl", records)])[0]
    every = corpus_score.score_run(manifest, run)["subsets"]["all"]
    assert every["near_miss_fp"] == near_miss
    assert every["permitted"] == permitted


def test_semantic_block_counts_only_the_slugs_no_metric_can_find(tmp_path: Path):
    path = tmp_path / "m.json"
    path.write_text(json.dumps({"schema": 1, "fixtures": {"a.py": {
        "subset": "tuning", "negatives": [], "tolerated": [],
        "positives": [{"slug": "feature-envy", "symbols": ["f"]},
                      {"slug": "long-function", "symbols": ["g"]}]}}}), encoding="utf-8")
    manifest = corpus_score.load_manifest(path)
    records = _cells("r1", [("a.py", "feature-envy", "f"), ("a.py", "loops", "g")])
    run = corpus_score.load_runs([_run_file(tmp_path, "r.jsonl", records)])[0]
    subsets = corpus_score.score_run(manifest, run)["subsets"]
    assert subsets["all"]["recall"] == 0.5
    assert subsets["semantic"]["positives"] == 1
    assert subsets["semantic"]["recall"] == 1.0
    assert subsets["semantic"]["extras"] == 0
    assert set(corpus_score.SEMANTIC_SLUGS) <= set(corpus_score.CANONICAL_SLUGS)


def test_precision_is_none_when_nothing_was_reported(tmp_path: Path):
    manifest = corpus_score.load_manifest(_manifest(tmp_path))
    run = corpus_score.load_runs([_run_file(tmp_path, "r.jsonl", [_run_record("r1")])])[0]
    every = corpus_score.score_run(manifest, run)["subsets"]["all"]
    assert every["precision"] is None
    assert every["recall"] == 0.0


# -- agreement ----------------------------------------------------------------------------


def test_agreement_is_mean_pairwise_jaccard_and_fleiss_kappa(tmp_path: Path):
    manifest = corpus_score.load_manifest(_manifest(tmp_path))
    files = [
        _run_file(tmp_path, "1.jsonl", _cells("r1", [("a.py", "feature-envy", "Report.total"),
                                                     ("a.py", "middle-man", "Proxy")])),
        _run_file(tmp_path, "2.jsonl", _cells("r2", [("a.py", "feature-envy", "Report")])),
        _run_file(tmp_path, "3.jsonl", _cells("r3", [("a.py", "feature-envy", "Report.total"),
                                                     ("b.py", "loops", "f")])),
    ]
    runs = corpus_score.load_runs(files)
    result = corpus_score.agreement(manifest, runs)
    # r1={P1,P2} r2={P1} r3={P1,E}: Jaccard 1/2, 1/3, 1/2.
    assert result["mean_jaccard"] == pytest.approx(4 / 9)
    # Items: 3 positives, 2 negatives, 1 extra; n = 3 raters.
    assert result["items"] == 6
    assert result["raters"] == 3
    reported = [3, 1, 0, 0, 0, 1]
    p_bar = sum((k * (k - 1) + (3 - k) * (2 - k)) / 6 for k in reported) / 6
    p_yes = sum(reported) / 18
    p_e = p_yes**2 + (1 - p_yes) ** 2
    assert result["fleiss_kappa"] == pytest.approx((p_bar - p_e) / (1 - p_e))
    assert result["cell_reports"] == 5


def test_agreement_needs_three_runs(tmp_path: Path, capsys: pytest.CaptureFixture[str]):
    manifest = _manifest(tmp_path)
    files = [_run_file(tmp_path, f"{i}.jsonl", _cells(f"r{i}", [])) for i in range(2)]
    assert corpus_score.main(["--manifest", str(manifest), *map(str, files)]) == 0
    assert "agreement needs 3 runs" in capsys.readouterr().out


# -- the command --------------------------------------------------------------------------


def test_json_output_and_exit_zero(tmp_path: Path, capsys: pytest.CaptureFixture[str]):
    manifest = _manifest(tmp_path)
    files = [_run_file(tmp_path, f"{i}.jsonl",
                       _cells(f"r{i}", [("a.py", "middle-man", "Proxy")])) for i in range(3)]
    code = corpus_score.main(["--manifest", str(manifest), "--json", *map(str, files)])
    assert code == 0
    doc = json.loads(capsys.readouterr().out)
    assert len(doc["runs"]) == 3
    assert doc["agreement"]["mean_jaccard"] == 1.0
    assert doc["exit"] == 0


def test_thresholds_make_it_a_tripwire(tmp_path: Path, capsys: pytest.CaptureFixture[str]):
    manifest = str(_manifest(tmp_path))
    run = str(_run_file(tmp_path, "r.jsonl", _cells("r1", [("a.py", "middle-man", "Proxy"),
                                                           ("b.py", "global-data", "LIMIT")])))
    assert corpus_score.main(["--manifest", manifest, "--min-recall", "0.3", run]) == 0
    assert corpus_score.main(["--manifest", manifest, "--min-recall", "0.5", run]) == 1
    assert corpus_score.main(["--manifest", manifest, "--max-false-positives", "1", run]) == 0
    assert corpus_score.main(["--manifest", manifest, "--max-false-positives", "0", run]) == 1
    tuning = ["--subset", "tuning", "--min-recall", "0.5"]
    assert corpus_score.main(["--manifest", manifest, *tuning, run]) == 0


def test_mixed_detectors_are_refused_unless_allowed(tmp_path: Path):
    manifest = str(_manifest(tmp_path))
    one = str(_run_file(tmp_path, "1.jsonl", _cells("r1", [])))
    two = str(_run_file(tmp_path, "2.jsonl", _cells("r2", [], catalogue="c2")))
    three = str(_run_file(tmp_path, "3.jsonl", _cells("r3", [], model="m-2")))
    assert corpus_score.main(["--manifest", manifest, one, two]) == 2
    assert corpus_score.main(["--manifest", manifest, one, three]) == 2
    assert corpus_score.main(["--manifest", manifest, "--allow-mixed", one, two, three]) == 0


@pytest.mark.parametrize(
    "lines",
    [
        ["not json"],
        [json.dumps(_finding("r9", "middle-man", "a.py", "Proxy"))],          # no run record
        [json.dumps(_run_record("r1")), json.dumps(_run_record("r1"))],       # run given twice
        [json.dumps(_run_record("r1")), json.dumps(_finding("r1", "x", "a.py", "a b"))],
        [json.dumps({"type": "mystery"})],
        [],
    ],
)
def test_unusable_run_files_exit_two(tmp_path: Path, lines: list[str]):
    manifest = str(_manifest(tmp_path))
    run = tmp_path / "bad.jsonl"
    run.write_text("".join(line + "\n" for line in lines), encoding="utf-8")
    assert corpus_score.main(["--manifest", manifest, str(run)]) == 2


def test_unusable_manifest_and_denied_paths_exit_two(tmp_path: Path):
    run = str(_run_file(tmp_path, "r.jsonl", _cells("r1", [])))
    assert corpus_score.main(["--manifest", str(tmp_path / "none.json"), run]) == 2
    bad = tmp_path / "bad.json"
    bad.write_text(json.dumps({"schema": 1, "fixtures": {"a.py": {
        "subset": "tuning", "positives": [{"slug": "no-such-smell", "symbols": ["f"]}],
        "negatives": [], "tolerated": []}}}), encoding="utf-8")
    assert corpus_score.main(["--manifest", str(bad), run]) == 2
    denied = tmp_path / "RedCap_runs"
    denied.mkdir()
    hidden = _run_file(denied, "r.jsonl", _cells("r1", []))
    assert corpus_score.main(["--manifest", str(_manifest(tmp_path)), str(hidden)]) == 2


@pytest.mark.parametrize(
    ("slug", "path", "symbol"),
    [
        ("return account.principal + interest", "a.py", "Report"),
        ("feature-envy", 'api_key = "hunter2"', "Report"),
        ("feature-envy", "print('secret literal')/a.py", "Report"),
        ("feature-envy", "sub/a.py", "Report"),
        ("feature-envy", "a.py", "Report." + chr(0x3BB)),
        ("feature-envy", "a.py", "Report\n"),
        ("Feature-Envy", "a.py", "Report"),
    ],
)
def test_a_finding_must_hold_names_only(tmp_path: Path, slug: str, path: str, symbol: str):
    manifest = str(_manifest(tmp_path))
    run = _run_file(tmp_path, "r.jsonl", [_run_record("r1"), _finding("r1", slug, path, symbol)])
    assert corpus_score.main(["--manifest", manifest, str(run)]) == 2


def test_non_ascii_model_ids_print_escaped(tmp_path: Path, capsys: pytest.CaptureFixture[str]):
    manifest = str(_manifest(tmp_path))
    run = _run_file(tmp_path, "r.jsonl", _cells("r1", [], model="m-" + chr(0x3BB)))
    assert corpus_score.main(["--manifest", manifest, str(run)]) == 0
    assert capsys.readouterr().out.isascii()


def test_an_unexpected_error_exits_two_not_one(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    manifest = str(_manifest(tmp_path))
    run = str(_run_file(tmp_path, "r.jsonl", _cells("r1", [])))

    def boom(*args, **kwargs):
        raise RuntimeError("boom")

    monkeypatch.setattr(corpus_score, "score_run", boom)
    assert corpus_score.main(["--manifest", manifest, run]) == 2


def test_undefined_recall_is_not_a_threshold_failure(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
):
    path = tmp_path / "m.json"
    path.write_text(json.dumps({"schema": 1, "fixtures": {"a.py": {
        "subset": "tuning", "negatives": [], "tolerated": [],
        "positives": [{"slug": "feature-envy", "symbols": ["f"]}]}}}), encoding="utf-8")
    run = str(_run_file(tmp_path, "r.jsonl", _cells("r1", [])))
    code = corpus_score.main(["--manifest", str(path), "--subset", "held_out",
                              "--min-recall", "0.5", run])
    assert code == 0
    assert "n/a" in capsys.readouterr().out


def test_a_negative_false_positive_limit_is_refused(tmp_path: Path):
    manifest = str(_manifest(tmp_path))
    run = str(_run_file(tmp_path, "r.jsonl", _cells("r1", [])))
    assert corpus_score.main(["--manifest", manifest, "--max-false-positives", "-1", run]) == 2


def test_byte_order_marks_are_accepted(tmp_path: Path):
    manifest = _manifest(tmp_path)
    manifest.write_bytes(bytes.fromhex("efbbbf") + manifest.read_bytes())
    run = _run_file(tmp_path, "r.jsonl", _cells("r1", [("a.py", "middle-man", "Proxy")]))
    run.write_bytes(bytes.fromhex("efbbbf") + run.read_bytes())
    assert corpus_score.main(["--manifest", str(manifest), str(run)]) == 0


def test_a_label_alias_slug_hits_the_same_label(tmp_path: Path):
    path = tmp_path / "m.json"
    path.write_text(json.dumps({"schema": 1, "fixtures": {
        "a.py": {"subset": "tuning", "negatives": [], "tolerated": [], "positives": [
            {"slug": "zero-production-callers", "aliases": ["speculative-generality"],
             "symbols": ["T"]}]},
        "b.py": {"subset": "tuning", "positives": [], "tolerated": [], "negatives": [
            {"slug": "zero-production-callers", "aliases": ["speculative-generality"],
             "symbols": ["R"], "allowed_severity": ["LOW"]}]}}}), encoding="utf-8")
    manifest = corpus_score.load_manifest(path)
    records = [_run_record("r1"), _finding("r1", "speculative-generality", "a.py", "T"),
               _finding("r1", "speculative-generality", "b.py", "R", "LOW")]
    run = corpus_score.load_runs([_run_file(tmp_path, "r.jsonl", records)])[0]
    every = corpus_score.score_run(manifest, run)["subsets"]["all"]
    assert (every["true_positives"], every["permitted"], every["extras"]) == (1, 1, 0)
    bad = json.loads(path.read_text(encoding="utf-8"))
    bad["fixtures"]["a.py"]["positives"][0]["aliases"] = ["no-such-smell"]
    path.write_text(json.dumps(bad), encoding="utf-8")
    with pytest.raises(corpus_score.CorpusError):
        corpus_score.load_manifest(path)


def test_text_output_is_ascii(tmp_path: Path, capsys: pytest.CaptureFixture[str]):
    manifest = str(_manifest(tmp_path))
    run = str(_run_file(tmp_path, "r.jsonl", _cells("r1", [("a.py", "loops", "f")])))
    assert corpus_score.main(["--manifest", manifest, run]) == 0
    out = capsys.readouterr().out
    out.encode("ascii")
    assert "recall" in out and "precision" in out


# -- the real corpus ----------------------------------------------------------------------

_FIXTURES = _CORPUS / "fixtures"
_MANIFEST = _CORPUS / "labels" / "manifest.json"

# Words that would tell a reader which smell a fixture carries. Compared, lower-cased and
# with underscores removed, against comments, docstrings and identifiers.
_TELLTALES = tuple(slug.replace("-", "") for slug in corpus_score.CANONICAL_SLUGS) + (
    "smell", "envy", "envious", "chain", "clump", "obsess", "speculat", "generality",
    "middleman", "mysterious", "duplicat", "temporary", "primitive", "refactor", "fowler",
    "bequest", "intimacy", "insider", "shotgun", "divergent", "switch", "deadcode",
    "nearmiss", "positive", "negative", "exempt",
)
_STDLIB_NAMES = {"dataclass", "dataclasses"}


def _defined_symbols(tree: ast.Module) -> set[str]:
    """Qualified names a fixture defines: functions, classes, methods, fields, constants."""
    found: set[str] = set()

    def targets(node: ast.AST) -> list[ast.expr]:
        if isinstance(node, ast.Assign):
            return list(node.targets)
        if isinstance(node, (ast.AnnAssign, ast.AugAssign)):
            return [node.target]
        return []

    def visit(body: list[ast.stmt], prefix: str, cls: str | None) -> None:
        for node in body:
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                name = f"{prefix}{node.name}"
                found.add(name)
                is_class = isinstance(node, ast.ClassDef)
                visit(node.body, f"{name}.", name if is_class else cls)
                if not is_class and cls:
                    for sub in ast.walk(node):
                        for target in targets(sub):
                            if (isinstance(target, ast.Attribute)
                                    and isinstance(target.value, ast.Name)
                                    and target.value.id == "self"):
                                found.add(f"{cls}.{target.attr}")
            for target in targets(node):
                if isinstance(target, ast.Name):
                    found.add(f"{prefix}{target.id}")

    visit(tree.body, "", None)
    return found


def _manifest_data() -> dict:
    return json.loads(_MANIFEST.read_text(encoding="utf-8"))


def _fixture_files() -> list[Path]:
    return sorted(_FIXTURES.glob("*.py"))


def test_real_manifest_loads_and_labels_every_fixture() -> None:
    manifest = corpus_score.load_manifest(_MANIFEST)
    on_disk = {p.name for p in _fixture_files()}
    assert on_disk, "no fixtures"
    assert set(manifest.subsets) == on_disk, "manifest and fixtures/ disagree"
    positives = [lab for lab in manifest.labels if lab.kind == "positive"]
    assert len(positives) >= 10
    held = sum(1 for s in manifest.subsets.values() if s == "held_out")
    assert 0.25 <= held / len(on_disk) <= 0.4, f"held-out share {held}/{len(on_disk)}"


def test_real_manifest_symbols_are_defined_in_their_fixtures() -> None:
    undefined: list[str] = []
    for name, entry in _manifest_data()["fixtures"].items():
        tree = ast.parse((_FIXTURES / name).read_text(encoding="utf-8"))
        defined = _defined_symbols(tree)
        for kind in ("positives", "negatives", "tolerated"):
            for label in entry[kind]:
                assert label["slug"] in corpus_score.CANONICAL_SLUGS, label
                undefined += [f"{name}:{s}" for s in label["symbols"] if s not in defined]
    assert not undefined, undefined


def test_real_corpus_covers_the_semantic_smells_and_the_exemptions() -> None:
    data = _manifest_data()["fixtures"]
    positive = {lab["slug"] for e in data.values() for lab in e["positives"]}
    negative = {lab["slug"] for e in data.values() for lab in e["negatives"]}
    semantic = {
        "feature-envy", "mysterious-name", "speculative-generality", "zero-production-callers",
        "repeated-switches-selection", "repeated-switches-ownership", "message-chains",
        "duplicated-code", "temporary-field", "middle-man", "primitive-obsession",
        "data-clumps",
    }
    assert semantic <= positive, semantic - positive
    assert semantic <= set(corpus_score.SEMANTIC_SLUGS)
    assert {"data-class", "comments", "mysterious-name", "global-data",
            "zero-production-callers"} <= negative


def test_canonical_slugs_are_the_catalogue_slugs() -> None:
    """The scorer takes its slug list from the one catalogue parser, ``findings_log.py``."""
    text = (_PLUGIN / "reference" / "smell-catalog.md").read_text(encoding="utf-8")
    lines = re.findall(r"Slugs:(.*)", text)
    listed = {s for line in lines for s in re.findall(r"`([^`]+)`", line)}
    assert listed, "no Slugs: line found in the catalogue"
    assert listed <= set(corpus_score.CANONICAL_SLUGS), listed - set(corpus_score.CANONICAL_SLUGS)
    findings_log = _load("findings_log")
    assert set(corpus_score.CANONICAL_SLUGS) == findings_log.load_catalogue().slugs


def test_labelled_top_level_names_are_unique_across_the_corpus() -> None:
    """A caller count by name must not be confounded by a namesake in another fixture."""
    owners: dict[str, list[str]] = {}
    for path in _fixture_files():
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in tree.body:
            if isinstance(node, (ast.FunctionDef, ast.ClassDef)) and node.name != "main":
                owners.setdefault(node.name, []).append(path.name)
    shared = {n: f for n, f in owners.items() if len(f) > 1}
    assert not shared, shared


def test_fixtures_parse_are_short_and_carry_no_telltale_words() -> None:
    problems: list[str] = []
    for path in _fixture_files():
        raw = path.read_bytes()
        assert b"\r\n" not in raw, f"{path.name}: CRLF"
        text = raw.decode("ascii")
        tree = ast.parse(text)
        if len(text.splitlines()) > 45:
            problems.append(f"{path.name}: {len(text.splitlines())} lines")
        words: list[str] = []
        for tok in tokenize.generate_tokens(io.StringIO(text).readline):
            if tok.type == tokenize.COMMENT:
                words.append(tok.string)
            elif tok.type == tokenize.NAME and tok.string not in _STDLIB_NAMES:
                words.append(tok.string)
        for node in ast.walk(tree):
            if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef)):
                words.append(ast.get_docstring(node) or "")
        for word in words:
            flat = word.lower().replace("_", "").replace(" ", "").replace("-", "")
            hits = [t for t in _TELLTALES if t in flat]
            if hits:
                problems.append(f"{path.name}: {word!r} contains {hits}")
        if re.search(r"(?:/|\\)[A-Za-z]", "".join(
                n.value for n in ast.walk(tree)
                if isinstance(n, ast.Constant) and isinstance(n.value, str))):
            problems.append(f"{path.name}: a string literal looks like a path")
    assert not problems, problems


def test_real_manifest_labels_do_not_overlap() -> None:
    """A cell is a positive, a negative or tolerated, never two of them."""
    for name, entry in _manifest_data()["fixtures"].items():
        cells = [(kind, slug, s) for kind in ("positives", "negatives", "tolerated")
                 for lab in entry[kind] for slug in (lab["slug"], *lab.get("aliases", ()))
                 for s in lab["symbols"]]
        for (k1, s1, y1), (k2, s2, y2) in combinations(cells, 2):
            if k1 != k2 and s1 == s2:
                assert not corpus_score.symbol_matches(y1, y2), (name, s1, y1, y2)
