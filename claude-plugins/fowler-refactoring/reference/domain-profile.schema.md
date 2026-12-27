# Domain profile schema

A profile is `.claude/refactor-profiles/<name>.md`: project-local, git-tracked, and the
**only** thing that must change to register a new refactoring domain. If adding a domain
ever requires editing `skills/refactor/SKILL.md`, the extension point has failed and the fix
belongs in the extension point, not in a second orchestrator.

The plugin itself ships one profile, `profiles/default.md` (the *Minimal valid profile*
below). It is used only when no `--profile` was typed and the project has no `default.md`
of its own. Domain profiles never live in the plugin: they name a project's symbols and
skills, so they belong to that project.

**Validating profiles.** `python ${CLAUDE_PLUGIN_ROOT}/scripts/check_profiles.py <project_root>`
applies every rule on this page to the profiles in `<project_root>/.claude/refactor-profiles/`
and exits 1 on a problem. A missing profiles directory is a problem too (exit 1), so a
mistyped root cannot pass as "no profiles"; a project that deliberately has none passes
`--allow-absent`. `--profiles-dir <dir>` checks one directory with no project around it (an
`invariant_skill` other than `none` is then a problem). Call it from the project's own test
suite or pre-commit hook; the plugin's suite runs the same code over the built-in profile.
⚠️ The checker does **not** resolve symbols against the project's source: a row naming a
symbol since renamed still passes and silently never fires. Re-grep the triggers after a
rename.

## ⚠️ Where a profile must be committed

A profile is **project data and follows the branch**. The plugin is tooling and follows the
marketplace — installed once from the primary clone and visible in every worktree without a
separate install. These are not the same lifecycle.

⛔ **Commit a new profile to `main`, never to a feature branch.** A branch that forgot to
merge it runs without that profile's *Not smells — intentional design* list, so settled
design decisions are re-reported as findings and **nothing says the list was missing**. A
wrong default does not fail; it produces well-formed output for the wrong convention.

## Frontmatter

| key | required | type | meaning |
|---|---|---|---|
| `profile` | yes | string | MUST equal the filename stem. Checked by `scripts/check_profiles.py`. |
| `invariant_skill` | no | string \| `none` | Project skill supplying the invariant catalogue. When set, MUST resolve to a real `.claude/skills/<name>/SKILL.md`. Phase 2b copies each fired ID's **full statement verbatim** from it into the property-tester brief; an ID it does not define reaches the tester as `statement not available` and is reported not covered. |
| `property_tests` | yes | `true` \| `false` | Whether to invoke `brief-property-tester.template.md` in phase 2b. |
| `deny_paths` | no | comma-separated globs | Paths `scripts/smell_metrics.py` must never open, added to its `--deny` list (`fnmatch` syntax against the repo-relative path; a glob with no wildcard denies a whole directory). Plain globs only: no brackets, no quotes, no empty entry. |

## Body sections

The first three sections below are required, each as a `## ` heading with exactly this text.
The last two are optional and read only by `scripts/smell_metrics.py`.

### `## Coverage checklist`

A trigger table. Each row maps a **symbol or construct the target may contain** to the
invariant IDs that must then be covered, and the coverage expected. The section holds only
blank lines, the piped table (every row written `| … | … | … |`, outer pipes included), or,
for an empty checklist, the placeholder `*(none …)*`. A pipeless table, a bullet list or a
paragraph here is rejected: the orchestrator reads piped rows only, so such content would
never fire.

### The three trigger kinds

A row's first cell is its **trigger**. Exactly three forms are recognised; anything else is
prose and can **never fire**, which `scripts/check_profiles.py` rejects.

| form | fires when | example |
|---|---|---|
| backticked **symbols**: dotted identifiers, comma-separated | any symbol appears in the target, **or is the target module's own basename** | `` `berry_phase` ``, `` `pkg.geom.Holonomy` `` |
| `pattern:` + backticked **substrings**, comma-separated | any substring occurs anywhere in the target text | `pattern:` `` `tol` ``, `` `threshold` `` |
| `meta:` + exactly `≥N other rows fired` (or `>=N`) or `no other row fired` | the condition holds after the other rows resolve | `meta: ≥2 other rows fired` |

