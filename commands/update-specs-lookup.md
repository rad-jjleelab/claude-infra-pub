Regenerate the specs/README.md lookup table from YAML frontmatter in spec files.

1. Read the conda env name from `specs/spec_config.yaml` in the current project:
   ```
   grep 'conda_env:' specs/spec_config.yaml
   ```
   If `specs/spec_config.yaml` does not exist, tell the user to run the bootstrap script:
   ```
   python ~/PycharmProjects/cortical-notebooks/scripts/bootstrap_specs_lookup.py --project-root <project> --conda-env <env>
   ```

2. Run the regeneration script using the conda env from step 1:
   ```
   conda run -n <conda_env> python ~/.claude/tools/update_specs_lookup.py --project-root $PWD 2>&1
   ```

3. On success: report the script's output verbatim. The script prints totals and a change summary (new/removed files, new/removed keywords, topic changes), or an "already up to date" message if nothing changed.

4. On warnings (missing frontmatter, unknown `about` terms, broken `related_specs` references): list the affected spec files and remind the user to fix them per the convention below.

5. On failure (exit code 1): report the error and suggest checking that spec files have valid `---` frontmatter blocks.

## YAML Frontmatter Convention

Every `specs/*.md` file (except `README.md`) must begin with a YAML frontmatter block:

```yaml
---
title: Short Title
description: One-sentence summary of the spec's purpose
keywords:
  - plain text term
  - compound term / alternate name
code_keywords:
  - ClassName
  - function_name
  - module_file.py
status: active
spec_type: implementation
about:
  - topic category 1
  - topic category 2
related_specs:
  - depends_on: other_spec.md
  - reviews: target_spec.md
---
```

### Field Reference

| Field | Required | Type | Default | Description |
|-------|----------|------|---------|-------------|
| `title` | yes | string | — | Short display title for the file summary table |
| `description` | yes | string | — | One-sentence description for the file summary table |
| `keywords` | no | list of strings | `[]` | Plain-text terms rendered as-is in the keyword index |
| `code_keywords` | no | list of strings | `[]` | Identifiers rendered with backticks in the keyword index |
| `status` | no | enum | `active` | Document lifecycle (see `specs/spec_config.yaml` for allowed values) |
| `completion` | no | enum | `spec-only` | Implementation progress (see `specs/spec_config.yaml` for allowed values) |
| `spec_type` | no | enum | `implementation` | Document classification (see `specs/spec_config.yaml` for allowed values) |
| `about` | no | list of strings | `[]` | Coarse topic categories (1-3 per spec) from project's controlled vocabulary |
| `related_specs` | no | list of mappings | `[]` | Inter-spec relationships as `{relation: filename}` entries |

### Project-Specific Configuration

Allowed values for `status`, `completion`, `spec_type`, `about` terms, and `relation_types` are defined in `specs/spec_config.yaml`. Edit that file to customize the controlled vocabulary for your project.

### Keyword Taxonomy

**Include:**
- Mathematical concepts (Berry phase, Chern number, gauge invariance)
- Design patterns and architectural terms (batch rendering, layer architecture)
- Domain-specific terms (grayordinates, CIFTI, monodromy)
- Class names, function names, module filenames (`CorticalMapRenderer`, `render_batch`, `notebook_viz.py`)

**Do not include:**
- Generic terms (Python, code, file, function)
- Long phrases (> 4 words) — use the description field instead
- Duplicates of the title
- Spec filenames — use `related_specs` instead

### Plain vs Code Keywords

- `keywords`: terms that appear as regular text (Berry phase, colorbar, PyVista)
- `code_keywords`: identifiers that should display in monospace (class names, function names, filenames)
- For compound keywords mixing prose and code, use `keywords` with embedded backticks:
  ```yaml
  keywords:
    - "Numba / `@njit`"
    - "`render_scalar` / `render_rgb`"
  ```
