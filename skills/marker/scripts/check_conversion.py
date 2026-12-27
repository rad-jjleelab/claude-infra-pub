#!/usr/bin/env python3
"""Marker output autochecker — computes f_risk and updates manifest.json.

Pure stdlib; no Marker import. Reads the converted markdown, enumerates
inline (``$…$``) and display (``$$…$$``) math spans, applies the flag
rules from ``specs/marker-claude-code-spec.md`` §5.3, and writes the
result into the project's ``refs/.marker/manifest.json`` entry keyed by
``pdf_sha256``.

Usage::

    python3 check_conversion.py \\
        --pdf     refs/pdf/<stem>.pdf \\
        --md      refs/md/<stem>.md \\
        --manifest refs/.marker/manifest.json \\
        --config  ~/.claude/skills/marker/config/hifi.json

Exit codes:
  0   f_risk below the warn threshold; status set to ``verified`` or
      left ``converted``-pending-verify.
  1   hard failure (missing inputs, malformed JSON).
  2   f_risk in the warn band; caller should chain /pdf-verify.
  3   f_risk at/above the block threshold; caller should surface the
      worst offenders.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import sys
from dataclasses import asdict, dataclass, field
from typing import Iterator

# --- Flag rule machinery -----------------------------------------------------

_RE_FENCE = re.compile(r"^\s{0,3}(```|~~~)")
_RE_DISPLAY = re.compile(r"\$\$(.+?)\$\$", re.DOTALL)
_RE_INLINE = re.compile(r"(?<!\$)\$(?!\$)([^\n$]+?)(?<!\$)\$(?!\$)")
_RE_STRAY_BACKSLASH = re.compile(
    r"(?<![A-Za-z])\\(?:alpha|beta|gamma|delta|frac|int|sum|partial|"
    r"sqrt|nabla|infty|theta|phi|psi|omega|mu|nu|sigma|lambda)"
)
_RE_MATH_TOKEN = re.compile(r"(\\[A-Za-z]+|[=+\-*/<>])")


@dataclass
class FlaggedSpan:
    line: int
    kind: str  # "inline" | "display" | "stray"
    rule: str
    excerpt: str


@dataclass
class CheckResult:
    n_inline: int = 0
    n_display: int = 0
    flagged: list[FlaggedSpan] = field(default_factory=list)

    @property
    def f_risk(self) -> float:
        total = self.n_inline + self.n_display
        if total == 0:
            return 0.0
        # Count each span at most once — spec §5.1 defines N_flagged as
        # the number of spans that trip any rule, not the number of rule
        # hits. Stray-backslash flags (not tied to a span) count as their
        # own "stray" entries.
        unique_keys: set[tuple[str, int, str]] = set()
        for f in self.flagged:
            unique_keys.add((f.kind, f.line, f.excerpt[:60]))
        return min(1.0, len(unique_keys) / total)


def _iter_non_code_text(src: str) -> Iterator[tuple[int, str]]:
    """Yield (1-based line number, line content) excluding fenced code blocks."""
    in_fence = False
    for idx, raw in enumerate(src.splitlines(), start=1):
        if _RE_FENCE.match(raw):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        yield idx, raw


def _balanced(s: str, openers: str, closers: str) -> bool:
    depth = 0
    for ch in s:
        if ch in openers:
            depth += 1
        elif ch in closers:
            depth -= 1
            if depth < 0:
                return False
    return depth == 0


def _is_display_block_suspicious(body: str) -> bool:
    body = body.strip()
    if not body:
        return True
    if _RE_MATH_TOKEN.search(body) is None:
        # no \cmd, no =, +, -, *, /, <, > → probably prose mis-fenced
        return True
    return False


def _has_repeated_run(s: str, min_run: int = 4) -> bool:
    tokens = re.findall(r"\\[A-Za-z]+|.", s)
    run = 1
    for a, b in zip(tokens, tokens[1:]):
        if a == b and a.strip():
            run += 1
            if run >= min_run:
                return True
        else:
            run = 1
    return False


def _display_line_ranges(md_text: str) -> list[tuple[int, int]]:
    """Return 1-based [start_line, end_line] inclusive ranges for every
    ``$$…$$`` block, so inline and stray scans can skip them."""
    ranges: list[tuple[int, int]] = []
    for match in _RE_DISPLAY.finditer(md_text):
        start = md_text.count("\n", 0, match.start()) + 1
        end = md_text.count("\n", 0, match.end()) + 1
        ranges.append((start, end))
    return ranges


def _line_in_ranges(line: int, ranges: list[tuple[int, int]]) -> bool:
    return any(lo <= line <= hi for lo, hi in ranges)


def check_markdown(md_text: str, *, inline_max_chars: int) -> CheckResult:
    result = CheckResult()

    # 1. Display spans (multiline-capable). Each span is flagged at most
    #    once per rule hit, but `f_risk` uses the unique-span count.
    for match in _RE_DISPLAY.finditer(md_text):
        body = match.group(1)
        line = md_text.count("\n", 0, match.start()) + 1
        result.n_display += 1
        rules: list[str] = []
        if not _balanced(body, "{([", "})]"):
            rules.append("unbalanced_delimiters")
        if body.strip() == "":
            rules.append("empty_span")
        if _is_display_block_suspicious(body):
            rules.append("display_block_lacks_math_token")
        if _has_repeated_run(body):
            rules.append("repeated_token_run")
        if "\n\n" in body.strip("\n"):
            rules.append("page_break_inside_math_block")
        for rule in rules:
            result.flagged.append(
                FlaggedSpan(
                    line=line,
                    kind="display",
                    rule=rule,
                    excerpt=body[:80].replace("\n", " "),
                )
            )

    # 2. Inline spans (per non-code, non-display line).
    display_ranges = _display_line_ranges(md_text)
    seen_stray_lines: set[int] = set()
    for lineno, line in _iter_non_code_text(md_text):
        if _line_in_ranges(lineno, display_ranges):
            continue  # inside a $$…$$ block; content belongs to display

        scratch = _RE_DISPLAY.sub("", line)
        for m in _RE_INLINE.finditer(scratch):
            body = m.group(1)
            result.n_inline += 1
            rules: list[str] = []
            if not _balanced(body, "{([", "})]"):
                rules.append("unbalanced_delimiters")
            if body.strip() == "":
                rules.append("empty_span")
            if len(body) > inline_max_chars:
                rules.append("inline_span_exceeds_chars")
            if _has_repeated_run(body):
                rules.append("repeated_token_run")
            for rule in rules:
                result.flagged.append(
                    FlaggedSpan(
                        line=lineno,
                        kind="inline",
                        rule=rule,
                        excerpt=body[:80],
                    )
                )

        # 3. Stray math commands outside any math span. Dedupe by line
        #    so that a single line sprinkled with escaped commands
        #    contributes one flag, not one per token.
        if lineno in seen_stray_lines:
            continue
        bare = _RE_INLINE.sub("", scratch)
        m = _RE_STRAY_BACKSLASH.search(bare)
        if m:
            seen_stray_lines.add(lineno)
            result.flagged.append(
                FlaggedSpan(
                    line=lineno,
                    kind="stray",
                    rule="free_backslash_command_outside_math",
                    excerpt=bare[max(0, m.start() - 20):m.end() + 20],
                )
            )

    return result


# --- Manifest update --------------------------------------------------------


def _sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(8192), b""):
            h.update(chunk)
    return h.hexdigest()


def _sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def _now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


def _atomic_write_json(path: pathlib.Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(payload, indent=2, sort_keys=True))
    os.replace(tmp, path)


def _load_manifest(manifest_path: pathlib.Path) -> dict:
    if manifest_path.exists():
        try:
            return json.loads(manifest_path.read_text())
        except json.JSONDecodeError as exc:
            raise SystemExit(
                f"[check_conversion:ERROR] malformed manifest at {manifest_path}: {exc}"
            ) from exc
    return {"__project__": {}, "entries": []}


def _upsert_entry(manifest: dict, entry: dict) -> dict:
    entries = manifest.setdefault("entries", [])
    for existing in entries:
        if existing.get("pdf_sha256") == entry["pdf_sha256"]:
            existing.update(entry)
            existing["last_updated_iso"] = _now_iso()
            return manifest
    entry["created_iso"] = entry.get("created_iso") or _now_iso()
    entry["last_updated_iso"] = _now_iso()
    entries.append(entry)
    return manifest


# --- Main -------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pdf", required=True, type=pathlib.Path)
    parser.add_argument("--md", required=True, type=pathlib.Path)
    parser.add_argument("--manifest", required=True, type=pathlib.Path)
    parser.add_argument("--config", required=True, type=pathlib.Path)
    args = parser.parse_args(argv)

    for p in (args.pdf, args.md, args.config):
        if not p.exists():
            print(f"[check_conversion:ERROR] missing: {p}", file=sys.stderr)
            return 1

    config = json.loads(args.config.read_text())
    autocheck = config.get("autochecker", {})
    warn = float(autocheck.get("f_risk_warn", 0.05))
    block = float(autocheck.get("f_risk_block", 0.20))
    inline_max = int(
        autocheck.get("flag_rules", {}).get("inline_span_exceeds_chars", 300)
    )

    md_text = args.md.read_text()
    result = check_markdown(md_text, inline_max_chars=inline_max)

    if result.f_risk < warn:
        status = "converted"
        exit_code = 0
    elif result.f_risk < block:
        status = "needs_review"
        exit_code = 2
    else:
        status = "rejected"
        exit_code = 3

    manifest_path = args.manifest
    manifest = _load_manifest(manifest_path)
    project_root = manifest_path.parent.parent  # refs/.marker → project root
    try:
        pdf_rel = str(args.pdf.resolve().relative_to(project_root.resolve()))
    except ValueError:
        pdf_rel = str(args.pdf)
    try:
        md_rel = str(args.md.resolve().relative_to(project_root.resolve()))
    except ValueError:
        md_rel = str(args.md)

    entry = {
        "pdf_sha256": _sha256_file(args.pdf),
        "pdf_path": pdf_rel,
        "md_path": md_rel,
        "config_hash": _sha256_text(args.config.read_text()),
        "llm_service": config.get("llm_service", {}).get("name"),
        "llm_model": config.get("llm_service", {}).get("claude_model_name"),
        "status": status,
        "f_risk": result.f_risk,
        "flagged_spans": [asdict(f) for f in result.flagged],
    }

    manifest = _upsert_entry(manifest, entry)
    _atomic_write_json(manifest_path, manifest)

    print(
        f"[check_conversion] n_inline={result.n_inline} n_display={result.n_display} "
        f"flagged={len(result.flagged)} f_risk={result.f_risk:.4f} → {status}",
        file=sys.stderr,
    )
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
