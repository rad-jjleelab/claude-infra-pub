#!/usr/bin/env python3
"""Characterization of tools/find.py — WHERE IT WINS and WHERE IT FAILS.

Stdlib-only (matches claude-infra conventions). Run: ``python3 tests/test_find_characterization.py``.

Unlike test_find.py (correctness of the algorithm), this module *characterizes the
operating envelope* so callers (and the wiring in docs/find_py_wiring.md) know when to
reach for find.py vs a simpler tool. Each test encodes one benefit or one failure
condition as an executable, asserted fact. Timings are ratios (robust to machine speed),
not absolute thresholds.

Summary of what these pin:
  BENEFIT  semantic recall — find.py surfaces a file that a literal substring grep misses.
  BENEFIT  snippet-first output bounds context even when a large hub ranks top.
  FAILURE  exact-symbol lookup — grep is much faster; find.py rebuilds the whole index.
  FAILURE  no persistent index — per-call cost grows ~linearly with corpus size.
  FAILURE  short/ambiguous query — precision collapses without discriminating terms.
"""

from __future__ import annotations

import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
import find  # noqa: E402


def _check(name: str, cond: bool, detail: str = "") -> bool:
    print(f"  {'PASS' if cond else 'FAIL'}  {name}{'' if cond else '  -- ' + detail}")
    return cond


def _timed(fn) -> float:
    t0 = time.perf_counter()
    fn()
    return time.perf_counter() - t0


def _make_corpus(root: Path, n_prose: int, n_code: int, target: bool = False) -> None:
    (root / "specs").mkdir(parents=True, exist_ok=True)
    (root / "src").mkdir(parents=True, exist_ok=True)
    for i in range(n_prose):
        (root / "specs" / f"SPEC_topic_{i:03d}.md").write_text(
            f"---\ndescription: routine spec number {i} about cohort membership and manifests\n---\n"
            f"# Topic {i}\nUnrelated filler about scan quality gates.\n",
            encoding="utf-8",
        )
    for i in range(n_code):
        (root / "src" / f"module_{i:03d}.py").write_text(
            f'"""Module {i} — filesystem path helpers."""\ndef helper_{i}(): ...\n',
            encoding="utf-8",
        )
    if target:
        # The intended answer: frontmatter/heading match the SEMANTIC query, but the
        # file body deliberately does NOT contain the literal query phrase.
        (root / "specs" / "SPEC_u1_equivariance.md").write_text(
            "---\ndescription: U(1) equivariance for complex-domain amplitude normalization\n---\n"
            "# U(1) equivariance\nThe rescaling must preserve phase pointwise.\n",
            encoding="utf-8",
        )


def _substring_grep(root: Path, phrase: str) -> list[str]:
    """A naive literal substring grep over the corpus (the 'simpler tool' baseline)."""
    hits = []
    for p in list(root.rglob("*.md")) + list(root.rglob("*.py")):
        try:
            if phrase.lower() in p.read_text(encoding="utf-8", errors="ignore").lower():
                hits.append(p.relative_to(root).as_posix())
        except OSError:
            pass
    return hits


# ─────────────────────────────────────────────────────── BENEFITS ──────────
def test_benefit_semantic_recall_beats_substring_grep() -> bool:
    """find.py surfaces a semantically-matching file that a literal grep MISSES.

    This is the case that justifies the tool: the query phrase 'complex normalization
    equivariance' does not appear verbatim in the target, so a substring grep returns
    nothing, while BM25 matches on the frontmatter/keyword terms.
    """
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _make_corpus(root, n_prose=40, n_code=40, target=True)
        query = "complex normalization equivariance amplitude"
        grep_hits = _substring_grep(root, query)  # literal phrase → expect none
        find_top = [h[0] for h in find.rank(root, query, mode="auto", k=3)]
        ok = (not grep_hits) and find_top and find_top[0] == "specs/SPEC_u1_equivariance.md"
        return _check("BENEFIT semantic recall: find.py finds what literal grep misses",
                      ok, f"grep={grep_hits} find_top={find_top}")


def test_benefit_snippet_first_bounds_context_even_with_large_hub() -> bool:
    """Even when a LARGE file ranks in the top-k, the returned row is a short snippet,
    so find.py's own output cost stays tiny — the caller controls the Read cost."""
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _make_corpus(root, n_prose=10, n_code=10)
        # a large, highly-linked hub matching the query
        (root / "src" / "spinor_builder.py").write_text(
            '"""Spinor builder — central hub."""\nclass SpinorBuilder:\n' + "    # filler\n" * 5000,
            encoding="utf-8",
        )
        (root / "specs" / "SPEC_hub.md").write_text(
            "# spinor builder\nSee src/spinor_builder.py for the spinor builder.\n", encoding="utf-8")
        hits = find.rank(root, "spinor builder", mode="auto", k=3)
        row_chars = max((len(f"{p}  —  {snip}") for p, _s, snip in hits), default=0)
        big = (root / "src" / "spinor_builder.py").stat().st_size
        # the hub is huge, but every printed row is bounded (< ~200 chars)
        ok = big > 50_000 and row_chars < 200 and any(p == "src/spinor_builder.py" for p, _s, _sn in hits)
        return _check("BENEFIT snippet-first caps output even with a huge hub in top-k",
                      ok, f"hub_bytes={big} max_row_chars={row_chars}")


