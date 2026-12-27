#!/usr/bin/env python3
"""Probe PDFs to recommend a Marker recipe.

For each input PDF, reports text density, image density, and math-token
density (count of LaTeX-style commands found in the embedded text layer).
Prints a table and a recipe recommendation per file.

Recommendations:
  - **bulk**: clean text layer, low image density, math is text-encoded.
    `bulk.json` suffices (no LLM, cheap).
  - **hifi**: rich text but many images and few math tokens — Gemini-style
    rasterized equations need `--use_llm --redo_inline_math`.
  - **hifi+ocr**: thin/missing text layer → PDF is likely a scan.
    Recommend `--force-ocr` in addition to LLM repair.

Usage::

    python3 probe_pdf.py refs/pdf/*.pdf
    python3 probe_pdf.py --json refs/pdf/foo.pdf
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

try:
    import pymupdf
except ImportError as exc:  # pragma: no cover
    sys.stderr.write(
        "[probe_pdf:ERROR] pymupdf not available; "
        "run `conda run -n marker pip install pymupdf`\n"
    )
    raise SystemExit(1) from exc

# Tokens that indicate math content survives in the embedded text layer
# (vs. having been rasterized into an image). Modern PDFs typically encode
# greek letters and operators as Unicode glyphs; older / LaTeX-exported PDFs
# may carry literal `\command` strings. Cover both.
_MATH_TOKEN_RE = re.compile(
    # LaTeX commands (PDFs with leaked source)
    r"\\(?:alpha|beta|gamma|delta|epsilon|zeta|eta|theta|iota|kappa|lambda|"
    r"mu|nu|xi|pi|rho|sigma|tau|upsilon|phi|chi|psi|omega|"
    r"Alpha|Beta|Gamma|Delta|Theta|Lambda|Pi|Sigma|Phi|Psi|Omega|"
    r"frac|int|sum|prod|partial|sqrt|nabla|infty|cdot|times|cdots|ldots|"
    r"mathbb|mathcal|mathrm|mathbf|mathfrak|"
    r"begin|end|left|right|hat|tilde|bar|vec|dot)"
    # LaTeX-ish syntax
    r"|[\^_]\{|\$\$"
    # Unicode greek letters (excluding ASCII-overlapping ranges)
    r"|[Α-Ωα-ω]"
    # Common Unicode math operators / symbols
    r"|[∀-⋿]"  # mathematical operators block (∀ ∂ ∇ ∈ ∑ ∫ etc.)
    r"|[⨀-⫿]"  # supplemental math operators
    r"|[⟀-⟯]"  # misc math symbols A
    r"|[⦀-⧿]"  # misc math symbols B
    r"|[⁰-₟]"  # super- and subscript digits
    # Blackboard bold / script letters used in physics (ℂ ℍ ℕ ℙ ℚ ℝ ℤ)
    r"|[ℂℍℕℙ-ℝℤ]"
    # Common ligatures inside math: subscript/superscript markers in text
    r"|(?<=[A-Za-z])[₀-₉⁰-⁹]"
)


def _probe(pdf_path: pathlib.Path) -> dict:
    doc = pymupdf.open(str(pdf_path))
    n_pages = doc.page_count
    total_text = 0
    total_images = 0
    total_math = 0
    encrypted = bool(doc.is_encrypted)
    for page in doc:
        text = page.get_text()
        total_text += len(text)
        total_images += len(page.get_images(full=True))
        total_math += len(_MATH_TOKEN_RE.findall(text))
    doc.close()
    pages = max(n_pages, 1)
    return {
        "pdf": str(pdf_path),
        "pages": n_pages,
        "encrypted": encrypted,
        "text_per_page": total_text / pages,
        "images_per_page": total_images / pages,
        "math_per_page": total_math / pages,
    }


def _recommend(stats: dict) -> tuple[str, str]:
    if stats["encrypted"]:
        return "skip", "PDF is password-protected"
    text = stats["text_per_page"]
    imgs = stats["images_per_page"]
    math = stats["math_per_page"]
    # thin text layer → likely a scan; needs OCR on top of the LLM repair pass
    if text < 200:
        return "hifi+ocr", "thin text layer; PDF is likely scanned"
    # high image density → rasterized figures/equations; Marker's LLM
    # repair pass can re-extract them from the image crops. Strongest
    # signal when text-math density is low (math is in images, not text).
    if imgs > 5:
        if math < 1:
            return "hifi", (
                f"many images ({imgs:.1f}/pg) + low text-math density "
                f"({math:.1f}/pg) → math is rasterized"
            )
        return "hifi", (
            f"many images ({imgs:.1f}/pg) → rasterized content needs LLM repair"
        )
    # math-heavy text with reasonable image count → hifi recipe still helps
    # repair OCR-style mis-extraction in inline spans
    if math > 3:
        return "hifi", "math-heavy text → LLM repair worth the cost"
    # clean prose, no unusual image density → bulk is enough
    if imgs <= 2:
        return "bulk", "clean text, low image density → no LLM needed"
    return "bulk", "default — heuristics didn't trigger"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pdfs", nargs="+", type=pathlib.Path)
    parser.add_argument(
        "--json",
        action="store_true",
        help="emit JSON instead of a human table (one record per PDF, NDJSON)",
    )
    args = parser.parse_args(argv)

    rows = []
    for pdf in args.pdfs:
        if not pdf.exists():
            sys.stderr.write(f"[probe_pdf:WARN] missing: {pdf}\n")
            continue
        try:
            stats = _probe(pdf)
        except Exception as exc:  # pragma: no cover
            sys.stderr.write(f"[probe_pdf:ERROR] {pdf}: {exc}\n")
            continue
        recipe, reason = _recommend(stats)
        stats["recommend"] = recipe
        stats["reason"] = reason
        rows.append(stats)

    if args.json:
        for r in rows:
            print(json.dumps(r))
        return 0

    print(
        f"{'paper':<50} {'pgs':>4} {'text/pg':>8} {'imgs/pg':>8} "
        f"{'math/pg':>8}  {'recommend':<9}  reason"
    )
    print("-" * 130)
    for r in rows:
        stem = pathlib.Path(r["pdf"]).stem[:48]
        print(
            f"{stem:<50} {r['pages']:>4} {int(r['text_per_page']):>8} "
            f"{r['images_per_page']:>8.1f} {r['math_per_page']:>8.1f}  "
            f"{r['recommend']:<9}  {r['reason']}"
        )

    # Summary footer: count of each recommendation
    counts: dict[str, int] = {}
    for r in rows:
        counts[r["recommend"]] = counts.get(r["recommend"], 0) + 1
    summary = ", ".join(f"{k}={v}" for k, v in sorted(counts.items()))
    print("-" * 130)
    print(f"summary: {len(rows)} PDFs — {summary}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
