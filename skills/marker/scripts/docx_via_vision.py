#!/usr/bin/env python3
"""DOCX → math-aware markdown via vision LLM.

Extracts inline equation images from a DOCX (typically Google Docs export),
sends each through Claude's vision API to recover LaTeX, and splices the
LaTeX back into the markdown produced by pandoc. Designed for documents
where math has been rasterized as images (Google Docs equations are stored
as PNGs even when authored via the equation editor).

Pipeline:
    1. pandoc <docx> → raw.md (with `![](media/imageN.png){width=...}` refs)
    2. for each unique image: vision API → LaTeX (cached by SHA-256)
    3. classify each occurrence as inline/display via pandoc width attribute
       and image aspect ratio
    4. substitute `${latex}$` (inline) or `$${latex}$$` (display)

The cache means re-runs after editing prompts or thresholds are free.

Usage::

    python3 docx_via_vision.py \\
        --docx "docs/Twistor Toy Problems.docx" \\
        --output-md refs/md/twistor_toy_problems_vision.md
"""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import hashlib
import os
import pathlib
import re
import subprocess
import sys
import tempfile

try:
    from anthropic import Anthropic
    from PIL import Image
    from tqdm import tqdm
except ImportError as exc:
    sys.stderr.write(f"[docx_via_vision:ERROR] missing dep: {exc}\n")
    sys.stderr.write(
        "Install into the marker env: "
        "conda run -n marker pip install anthropic pillow tqdm\n"
    )
    raise SystemExit(1) from exc


PROMPT_EQUATION = """The image contains a mathematical expression rendered \
from a Google Docs equation.

Output ONLY the LaTeX source for this expression. Use:
- \\frac{}{} for fractions
- ^{} for superscripts (always braces: x^{2}, not x^2)
- _{} for subscripts (always braces: x_{i}, not x_i)
- \\mathbb{} for blackboard bold (e.g. \\mathbb{R}, \\mathbb{PT})
- \\mathcal{} for script
- \\partial for partial derivatives
- Standard greek-letter commands (\\alpha, \\beta, \\Omega, ...)
- \\langle, \\rangle for angle brackets; \\lvert, \\rvert for absolute value
- \\, for thin space, \\; for medium space (only when needed for clarity)

Return ONLY the LaTeX, with NO surrounding $ delimiters, NO explanation,
NO markdown code fence. If the image is not a mathematical expression,
return the literal string: NOT_MATH"""


# Match `![](…/media/imageNNN.png){…}`. Pandoc emits absolute paths when
# --extract-media is given an absolute directory, so anchor on `/media/`
# and capture only the bare filename.
_IMG_REF_RE = re.compile(
    r"!\[\]\((?P<path>[^)]+?/media/(?P<name>image[\w-]+\.\w+))\)"
    r"(?:\{(?P<attrs>[^}]*)\})?"
)
_PANDOC_WIDTH_RE = re.compile(r'width="([\d.]+)([a-z]+)"')


def _run_pandoc(docx_path: pathlib.Path, work_dir: pathlib.Path) -> pathlib.Path:
    """Convert DOCX → markdown, extracting media into work_dir/media/."""
    md_path = work_dir / "raw.md"
    subprocess.run(
        [
            "pandoc",
            str(docx_path),
            "--wrap=preserve",
            "--extract-media",
            str(work_dir),
            "-o",
            str(md_path),
        ],
        check=True,
        capture_output=True,
    )
    return md_path