# ─────────────────────────────────────────────────────── FAILURES ──────────
def test_failure_exact_symbol_grep_is_much_faster() -> bool:
    """FAILURE CONDITION: for an EXACT known symbol, grep is faster than find.py, which
    rebuilds the entire BM25 index + authority graph on every call (strictly more work
    than a scan). Use grep when you know the literal string. The measured margin grows
    with corpus size; we assert only the robust direction (find.py clearly slower)."""
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _make_corpus(root, n_prose=250, n_code=250)
        (root / "src" / "target.py").write_text('def fubini_study_distance_spinor(): ...\n', encoding="utf-8")
        symbol = "def fubini_study_distance_spinor"

        # best-of-3 to damp machine noise
        t_grep = min(_timed(lambda: _substring_grep(root, symbol)) for _ in range(3))
        t_find = min(_timed(lambda: find.rank(root, "fubini study distance spinor", mode="code", k=3)) for _ in range(3))
        grep_hits = _substring_grep(root, symbol)

        ratio = t_find / max(t_grep, 1e-9)
        ok = ("src/target.py" in grep_hits) and (ratio > 1.3)  # robustly slower
        return _check("FAILURE exact-symbol: find.py clearly slower than grep (rebuilds index)",
                      ok, f"t_grep={t_grep*1000:.1f}ms t_find={t_find*1000:.1f}ms ratio={ratio:.1f}x")


def test_failure_cost_scales_with_corpus_size() -> bool:
    """FAILURE CONDITION: find.py has NO persistent index — it re-parses the whole corpus
    every call, so per-call cost grows ~linearly with corpus size (grep pays the same)."""
    import tempfile
    def build_and_time(n: int) -> float:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _make_corpus(root, n_prose=n, n_code=n)
            t0 = time.perf_counter()
            find.rank(root, "cohort membership manifests", mode="auto", k=3)
            return time.perf_counter() - t0
    small = build_and_time(30)
    large = build_and_time(240)  # 8x the files
    # cost clearly grows with corpus (super-constant); documents the O(corpus) per-call tax
    ok = large > 1.8 * small
    return _check("FAILURE per-call cost grows with corpus size (no persistent index)",
                  ok, f"t(30)={small*1000:.1f}ms t(240)={large*1000:.1f}ms ratio={large/max(small,1e-9):.1f}x")


def test_failure_short_ambiguous_query_degrades_precision() -> bool:
    """FAILURE CONDITION: a short/common query lacks discriminating terms, so ranking is
    poor; a specific multi-term query recovers it. find.py needs jargon-exact query terms."""
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        _make_corpus(root, n_prose=60, n_code=0)
        # 15 specs all mention 'spec'; only one is about the specific topic
        for i in range(15):
            (root / "specs" / f"SPEC_common_{i:02d}.md").write_text(
                "---\ndescription: this spec describes a spec about specs\n---\n# spec\n", encoding="utf-8")
        (root / "specs" / "SPEC_ridge_gauge_closure.md").write_text(
            "---\ndescription: eta ridge preferred over marginal gauge symmetry closure\n---\n"
            "# ridge gauge closure\n", encoding="utf-8")
        target = "specs/SPEC_ridge_gauge_closure.md"
        vague_top = [h[0] for h in find.rank(root, "spec", mode="prose", k=3)]
        sharp_top = [h[0] for h in find.rank(root, "eta ridge marginal gauge closure", mode="prose", k=3)]
        ok = (target not in vague_top) and (sharp_top and sharp_top[0] == target)
        return _check("FAILURE short/ambiguous query ranks poorly; specific terms recover it",
                      ok, f"vague_top={vague_top[:2]} sharp_top1={sharp_top[:1]}")


def main() -> int:
    tests = [
        test_benefit_semantic_recall_beats_substring_grep,
        test_benefit_snippet_first_bounds_context_even_with_large_hub,
        test_failure_exact_symbol_grep_is_much_faster,
        test_failure_cost_scales_with_corpus_size,
        test_failure_short_ambiguous_query_degrades_precision,
    ]
    print("test_find_characterization.py")
    results = [t() for t in tests]
    passed, total = sum(results), len(results)
    print(f"\n{passed}/{total} passed")
    return 0 if passed == total else 1


if __name__ == "__main__":
    raise SystemExit(main())
