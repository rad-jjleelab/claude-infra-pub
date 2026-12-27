# Refactoring standards — moved 2026-08-20

The Fowler-discipline refactoring schema now lives **inside the plugin that applies it**:

> `analytic_signal_sst/claude-plugins/fowler-refactoring/reference/refactoring-standards.md`

It was byte-identical to this file at the move (`diff -q`, 2026-08-20), so nothing was
edited in transit.

## Why the move

The standards and the tooling that enforces them drifted apart when they lived in separate
trees. Co-locating them means a change to the discipline and a change to the skill that
applies it land in the same commit.

## What still depends on this stub — corrected 2026-08-21

This stub previously claimed to be load-bearing for
`analytic_signal_sst/docs/engineering/design/architecture_errata_evolution.md:320`. **That is
no longer true, and the reasoning was weak even when it was.** This file lives in
`claude-infra`, which is never pushed anywhere, so it kept that citation resolving on one
machine and nowhere else — for any other clone of that repository the citation already
resolved to nothing. §5 now cites the in-repo copy directly and does not depend on this file.

⚠️ **Still keep the stub.** What genuinely depends on it is machine-scope and cross-project:

- `~/.claude/CLAUDE.md` § Refactoring Standards cites this path.
- Six specs and two tests in `analytic_signal_sst` cite it *as the operator's cross-project
  standard* — which is what this path denotes and what a project-local plugin path would not.
- Other repositories on this machine cite it the same way.

So the rule is directional: a citation that means **"the machine-scope cross-project schema"**
belongs here; a citation that governs **one repository's own work** should name that
repository's in-repo copy, which a reader can actually follow.

Design: `docs/engineering/design/DESIGN_2026-08-20_refactoring_skills_plugin.md` §4.
