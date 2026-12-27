#!/usr/bin/env python3
"""Build a verification packet for /pdf-verify.

Reads ``refs/md/<stem>.md`` plus the corresponding manifest entry,
constructs a stratified sample (``3 display + 5 inline + every flagged
span``), rasterizes the relevant PDF pages via ``pymupdf`` (falls back
to ``pdftoppm`` when available), and emits
``refs/.marker/samples/<stem>.md`` populated from
``~/.claude/skills/marker/templates/sample_review.md``.

The sampling RNG is seeded from the PDF's sha256, so re-running the
command on the same conversion produces the same packet.

Usage::

    python3 sample_equations.py \\
        --stem ichise_2002 \\
        --manifest refs/.marker/manifest.json \\
        --template ~/.claude/skills/marker/templates/sample_review.md \\
        --config ~/.claude/skills/marker/config/hifi.json

Exit codes:
  0 — packet written or already current.
  1 — hard failure (missing inputs, no math in markdown, etc.).
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import pathlib
import random
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass

_RE_FENCE = re.compile(r"^\s{0,3}(```|~~~)")
_RE_DISPLAY = re.compile(r"\$\$(.+?)\$\$", re.DOTALL)
_RE_INLINE = re.compile(r"(?<!\$)\$(?!\$)([^\n$]+?)(?<!\$)\$(?!\$)")
_RE_PAGE_MARKER = re.compile(r"<!--\s*Page\s+(\d+)\s*-->", re.IGNORECASE)


@dataclass
class Span:
    kind: str  # "inline" | "display" | "stray"
    line: int
    body: str
    rule: str  # "random" | <flag rule>
    page: int | None = None


def _enumerate_spans(md_text: str) -> tuple[list[Span], list[Span]]:
    display: list[Span] = []
    inline: list[Span] = []

    # Display first (multiline).
    for m in _RE_DISPLAY.finditer(md_text):
        body = m.group(1)
        line = md_text.count("\n", 0, m.start()) + 1
        display.append(Span(kind="display", line=line, body=body, rule="random"))

    # Inline per line, excluding code fences.
    in_fence = False
    for idx, raw in enumerate(md_text.splitlines(), start=1):
        if _RE_FENCE.match(raw):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        scratch = _RE_DISPLAY.sub("", raw)
        for m in _RE_INLINE.finditer(scratch):
            body = m.group(1)
            inline.append(Span(kind="inline", line=idx, body=body, rule="random"))

    return display, inline


def _infer_page_number(md_text: str, target_line: int) -> int | None:
    """Find the last <!-- Page N --> before target_line; return N."""
    page = None
    running_line = 0
    for raw in md_text.splitlines():
        running_line += 1
        if running_line >= target_line:
            break
        m = _RE_PAGE_MARKER.search(raw)
        if m:
            page = int(m.group(1))
    return page


def _sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(8192), b""):
            h.update(chunk)
    return h.hexdigest()


def _rasterize_page(pdf_path: pathlib.Path, page: int, out_png: pathlib.Path) -> bool:
    """Render 1-based *page* of *pdf_path* to *out_png*. Return True on success."""
    out_png.parent.mkdir(parents=True, exist_ok=True)
    if out_png.exists():
        return True

    # Preferred: pymupdf (fitz) — self-contained, bundled with marker env.
    try:
        import fitz  # type: ignore
    except ImportError:
        fitz = None  # type: ignore

    if fitz is not None:
        try:
            doc = fitz.open(str(pdf_path))
            if page < 1 or page > doc.page_count:
                return False
            pm = doc.load_page(page - 1).get_pixmap(dpi=150)
            pm.save(str(out_png))
            return True
        except Exception as exc:  # noqa: BLE001 — fall through to pdftoppm
            print(f"[sample_equations] pymupdf failed ({exc}); trying pdftoppm", file=sys.stderr)

    # Fallback: pdftoppm, if available.
    if shutil.which("pdftoppm"):
        tmp_stem = out_png.with_suffix("")
        try:
            subprocess.run(
                [
                    "pdftoppm", "-r", "150", "-f", str(page), "-l", str(page),
                    "-png", str(pdf_path), str(tmp_stem),
                ],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            # pdftoppm writes <stem>-<page>.png with zero-padded page numbers.
            for candidate in tmp_stem.parent.glob(f"{tmp_stem.name}-*.png"):
                candidate.rename(out_png)
                return True
        except subprocess.CalledProcessError:
            pass

    return False


def _load_manifest_entry(manifest_path: pathlib.Path, stem: str) -> dict:
    manifest = json.loads(manifest_path.read_text())
    for entry in manifest.get("entries", []):
        md_path = entry.get("md_path") or ""
        if pathlib.Path(md_path).stem == stem:
            return entry
    raise SystemExit(f"[sample_equations:ERROR] no manifest entry for stem={stem}")


def _render_sample_block(
    template: str,
    *,
    idx: int,
    total: int,
    span: Span,
    page_png_rel: str,
    md_context: str,
) -> str:
    """Substitute {{…}} placeholders in the template's per-sample block."""
    if span.kind == "display":
        rendered = f"$${span.body}$$"
    elif span.kind == "inline":
        rendered = f"${span.body}$"
    else:
        rendered = f"`{span.body}`"
    return (
        template
        .replace("{{i}}", str(idx))
        .replace("{{n}}", str(total))
        .replace("{{kind}}", span.kind)
        .replace("{{line}}", str(span.line))
        .replace("{{rule}}", span.rule)
        .replace("{{span_rendered}}", rendered)
        .replace("{{span}}", span.body)
        .replace("{{page}}", str(span.page) if span.page is not None else "?")
        .replace("{{page_png_rel}}", page_png_rel)
        .replace("{{context_before}}", md_context)
        .replace("{{context_after}}", "")
    )


