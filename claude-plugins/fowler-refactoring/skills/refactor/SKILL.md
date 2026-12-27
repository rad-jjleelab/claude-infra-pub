---
name: refactor
description: >
  Run a Fowler-discipline refactoring session with mandatory user gates. Use when the user
  says "refactor", "clean up this module", "address the smells in", or names a Fowler smell
  or refactoring. Accepts an optional domain profile argument (e.g. "geometric",
  "geometric-phase") that adds an invariant coverage checklist and property tests.
argument-hint: "[target] [--profile <name>]"
---

# Refactoring orchestrator

Replaces the retired `/refactor`, `/refactor-geometric` and `/refactor-geometric-phase`
commands. Those three were template copies differing only in three small tables; the
variation now lives in each project's `.claude/refactor-profiles/<name>.md` as **data**. Shipping a second copy of this file for a
new domain would reproduce, in the tooling, the Duplicated Code the tooling exists to remove.

## Step 0 — Resolve the profile (before anything else)

Profiles are project data: `.claude/refactor-profiles/<name>.md` in the project being
refactored. The plugin ships exactly one, the general
`${CLAUDE_PLUGIN_ROOT}/profiles/default.md`, so that a project with no profiles of its own
can still run a session.

1. No `--profile` ⇒ load the project's `.claude/refactor-profiles/default.md`. If the
   project has none, load the built-in `${CLAUDE_PLUGIN_ROOT}/profiles/default.md` and say
   that the built-in general profile is in force.
2. `--profile <name>` ⇒ load the project's `.claude/refactor-profiles/<name>.md`. The
   built-in directory is never searched for a typed name.
3. ⛔ **If that file does not exist, STOP and say so.** List the profiles that do exist and
   ask which was meant.

> **Never fall back to `default` for a name the user typed.** A wrong default does not fail —
> it produces well-formed output for the wrong convention, and the session looks successful
> while assessing coverage against a catalogue the user did not ask for. It is the single
> most important line in this file. The built-in profile in clause 1 is not an exception: it
> applies only when no name was typed, and it is announced.

Announce the resolved profile, its `invariant_skill`, and whether `property_tests` is on,
before Phase 1. The user must be able to see which convention is in force.

