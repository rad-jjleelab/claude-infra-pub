# Coding Standards — SOLID & DRY

On-demand reference for `~/.claude/CLAUDE.md` § SOLID Principles and § DRY.

---

## SOLID Principles

Apply these to every class and module. When writing new code, state which
principle guided a design decision if it is non-obvious.

**S — Single Responsibility**
Each class or module has one reason to change. If you find yourself writing
"and" when describing what a class does, split it.

**O — Open / Closed**
Classes are open for extension, closed for modification. Prefer adding new
strategy/subclass implementations over editing existing ones when behaviour
needs to vary.

**L — Liskov Substitution**
Subtypes must be substitutable for their base type without altering
correctness. Avoid overriding methods in ways that strengthen preconditions
or weaken postconditions.

**I — Interface Segregation**
No class should be forced to depend on methods it does not use. Prefer
several narrow abstract base classes over one fat interface.

**D — Dependency Inversion**
Depend on abstractions, not concretions. High-level orchestration modules
should not import low-level implementation details directly; inject them or
reference them via protocols/ABCs.

---

## DRY — Don't Repeat Yourself

- Every piece of knowledge has a single, authoritative representation.
- Constants belong in one place (e.g. `config.py`, `HCP_CONSTANTS`);
  never copy-paste them across modules.
- If the same logic appears twice, extract it. The third occurrence is never
  acceptable.
- Config files (`~/.analytic_signal_sst/config.yaml`, `config.json`) are the
  single source of truth for paths and parameters. Code reads from them;
  it does not duplicate their values.
- In CLAUDE.md files: shared standards live here (`~/.claude/CLAUDE.md`);
  project files reference this file and add only project-specific content.

---

## Python Linting (Ruff) — canonical config

Ruff is the standard linter across every project in `~/PycharmProjects/**`.
Use this **single canonical configuration**; copy it into the project's
`pyproject.toml` (or use the standalone `ruff.toml` form). Only `target-version`
and `known-first-party` are per-project. Do **not** invent per-project rule sets,
and do **not** "fix" the ignored classes by churning code (see the rationale):

```toml
[tool.ruff]
line-length = 99
target-version = "py313"   # match the project's Python: py39 / py311 / py312 / py313

[tool.ruff.lint]
select = ["E", "F", "I"]
ignore = [
    "E402",  # module-import-not-at-top — intentional in scripts/notebooks
    "E501",  # line-too-long — the formatter owns wrapping, not the linter
    "E731",  # lambda-assignment — acceptable in scientific code
    "E741",  # ambiguous-variable-name — scientific code uses l, I, O
    "F401",  # unused-import — pervasive facade re-exports; KEEP, don't strip
    "F811",  # redefined-while-unused — lazy-import / fixture patterns
    "F821",  # undefined-name — false positives from TYPE_CHECKING imports
    "F841",  # unused-variable — intentional in test assertions
]

[tool.ruff.lint.isort]
known-first-party = ["<top_level_import_package>"]
```

**Rationale.** `select = E/F/I` catches real errors and orders imports; the
`ignore` set encodes deliberate ecosystem patterns — facade re-exports (`F401`),
single-letter scientific names (`E741`), formatter-owned wrapping (`E501`). With
these ignores, a "hundreds of issues" report collapses to genuine ones (typically
`F541` f-strings-without-placeholders and `I001` import sorting, both safe
`ruff --fix` autofixes, plus `E722` bare-excepts → `except Exception:`).

**Provisioning sources (single source of truth, layered):**
- This file — authoritative for all `~/PycharmProjects/**` projects.
- `~/.claude/hpc-toolkit/templates/ruff.toml` — installer provisions it to
  toolkit-managed projects.
- `~/.config/ruff/ruff.toml` — ruff's user-level fallback for projects with no
  `[tool.ruff]` of their own.
- brainsmash ecosystem: `brainsmash-interop/specs/ecosystem/SPEC_pr_strategy.md`
  §8.3.
