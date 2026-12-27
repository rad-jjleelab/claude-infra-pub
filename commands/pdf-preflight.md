Probe PDFs and recommend a Marker recipe per file.

## Invocation

- `/pdf-preflight <pdf>` — probe a single file.
- `/pdf-preflight <glob>` — e.g. `refs/pdf/*.pdf`; expanded by the shell.
- `/pdf-preflight refs/pdf/` — probe the entire project corpus.
- `/pdf-preflight refs/pdf/ --json` — emit NDJSON instead of a table
  (suitable for piping into another tool).

## What this command MUST do

1. **Resolve PDF paths.** Accept files, globs, or a directory. When
   given a directory, treat as `<dir>/*.pdf`. Refuse if no PDFs match.

2. **Run the probe** for each PDF via
   `python3 ~/.claude/skills/marker/scripts/probe_pdf.py <pdfs...>`,
   inside the `marker` conda env (uses `pymupdf`).

3. **Report per-file** stats:
   - page count
   - text density (chars/page)
   - image density (images/page)
   - math-token density (count of `\alpha`, `\frac`, `\mathbb`, `^{`,
     `_{`, `$$` etc. per page)
   - **recipe recommendation**:
     - **bulk** — clean text, low image density, math is text-encoded.
       `bulk.json` is sufficient (no LLM, cheap).
     - **hifi** — text rich but many images with low math-token density.
       Likely an LLM-generated PDF that rasterized equations; needs
       `--use_llm --redo_inline_math`.
     - **hifi+ocr** — thin or missing text layer; PDF is likely a scan.
       Add `--force-ocr` on top of the LLM repair pass.
     - **skip** — PDF is encrypted.
   - one-line **reason** explaining why each recipe was chosen.

4. **Print a summary footer** counting recipes
   (`bulk=4, hifi=2, hifi+ocr=1`) so the operator can plan corpus-wide
   conversion at a glance.

## What this command MUST NOT do

- MUST NOT call any LLM. The probe is purely structural.
- MUST NOT modify any PDF or any file under `refs/`.
- MUST NOT auto-trigger `/pdf-convert` or `/pdf-bulk`. The recommendation
  is advisory; the operator decides the recipe.
- MUST NOT print the PDF text content — only its length statistics.
  Some PDFs may contain confidential prose; we only need aggregates.

## Recipe → next-command mapping

The reported recommendation maps directly onto subsequent slash commands:

| recipe     | command                                                            |
|------------|--------------------------------------------------------------------|
| `bulk`     | `/pdf-bulk <pdf> --where local`                                    |
| `hifi`     | `/pdf-convert <pdf>`                                               |
| `hifi+ocr` | `/pdf-convert <pdf>` and pass `--force-ocr` to `convert_single.sh` |
| `skip`     | (none — file is password-protected; cannot convert)                |

## Error recovery

- **`pymupdf` not installed in the `marker` env** → suggest
  `conda run -n marker pip install pymupdf` and abort.
- **Encrypted PDF** → emit `skip` row with the reason, continue with
  remaining PDFs.
- **Corrupt PDF** → emit a `WARN` line on stderr, skip the row, continue.

## Heuristic thresholds (subject to tuning)

| condition                                        | recommendation |
|--------------------------------------------------|----------------|
| `text_per_page < 200`                            | `hifi+ocr`     |
| `images_per_page > 5` AND `math_per_page < 1`    | `hifi`         |
| `math_per_page > 3`                              | `hifi`         |
| `images_per_page <= 2`                           | `bulk`         |
| (otherwise)                                      | `bulk`         |

Thresholds live in `~/.claude/skills/marker/scripts/probe_pdf.py`. Adjust
there; do not duplicate the logic in the slash command.