Create one **session directory** outside the working tree (`<session>`), so nothing in it
appears in `git status`. It holds the evidence the Landing gate audit reads: the pinner
brief as sent, the pinner's files-opened list, the probe report, the Phase 1 measurements,
every step's JUnit reports, and `<session>/gates.md`, to which every gate is appended as it
closes (Gate 1's entry excepted: see *Recording the findings log*): gate and step number,
what was presented, the user's answer verbatim, and the commit made after it (or `none`).
Never edit an earlier entry. Note `git rev-parse HEAD` there as `<base>`, the start of the
range the audit reads. ⛔ `<session>` holds the plan; no subagent brief ever contains its
path.

## Phase 1 — Smell detection

Invoke `smell-detect` on the target, passing the profile's *Not smells — intentional design*
list; its Step 1 measurement files go in `<session>` (`metrics.json`, `metrics.jsonl`). Do
not report a construct named there, however well it matches a category. It returns findings
numbered `S1..Sn`, each with a stable finding key, and three lists whose entries carry keys:
**Exempted** (the catalogue's conditional `Not a finding:` lines), **Suppressed by profile**,
and **Measured, not reported**.

⛔ **Nothing is written to the findings log until the last pinner's pins are committed**
(*Recording the findings log*, Phase 3). Until then hold, in this conversation: the report and
its three lists, the Gate 1 answers, and every disposition that occurs before then (a step
rolled back, an item declined for its cost). No findings-log file of this session, and no
record of the Gate 1 answers, exists while a plan-blind pinner can run.

### ⛔ GATE 1 — Triage

Delegate ordering to `refactor-triage`. Do not ask three free-text questions; present the
triage table and its stated dependencies, and let the user confirm or reorder. Present also
the **Exempted**, **Suppressed by profile** and **Measured, not reported** lists (an entry the
user overturns is reported as a finding and triaged), and every HARD cycle triage put to the
operator rather than decomposed or merged.

Ask one optional question: **"Are any of these wrong?"**, answered by S-number. Only those
answers become `not_smell` verdicts; selecting or deferring a finding is not a verdict. Gate
1's entry, these answers included, is held and appended to `gates.md` when the findings log
is opened. When
the user rules a construct not a smell, remind them that a lasting exemption is an entry in
the profile's *Not smells — intentional design* list, committed on the default branch as
`reference/domain-profile.schema.md` requires.

## Phase 2a — Pin

Invoke `pin-classification`, once per triage item. Dispatch an item's pinner only after
every item in its **pins after** cell has landed, since those items would invalidate its
pins. That is timing only: the pinner still receives no plan.

`pin-classification` P2 launches a **generic** subagent whose prompt is
`${CLAUDE_PLUGIN_ROOT}/reference/brief-pinner.template.md` with `FILES` and `SYMBOLS`
filled in; `SYMBOLS` is every function, method and property the step will move, rename or
edit, private helpers included. The prompt is not all it can see: P2 says what else it can
read and how the exposure is reduced. Save the brief as sent to `<session>/pinner-brief-<item>.md`
and the pinner's files-opened list to `<session>/pinner-files-<item>.txt`.

⛔ **Never pass the smell report, the triage table, the T-number, an S-number or finding
key, the findings log's path, the session directory's path, or any description of the
intended end state into that prompt.** A pinner that knows
the intended end state writes tests that agree with the intention and cannot fail for the
reason they state. This is not style: with a plan-aware pinner,
`test_pin_the_two_spellings_are_not_interchangeable` was rewritten to survive the repair,
and the coverage hole it left — nothing in the suite exercising `records_for`'s default, a
production path — was found only later (FG-1).

Then P2b: `python ${CLAUDE_PLUGIN_ROOT}/scripts/pin_mutation_probe.py --symbol <module:qualname> ... <new pin files>`
with one `--symbol` per entry of `SYMBOLS`, its output saved to `<session>/probe-<item>.txt`.
It must exit 0, or its remaining findings go to Gate 2. Commit nothing yet: the pins are
committed once the rulings are encoded (Phase 3).

## Phase 2b — Property tests

Only when the profile sets `property_tests: true`. Invoke the generic subagent with
`${CLAUDE_PLUGIN_ROOT}/reference/brief-property-tester.template.md`. The same prohibition
applies, the findings log's and the session directory's paths included. Fill the brief's placeholders as follows — an ID alone is not an invariant, and a
tester handed only `§IV` must invent what it means:

- `INVARIANTS`: for each fired ID, the ID and its **full statement copied verbatim** from the
  profile's `invariant_skill`. If `invariant_skill` is `none` or does not define the ID, write
  `<ID>: statement not available`; the tester then reports that ID not covered.
- `TOLERANCES`: the profile's `## Tolerances` section, verbatim (or the catalogue section it
  points to).
- `EXPECTED_COVERAGE`: each fired row's `expected coverage` value.

These are invariants, not plan: they say what must hold, never what the code will become.

After the tester returns, build the coverage table for Gate 2: one row per fired ID, its
expected coverage, and what was achieved (`PIN` if a pin exercises it, `PROP` if the tester
reported it covered). Any row whose achieved coverage falls short of the expected value, and
every `MISSING` row, is listed as a **coverage hole**. ⚠️ This comparison reads the tester's
own report; nothing checks mechanically that a property tests what its ID says. Read each
property against its statement before counting it.

### Resolving the coverage checklist

Walk the profile's checklist rows. Resolve **symbol and pattern rows first, then meta rows**
— a meta rule reads the others' outcomes, so evaluating it early sees nothing and it silently
never fires.

A row fires when:

1. one of its backticked **symbols** appears in the target — verify by grep, report the count; or
2. one of its symbols **is the target module's own basename**; or
3. it is a `pattern:` row and one of its backticked **substrings** occurs in the target; or
4. it is a `meta:` row and its stated condition holds over the already-resolved rows.

⚠️ **Clause 2 is not a convenience — without it the rule is dead exactly where it matters
most.** A module never names itself, so `fs_metrics` occurs **0 times** inside
`fs_metrics.py`. A grep-only rule therefore drops every module-keyed row precisely when that
module is the thing being refactored: measured on the `geometric` profile, §IV, §V and §VII
all go silent on their own modules. That is the **false-negative** arm — the checklist reports
"no invariant needed here" and the property-tester is never told to cover the invariants of
the module that defines them. Caught 2026-08-20 by diffing a session's checklist against the retired command's output.

A rule that does not fire MUST NOT be reported: a checklist that never says *no* cannot
detect a coverage hole. But a rule that *cannot* fire is worse — it never says anything.

### ⛔ GATE 2 — Ruling

The substantive change from the old commands, which asked only *"are these tests adequate?"* —
a question that cannot surface the one the operator must answer.

Present the pin ledger and, for each pinned behaviour, the classification
`pin-classification` proposes: **CONTRACT** (intended, pin it forward) or **DEFECT** (a fault,
pin it `xfail(strict=True)` under a `RULING_*` constant, **keeping** the passing as-is pin of
today's behaviour beside it). Present also:

- the `pin_mutation_probe.py` report: every `SURVIVOR`, `INSENSITIVE` or `UNPINNED` line
  still left, and every symbol left **unprobed** (an unsupported kind). Each is fixed, or
  accepted by the operator with a reason recorded in `gates.md`;
- that plan-blindness was **reduced, not proven**: show the pinner's files-opened list and
  the result of the `pin-classification` P2 step 3 grep checks;
- the Phase 2b coverage holes;
- every property the tester reports failing on today's code, with its falsifying example.

A failing property is ruled one of two ways:

| ruling | encoding |
|---|---|
| DEFECT — today's code breaks the invariant | the property is marked `xfail(strict=True, reason=RULING_X)`; a property has no single as-is value to pin, so the module sets `RULING_X_AS_IS_WAIVER = "<why>"` beside it |
| mis-specified — the property is wrong, not the code | the property-tester corrects or deletes it, reruns, and the result comes back to this gate before Phase 3 |

The operator rules. Record the ruling in the ledger with its rationale and in `gates.md`,
and invoke `refactor-journal` to record each ruling as binding direction.

The ledger is `python ${CLAUDE_PLUGIN_ROOT}/scripts/pin_ledger.py <tests>`. Exit 1 means a pin is
unclassified, not strict, or a ruled defect has neither an as-is pin nor a waiver; exit 2 means the path does not
exist or a test file was not read. Run it before the ruling to list the pins, and again once
the rulings are encoded: Gate 2 closes only when it exits 0.

## Phase 3 — Refactor

⛔ **Before an item's first step:**

1. Encode the rulings and commit the pins. `python ${CLAUDE_PLUGIN_ROOT}/scripts/pin_ledger.py <tests>` must
   exit 0, and `git status --porcelain` must show nothing but files that were untracked
   before the session. Note those files: they are the pre-session snapshot. An uncommitted
   pin is not a fence, and the rollback below discards every uncommitted change, which is
   safe only because the tree is clean. Append the pin commit to `gates.md`, under the
   Gate 2 rulings it encodes. Tag the session's first pin commit `<feature>-v0`
   (`reference/refactoring-standards.md`, the characterization fixture) unless that tag
   exists.
2. Record the baseline in the session directory:
   `python ${CLAUDE_PLUGIN_ROOT}/scripts/bar_report.py --check -- pytest -q --junitxml=<session>/step-<n>-before.xml <tests>`,
   with `n` the item's first step number. The script runs pytest itself so that it has the
   exit status; a pipe loses it. A baseline that is not green is not a baseline: stop.

#### Recording the findings log

One rule, also stated in `smell-detect`: nothing is written to the findings log until the
last pinner's pins are committed. That is before the first step when no item has a **pins
after** entry, otherwise after a later item's pins, and at the Landing gate at the latest.
The script is the only writer (`smell-detect` § *Recording the report*); `<log>` below stands
for `python ${CLAUDE_PLUGIN_ROOT}/scripts/findings_log.py`.

1. `<log> open --mode session --model <model id> --profile <resolved profile file>`. Then
   append the held Gate 1 entry to `gates.md`, saying it was held until now, followed by the
   printed `run_id`.
2. Each finding (an overturned list entry included): `<log> add --run <run_id> --slug <slug> --path <path> --symbol <symbol> --severity <severity>`,
   plus `--metric <metric> <value> <threshold>` when Phase 1 measured its key. Each
   **Exempted** entry: `add` with `--status exempted --suppressed-by catalogue` and no
   severity; each **Suppressed by profile** entry: `--suppressed-by profile`.
3. `<log> import-metrics --run <run_id> <session>/metrics.jsonl`.
4. Each finding's Gate 1 fate: `<log> dispose --key <key> --by inferred --action selected`
   or `--action deferred`.
5. Each S-number the user answered wrong: `<log> dispose --key <key> --by operator --verdict not_smell`.
   No other verdict is written from Gate 1.
6. Each overturned Exempted or Suppressed by profile entry, and each smell the user named
   that the report lacked: `<log> missed --run <run_id> --slug <slug> --path <path> --symbol <symbol>`.
7. Each held disposition, in the order it occurred: a step rolled back,
   `<log> dispose --key <key> --by inferred --action rolled_back`; an item the user dropped
   for its cost, `<log> dispose --key <key> --by operator --action declined_cost`.

After the log is open, write those two dispositions as they occur.

One micro-step at a time, executed inline using
`${CLAUDE_PLUGIN_ROOT}/reference/brief-refactorer.template.md`. The refactorer needs no
isolation — it is fenced by `git`, not by ignorance — and it does **not commit**. Steps are
numbered by attempt across the session, `n = 1, 2, …`; every attempt keeps its reports,
`<session>/step-<n>-before.xml` and `<session>/step-<n>-after.xml`, rolled back or not. Within
an item, step *n+1*'s before report is a copy of the after report of the last step committed.

#### Step types

Each step is declared before it runs, with its type, and the declaration is shown at Gate 3.

- **refactor** — the default. No test file may change.
- **patch-retarget** — a Move Function, Move Method or Extract Class step whose tests reach
  the moved name through a patch target or an import path (`extract-class-safely` §1). The
  move and the retargeting of those strings in the tests happen **in this one step**: the
  old target still resolves through the facade, so retargeting later leaves the patch
  silently missing, and the new module does not exist earlier. Declare each old → new
  replacement (dotted paths such as `pkg.mod.NAME` → `pkg.new.NAME`, and a module name the
  tests use with `patch.object`) and the test files to be edited.

After each step, with the step still uncommitted:

1. **The test diff is allowed by the step's type.** For **refactor**: no test file appears
   in `git diff --name-only HEAD`, and none among the untracked files that are not in the
   pre-session snapshot. For **patch-retarget**: `git diff --name-status HEAD -- <tests>`
   shows only `M` on the declared files, no new test file is untracked, and in
   `git diff -U0 HEAD -- <tests>` every `-`/`+` line (other than the `---`/`+++` headers)
   is either an import line (`import …` / `from … import …`), or a `-` line that becomes
   its paired `+` line when the declared replacements are applied to it. Any other
   changed line (an assertion, an expected value, a fixture, a new stub check) means the
   step edited its own measurement: roll back.
2. `python ${CLAUDE_PLUGIN_ROOT}/scripts/bar_report.py --check -- pytest -q --junitxml=<session>/step-<n>-after.xml <tests>`
   exits 0.
3. `python ${CLAUDE_PLUGIN_ROOT}/scripts/bar_compare.py <session>/step-<n>-before.xml <session>/step-<n>-after.xml`
   exits 0: the same tests, each with the same outcome. Counts alone cannot see a test that
   vanished, was renamed, or newly skips. Retargeting renames no test, so this holds for a
   patch-retarget step too.

If any of the three fails, roll back as the brief's rule 5 states and report rather than
repairing forward. If all three hold, go to Gate 3.

### ⛔ GATE 3 — Step review

Present the step's declared type, the diff, the bar as `N passed / M xfailed / K XPASS`
(with any skipped, deselected or error count), and the `bar_compare.py` verdict. For a
patch-retarget step, present the test diff separately, with the declared replacements and
the result of check 1. The user chooses: continue · next smell · stop.

Only when the user has answered, and the answer is appended to `gates.md`, does the
orchestrator commit the step: one commit per micro-step, a patch-retarget step included
(its subject names the move and says `patch-retarget`). A step the user rejects is rolled
back, not committed.

## Phase 4 — Repair

**Entered only when the ledger holds at least one `RULING_*` DEFECT pin.** Sessions with no
defects see exactly the three gates the old commands had, and never meet this phase.

Invoke `fault-repair`. It requires a written predicted flip set `Δ̂` **before** the edit and
halts on any element of `ΔP \ Δ̂` — an unpredicted flip means the model of the fault was
wrong, and continuing propagates a misclassification.

### ⛔ GATE 4 — Repair review

Present `Δ̂`, the dependents list from `fault-repair` R7, the observed `ΔP` as
`bar_compare.py --expect` reported it, and the bar. Save the repair's before and after
reports as `<session>/repair-<RULING>-before.xml` and `-after.xml`, and `Δ̂` beside them as
`<session>/repair-<RULING>-predicted.txt`. The user accepts or reverts. Either answer is a
ruling: append it to `gates.md`, and invoke `refactor-journal` to record it.

## ⛔ Landing gate

Before the session's commits are pushed, put up for review, or merged — and whenever the user
answers *stop* — run `refactor-adherence-audit` in a **fresh subagent**: `Agent` / `Task`
with `subagent_type: general-purpose` and an explicit `model`, never a fork and never this
context invoking the skill itself. Its prompt names the skill and gives only:

- the commit range `<base>..<head>` and the `<feature>-v0` tag;
- the output of `pin_ledger.py <tests>` at `<head>`;
- the per-step JUnit reports (`<session>/step-*.xml`, `<session>/repair-*`);
- `<session>/gates.md`, the recorded gate rulings;
- each pinner brief as sent and its files-opened list, and the probe reports;
- the journal's path.

Never the session's own summary of what it did. Present the audit's Held, Unverified,
Violated and Dispositions sections. Every `FG-n` stays open until the user records a
disposition in `gates.md`; an open `FG-n` blocks landing. ⚠️ Nothing outside this file
triggers the audit or the journal: a session that skips this gate lands unaudited and no
check will say so.

## Rules preserved verbatim from the commands being replaced

- **Never bypass a gate.** Not even when the next step is obvious.
- **Never pass refactoring plans to the pinner** (or the property-tester).
- **One smell at a time.**
- **Respect git state.** Do not commit across a gate the user has not answered.
- **If confused, stop.** Ask; do not guess.
