Sample equations from a converted paper and ask the human to eyeball
them against the source PDF.

## Invocation

- `/pdf-verify` — pick the single most-recent `needs_review` entry
  from `refs/.marker/manifest.json`; refuse if multiple are ambiguous.
- `/pdf-verify <stem>` — verify a specific paper by file stem
  (basename without `.pdf`/`.md`).
- `/pdf-verify <stem> --sample <n>` — override the default sample size
  (default 8 = 3 display + 5 inline + all flagged).

## What this command MUST do

1. **Resolve the target stem.**
   - If `<stem>` omitted and exactly one paper is `needs_review` or
     `converted` without verification, use it.
   - If `<stem>` omitted and multiple candidates exist, print the list
     (stem, `f_risk`, `status`, `md_path`) and stop for user input.
   - Load `refs/md/<stem>.md` and verify it exists. Load the
     corresponding manifest entry via `pdf_sha256` or `md_path` match.

2. **Enumerate math spans in the markdown.**
   - Inline: `$…$` where the content is not escaped and not inside a
     code fence (`` ``` `` or `~~~`).
   - Display: `$$…$$` (may span multiple lines).
   - Preserve line number of the opening delimiter.

3. **Build a stratified sample.**
   - Default: up to 3 random display equations, up to 5 random inline
     spans, and every span flagged at-risk in the manifest's
     `flagged_spans` array. Deduplicate.
   - Use a seeded RNG (seed = `sha256(pdf_path)[:8]` as int) so a
     repeat invocation is deterministic.

4. **Render each sample's source PDF page** via
   `python3 ~/.claude/skills/marker/scripts/sample_equations.py`. For
   each sampled span:
   - Infer the PDF page from the markdown's Marker page marker (Marker
     emits `<!-- Page N -->` or similar between pages).
   - Use `pymupdf` to rasterize just that page as a PNG into
     `refs/.marker/samples/<stem>/page-<N>.png` (one PNG per distinct
     page; samples from the same page share it).
   - If pymupdf is unavailable, fall back to `pdftoppm` if on PATH,
     else record "rendering unavailable" in the sample file and skip
     the image.

5. **Write the verification sheet** at
   `refs/.marker/samples/<stem>.md` using the layout in
   `~/.claude/skills/marker/templates/sample_review.md`. Each sample
   block contains:
   - sample index, span kind (inline | display), line number, rule
     that flagged it (or `random`).
   - the literal span from the markdown.
   - a relative-link to the rendered page image.
   - a `[ ] match`, `[ ] mismatch`, `[ ] can't tell` tri-state row.

6. **Present samples to the user, one at a time.** For each:
   - Show the markdown span, the rule (or `random`), and the PDF page
     image path. Also echo a small (≤ 20-line) context window from the
     markdown before and after the span.
   - Accept: `m` (match), `x` (mismatch), `?` (can't tell), `q` (quit).
   - On `q` before all samples reviewed, the manifest is marked
     `partially_verified` with the counts so far.

7. **Update the manifest** atomically:
   - Add a `verification` sub-object: `sampled`, `matched`,
     `mismatched`, `inconclusive`, `timestamp`, `reviewer = "human"`.
   - If `mismatched / sampled > 0.20`, set `status = "rejected"` and
     print the fix recommendation (re-run with stronger LLM, or try
     CHPC). Otherwise set `status = "verified"`.
   - Back up the prior manifest to
     `refs/.marker/logs/manifest-backup-<ISO8601>.json` before writing.

## What this command MUST NOT do

- MUST NOT mutate `refs/md/<stem>.md` (no silent re-flowing). A future
  `/pdf-fix` may do that, but `/pdf-verify` is read-only on the
  conversion.
- MUST NOT re-rasterize PDF pages that were rendered in a prior run
  for the same stem (check for existing PNGs before calling pymupdf).
- MUST NOT auto-escalate a `rejected` paper to re-conversion — the
  user invokes `/pdf-convert --force` or `/pdf-bulk` deliberately.
- MUST NOT send sample text to any LLM. Verification is strictly
  operator-driven; automating it would defeat its purpose.

## Error recovery

- Manifest entry missing or stem not found → print the known entries
  and stop.
- No math spans found in the markdown → write an empty sample sheet
  flagging the anomaly (spec §5.2 expects at least some math in an
  equation-heavy paper) and set `status = "needs_review"` with
  `note: "no math spans detected"`.
- User interrupts (Ctrl-C) → persist the partial-review state so the
  session can be resumed from the next invocation.