No other `meta:` condition is recognised.

⚠️ **Why `pattern:` takes substrings, not a regex.** A regex with alternation contains `|`,
which terminates a Markdown table cell. Substrings are table-safe, greppable, and
sufficient for the rules that need them.

⚠️ **Why `meta:` must resolve last.** It reads the other rows' outcomes, so the orchestrator
resolves symbol and pattern rows first, then meta rows. A meta rule evaluated early sees an
empty result set and silently never fires.

| column | meaning |
|---|---|
| `target symbol` | the trigger — one of the three forms above |
| `invariant IDs` | catalogue sections that fire when it is present: one or more IDs, comma-separated, no spaces inside an ID (`§I, §II`, `INV-4`) |
| `expected coverage` | exactly one of `PIN` (characterization only) · `PROP` (property test only) · `BOTH` · `MISSING` |

⚠️ **Rules fire on presence, not on intent.** A rule whose symbol does not appear in the
target MUST NOT be reported. A checklist that emits every category regardless of the target
cannot detect a coverage hole, because it never says *no*. That is the false-positive arm;
a row that cannot fire at all is the false-negative arm.

### `## Not smells — intentional design`

Constructs that match a Fowler category but are deliberate here. `smell-detect` consults
this **before** reporting, so a settled design decision is not re-litigated every session.

The smell catalogue also carries conditional `Not a finding:` lines. `smell-detect` lists
every construct it exempts by one of those in its report's **Exempted** list, which the user
can overturn at Gate 1. A profile can widen the exemptions by naming a construct here; it
cannot force a catalogue-exempt construct to be reported. Overturn it at Gate 1 instead.

### `## Tolerances`

Numerical prescriptions, or a pointer to the catalogue section carrying them. Phase 2b copies
this section **verbatim** into the property-tester brief; a tolerance the tester picks
itself is reported as self-chosen. Write `*(none)*` when there are none.

### `## Smell thresholds` (optional)

Overrides `DEFAULTS` in `scripts/smell_metrics.py`, the one table of thresholds; a metric not
listed keeps its default. A value strictly over its threshold is a candidate.

| column | meaning |
|---|---|
| `metric` | a metric name from `DEFAULTS` (`function_lines`, `parameters`, `nesting`, `branches`, `class_methods`, `class_lines`, `global_statements`, `module_writes`, `param_mutations`, `accumulate_loops`) |
| `value` | a number ≥ 0 |
| `reason` | why this project differs; never empty |

### `## Metric exemptions` (optional)

Suppresses a metric's candidates for matching symbols. A suppressed candidate is still
listed, as exempted; it is never dropped.

| column | meaning |
|---|---|
| `metric` | a metric name from `DEFAULTS` |
| `symbol glob` | `fnmatch` glob, no spaces, matched against the qualified symbol (`Pipeline.*`); when it contains `:`, against `path:symbol` (`src/legacy/*.py:*`) |
| `reason` | why the candidate is not evidence here; never empty |

Both sections follow the checklist's row rules: piped rows, a header row, a separator row,
or the placeholder `*(none …)*`. `check_profiles.py` reports an unknown metric name, a value
that is not a number ≥ 0, an empty reason, a malformed row and a malformed `deny_paths`.
`smell_metrics.py --profile` opens a project profile only when `scripts/read_scope.py` lists
it (tracked, or untracked and not ignored), and names each problem by section and line
number without quoting the line.

## Minimal valid profile

```markdown
---
profile: default
invariant_skill: none
property_tests: false
---

## Coverage checklist

*(none — the general profile carries no invariant catalogue)*

## Not smells — intentional design

*(none)*

## Tolerances

*(none)*
```
