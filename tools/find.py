#!/usr/bin/env python3
"""find.py — BM25 × PageRank snippet-first retrieval for docs / specs / code.

Purpose
-------
A lookup tool for Claude Code sessions: given a natural-language query, print the
top-k most relevant files as ``path — why`` rows. **Snippet-first** — the rows are
cheap to pull into context; the caller then Reads only the file(s) it actually needs.

Why this design (measured, not assumed)
----------------------------------------
Ported from a context-utilization experiment over this project family's corpus.
Measured mean precision@3 across 6 escalating queries (L1→L3):

    grep-the-catalog (status quo)         0.33   (blind to code)
    BM25                                  0.64   (cheapest context)
    BM25 × PageRank authority prior       0.83   (best; never regressed BM25)

BM25 supplies query-dependent relevance; the PageRank prior supplies
query-independent authority over the cross-reference graph (prose: markdown links;
code: import graph), raising precision so the caller Reads fewer wrong files. The
experiment's one downside — the prior occasionally floats a high-indegree hub into
the top-k — costs nothing here because output is snippet-only: a hub in the list is
one cheap row, not a full-file read.

No embeddings (deliberate): a dependency + non-determinism for a small, jargon-exact
corpus where BM25 already matches on the terms you would search (``neg_dt_xi``,
``AC-XS``). Pure standard library.

Usage
-----
    python tools/find.py "U(1) equivariance complex normalization" [-k 5] [--mode auto]
    python tools/find.py "where is neg_dt_xi ridge computed" --mode code
    find.py "..." --root /path/to/project        # default: git toplevel of CWD

Modes: ``prose`` (docs/ specs/), ``code`` (src/ tools/ scripts/ hpc/), ``auto`` (both).
"""

from __future__ import annotations

import argparse
import math
import re
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

# --------------------------------------------------------------------------- corpus
PROSE_GLOBS = ["docs/**/*.md", "specs/**/*.md"]
CODE_DIRS = ["src", "tools", "scripts", "hpc"]
CODE_EXT = {".py", ".sh"}
#: Top-level generated catalogs — never answer candidates (they ARE the thing find.py replaces).
CATALOG_FILES = {"specs/README.md", "docs/README.md"}
#: Config files referenced as answer targets even though they live at the repo root.
ROOT_EXTRA = [".gitleaks.toml"]


def detect_root(start: Path | None = None) -> Path:
    """Return the git top-level of *start* (default CWD), or *start* itself if not a repo."""
    start = (start or Path.cwd()).resolve()
    try:
        out = subprocess.run(
            ["git", "-C", str(start), "rev-parse", "--show-toplevel"],
            capture_output=True, text=True, check=True,
        )
        return Path(out.stdout.strip())
    except (subprocess.CalledProcessError, FileNotFoundError):
        return start


def list_corpus(root: Path, mode: str) -> tuple[list[str], list[str]]:
    """Return (prose_rels, code_rels) under *root*, filtered by *mode*.

    ``mode`` in {"prose", "code", "auto"}. Paths are repo-relative POSIX strings.
    """
    prose: list[str] = []
    code: list[str] = []
    if mode in ("prose", "auto"):
        for g in PROSE_GLOBS:
            for p in root.glob(g):
                rel = p.relative_to(root).as_posix()
                if rel not in CATALOG_FILES and p.is_file():
                    prose.append(rel)
    if mode in ("code", "auto"):
        for d in CODE_DIRS:
            base = root / d
            if not base.is_dir():
                continue
            for p in base.rglob("*"):
                if p.suffix in CODE_EXT and p.is_file():
                    code.append(p.relative_to(root).as_posix())
        for rel in ROOT_EXTRA:
            if (root / rel).is_file():
                code.append(rel)
    return sorted(set(prose)), sorted(set(code))


# ----------------------------------------------------------------------- tokenizing
_WORD = re.compile(r"[A-Za-z0-9_]+")
_STOP = set(
    "the a an of to in for and or is are be on with by at as from that this it "
    "if then else when which how what why into over per via not no yes".split()
)


def _split_ident(tok: str) -> list[str]:
    """Split snake_case / path-like tokens into subwords (drops empties)."""
    return [p for p in re.split(r"[_\-.]+", tok) if p]


def _path_terms(rel: str) -> str:
    return re.sub(r"[/_\-.]+", " ", rel)


def tokenize(s: str) -> list[str]:
    """Lowercase word tokens with snake_case subword expansion; stopwords dropped."""
    out: list[str] = []
    for t in _WORD.findall(s.lower()):
        if t in _STOP or len(t) < 2:
            continue
        out.append(t)
        for sub in _split_ident(t):
            sub = sub.lower()
            if len(sub) >= 2 and sub != t:
                out.append(sub)
    return out


