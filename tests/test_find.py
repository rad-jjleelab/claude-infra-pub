#!/usr/bin/env python3
"""Stdlib-only tests for tools/find.py (no pytest dependency — matches claude-infra
conventions). Run: ``python3 tests/test_find.py`` → exits 0 on pass, 1 on failure.

Covers the pure algorithm units (BM25 relevance, PageRank authority) and an
end-to-end fixture-corpus integration (query → expected file ranks top), so the
retrieval behavior is repo-independent and pinned.
"""

from __future__ import annotations

import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
import find  # noqa: E402


def _check(name: str, cond: bool, detail: str = "") -> bool:
    print(f"  {'PASS' if cond else 'FAIL'}  {name}{'' if cond else '  -- ' + detail}")
    return cond


def test_bm25_ranks_exact_term_match_first() -> bool:
    docs = {
        "a": find.tokenize("fubini study distance geodesic metric"),
        "b": find.tokenize("berry phase holonomy connection curvature"),
        "c": find.tokenize("spinor unimodular normalization amplitude"),
    }
    bm = find.BM25(docs)
    scores = bm.score(find.tokenize("berry phase holonomy"))
    ranked = sorted(scores, key=lambda p: scores[p], reverse=True)
    return _check("BM25 ranks the exact-term-match doc first", ranked and ranked[0] == "b", f"ranked={ranked}")


def test_bm25_idf_downweights_ubiquitous_terms() -> bool:
    # 'the' appears everywhere → idf near zero; a rare term must dominate ranking.
    docs = {p: find.tokenize(f"the the the common {rare}") for p, rare in
            [("x", "quarantine"), ("y", "common"), ("z", "common")]}
    bm = find.BM25(docs)
    scores = bm.score(find.tokenize("quarantine"))
    ranked = sorted(scores, key=lambda p: scores[p], reverse=True)
    return _check("BM25 idf surfaces the doc with the rare query term", ranked and ranked[0] == "x", f"ranked={ranked}")


def test_pagerank_prefers_highly_linked_node() -> bool:
    # hub is pointed to by a, b, c; leaf by nobody.
    edges = {"a": {"hub"}, "b": {"hub"}, "c": {"hub"}, "hub": set(), "leaf": set()}
    pr = find.pagerank(edges)
    return _check("PageRank scores a highly-linked hub above an unlinked leaf",
                  pr["hub"] > pr["leaf"], f"hub={pr['hub']:.4f} leaf={pr['leaf']:.4f}")


def test_authority_prior_is_bounded() -> bool:
    pr = {"hi": 1.0, "lo": 0.0}
    prior = find.authority_prior(pr, {"hi", "lo", "absent"})
    ok = (abs(prior["hi"] - 1.0) < 1e-9 and abs(prior["lo"] - 0.15) < 1e-9
          and abs(prior["absent"] - 0.15) < 1e-9)
    return _check("authority prior is bounded to [0.15, 1.0] with a 0.15 floor", ok, f"prior={prior}")


def test_tokenize_expands_snake_case_and_drops_stopwords() -> bool:
    toks = set(find.tokenize("the neg_dt_xi ridge"))
    ok = "neg_dt_xi" in toks and "neg" in toks and "xi" in toks and "the" not in toks
    return _check("tokenize expands snake_case subwords and drops stopwords", ok, f"toks={sorted(toks)}")


def test_integration_fixture_corpus_ranks_expected_file() -> bool:
    """Build a tiny repo-shaped corpus; a targeted query must rank the right file top."""
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        (root / "specs").mkdir()
        (root / "src").mkdir()
        # The intended target: a spec whose frontmatter + heading match the query terms.
        (root / "specs" / "SPEC_u1_equivariance.md").write_text(
            "---\ndescription: U(1) equivariance for complex-domain amplitude normalization\n---\n"
            "# U(1) equivariance\nEvery complex normalization must be U(1)-equivariant.\n",
            encoding="utf-8",
        )
        (root / "specs" / "SPEC_unrelated_cohort.md").write_text(
            "---\ndescription: cohort membership YAML construction and scan quality gates\n---\n"
            "# Cohort construction\nSubject lists and exclusions.\n",
            encoding="utf-8",
        )
        (root / "src" / "unrelated.py").write_text(
            '"""Filesystem path helpers unrelated to phase."""\ndef resolve_path(): ...\n',
            encoding="utf-8",
        )
        hits = find.rank(root, "U(1) equivariance complex normalization", mode="auto", k=3)
        paths = [h[0] for h in hits]
        ok = paths and paths[0] == "specs/SPEC_u1_equivariance.md"
        return _check("fixture: query ranks the matching spec first", ok, f"ranked={paths}")


def test_mode_code_excludes_prose() -> bool:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        (root / "specs").mkdir()
        (root / "src").mkdir()
        (root / "specs" / "SPEC_x.md").write_text("# spinor\nspinor builder\n", encoding="utf-8")
        (root / "src" / "spinor_builder.py").write_text('"""Spinor builder."""\nclass SpinorBuilder: ...\n', encoding="utf-8")
        hits = find.rank(root, "spinor builder", mode="code", k=5)
        paths = [h[0] for h in hits]
        ok = all(p.startswith("src/") for p in paths) and "src/spinor_builder.py" in paths
        return _check("mode=code returns only code files", ok, f"ranked={paths}")


def main() -> int:
    tests = [
        test_bm25_ranks_exact_term_match_first,
        test_bm25_idf_downweights_ubiquitous_terms,
        test_pagerank_prefers_highly_linked_node,
        test_authority_prior_is_bounded,
        test_tokenize_expands_snake_case_and_drops_stopwords,
        test_integration_fixture_corpus_ranks_expected_file,
        test_mode_code_excludes_prose,
    ]
    print("test_find.py")
    results = [t() for t in tests]
    passed, total = sum(results), len(results)
    print(f"\n{passed}/{total} passed")
    return 0 if passed == total else 1


if __name__ == "__main__":
    raise SystemExit(main())
