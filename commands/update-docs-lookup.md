Regenerate the docs/README.md lookup table from the docs/ Markdown tree.

Unlike `specs/*.md`, docs files carry no YAML frontmatter, so metadata is
derived heuristically from each file's path, its first `# ` heading, and its
filename. No `spec_config.yaml` or conda-config lookup is required.

1. Run the regeneration script (the docs generator has no external deps beyond
   stdlib, but run it in the project env for consistency with the specs tool):
   ```
   conda run -n analytic_signal_sst python ~/.claude/tools/update_docs_lookup.py --project-root $PWD 2>&1
   ```

2. On success: report the script's output verbatim. The script prints the total
   file/category counts and a change summary (added/removed files), or an
   "already up to date" message if nothing changed.

3. On failure (docs/ directory missing, or no `*.md` files found): report the
   error. The script exits non-zero with a clear message.

## What the generator does

- Recursively walks `docs/**/*.md`, excluding `docs/README.md`.
- Groups files by **category** = POSIX-relative sub-directory under `docs/`
  (e.g. `docs/science/findings/X.md` → `science/findings`); top-level files are
  grouped under `(top level)`.
- Derives **title** from the first Markdown `# ` heading (falls back to the
  filename stem), **date** from the first `YYYY-MM-DD` in the filename, and a
  **description** from an explicit `> summary:` / `**Summary:**` marker near the
  top or the first substantive line after the heading.
- Writes `docs/README.md` with a `## <category>` section per category, each a
  `| File | Title | Date |` table sorted by filename.

## Conventions that improve the output

Because metadata is inferred (not declared), you get the best lookup table when
each `docs/*.md` file:

- Opens with a single descriptive `# Title` heading.
- Encodes its date in the filename as `YYYY-MM-DD` when the doc is dated
  (handoffs, findings, plans).
- Optionally carries a `> summary: ...` blockquote or `**Summary:** ...` line
  in the first ~15 lines for a curated description.

There is no controlled vocabulary or frontmatter to maintain — the sub-directory
layout *is* the category taxonomy.