def _hash_image(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()[:16]


def _latex_from_image(
    client: Anthropic,
    model: str,
    image_path: pathlib.Path,
    cache_dir: pathlib.Path,
) -> tuple[str, bool]:
    """Return (latex, cache_hit). Idempotent on identical image bytes."""
    h = _hash_image(image_path)
    cache_path = cache_dir / f"{h}.txt"
    if cache_path.exists():
        return cache_path.read_text(), True

    img_b64 = base64.standard_b64encode(image_path.read_bytes()).decode()
    suffix = image_path.suffix.lstrip(".").lower()
    media_type = f"image/{'jpeg' if suffix == 'jpg' else suffix}"

    response = client.messages.create(
        model=model,
        max_tokens=512,
        messages=[
            {
                "role": "user",
                "content": [
                    {
                        "type": "image",
                        "source": {
                            "type": "base64",
                            "media_type": media_type,
                            "data": img_b64,
                        },
                    },
                    {"type": "text", "text": PROMPT_EQUATION},
                ],
            }
        ],
    )
    latex = response.content[0].text.strip()
    # Strip any accidental surrounding $ delimiters the model may emit.
    latex = re.sub(r"^\$+|\$+$", "", latex).strip()
    cache_path.write_text(latex)
    return latex, False


def _classify_kind(image_path: pathlib.Path, attrs_str: str | None) -> str:
    """Decide inline vs display from image aspect + pandoc width attribute."""
    try:
        w, h = Image.open(image_path).size
    except Exception:
        w, h = 100, 50
    aspect = w / max(h, 1)
    pandoc_inches = None
    if attrs_str:
        m = _PANDOC_WIDTH_RE.search(attrs_str)
        if m and m.group(2) == "in":
            pandoc_inches = float(m.group(1))
    # Pandoc records the on-page width; >3 inches almost always means the
    # equation occupies a full line in the source doc.
    if pandoc_inches is not None and pandoc_inches > 3.0:
        return "display"
    # Fallback: tall+wide rasters with high aspect ratio.
    if aspect > 5 and w > 400:
        return "display"
    return "inline"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--docx", required=True, type=pathlib.Path)
    parser.add_argument("--output-md", required=True, type=pathlib.Path)
    parser.add_argument(
        "--cache-dir",
        type=pathlib.Path,
        default=pathlib.Path.home() / ".cache" / "marker_docx_vision",
        help="LaTeX cache, keyed by image SHA-256",
    )
    parser.add_argument(
        "--model",
        default="claude-sonnet-4-6",
        help="Anthropic vision-capable model",
    )
    parser.add_argument(
        "--workers",
        type=int,
        default=5,
        help="concurrent vision API calls",
    )
    parser.add_argument(
        "--keep-raw-md",
        type=pathlib.Path,
        default=None,
        help="if set, also write the pre-substitution pandoc markdown here",
    )
    args = parser.parse_args(argv)

    if not args.docx.exists():
        sys.exit(f"[docx_via_vision:ERROR] DOCX not found: {args.docx}")
    if not os.environ.get("ANTHROPIC_API_KEY"):
        sys.exit(
            "[docx_via_vision:ERROR] ANTHROPIC_API_KEY not set. "
            "Source ~/.claude/skills/marker/config/llm_services.env first."
        )
    args.cache_dir.mkdir(parents=True, exist_ok=True)

    client = Anthropic()

    with tempfile.TemporaryDirectory() as td:
        work_dir = pathlib.Path(td)
        media_dir = work_dir / "media"
        md_path = _run_pandoc(args.docx, work_dir)
        md_text = md_path.read_text()
        if args.keep_raw_md:
            args.keep_raw_md.parent.mkdir(parents=True, exist_ok=True)
            args.keep_raw_md.write_text(md_text)

        matches = list(_IMG_REF_RE.finditer(md_text))
        unique_images = sorted({m.group("name") for m in matches})
        print(
            f"[docx_via_vision] {len(matches)} image refs across "
            f"{len(unique_images)} unique images",
            file=sys.stderr,
        )
        if not unique_images:
            print(
                "[docx_via_vision] no image references found; "
                "writing pandoc output unchanged",
                file=sys.stderr,
            )
            args.output_md.write_text(md_text)
            return 0

        latex_for: dict[str, str] = {}
        cache_hits = 0

        def fetch(img_name: str):
            img_path = media_dir / img_name
            if not img_path.exists():
                return img_name, "% MISSING_IMAGE", False
            try:
                latex, hit = _latex_from_image(
                    client, args.model, img_path, args.cache_dir
                )
            except Exception as exc:
                return img_name, f"% ERROR: {exc}", False
            return img_name, latex, hit

        with concurrent.futures.ThreadPoolExecutor(
            max_workers=args.workers
        ) as ex:
            futures = [ex.submit(fetch, name) for name in unique_images]
            for fut in tqdm(
                concurrent.futures.as_completed(futures),
                total=len(futures),
                desc="vision",
                file=sys.stderr,
            ):
                img_name, latex, hit = fut.result()
                latex_for[img_name] = latex
                if hit:
                    cache_hits += 1

        print(
            f"[docx_via_vision] cache hits: {cache_hits}/{len(unique_images)} "
            f"({100 * cache_hits // max(len(unique_images), 1)}%)",
            file=sys.stderr,
        )

        # Per-occurrence substitution: classify inline vs display from THIS
        # match's pandoc attrs (same image may appear inline AND display).
        def replace(match: re.Match) -> str:
            img_name = match.group("name")
            attrs = match.group("attrs") or ""
            latex = latex_for.get(img_name, "")
            if latex == "NOT_MATH":
                return match.group(0)  # preserve non-math image refs as-is
            if latex.startswith("%"):
                # Comment: preserve as a code-styled marker
                return f"`{latex.strip().lstrip('%').strip()}`"
            kind = _classify_kind(media_dir / img_name, attrs)
            if kind == "display":
                return f"$${latex}$$"
            return f"${latex}$"

        md_clean = _IMG_REF_RE.sub(replace, md_text)

        args.output_md.parent.mkdir(parents=True, exist_ok=True)
        args.output_md.write_text(md_clean)
        n_display = md_clean.count("$$") // 2
        # Approximate inline count: total $-pairs minus display pairs.
        total_dollars = md_clean.count("$") - 2 * (md_clean.count("$$"))
        n_inline = total_dollars // 2
        print(
            f"[docx_via_vision] wrote {args.output_md} "
            f"({len(md_clean)} bytes; ~{n_display} display + ~{n_inline} inline math spans)",
            file=sys.stderr,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
