---
name: marker
description: |
  Convert PDF documents to math-aware markdown for LLM ingestion, with an
  automated correctness checker, optional HPC offload (SLURM on CHPC or
  RIS Compute 2), and a human-in-the-loop verification step for
  equation-heavy papers. Trigger whenever the user mentions converting
  PDFs, reading a paper, preparing references for Claude Code, or the
  `refs/pdf/` directory in a project. Owns:

    - scripts under `~/.claude/skills/marker/scripts/`
    - configs under `~/.claude/skills/marker/config/`
    - templates under `~/.claude/skills/marker/templates/`
    - slash commands `/pdf-organize`, `/pdf-preflight`, `/pdf-convert`,
      `/pdf-verify`, `/pdf-bulk`

  Specification: `specs/marker-claude-code-spec.md` in the project that
  first adopts Marker.
---

# Marker × Claude Code Skill

Thin integration layer wrapping the Marker PDF → markdown converter
(https://github.com/datalab-to/marker) with an autochecker and a
manifest-based verification lifecycle. Tailored for single-user setups
that need math-accurate conversion of physics / neuroscience /
nuclear-medicine papers into LLM-ingestable markdown.

## ⚠️ MinerU-first gate (operator directive 2026-07-16)

**ALWAYS run MinerU first, and only fall back to Marker if MinerU's output is
inadequate.** Before invoking ANY Marker path (`/pdf-convert`, `/pdf-bulk`,
`convert_single.sh`, `docx_via_vision.py`), attempt the extraction with MinerU:

```bash
conda run -n mineru mineru -p <file.pdf> -o <outdir> -m txt -b pipeline -l en
# born-digital → -m txt (fast); scanned/image PDF → -m ocr
# output: <outdir>/<stem>/txt/<stem>.md  (+ *_content_list.json, *_middle.json)
```

Use Marker **only** when MinerU is genuinely insufficient — e.g. equation-dense
pages where MinerU's LaTeX is wrong and the human-in-the-loop `/pdf-verify`
lifecycle is needed. State *why* MinerU was inadequate before switching.

**Claude API access is DISABLED** in this skill (operator directive 2026-07-16):
`use_llm=false` in `config/{hifi,bulk}.json`, the LLM flags in
`convert_single.sh` are gated on an API key being present, and the
`ANTHROPIC_API_KEY` in `config/llm_services.env` is commented out. Marker
therefore runs **LLM-free (surya only)**. Do **not** re-enable the LLM path or
re-populate the key without an explicit operator instruction. (`docx_via_vision.py`
also depends on that now-absent key, so it is inert as well.)

## Rule of thumb

- **Reusable across projects** → lives in `~/.claude/skills/marker/`.
- **Paper-specific artifacts** → live in each project's
  `refs/{pdf,md,images,.marker}/`.
- **`~/.claude/` owns code; `refs/` owns data.** No exceptions.

## Scripts (`~/.claude/skills/marker/scripts/`)

| Script | Invoker | What it does |
|---|---|---|
| `install.sh` | operator, once | Creates the `marker` conda env (override with `CONDA_ENV`), installs `marker-pdf[full]` (override Python with `PYTHON_VERSION`), pre-warms `surya` weights, stages `llm_services.env`. Idempotent. |
| `preflight.sh` | every slash command | Checks env activation, API keys, torch device, target PDF readability, `refs/` tree. Exits 0 (pass), 1 (real blocker), 2 (auto-fixed). |
| `probe_pdf.py` | `/pdf-preflight` | Per-PDF heuristic: reads text density, image density, math-token density via `pymupdf`, prints a recipe recommendation (`bulk` / `hifi` / `hifi+ocr` / `skip`). Pure structural, no LLM, no PDF mutation. |
| `docx_via_vision.py` | direct invocation | DOCX → math-aware markdown via Claude vision. Bypasses Marker entirely for documents where the source is a Google Doc / Gemini-generated DOCX with rasterized equations. pandoc extracts inline images (one per equation), each is sent to Claude vision for LaTeX recovery, and the LaTeX is spliced into the markdown by image SHA-keyed cache. See "When NOT to use Marker" below. |
| `convert_single.sh` | `/pdf-convert` | High-fidelity `marker_single` wrapper: `--use_llm --redo_inline_math --force_ocr --llm_service marker.services.claude.ClaudeService`, config from `hifi.json`. Honors figure-policy cached in project manifest. |
| `convert_bulk.sh` | `/pdf-bulk` (local mode) | Bulk `marker` CLI wrapper using `bulk.json` for cheaper throughput settings. |
| `check_conversion.py` | post-convert hook | Computes `f_risk` per spec §5; writes flagged spans into `refs/.marker/manifest.json`; returns non-zero when `f_risk ≥ block_threshold`. Pure stdlib. |
| `sample_equations.py` | `/pdf-verify` | Builds stratified sample (3 display + 5 inline + all flagged) for human review; renders PDF pages via `pymupdf`; writes `refs/.marker/samples/<stem>.md` using `templates/sample_review.md`. |
| `submit_chpc.sbatch` | `/pdf-bulk chpc` | SLURM template for CHPC (`<chpc slurm account>`, `cluster=chpc`); runs `marker` inside an Apptainer container pulled from `docker://datalab/marker:latest`. |
| `submit_ris.sbatch` | `/pdf-bulk ris` | SLURM template for RIS Compute 2 (`<ris slurm account>`, partition `general-gpu`, H100×4). Persistent staging under `<ris storage>/<user>/Active/<project>/`; `/scratch2/` is off-limits (28-day TTL + policy restrictions). |

## Manifest JSON schema

Every PDF touched by the skill gets a record in
`refs/.marker/manifest.json` matching
`~/.claude/skills/marker/templates/manifest.schema.json`. Key fields:

- `pdf_sha256` — digest of the source PDF (stable key).
- `pdf_path`, `md_path` — project-relative paths.
- `config_hash` — SHA-256 of the effective Marker config (hifi.json
  merged with CLI overrides).
- `marker_version`, `surya_version`, `llm_service`, `llm_model` —
  reproducibility.
- `status` — enum: `pending` | `converted` | `needs_review` |
  `verified` | `rejected`.
- `f_risk`, `flagged_spans` — from `check_conversion.py`.
- `runner` — `local` | `chpc` | `ris`.
- `timestamps`, `runtime_seconds`.

## Decision tree: local vs CHPC vs RIS

```
/pdf-bulk <folder>
     │
     ├── pdfinfo total pages > 300 OR count > 20
     │     → suggest CHPC (SLURM) by default
     │
     ├── operator overrides with `local`, `chpc`, or `ris`
     │
     └── <local>  → convert_bulk.sh in the marker conda env
        <chpc>   → rsync refs/pdf/ to $CHPC_SCRATCH, sbatch submit_chpc.sbatch, rsync back
        <ris>    → rsync to <ris storage>/<user>/Active/<project>/, sbatch submit_ris.sbatch, rsync back
```

## Correctness model

The skill never auto-marks a conversion as `verified`. Status transitions:

```
pending ──/pdf-convert──► converted ──f_risk<warn────► verified
                                 │
                                 ├──f_risk≥warn─► needs_review
                                 │                 └─/pdf-verify ok──► verified
                                 │                 └─/pdf-verify fail──► rejected
                                 └──f_risk≥block─► rejected (no verification offered;
                                                  re-run with stronger LLM / HPC)
```

See `config/hifi.json` for the warn (`0.05`) and block (`0.20`) thresholds.

## Auto-fixed config issues

`preflight.sh` silently fixes:

- conda env not activated → activate it,
- missing `~/.venvs/marker` legacy artifact → ignore (deprecated),
- torch device unreachable on Mac → fall back `mps → cpu`, log the fallback.

It does NOT silently fix:

- unset API keys (exits 1 with the exact `export` command),
- password-protected PDFs (refuses, reports),
- OOM (retries once with halved `--workers`, then fails loudly).

## When NOT to use Marker (use `docx_via_vision.py` instead)

Marker's pipeline assumes math is text-encoded with rasterized
**glyphs at most**. It re-OCRs unclear glyphs and asks the LLM to
repair flagged math regions. This works for journal PDFs and scans.

It does **not** work for documents where each equation is a separate
**embedded image** with no surrounding text-layer math. Google Docs
and Gemini-generated DOCX/PDF exports are the canonical case: every
equation — even single greek letters — is rasterized as its own PNG.
Surya classifies these images as figures, not math, so
`--redo_inline_math` never invokes the LLM on them, and the equation
content is silently lost (e.g. `"a complex projective space, , known as twistor space"` with empty commas where `$\mathbb{PT}$` should be).

**Diagnostic** — run `/pdf-preflight` and look at `imgs/pg`. A 14-page
born-digital paper with `imgs/pg ≥ 5` and a single-digit text-math span
count is the signature of this damage class.

**Right tool** — if you have the original `.docx` (Google Doc:
`File → Download → Microsoft Word`), bypass Marker entirely:

```bash
set -a; source ~/.claude/skills/marker/config/llm_services.env; set +a
conda run -n marker python ~/.claude/skills/marker/scripts/docx_via_vision.py \
    --docx "path/to/source.docx" \
    --output-md refs/md/<stem>.md
```

Each equation image goes to Claude vision once, results are SHA-cached
under `~/.cache/marker_docx_vision/`, and the cleaned markdown lands in
`refs/md/<stem>.md`. Empirically (twistor_toy_problems, 2026-04): this
recovered 196 inline + 24 display math spans where Marker hifi recovered
5 + 24, at ~$0.50 in Sonnet vision tokens for 159 unique images. Pandoc
alone is unusable because it preserves images as `![](media/...)` refs
without ever attempting LaTeX reconstruction.

Caveats:
- Requires the DOCX (or another container with per-equation image
  crops). PDF-with-rasterized-math has no clean recovery path short of
  rendering each page and sending it to vision — comparable cost, worse
  resolution, no clean inline/display classification.
- `/pdf-verify` is not wired up for this pipeline yet; visual review
  is on the operator.
- The cache is keyed by image SHA-256, so re-runs over a stable doc
  cost nothing.

## Related specs

- `specs/marker-claude-code-spec.md` — canonical specification (this
  skill's body-of-evidence).
- `CLAUDE.md` (project) — for HPC account / scratch conventions
  consumed by the submit templates.
