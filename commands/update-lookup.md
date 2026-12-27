Regenerate BOTH lookup tables — `specs/README.md` and `docs/README.md` — in one
pass. This is the umbrella command; it runs the specs generator first, then the
docs generator, and reports both change summaries.

1. Read the conda env name from `specs/spec_config.yaml` in the current project
   (needed by the specs generator, which parses YAML frontmatter):
   ```
   grep 'conda_env:' specs/spec_config.yaml
   ```
   If `specs/spec_config.yaml` does not exist, tell the user to run the
   bootstrap script:
   ```
   python ~/PycharmProjects/cortical-notebooks/scripts/bootstrap_specs_lookup.py --project-root <project> --conda-env <env>
   ```

2. Regenerate `specs/README.md` (frontmatter-driven) using the conda env from
   step 1:
   ```
   conda run -n <conda_env> python ~/.claude/tools/update_specs_lookup.py --project-root $PWD 2>&1
   ```
   Report its output verbatim (totals + change summary, or "already up to date").
   Surface any warnings (missing frontmatter, unknown `about` terms, broken
   `related_specs`) as with `/update-specs-lookup`.

3. Regenerate `docs/README.md` (heading-driven) using the same env:
   ```
   conda run -n <conda_env> python ~/.claude/tools/update_docs_lookup.py --project-root $PWD 2>&1
   ```
   Report its output verbatim (totals + change summary, or "already up to date").

4. Summarize: state whether each of `specs/README.md` and `docs/README.md`
   changed or was already current, and flag any errors (specs exit 1 = no valid
   frontmatter; docs non-zero = docs/ missing or empty).

Notes:
- The two generators are independent — a failure in one does not block the
  other, but run specs first so its warnings are reported before the docs pass.
- Both share the plumbing in `~/.claude/tools/_lookup_common.py` (atomic write,
  up-to-date short-circuit, change summary), so their write/report behavior is
  consistent.
- See `/update-specs-lookup` and `/update-docs-lookup` for the single-target
  variants and their respective conventions.
