---
name: smell-detect
description: >
  Read-only Fowler code-smell analysis of a file or module. Reports each smell with
  location, evidence, severity and the named refactoring that addresses it. Use when the
  user asks "what smells here", "review this module for tech debt", or as phase 1 of a
  refactoring session. Never modifies project files; records findings in an untracked log.
---

# Smell detection

Catalogue: `${CLAUDE_PLUGIN_ROOT}/reference/smell-catalog.md` — six categories of Fowler
smells and their named moves. Referenced, not inlined, so adding a smell is a data edit.
The catalogue holds categories and cures only; **the reporting rules below are the single
authoritative copy**, and the catalogue points here.

⚠️ **This skill never modifies a project file.** It reads and reports. Its one write is the
findings log, through the script below, outside every working tree.

Before an edit to this file or to the catalogue lands, follow
`${CLAUDE_PLUGIN_ROOT}/reference/smell-eval.md` and record the scores it asks for.

> As a skill this runs in the calling context, so read-only is an *instruction*, not a
> runtime guarantee. If a run is ever observed writing a file, add a plugin agent with
> `tools: Read, Grep, Glob` and have this skill delegate the analysis to it; the recording
> below stays here.

## Step 0 — Two exemption sources, applied differently

1. **The profile's *Not smells — intentional design* list.** Read it before reporting
   anything. **A construct named there is not a finding**, however well it matches a
   category. This exists so a settled design decision is not re-litigated every session.
   Each construct you leave out this way goes in the report's **Suppressed by profile**
   list, with the key it would have had and the list entry that names it.
2. **The catalogue's `Not a finding:` lines.** These are conditional, not blanket: one
   applies only when **every** condition it states holds, including its `unless` clause.
   Check each condition against the code. Every construct you exempt this way goes in the
   report's **Exempted** list with its key, the line applied and the conditions checked, so
   the reader can overturn it. An exemption that is not listed was not applied.

A profile can widen the exemptions (by naming a construct) but has no section that forces
a catalogue-exempt construct to be reported. The **Exempted** list is where that is caught:
the user overturns an entry there, and it is reported.

## Step 1 — Measurements, read last

Before reading the target, measure it, writing the output to files outside the repository
without reading them:

    python ${CLAUDE_PLUGIN_ROOT}/scripts/smell_metrics.py <target> --json [--profile <file>] > <metrics.json>
    python ${CLAUDE_PLUGIN_ROOT}/scripts/smell_metrics.py <target> --jsonl-findings --run-id pending [--profile <file>] > <metrics.jsonl>

`--profile` is the profile in force. Do not open `<metrics.json>` until your own report is
drafted from your own reading: a measurement is evidence for a finding, never a list to work
through. `<metrics.jsonl>` is never read; it is only imported into the findings log. Then, for
each entry under `candidates`:

* a finding with the same key (`<slug>:<path>:<symbol>`): cite it in the evidence as
  `<metric>=<value> (threshold <threshold>)`, and add `--metric <metric> <value> <threshold>`
  to that finding's `findings_log.py add`;
* no such finding: read that symbol now and decide. A value over a threshold is not by itself
  a smell (a flat dispatch table is long; a parameter mutated by contract is mutated). Report
  it only when the reading supports it; otherwise list it under **Measured, not reported**
  with its key and one reason, so the user can overturn it at Gate 1.