def _split_template(template_text: str) -> tuple[str, str, str]:
    """Split the template into (header, per-sample block, footer).

    The per-sample block is everything between the two horizontal rules
    around the first Sample heading. Header is everything before; footer
    is everything after.
    """
    rule = "\n---\n"
    parts = template_text.split(rule)
    if len(parts) < 3:
        return template_text, "", ""
    header = parts[0]
    # The block is parts[1] and parts[2] is the boilerplate footer comment.
    block = rule + parts[1] + rule
    footer = rule.join(parts[2:])
    return header, block, footer


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stem", required=True)
    parser.add_argument("--manifest", required=True, type=pathlib.Path)
    parser.add_argument("--template", required=True, type=pathlib.Path)
    parser.add_argument("--config", required=True, type=pathlib.Path)
    parser.add_argument(
        "--sample-override",
        type=int,
        default=None,
        help="override display + inline count (keeps all flagged)",
    )
    args = parser.parse_args(argv)

    for p in (args.manifest, args.template, args.config):
        if not p.exists():
            print(f"[sample_equations:ERROR] missing: {p}", file=sys.stderr)
            return 1

    entry = _load_manifest_entry(args.manifest, args.stem)
    config = json.loads(args.config.read_text())
    verify_cfg = config.get("verification", {})

    project_root = args.manifest.parent.parent  # refs/.marker → project root
    pdf_path = project_root / entry["pdf_path"]
    md_path = project_root / entry["md_path"]
    if not md_path.exists() or not pdf_path.exists():
        print(
            f"[sample_equations:ERROR] md/pdf not found: {md_path} / {pdf_path}",
            file=sys.stderr,
        )
        return 1

    md_text = md_path.read_text()
    displays, inlines = _enumerate_spans(md_text)
    if not (displays or inlines):
        print("[sample_equations:ERROR] no math spans detected in markdown", file=sys.stderr)
        return 1

    # Seed RNG from PDF sha256 for deterministic sampling.
    seed_hex = _sha256_file(pdf_path)[:8]
    rng = random.Random(int(seed_hex, 16))

    n_display = verify_cfg.get("sample_display_count", 3)
    n_inline = verify_cfg.get("sample_inline_count", 5)
    if args.sample_override is not None:
        half = max(1, args.sample_override // 2)
        n_display = min(half, n_display)
        n_inline = min(args.sample_override - n_display, n_inline)

    picked: list[Span] = []
    picked.extend(rng.sample(displays, min(n_display, len(displays))))
    picked.extend(rng.sample(inlines, min(n_inline, len(inlines))))

    # Add every flagged span from the manifest.
    for flag in entry.get("flagged_spans") or []:
        span = Span(
            kind=flag["kind"],
            line=flag["line"],
            body=flag["excerpt"],
            rule=flag["rule"],
        )
        picked.append(span)

    # Deduplicate by (kind, line, body).
    dedup: dict[tuple[str, int, str], Span] = {}
    for s in picked:
        key = (s.kind, s.line, s.body[:60])
        dedup.setdefault(key, s)
    picked = sorted(dedup.values(), key=lambda s: (s.line, s.kind))

    # Resolve page numbers for each pick.
    for s in picked:
        s.page = _infer_page_number(md_text, s.line)

    # Render pages (one PNG per distinct page; shared across samples).
    samples_dir = args.manifest.parent / "samples" / args.stem
    samples_dir.mkdir(parents=True, exist_ok=True)
    for s in picked:
        if s.page is None:
            continue
        png = samples_dir / f"page-{s.page:03d}.png"
        _rasterize_page(pdf_path, s.page, png)

    # Build the sheet.
    template_text = args.template.read_text()
    header, block, footer = _split_template(template_text)

    def subst(header_text: str) -> str:
        return (
            header_text
            .replace("{{stem}}", args.stem)
            .replace("{{timestamp_iso}}", dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"))
            .replace("{{md_path}}", str(md_path))
            .replace("{{pdf_path}}", str(pdf_path))
            .replace("{{f_risk}}", f"{entry.get('f_risk') or 0.0:.4f}")
            .replace("{{status_at_sample}}", entry.get("status") or "unknown")
        )

    out_parts = [subst(header)]
    context_window = 10
    md_lines = md_text.splitlines()
    for i, s in enumerate(picked, start=1):
        lo = max(0, s.line - 1 - context_window)
        hi = min(len(md_lines), s.line - 1 + context_window + 1)
        context = "\n".join(md_lines[lo:hi])
        if s.page is not None:
            png_rel = os.path.relpath(
                samples_dir / f"page-{s.page:03d}.png", samples_dir.parent
            )
        else:
            png_rel = "(no-page-marker)"
        out_parts.append(
            _render_sample_block(
                block,
                idx=i,
                total=len(picked),
                span=s,
                page_png_rel=png_rel,
                md_context=context,
            )
        )
    out_parts.append(
        footer.replace("{{stem}}", args.stem)
    )

    sheet_path = args.manifest.parent / "samples" / f"{args.stem}.md"
    sheet_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = sheet_path.with_suffix(sheet_path.suffix + ".tmp")
    tmp.write_text("".join(out_parts))
    os.replace(tmp, sheet_path)
    print(
        f"[sample_equations] wrote {sheet_path} ({len(picked)} samples, "
        f"{len(displays)} display spans, {len(inlines)} inline spans)",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
