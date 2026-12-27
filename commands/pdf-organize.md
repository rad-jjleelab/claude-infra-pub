Locate stray PDFs in the current project and migrate them into
`refs/pdf/`, initializing the Marker tree and manifest.

## Invocation

`/pdf-organize` — scans the current project for PDFs outside `refs/`.

## What this command MUST do

1. **Resolve the project root.** Use `git rev-parse --show-toplevel`. If
   the CWD is not a git repo, ask the user for the project root before
   proceeding.

2. **Find stray PDFs.** Run
   ```bash
   find . -name '*.pdf' -type f \
       -not -path './refs/*' \
       -not -path './.git/*' \
       -not -path '*/node_modules/*'
   ```
   Report candidates grouped by directory with sizes. Skip if none.

3. **Ask per group** (one prompt per parent directory, not per file):
   move (default), copy, or skip. Accept a single-pass `all move` /
   `all copy` / `all skip` answer to avoid friction on large trees.

4. **Create the refs tree** if absent:
   ```bash
   mkdir -p refs/pdf refs/md refs/images refs/.marker/logs refs/.marker/samples
   ```

5. **Migrate the accepted PDFs** (`mv` for move, `cp` for copy). Preserve
   spaces in filenames; quote paths.

6. **Stub each new entry** in `refs/.marker/manifest.json`:
   - Compute `pdf_sha256` via `shasum -a 256`.
   - Append a JSON object matching
     `~/.claude/skills/marker/templates/manifest.schema.json` with
     `status: "pending"`, a timestamp, and null fields for the
     conversion-derived metadata.
   - Initialize the manifest as a JSON array if absent.
   - Atomic write: write to `manifest.json.tmp` then `mv` over.

7. **Offer to `.gitignore` the large artifacts** if the project is a
   git repo and `.gitignore` does not already cover them:
   ```
   refs/pdf/
   refs/images/
   refs/.marker/
   ```
   Leave `refs/md/` tracked (markdown is the reviewable product). Write
   the additions only with user consent.

8. **Print a summary** — number moved/copied/skipped, path to
   `manifest.json`, and the two suggested next steps:
   - single paper: `/pdf-convert refs/pdf/<file.pdf>`
   - corpus:       `/pdf-bulk refs/pdf/`

## What this command MUST NOT do

- MUST NOT move PDFs out of the project root (no cross-project migration).
- MUST NOT modify existing `refs/.marker/manifest.json` records; only
  append new ones or refuse on collision (same `pdf_sha256` → skip).
- MUST NOT silently overwrite an existing destination file in `refs/pdf/`.
  If a collision would occur, ask the user per-file: skip, rename-source,
  or abort.
- MUST NOT run any Marker conversion here — this command is staging only.

## Error recovery

- If the manifest file is malformed JSON, STOP, report the line that
  fails to parse, and suggest the user restore from
  `refs/.marker/logs/manifest-backup-*.json` (which step 6 writes before
  each manifest update).
- If `shasum` is not on PATH, fall back to `sha256sum`; if neither is
  available, exit 1 with the exact install instruction for the platform.