A measurement never sets or raises a severity; severity is the expected cost of a defect
(below). `nesting` and `branches` have no slug: cite them only as evidence for a finding you
already have. Entries under `exempted` were suppressed by the profile's `## Metric
exemptions`: do not report them. Exit 2 names a target that was refused, a file that does
not parse, or a profile it refused: tell the user it was not measured. A refused file is
never read.

## Report shape

Number findings **S1, S2, …** in report order. For each finding:

* **id** — the S-number, plus a stable key `<smell-slug>:<repo-relative-path>:<symbol>`:
  the slug is the entry's first name in kebab-case (`long-function`), or, when the entry
  has a `Slugs:` line, one of the slugs listed there (`repeated-switches-selection`); the
  path uses `/`; the symbol is the qualified name (`Pipeline.run`), or `L<line>` only when
  no symbol encloses the site. For Global Data the symbol is the module-level name
  (`REGISTRY`, `sys.path`), as `smell_metrics.py` keys it.
  S-numbers are local to one report; **the key is the identity across runs and sessions**,
  and triage cites both.
* the Fowler smell name · exact location (file, symbol, line range) · one sentence of
  evidence · the named refactoring(s) that address it · severity.

Then three lists, each possibly empty, each entry carrying its key:

* **Exempted** (Step 0, item 2): the `Not a finding:` line applied and the conditions checked;
* **Suppressed by profile** (Step 0, item 1): the profile list entry that names it;
* **Measured, not reported** (Step 1): the metric, value and threshold, and one reason.

### Severity is the expected cost of a defect at that site, not the size of the smell

| severity | a defect here would… | example |
|---|---|---|
| **HIGH** | produce a wrong result or decision silently, or already has | a duplicated gating predicate whose copies can diverge; two ways to select a kind that can disagree |
| **MEDIUM** | be caught loudly (raise, failing test), or make the next change likely to introduce one | a long function whose branches are tested; a message chain through three objects |
| **LOW** | not exist; the cost is reading time | a misleading local name; a stale section-label comment |

A three-line duplication in a gating predicate is HIGH before its copies diverge; a long
method that is merely long is MEDIUM at most. `refactor-triage` uses this value as the
numerator of its ordering, so the label shown to the user is the one that sets the order.

## Reporting rules (authoritative)

They come from measurement, and they change what gets reported.

### 1. Repeated Switches is TWO findings, not one

Report **selection** — how many places decide what kind of thing this is — and
**ownership** — how many types define the same method, i.e. which one is entitled to answer
it — **separately**, as two S-numbers, slugs `repeated-switches-selection` and
`repeated-switches-ownership`. They have different cures, and collapsing them loses the
second repair.

⛔ "Collapse the two hierarchies" is the **wrong** cure when they overlap on one method;
that is *Move Function* / *Remove Middle Man*. A single merged finding leads straight to it.
The catalogue's collapse cure for *Parallel Inheritance Hierarchies* applies only when the
hierarchies mirror each other class for class.

### 2. An abstraction with zero production callers is its own finding

Count callers with a repo-wide search for the name as a word (`git grep -n -w <Name>`),
excluding its definition and every file under the test directories. Report the count with
the finding, as speculative generality, slug `zero-production-callers`. It is invisible to
the standard catalogue.
Measured: one such type was built, tested and unused for two weeks; a second of the same
shape was deleted outright.

⚠️ **Tests are not production callers.** An abstraction exercised only by its own tests reads
as covered and is unused.

⚠️ **Zero hits in the repo is not zero callers** when the symbol is reachable from outside
it. Before reporting HIGH or MEDIUM, check that the symbol is not: exported (listed in
`__all__`, re-exported from a package `__init__`, or documented as API); registered as an
entry point or plugin (`pyproject.toml` entry points, a registry decorator); or reached by
name (the name as a string in code or config, `getattr`, `importlib`). If any check hits,
or cannot be made, report it **LOW** with `callers: 0 in repo; external use unknown`, and
never recommend deletion on the count alone.

## Recording the report

`${CLAUDE_PLUGIN_ROOT}/scripts/findings_log.py` is the only writer of the findings log. Never
write or edit a log file yourself. Arguments are names only: never source text, evidence or a
literal.

⛔ **Invoked by `refactor`, record nothing**: the orchestrator records this report once the
last pinner's pins are committed (`refactor` § *Recording the findings log*). ⛔ **Invoked by
an evaluation (`smell-eval.md`), record nothing**: reply only. Run standalone, record at once,
right after the report; `<log>` stands for
`python ${CLAUDE_PLUGIN_ROOT}/scripts/findings_log.py`:

1. `<log> open --mode standalone --model <model id>`, adding `--profile <file>` when a profile
   was in force. `<model id>` is the id you run as, or `unknown`. Note the `run_id` it prints.
2. Each finding: `<log> add --run <run_id> --slug <slug> --path <path> --symbol <symbol> --severity <HIGH|MEDIUM|LOW>`,
   plus `--metric <metric> <value> <threshold>` when Step 1 measured its key.
3. Each **Exempted** entry: `add` with its key's slug, path and symbol, no `--severity`, and
   `--status exempted --suppressed-by catalogue`. Each **Suppressed by profile** entry: the
   same with `--suppressed-by profile`.
4. The measurements: `<log> import-metrics --run <run_id> <metrics.jsonl>`. It adds every
   measured candidate whose key the run does not hold (the **Measured, not reported**
   entries, and the profile's metric exemptions as exempted) with `source` metric.
5. When the user rules on a finding: `<log> dispose --key <key> --by operator --verdict <smell|not_smell|unsure>`.
   Only the user's words give a verdict; never infer one.
6. When the user names a smell this report did not:
   `<log> missed --run <run_id> --slug <slug> --path <path> --symbol <symbol>`.

Exit 2 means a field was refused: read the `[STOP]` line and correct the field. A finding
that cannot be recorded (a refused path) is named to the user as unrecorded. A key is printed
with non-ASCII characters escaped; paste it to `dispose --key` as printed.

**What the log measures.** `findings_log.py summary` gives, per slug and overall, precision
bounds over the latest disposition of each key (lower = smell / N, upper = 1 - not_smell / N)
and a rate only once 20 findings of that slug are reviewed and coverage reaches 0.5;
`--by-detector` compares catalogue, skill and model versions. With one operator both accrue
slowly. It cannot measure recall: only `missed` records and the seeded corpus show what was
not reported. Selected or deferred says what was done, never whether a finding was right.
`findings_log.py sample --n 5` draws unreviewed keys, without their severity, for a blind audit.