# ------------------------------------------------------------------------- manifest
def prose_manifest(root: Path, rel: str) -> tuple[str, str, str]:
    """Return (index_text, heading, description) for a prose file.

    Features: path terms + first heading + frontmatter description/summary/title +
    the most frequent non-stopword identifiers in the first ~4 KB.
    """
    try:
        head = (root / rel).read_text(encoding="utf-8", errors="ignore")[:4000]
    except OSError:
        head = ""
    heading = desc = ""
    body = head
    fm = re.match(r"^---\s*\n(.*?)\n---\s*\n", head, re.S)
    if fm:
        m = re.search(r"^\s*(?:description|summary|title)\s*:\s*(.+)$", fm.group(1), re.M)
        if m:
            desc = m.group(1).strip().strip("\"'")
        body = head[fm.end():]
    hm = re.search(r"^\s{0,3}#{1,3}\s+(.+)$", body, re.M)
    if hm:
        heading = hm.group(1).strip()
    toks = [t.lower() for t in _WORD.findall(body)]
    kw = [t for t, _ in Counter(t for t in toks if t not in _STOP and len(t) > 2).most_common(25)]
    text = " ".join([_path_terms(rel), heading, desc, " ".join(kw)])
    return text, heading, desc


def code_manifest(root: Path, rel: str) -> tuple[str, str, str]:
    """Return (index_text, first_symbol, first_docline) for a code/config file.

    Features: path terms + def/class (or shell function / toml id) symbol names with
    subword expansion + the first docstring/comment line.
    """
    try:
        txt = (root / rel).read_text(encoding="utf-8", errors="ignore")[:8000]
    except OSError:
        txt = ""
    symbols: list[str] = []
    first_doc = ""
    if rel.endswith(".py"):
        symbols = re.findall(r"^\s*(?:def|class)\s+([A-Za-z_][A-Za-z0-9_]*)", txt, re.M)
        dm = re.search(r'"""(.+?)(?:\n|""")', txt, re.S)
        if dm:
            first_doc = dm.group(1).strip()[:200]
    elif rel.endswith(".sh"):
        symbols = re.findall(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\)", txt, re.M)
        cm = re.search(r"^#\s*(.+)$", txt, re.M)
        if cm:
            first_doc = cm.group(1).strip()[:200]
    elif rel.endswith(".toml"):
        symbols = re.findall(r'^\s*(?:id|description)\s*=\s*["\'](.+?)["\']', txt, re.M)
        cm = re.search(r"^#\s*(.+)$", txt, re.M)
        if cm:
            first_doc = cm.group(1).strip()[:200]
    expanded: list[str] = []
    for s in symbols[:40]:
        expanded.append(s)
        expanded.extend(_split_ident(s))
    text = " ".join([_path_terms(rel), " ".join(expanded), first_doc])
    return text, (symbols[0] if symbols else ""), first_doc


def build_manifest(root: Path, prose: list[str], code: list[str]) -> dict[str, dict]:
    """Map rel-path → {kind, text, snippet} for BM25 indexing + snippet output."""
    man: dict[str, dict] = {}
    for rel in prose:
        text, heading, desc = prose_manifest(root, rel)
        man[rel] = {"kind": "prose", "text": text, "snippet": (heading or desc or rel)[:120]}
    for rel in code:
        text, sym, doc = code_manifest(root, rel)
        snippet = (f"{sym} — {doc}" if (sym or doc) else rel)
        man[rel] = {"kind": "code", "text": text, "snippet": snippet[:120]}
    return man


# ------------------------------------------------------------------------------ BM25
class BM25:
    """Okapi BM25 over pre-tokenized documents (k1=1.5, b=0.75)."""

    def __init__(self, docs: dict[str, list[str]], k1: float = 1.5, b: float = 0.75):
        self.k1, self.b = k1, b
        self.paths = list(docs)
        self.tf = {p: Counter(docs[p]) for p in self.paths}
        self.doc_len = {p: len(docs[p]) for p in self.paths}
        n = len(self.paths)
        self.avgdl = (sum(self.doc_len.values()) / n) if n else 0.0
        df: Counter = Counter()
        for p in self.paths:
            for term in set(docs[p]):
                df[term] += 1
        self.idf = {t: math.log(1 + (n - c + 0.5) / (c + 0.5)) for t, c in df.items()}

    def score(self, query_terms: list[str]) -> dict[str, float]:
        scores: dict[str, float] = defaultdict(float)
        for term in set(query_terms):
            idf = self.idf.get(term)
            if idf is None:
                continue
            for p in self.paths:
                f = self.tf[p].get(term, 0)
                if not f:
                    continue
                denom = f + self.k1 * (1 - self.b + self.b * self.doc_len[p] / (self.avgdl or 1))
                scores[p] += idf * (f * (self.k1 + 1)) / denom
        return scores


# -------------------------------------------------------------- authority (PageRank)
_LINK = re.compile(r"\]\(([^)]+\.(?:md|py|sh|toml))[^)]*\)")
_PATHREF = re.compile(r"(?:[\w./-]+/)?[\w.-]+\.(?:md|py|sh|toml)")
_IMPORT = re.compile(r"^\s*(?:from\s+(\S+)\s+import|import\s+(\S+))", re.M)


