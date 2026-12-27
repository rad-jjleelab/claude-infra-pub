"""Tests for scripts/findings_log.py: the append-only log of smell findings and their fate."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import re
import subprocess
import sys
from pathlib import Path
from types import ModuleType

import pytest

pytestmark = pytest.mark.unit

PLUGIN_ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = PLUGIN_ROOT / "scripts"
ENV = "FOWLER_FINDINGS_DIR"


def _load(name: str) -> ModuleType:
    """Import ``scripts/<name>.py`` by path (``scripts/`` is not a package)."""
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / f"{name}.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


findings_log = _load("findings_log")

MODULE_TEXT = '''\
"""A module."""

CONFIG = {"k": 1}


class Pipeline:
    """Runs things."""

    @staticmethod
    def run(x):
        marker = "LITERAL_THAT_MUST_NOT_LEAK"
        return x + len(marker)


def helper(a, b):
    return a * b
'''

PROFILE_BYTES = b"\xef\xbb\xbf---\r\nprofile: p\r\n---\r\n"

ALLOWED = {
    "run": {"type", "schema", "run_id", "utc", "mode", "model", "repo_key", "target_commit",
            "detector"},
    "finding": {"type", "run_id", "key", "slug", "path", "symbol", "line_start", "line_end",
                "severity", "source", "status", "suppressed_by", "blob_sha", "body_sha",
                "metric"},
    "disposition": {"type", "run_id", "key", "verdict", "action", "by", "utc"},
}


def _write(path: Path, text: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


def _git(root: Path, *args: str) -> str:
    done = subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-C", str(root),
         *args],
        check=True, capture_output=True, text=True,
    )
    return done.stdout.strip()


@pytest.fixture(scope="module")
def repo(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """A committed repository with one module, an ignored file and a forbidden name."""
    root = tmp_path_factory.mktemp("flog") / "repo"
    _write(root / "src" / "pkg" / "mod.py", MODULE_TEXT)
    _write(root / "src" / "pkg" / "notes.txt", "n\n")
    _write(root / "src" / "redcap_export.py", "SECRET = 2\n")
    _write(root / "src" / "pkg" / "naïve.py", "def café():\n    return 1\n")
    _write(root / "scratch" / "ignored.py", "x = 1\n")
    _write(root / ".gitignore", "scratch/\n")
    (root / "prof").mkdir()
    (root / "prof" / "p.md").write_bytes(PROFILE_BYTES)
    (root / "prof" / "p.txt").write_bytes(PROFILE_BYTES)
    _git(root.parent, "init", "-q", str(root))
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "-m", "init")
    return root


@pytest.fixture()
def logdir(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    directory = tmp_path / "findings"
    monkeypatch.setenv(ENV, str(directory))
    return directory


@pytest.fixture(scope="module")
def shared(repo: Path, tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, str]:
    """One run, opened once, that the add and dispose tests append to."""
    directory = tmp_path_factory.mktemp("shared") / "findings"
    with pytest.MonkeyPatch.context() as patch:
        patch.setenv(ENV, str(directory))
        run_id, _ = findings_log.open_run(repo, "standalone", "unknown")
    return directory, run_id


@pytest.fixture()
def run(shared: tuple[Path, str], monkeypatch: pytest.MonkeyPatch) -> tuple[Path, str]:
    monkeypatch.setenv(ENV, str(shared[0]))
    return shared


def _records(directory: Path) -> list[dict]:
    out: list[dict] = []
    for path in sorted(directory.glob("*.jsonl")):
        out.extend(json.loads(line) for line in path.read_text(encoding="utf-8").splitlines())
    return out


def _of(directory: Path, key: str, kind: str = "finding") -> list[dict]:
    return [r for r in _records(directory) if r["type"] == kind and r["key"] == key]


def _open(repo: Path, capsys: pytest.CaptureFixture[str], *extra: str) -> str:
    assert findings_log.main(
        ["open", "--repo", str(repo), "--mode", "standalone", "--model", "unknown", *extra]
    ) == 0
    out = capsys.readouterr().out
    match = re.search(r"run_id: (\S+)", out)
    assert match, out
    return match.group(1)


def _add(repo: Path, run_id: str, *args: str) -> int:
    return findings_log.main(["add", "--repo", str(repo), "--run", run_id, *args])


# -- catalogue ---------------------------------------------------------------------------


def test_catalogue_slugs_are_canonical_and_aliases_normalise() -> None:
    cat = findings_log.load_catalogue()
    for slug in ("long-function", "repeated-switches-selection", "repeated-switches-ownership",
                 "speculative-generality", "zero-production-callers", "insider-trading",
                 "lazy-element", "dead-code", "data-class"):
        assert slug in cat.slugs, slug
    assert cat.canonical("Long Method") == "long-function"
    assert cat.canonical("long-method") == "long-function"
    assert cat.canonical("Inappropriate Intimacy") == "insider-trading"
    assert cat.canonical("lazy-class") == "lazy-element"
    assert cat.canonical("Speculative Generality") == "speculative-generality"
    with pytest.raises(findings_log.LogError, match="repeated-switches-selection"):
        cat.canonical("Switch Statements")
    with pytest.raises(findings_log.LogError, match="unknown"):
        cat.canonical("god-object")


def test_catalogue_parser_reads_slugs_lines_and_rejects_collisions() -> None:
    text = (
        "## Smell Catalog\n### A\n- **Alpha One / Old Alpha**: x.\n  Refactorings: y.\n"
        "- **Beta**: x.\n  Slugs: `beta-a`, `beta-b`.\n## Reporting rules\n- **Gamma**: no.\n"
    )
    cat = findings_log.parse_catalogue(text)
    assert cat.slugs == {"alpha-one", "beta-a", "beta-b"}
    assert cat.canonical("old-alpha") == "alpha-one"
    with pytest.raises(findings_log.LogError):
        findings_log.parse_catalogue("## Smell Catalog\n- **A / B**: x\n- **B**: y\n")
    with pytest.raises(findings_log.LogError):
        findings_log.parse_catalogue("## Smell Catalog\n- **A**: x\n  Slugs: Not A Slug\n")


# -- body hash ---------------------------------------------------------------------------


def test_body_hash_ignores_position_but_not_content() -> None:
    first = findings_log.locate(MODULE_TEXT, "Pipeline.run")
    shifted = findings_log.locate("\n\n\n" + MODULE_TEXT, "Pipeline.run")
    changed = findings_log.locate(MODULE_TEXT.replace("x + len", "x - len"), "Pipeline.run")
    assert first is not None and shifted is not None and changed is not None
    assert first.body_sha == shifted.body_sha != changed.body_sha
    assert (first.line_start, first.line_end) == (9, 12)  # the decorator is included
    assert findings_log.locate(MODULE_TEXT, "CONFIG") is not None
    assert findings_log.locate(MODULE_TEXT, "Pipeline.nothing") is None


# -- open --------------------------------------------------------------------------------


def _sha_lf(path: Path) -> str:
    return hashlib.sha256(path.read_bytes().replace(b"\r\n", b"\n")).hexdigest()


@pytest.mark.slow  # starts a process
def test_the_run_record_names_the_detector(repo: Path, shared: tuple[Path, str]) -> None:
    directory, run_id = shared
    run = _records(directory)[0]
    assert set(run) == ALLOWED["run"] and run["run_id"] == run_id
    assert run["type"] == "run" and run["schema"] == 1 and run["mode"] == "standalone"
    assert run["model"] == "unknown"
    assert run["target_commit"] == _git(repo, "rev-parse", "HEAD")
    assert re.fullmatch(r"[0-9a-f]{16,64}", run["repo_key"])
    det = run["detector"]
    assert det["catalogue_sha"] == _sha_lf(PLUGIN_ROOT / "reference" / "smell-catalog.md")
    assert det["skill_sha"] == _sha_lf(PLUGIN_ROOT / "skills" / "smell-detect" / "SKILL.md")
    assert det["profile"] == "none" and det["profile_sha"] is None


@pytest.mark.slow  # starts a process
def test_open_creates_a_new_lf_file_and_hashes_the_profile(
    repo: Path, logdir: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    run_id = _open(repo, capsys, "--profile", str(PLUGIN_ROOT / "profiles" / "default.md"))
    files = list(logdir.glob("*.jsonl"))
    assert [f.stem for f in files] == [run_id]
    assert re.fullmatch(r"\d{8}T\d{12}Z-[0-9a-f]{8}", run_id)
    raw = files[0].read_bytes()
    assert b"\r" not in raw and raw.endswith(b"\n") and raw.count(b"\n") == 1
    (run,) = _records(logdir)
    assert run["detector"]["profile"] == "default"
    assert run["detector"]["profile_sha"] == _sha_lf(PLUGIN_ROOT / "profiles" / "default.md")


@pytest.mark.slow  # starts a process
def test_open_requires_a_model(repo: Path, logdir: Path) -> None:
    with pytest.raises(SystemExit):
        findings_log.main(["open", "--repo", str(repo), "--mode", "standalone"])
    assert findings_log.main(
        ["open", "--repo", str(repo), "--mode", "standalone", "--model", "a model; rm"]
    ) == 2
    assert not logdir.exists() or not list(logdir.glob("*.jsonl"))


# -- add / missed / dispose --------------------------------------------------------------


@pytest.mark.slow  # starts a process
def test_add_normalises_the_slug_and_computes_the_hashes(
    repo: Path, run: tuple[Path, str]
) -> None:
    directory, run_id = run
    assert _add(repo, run_id, "--slug", "Long Method", "--path", "src\\pkg\\mod.py",
                "--symbol", "Pipeline.run", "--severity", "MEDIUM") == 0
    (first,) = _of(directory, "long-function:src/pkg/mod.py:Pipeline.run")
    assert set(first) == ALLOWED["finding"]
    assert first["slug"] == "long-function" and first["path"] == "src/pkg/mod.py"
    assert first["blob_sha"] == _git(repo, "hash-object", "src/pkg/mod.py")
    assert re.fullmatch(r"[0-9a-f]{64}", first["body_sha"])
    assert (first["line_start"], first["line_end"]) == (9, 12)
    assert first["source"] == "model" and first["status"] == "reported"
    assert first["severity"] == "MEDIUM"
    assert first["suppressed_by"] is None and first["metric"] is None
    text = "".join(p.read_text(encoding="utf-8") for p in directory.glob("*.jsonl"))
    assert "LITERAL_THAT_MUST_NOT_LEAK" not in text and "len(marker)" not in text


@pytest.mark.slow  # starts a process
@pytest.mark.parametrize(
    "args",
    [
        ["--slug", "god-object", "--path", "src/pkg/mod.py", "--symbol", "helper"],
        ["--slug", "repeated-switches", "--path", "src/pkg/mod.py", "--symbol", "helper"],
        ["--slug", "loops", "--path", "src/redcap_export.py", "--symbol", "SECRET"],
        ["--slug", "loops", "--path", "scratch/ignored.py", "--symbol", "x"],
        ["--slug", "loops", "--path", "../outside.py", "--symbol", "x"],
        ["--slug", "loops", "--path", "src/pkg", "--symbol", "x"],
        ["--slug", "loops", "--path", "src/pkg/mod.py", "--symbol", "a b"],
        ["--slug", "loops", "--path", "src/pkg/mod.py", "--symbol", "helper",
         "--status", "exempted"],
        ["--slug", "loops", "--path", "src/pkg/mod.py", "--symbol", "helper",
         "--source", "metric"],
    ],
)
def test_add_refuses_unusable_input(
    repo: Path, run: tuple[Path, str], capsys: pytest.CaptureFixture[str], args: list[str]
) -> None:
    directory, run_id = run
    before = len(_records(directory))
    assert _add(repo, run_id, *args) == 2
    assert "[STOP]" in capsys.readouterr().err
    assert len(_records(directory)) == before


@pytest.mark.slow  # starts a process
def test_add_refuses_an_unknown_run(repo: Path, run: tuple[Path, str]) -> None:
    assert _add(repo, "20260101T000000000000Z-00000000", "--slug", "loops", "--path",
                "src/pkg/mod.py", "--symbol", "helper") == 2
    assert _add(repo, "../../x", "--slug", "loops", "--path", "src/pkg/mod.py",
                "--symbol", "helper") == 2


@pytest.mark.slow  # eleven git processes
def test_exempted_metric_missed_and_duplicate(repo: Path, run: tuple[Path, str]) -> None:
    directory, run_id = run
    notes = "data-class:src/pkg/notes.txt:L1"
    assert _add(repo, run_id, "--slug", "data-class", "--path", "src/pkg/notes.txt",
                "--symbol", "L1", "--status", "exempted", "--suppressed-by", "catalogue") == 0
    (exempt,) = _of(directory, notes)
    assert exempt["status"] == "exempted" and exempt["suppressed_by"] == "catalogue"
    assert exempt["body_sha"] is None and exempt["line_start"] == exempt["line_end"] == 1
    assert _add(repo, run_id, "--slug", "loops", "--path", "src/pkg/mod.py",
                "--symbol", "helper", "--source", "metric",
                "--metric", "accumulate_loops", "3", "2.5") == 0
    (metric,) = _of(directory, "loops:src/pkg/mod.py:helper")
    assert metric["metric"] == {"name": "accumulate_loops", "value": 3, "threshold": 2.5}
    assert findings_log.main(["missed", "--repo", str(repo), "--run", run_id, "--slug",
                              "data-class", "--path", "src/pkg/notes.txt", "--symbol",
                              "L1"]) == 0
    missed = _of(directory, notes)[-1]
    assert missed["source"] == "missed" and missed["status"] == "reported"
    assert _add(repo, run_id, "--slug", "loops", "--path", "src/pkg/mod.py",
                "--symbol", "helper") == 2


@pytest.mark.slow  # starts a process
def test_dispose_separates_verdict_from_action(repo: Path, run: tuple[Path, str]) -> None:
    directory, run_id = run
    key = "loops:src/pkg/mod.py:disposable"
    record = {"type": "finding", "run_id": run_id, "key": key, "slug": "loops",
              "path": "src/pkg/mod.py", "symbol": "disposable", "line_start": None,
              "line_end": None, "severity": None, "source": "model", "status": "reported",
              "suppressed_by": None, "blob_sha": None, "body_sha": None, "metric": None}
    findings_log._append(directory / f"{run_id}.jsonl", record)

    def dispose(*args: str) -> int:
        return findings_log.main(["dispose", "--repo", str(repo), "--key", key, *args])

    assert dispose("--by", "inferred", "--verdict", "smell") == 2
    assert dispose("--by", "inferred") == 2
    assert findings_log.main(["dispose", "--repo", str(repo), "--key",
                              "loops:src/pkg/mod.py:nothing", "--by", "operator", "--verdict",
                              "smell"]) == 2
    assert dispose("--by", "inferred", "--action", "selected", "--run", run_id) == 0
    assert dispose("--by", "operator", "--verdict", "not_smell") == 0
    dispositions = _of(directory, key, "disposition")
    assert [set(d) for d in dispositions] == [ALLOWED["disposition"]] * 2
    assert dispositions[0]["action"] == "selected" and dispositions[0]["verdict"] is None
    assert dispositions[0]["by"] == "inferred"
    assert dispositions[1]["verdict"] == "not_smell" and dispositions[1]["run_id"] == run_id


@pytest.mark.slow  # starts a process
def test_default_directory_is_under_the_git_common_dir(
    repo: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv(ENV, raising=False)
    expected = (repo / ".git" / "fowler-refactoring" / "findings").resolve()
    assert findings_log.findings_dir(repo / "src").resolve() == expected


@pytest.mark.slow  # creates and removes a worktree
def test_every_worktree_of_a_clone_shares_the_directory(
    repo: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv(ENV, raising=False)
    seat = tmp_path / "seat"
    _git(repo, "worktree", "add", "-q", "--detach", str(seat))
    try:
        shared_dir = findings_log.findings_dir(repo).resolve()
        assert findings_log.findings_dir(seat).resolve() == shared_dir
    finally:
        _git(repo, "worktree", "remove", "--force", str(seat))


# -- readers -----------------------------------------------------------------------------


def _run(run_id: str, model: str = "m1", repo_key: str = "r" * 16) -> dict:
    return {"type": "run", "schema": 1, "run_id": run_id, "utc": "2026-01-01T00:00:00.000000Z",
            "mode": "eval", "model": model, "repo_key": repo_key, "target_commit": None,
            "detector": {"catalogue_sha": "c" * 64, "skill_sha": "s" * 64, "profile": "none",
                         "profile_sha": None, "plugin_version": None}}


def _finding(run_id: str, slug: str, symbol: str, severity: str = "HIGH",
             source: str = "model", status: str = "reported",
             suppressed_by: str | None = None) -> dict:
    return {"type": "finding", "run_id": run_id, "key": f"{slug}:a.py:{symbol}", "slug": slug,
            "path": "a.py", "symbol": symbol, "line_start": 1, "line_end": 2,
            "severity": severity, "source": source, "status": status,
            "suppressed_by": suppressed_by, "blob_sha": None, "body_sha": None, "metric": None}


def _disp(run_id: str, slug: str, symbol: str, utc: str, verdict: str | None = None,
          action: str | None = None, by: str = "operator") -> dict:
    return {"type": "disposition", "run_id": run_id, "key": f"{slug}:a.py:{symbol}",
            "verdict": verdict, "action": action, "by": by, "utc": utc}


def _dump(directory: Path, run_id: str, records: list[dict], junk: str = "") -> None:
    directory.mkdir(parents=True, exist_ok=True)
    lines = [json.dumps(r) for r in records] + ([junk] if junk else [])
    (directory / f"{run_id}.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8",
                                               newline="\n")


R1 = "20260101T000000000000Z-0000000a"
R2 = "20260102T000000000000Z-0000000b"


@pytest.fixture()
def corpus(tmp_path: Path) -> Path:
    """25 long-function findings (20 smell, 2 not), 4 loops findings (1 reviewed), extras."""
    directory = tmp_path / "corpus"
    first = [_run(R1)]
    first += [_finding(R1, "long-function", f"f{i}") for i in range(25)]
    first += [_disp(R1, "long-function", f"f{i}", "2026-01-01T01:00:00.000000Z",
                    verdict="smell") for i in range(20)]
    first += [_disp(R1, "long-function", "f20", "2026-01-01T01:00:00.000000Z",
                    verdict="smell")]
    first += [_finding(R1, "loops", f"g{i}") for i in range(4)]
    first += [_disp(R1, "loops", "g0", "2026-01-01T01:00:00.000000Z", verdict="smell")]
    first += [_disp(R1, "loops", f"g{i}", "2026-01-01T01:00:00.000000Z", action="deferred",
                    by="inferred") for i in range(4)]
    first += [_finding(R1, "data-class", "D", status="exempted", suppressed_by="profile")]
    first += [_finding(R1, "feature-envy", "E", source="missed", severity=None)]
    _dump(directory, R1, first, junk="{not json")
    second = [_run(R2, model="m2")]
    second += [_finding(R2, "long-function", "f0"), _finding(R2, "long-function", "f20")]
    second += [_disp(R2, "long-function", "f20", "2026-01-02T01:00:00.000000Z",
                     verdict="not_smell"),
               _disp(R2, "long-function", "f21", "2026-01-02T01:00:00.000000Z",
                     verdict="not_smell"),
               _disp(R2, "long-function", "f0", "2026-01-02T02:00:00.000000Z",
                     action="selected", by="inferred")]
    _dump(directory, R2, second)
    return directory


def test_summary_deduplicates_by_key_and_bounds_precision(corpus: Path) -> None:
    log = findings_log.read_log(corpus)
    assert log.skipped == 1
    report = findings_log.summarize(log)
    lf = report.by_slug["long-function"]
    assert (lf.n, lf.smell, lf.not_smell, lf.reviewed) == (25, 20, 2, 22)
    assert lf.lower == pytest.approx(20 / 25) and lf.upper == pytest.approx(1 - 2 / 25)
    assert lf.rate == pytest.approx(20 / 22) and lf.coverage == pytest.approx(22 / 25)
    loops = report.by_slug["loops"]
    assert (loops.n, loops.reviewed) == (4, 1) and loops.rate is None
    assert "data-class" not in report.by_slug and "feature-envy" not in report.by_slug
    assert report.overall.n == 29
    assert report.exempted == {"profile": 1}
    assert report.missed == {"feature-envy": 1}
    assert report.sources == {"model": 29, "missed": 1}
    assert report.actions == {"deferred": 4, "selected": 1}
    first_detector = findings_log._detector_id(log.runs[R1])
    by_first = findings_log.summarize(log, first_detector)
    assert by_first.exempted == {"profile": 1} and by_first.missed == {"feature-envy": 1}
    by_second = findings_log.summarize(log, findings_log._detector_id(log.runs[R2]))
    assert by_second.overall.n == 2 and by_second.exempted == {}


@pytest.mark.slow  # starts a process
def test_summary_cli_says_insufficient_data_and_never_calls_actions_correct(
    corpus: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setenv(ENV, str(corpus))
    assert findings_log.main(["summary"]) == 0
    out = capsys.readouterr().out
    loops_line = next(line for line in out.splitlines() if line.startswith("loops"))
    assert "insufficient data" in loops_line
    lf_line = next(line for line in out.splitlines() if line.startswith("long-function"))
    assert "0.91" in lf_line and "insufficient" not in lf_line
    assert "skipped 1 malformed line" in out
    assert all(ord(ch) < 128 for ch in out)
    assert findings_log.main(["summary", "--by-detector"]) == 0
    out = capsys.readouterr().out
    assert "m1" in out and "m2" in out


@pytest.mark.slow  # starts a process
def test_sample_is_blind_stratified_and_deterministic(
    corpus: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setenv(ENV, str(corpus))
    assert findings_log.main(["sample", "--n", "4", "--seed", "7"]) == 0
    first = capsys.readouterr().out
    assert findings_log.main(["sample", "--n", "4", "--seed", "7"]) == 0
    assert capsys.readouterr().out == first
    keys = re.findall(r"^(\S+:a\.py:\S+)", first, flags=re.M)
    assert len(keys) == 4
    assert {k.split(":")[0] for k in keys} == {"long-function", "loops"}
    reviewed = {f"long-function:a.py:f{i}" for i in range(22)} | {"loops:a.py:g0"}
    assert not set(keys) & reviewed
    assert "HIGH" not in first and "deferred" not in first


@pytest.mark.slow  # starts a process
def test_summary_of_a_missing_directory_is_unusable(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv(ENV, str(tmp_path / "absent"))
    assert findings_log.main(["summary"]) == 2


# -- refusals added after review ---------------------------------------------------------


@pytest.mark.slow  # starts a process
def test_an_override_inside_the_working_tree_is_refused(
    repo: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setenv(ENV, str(repo / "logs"))
    assert findings_log.main(["open", "--repo", str(repo), "--mode", "standalone",
                              "--model", "unknown"]) == 2
    assert "inside the working tree" in capsys.readouterr().err
    assert not (repo / "logs").exists()


@pytest.mark.slow  # starts a process
def test_an_os_error_is_a_stop_not_a_traceback(
    repo: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str]
) -> None:
    afile = _write(tmp_path / "afile", "x\n")
    monkeypatch.setenv(ENV, str(afile))
    assert findings_log.main(["open", "--repo", str(repo), "--mode", "standalone",
                              "--model", "unknown"]) == 2
    assert "[STOP]" in capsys.readouterr().err


def test_an_argument_error_is_a_stop_with_exit_two(capsys: pytest.CaptureFixture[str]) -> None:
    with pytest.raises(SystemExit) as exc:
        findings_log.main(["open", "--mode", "bogus", "--model", "x"])
    assert exc.value.code == 2
    assert "[STOP]" in capsys.readouterr().err


def test_json_lines_never_hold_nan(tmp_path: Path) -> None:
    target = tmp_path / "never-written.jsonl"
    with pytest.raises(ValueError):
        findings_log._append(target, {"v": float("nan")})
    assert not target.exists() or target.read_text(encoding="utf-8") == ""


@pytest.mark.slow  # starts a process
@pytest.mark.parametrize(
    "args",
    [
        ["--metric", "function_lines", "nan", "30"],
        ["--metric", "function_lines", "40", "inf"],
        ["--metric", "function_lines", "1e400", "30"],
        ["--metric", "api_key_abc123", "3", "2"],           # not a metric
        ["--metric", "parameters", "6", "5"],                # another slug's metric
        ["--source", "metric", "--metric", "function_lines", "20", "30"],  # not over
    ],
)
def test_metric_values_must_be_finite_known_and_consistent(
    repo: Path, run: tuple[Path, str], args: list[str]
) -> None:
    directory, run_id = run
    before = len(_records(directory))
    symbol = f"Unique{abs(hash(tuple(args))) % 10**8}"  # never refused as a duplicate key
    assert _add(repo, run_id, "--slug", "long-function", "--path", "src/pkg/mod.py",
                "--symbol", symbol, *args) == 2
    assert len(_records(directory)) == before


@pytest.mark.slow  # starts a process
@pytest.mark.parametrize("symbol", ["L0", "L01", "L999"])
def test_a_line_symbol_must_be_a_line_of_the_file(
    repo: Path, run: tuple[Path, str], symbol: str
) -> None:
    assert _add(repo, run[1], "--slug", "comments", "--path", "src/pkg/notes.txt",
                "--symbol", symbol) == 2


@pytest.mark.slow  # starts a process
def test_evidence_metric_on_a_model_finding_and_an_unresolved_symbol_note(
    repo: Path, run: tuple[Path, str], capsys: pytest.CaptureFixture[str]
) -> None:
    directory, run_id = run
    assert _add(repo, run_id, "--slug", "long-function", "--path", "src/pkg/mod.py",
                "--symbol", "helper", "--metric", "function_lines", "40", "30") == 0
    (record,) = _of(directory, "long-function:src/pkg/mod.py:helper")
    assert record["source"] == "model"
    assert record["metric"] == {"name": "function_lines", "value": 40, "threshold": 30}
    capsys.readouterr()
    assert _add(repo, run_id, "--slug", "lazy-element", "--path", "src/pkg/mod.py",
                "--symbol", "Nowhere") == 0
    assert "[NOTE]" in capsys.readouterr().out


@pytest.mark.slow  # starts a process
def test_a_printed_key_can_be_pasted_back(
    repo: Path, run: tuple[Path, str], capsys: pytest.CaptureFixture[str]
) -> None:
    directory, run_id = run
    assert _add(repo, run_id, "--slug", "lazy-element", "--path", "src/pkg/naïve.py",
                "--symbol", "café") == 0
    printed = capsys.readouterr().out.split("recorded ", 1)[1].split()[0]
    assert printed.isascii() and "\\x" in printed
    assert findings_log.main(["dispose", "--repo", str(repo), "--key", printed, "--by",
                              "operator", "--verdict", "smell"]) == 0
    (disp,) = _of(directory, "lazy-element:src/pkg/naïve.py:café", "disposition")
    assert disp["verdict"] == "smell"


@pytest.mark.slow  # starts a process
def test_target_commit_must_exist_and_is_stored_in_full(
    repo: Path, logdir: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    assert findings_log.main(["open", "--repo", str(repo), "--mode", "standalone", "--model",
                              "unknown", "--target-commit", "deadbeef"]) == 2
    head = _git(repo, "rev-parse", "HEAD")
    run_id = _open(repo, capsys, "--target-commit", head[:9])
    (run,) = [r for r in _records(logdir) if r["run_id"] == run_id]
    assert run["target_commit"] == head


@pytest.mark.slow  # five opens
def test_a_project_profile_is_hashed_as_stored_and_must_be_a_listed_md_file(
    repo: Path, logdir: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    run_id = _open(repo, capsys, "--profile", str(repo / "prof" / "p.md"))
    (run,) = [r for r in _records(logdir) if r["run_id"] == run_id]
    expected = hashlib.sha256(PROFILE_BYTES.replace(b"\r\n", b"\n")).hexdigest()
    assert run["detector"]["profile"] == "p" and run["detector"]["profile_sha"] == expected
    for bad in (repo / "prof" / "p.txt", repo / "scratch" / "ignored.py",
                PLUGIN_ROOT / "scripts" / "findings_log.py"):
        assert findings_log.main(["open", "--repo", str(repo), "--mode", "standalone",
                                  "--model", "unknown", "--profile", str(bad)]) == 2


@pytest.fixture(scope="module")
def other(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """A second repository holding the same module and a profile."""
    root = tmp_path_factory.mktemp("flog2") / "other"
    _write(root / "src" / "pkg" / "mod.py", MODULE_TEXT)
    _write(root / "p.md", "---\nprofile: p\n---\n")
    _git(root.parent, "init", "-q", str(root))
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "-m", "other")
    return root


@pytest.mark.slow  # two repositories, two runs, about twenty git processes
def test_runs_and_dispositions_stay_in_their_own_repository(
    repo: Path, other: Path, logdir: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    key = "lazy-element:src/pkg/mod.py:helper"
    mine = _open(repo, capsys)
    theirs = _open(other, capsys)
    for root, run_id in ((repo, mine), (other, theirs)):
        assert _add(root, run_id, "--slug", "lazy-element", "--path", "src/pkg/mod.py",
                    "--symbol", "helper") == 0
    assert _add(repo, theirs, "--slug", "large-class", "--path", "src/pkg/mod.py",
                "--symbol", "Pipeline") == 2
    assert findings_log.main(["dispose", "--repo", str(repo), "--key", key, "--by",
                              "operator", "--verdict", "not_smell", "--run", theirs]) == 2
    assert findings_log.main(["dispose", "--repo", str(repo), "--key", key, "--by",
                              "operator", "--verdict", "not_smell"]) == 0
    (disp,) = _of(logdir, key, "disposition")
    assert disp["run_id"] == mine
    assert findings_log.main(["open", "--repo", str(repo), "--mode", "standalone", "--model",
                              "unknown", "--profile", str(other / "p.md")]) == 2


def _metric_record(slug: str, symbol: str, metric: str, value: int, threshold: int,
                   exempt: bool = False) -> dict:
    return {"type": "finding", "run_id": "measured", "key": f"{slug}:src/pkg/mod.py:{symbol}",
            "slug": slug, "path": "src/pkg/mod.py", "symbol": symbol, "line_start": 1,
            "line_end": 2, "severity": None, "source": "metric",
            "status": "exempted" if exempt else "reported",
            "suppressed_by": "profile" if exempt else None, "blob_sha": None, "body_sha": None,
            "metric": {"name": metric, "value": value, "threshold": threshold}}


@pytest.mark.slow  # one add per imported record
def test_import_metrics_records_candidates_as_metric_findings(
    repo: Path, logdir: Path, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    run_id = _open(repo, capsys)
    assert _add(repo, run_id, "--slug", "long-function", "--path", "src/pkg/mod.py",
                "--symbol", "helper", "--metric", "function_lines", "40", "30") == 0
    lines = [json.dumps(_metric_record("long-function", "helper", "function_lines", 40, 30)),
             json.dumps(_metric_record("long-parameter-list", "helper", "parameters", 6, 5)),
             json.dumps(_metric_record("large-class", "Pipeline", "class_methods", 30, 20,
                                       exempt=True)),
             json.dumps(_metric_record("no-such-smell", "helper", "parameters", 6, 5)),
             "not json"]
    source = _write(tmp_path / "measured.jsonl", "\n".join(lines) + "\n")
    capsys.readouterr()
    code = findings_log.main(["import-metrics", "--repo", str(repo), "--run", run_id,
                              str(source)])
    out, err = capsys.readouterr()
    assert code == 2 and "imported 2" in out and "already recorded 1" in out
    assert "line 4" in err and "line 5" in err
    (lpl,) = _of(logdir, "long-parameter-list:src/pkg/mod.py:helper")
    assert lpl["source"] == "metric" and lpl["run_id"] == run_id
    assert lpl["blob_sha"] == _git(repo, "hash-object", "src/pkg/mod.py")
    (big,) = _of(logdir, "large-class:src/pkg/mod.py:Pipeline")
    assert (big["status"], big["suppressed_by"]) == ("exempted", "profile")
    assert len(_of(logdir, "long-function:src/pkg/mod.py:helper")) == 1
