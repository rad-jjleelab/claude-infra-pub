Run the Marker high-fidelity recipe on one or more PDFs and deposit
markdown outputs under `refs/md/`, with correctness checking.

## Invocation

- `/pdf-convert <file.pdf>` — single file.
- `/pdf-convert <glob>` — e.g. `refs/pdf/*.pdf`; expanded by the shell.
- `/pdf-convert --figure-policy describe refs/pdf/*.pdf` — override the
  project-wide figure policy for this invocation.

## What this command MUST do

1. **Run preflight.** Execute
   `bash ~/.claude/skills/marker/scripts/preflight.sh`. On exit code:
   - 0 → proceed.
   - 1 → STOP and surface the reported blocker.
   - 2 → proceed and log the auto-fix in stderr for the user to see.

2. **Determine figure policy** — once per project, then cache.
   - Read `refs/.marker/manifest.json` `__project__` block for
     `figure_policy`.
   - If absent, ask the user: `extract` (default) / `describe` / `skip`.
     - `extract`: keep figures as images (no extra Marker flags).
     - `describe`: `--disable_image_extraction --use_llm` (LLM writes
       text captions).
     - `skip`: `--disable_image_extraction` alone.
   - Write the choice back to the manifest's `__project__` block.
   - The `--figure-policy` CLI flag overrides the cached value for this
     run only.

3. **Invoke the single-paper wrapper** per PDF:
   ```bash
   bash ~/.claude/skills/marker/scripts/convert_single.sh \
       "$PDF" \
       --output-dir "$PROJECT_ROOT/refs/md" \
       --figure-policy "$POLICY" \
       --config ~/.claude/skills/marker/config/hifi.json
   ```
   The wrapper handles:
   - conda env activation,
   - `marker_single … --use_llm --redo_inline_math --force_ocr
     --llm_service marker.services.claude.ClaudeService`,
   - capturing stdout/stderr into `refs/.marker/logs/<stem>.log`.

4. **Run the autochecker:**
   ```bash
   python3 ~/.claude/skills/marker/scripts/check_conversion.py \
       --pdf "$PDF" \
       --md "refs/md/${STEM}.md" \
       --manifest "refs/.marker/manifest.json" \
       --config ~/.claude/skills/marker/config/hifi.json
   ```
   Writes `f_risk`, `flagged_spans`, and the derived `status`
   (`converted` → `verified` when `f_risk < warn`; `needs_review` when
   `warn ≤ f_risk < block`; `rejected` when `f_risk ≥ block`) into the
   manifest.

5. **On `needs_review`**, automatically invoke `/pdf-verify <stem>` —
   do not pass GO without the human seeing the sample.

6. **On `rejected`**, surface the 10 worst-offending spans and
   recommend the fix:
   - if the Claude model was the default (`claude-opus-4-6`), suggest
     re-running with `--llm_service openai` on a stronger model, OR
   - if corpus-sized, suggest `/pdf-bulk chpc` (more compute budget +
     deterministic model).
   Do NOT auto-retry — the user decides.

7. **Print a per-file verdict** after every conversion:
   ```
   refs/md/<stem>.md   f_risk=0.082   status=needs_review
   ```

## What this command MUST NOT do

- MUST NOT delete or rewrite an existing `refs/md/<stem>.md` without
  confirmation. If the `.md` exists, default behavior is to skip with a
  "use --force to re-convert" hint.
- MUST NOT invoke `/pdf-bulk` — this command is single-shot. The user
  picks bulk explicitly.
- MUST NOT embed API keys in any output artifact or log.
- MUST NOT consume API quota for PDFs already `verified` in the
  manifest (skip them with a status line, unless `--force`).

## Error recovery

- `marker_single` crash → capture the tail of `refs/.marker/logs/<stem>.log`,
  suggest either halving workers (`MARKER_WORKERS=2 /pdf-convert …`) or
  splitting the PDF (`pdftk input.pdf cat 1-50 output half1.pdf`).
- OCR timeout → re-run with `--force_ocr` disabled (surya's default
  detector), report the loss of hand-annotation recovery.
- Out-of-memory on Mac (MPS) → preflight auto-falls-back to CPU; if the
  CPU run also fails, the user needs to free memory or use `/pdf-bulk
  chpc`.