def build_link_graph(root: Path, prose: list[str], all_nodes: set[str]) -> dict[str, set[str]]:
    """Markdown cross-reference graph: edge rel→target for each linked/mentioned file."""
    by_name: dict[str, list[str]] = defaultdict(list)
    for rel in all_nodes:
        by_name[Path(rel).name].append(rel)
    edges: dict[str, set[str]] = {n: set() for n in all_nodes}
    for rel in prose:
        try:
            txt = (root / rel).read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        refs = {m.group(1) for m in _LINK.finditer(txt)} | {m.group(0) for m in _PATHREF.finditer(txt)}
        for r in refs:
            name = Path(r.split("#")[0].split("?")[0]).name
            for tgt in by_name.get(name, []):
                if tgt != rel:
                    edges[rel].add(tgt)
    return edges


def build_import_graph(root: Path, code: list[str], all_nodes: set[str]) -> dict[str, set[str]]:
    """Import graph over code files: edge importer→imported (by module basename).

    Best-effort: maps each imported dotted module to a file whose stem matches the
    module's last component. Surfaces most-depended-on modules as high-authority.
    """
    by_stem: dict[str, list[str]] = defaultdict(list)
    for rel in all_nodes:
        by_stem[Path(rel).stem].append(rel)
    edges: dict[str, set[str]] = {n: set() for n in all_nodes}
    for rel in code:
        if not rel.endswith(".py"):
            continue
        try:
            txt = (root / rel).read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for m in _IMPORT.finditer(txt):
            module = (m.group(1) or m.group(2) or "").split(",")[0].strip()
            if not module:
                continue
            last = module.split(".")[-1]
            for tgt in by_stem.get(last, []):
                if tgt != rel:
                    edges[rel].add(tgt)
    return edges


def pagerank(edges: dict[str, set[str]], d: float = 0.85, iters: int = 60) -> dict[str, float]:
    """Power-iteration PageRank with dangling-node redistribution."""
    nodes = list(edges)
    n = len(nodes)
    if n == 0:
        return {}
    pr = {v: 1.0 / n for v in nodes}
    out_deg = {v: len(edges[v]) for v in nodes}
    incoming: dict[str, list[str]] = defaultdict(list)
    for u in nodes:
        for v in edges[u]:
            incoming[v].append(u)
    for _ in range(iters):
        dangling = sum(pr[v] for v in nodes if out_deg[v] == 0)
        base = (1 - d) / n + d * dangling / n
        pr = {v: base + d * sum(pr[u] / out_deg[u] for u in incoming[v]) for v in nodes}
    return pr


def authority_prior(pr: dict[str, float], all_nodes: set[str]) -> dict[str, float]:
    """Map PageRank → prior in [0.15, 1.0]; the 0.15 floor keeps unlinked files rankable."""
    pr_max = max(pr.values()) if pr else 1.0
    return {n: 0.15 + 0.85 * (pr.get(n, 0.0) / (pr_max or 1.0)) for n in all_nodes}


# ------------------------------------------------------------------------------ rank
def rank(root: Path, query: str, mode: str, k: int) -> list[tuple[str, float, str]]:
    """Return the top-k (rel_path, score, snippet), ranked by BM25 × authority prior."""
    prose, code = list_corpus(root, mode)
    all_nodes = set(prose) | set(code)
    if not all_nodes:
        return []
    man = build_manifest(root, prose, code)
    bm25 = BM25({p: tokenize(man[p]["text"]) for p in man})

    # Authority graph. In prose/auto the curated markdown cross-reference graph is
    # the signal — and it already spans prose→code (a spec citing a src file confers
    # authority), which the context-utilization experiment validated at p@3 0.83.
    # The import graph is reserved for PURE code mode, where no prose links exist;
    # unioning it into auto measurably regressed precision (0.83→0.69), so we don't.
    edges: dict[str, set[str]] = {n: set() for n in all_nodes}
    if mode in ("prose", "auto"):
        for u, vs in build_link_graph(root, prose, all_nodes).items():
            edges[u] |= vs
    elif mode == "code":
        for u, vs in build_import_graph(root, code, all_nodes).items():
            edges[u] |= vs
    prior = authority_prior(pagerank(edges), all_nodes)

    bm = bm25.score(tokenize(query))
    scored = {p: s * prior.get(p, 0.15) for p, s in bm.items()}
    top = sorted(scored, key=lambda p: scored[p], reverse=True)[:k]
    return [(p, scored[p], man[p]["snippet"]) for p in top]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="BM25 × PageRank snippet-first retrieval over docs / specs / code.",
    )
    parser.add_argument("query", help="natural-language query")
    parser.add_argument("-k", type=int, default=5, help="number of results (default 5)")
    parser.add_argument(
        "--mode", choices=["prose", "code", "auto"], default="auto",
        help="corpus + authority graph to search (default auto)",
    )
    parser.add_argument("--root", type=Path, default=None, help="project root (default: git toplevel of CWD)")
    args = parser.parse_args(argv)

    root = detect_root(args.root)
    hits = rank(root, args.query, args.mode, args.k)
    if not hits:
        print(f"(no matches under {root} for mode={args.mode})", file=sys.stderr)
        return 1
    for path, score, snippet in hits:
        print(f"{path}  —  {snippet}  [{score:.2f}]")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
