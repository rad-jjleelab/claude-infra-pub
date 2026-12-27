---
name: refactor-triage
description: >
  Turn a smell report into an ordered work breakdown with explicit dependencies. Use when
  asked "what order should I fix these in", "which smell first", or when a smell list,
  priority list and task list have drifted apart and need reconciling into one table.
---

# Triage

## Ordering rule

Order by **defect prevented per unit of churn** — not by size, and not by how satisfying the
move is. Estimate both the same way every time:

* **defect prevented** = the item's highest `smell-detect` severity: HIGH 3, MEDIUM 2, LOW 1.
  That scale is defined in `smell-detect` (expected cost of a defect at the site); do not
  re-grade silently. If you disagree with a severity, relabel the finding in the smell
  report with the reason, before scoring, so the label the user sees is the one that set
  the order.
* **churn** = the number of files the item's diff must touch, callers and tests included
  (at least 1). Count them with a search for the moved or changed names, not by guess.
* **score** = defect prevented / churn. Order by score, highest first, subject to HARD
  dependencies.

**Tie-break, in this order, so equal scores never fall to whim:** (1) a repair before a
tidy; (2) fewer lines expected to change; (3) the lower S-number of the item's first
finding. Write the tie-break that decided each tied pair into the narrative.

⚠️ **Do not start with the big Extract Class.** Splitting a 1725-line module while three
classifiers still disagree **relocates the confusion without reducing it**, and does so
across a diff too large to review. Settle the disagreement first; then the split is
mechanical.

**Rank an item that repairs something broken above every item that tidies something
working**, other things equal.

## Test every claimed dependency — by counterfactual, not by sentence

⛔ Any plan sequencing item B behind item A **must state the counterfactual**: *what breaks
if B is done first?* Then classify the answer.

| the answer to "what breaks if B goes first?" | it is | consequence |
|---|---|---|
| B is impossible, or silently produces a wrong result | **HARD** | a real dependency; keep it |
| nothing breaks, B is merely cheaper / tidier after A | **SOFT** | ⛔ **not a dependency.** Record it as a *preference* and let value-per-churn decide the order |
| you cannot say | **UNTESTED** | treat as SOFT until someone can |

⚠️ **Requiring "a one-sentence justification" is not enough, and this is the measured
failure — not an unstated dependency but a STATED and plausible one.** The sequencing that
cost real time *had* a reason attached; it read as principled precisely because a sentence
was there. A rule satisfied by writing a sentence is satisfied by writing a wrong sentence.
The counterfactual is harder to fake because it names a consequence that either exists or
does not.

⛔ **A repair may never sit behind a tidy on a SOFT ordering.** "Other things equal" is the
escape hatch a soft ordering drives through; the counterfactual closes it.

**Also record the dependencies you CONSIDERED AND REJECTED**, with the reason. An absent
dependency is invisible in the output, so the next reader re-derives it — or worse, adds it
back. This is the same rule as *"note which smells were not selected"*, applied to edges
instead of nodes.

⚠️ **Do not pattern-match the worked example below onto a new case.** Ask the counterfactual
about *your* items and answer it from *your* code. The example is evidence that the failure
mode is real, not a template for which dependencies are false.

### Worked example — and the correction it needed

Measured: a live defect was scheduled behind an adoption. The defect had **two halves**, and
they had different answers:

* **the ownership half** — one method defined by two protocols — had **no** dependency on the
  adoption, and was repaired first, touching none of the adoption's code;
* **the selection half** — the actual zero-selection failure — **did** depend on it, and
  closed only once identity comparison replaced string comparison.

⇒ The original triage claimed the whole defect was independent of the adoption. That was
right about the first half and wrong about the second, and the arc corrected it mid-flight.

🔑 **The lesson is not "adoption dependencies are usually false."** It is that *"the live
defect"* was **not one item**, and a dependency claimed or denied over an item that is
secretly two will be wrong about one of them. **Decompose the item until each part has a
single answer to the counterfactual**, then classify each part separately.

### A HARD cycle is a decomposition failure, not an order to pick

If A HARD-depends on B and B HARD-depends on A (directly or through other items), do not
choose an order. Decompose both until the cycle breaks. If it does not break, either merge
them into one item that lands as one step, or put the cycle to the operator at the gate.
⛔ A cycle never leaves triage resolved silently: the table must show the merge or the
operator's ruling.

## Check, per item, which pins an earlier step invalidates

An earlier step that moves, renames, re-exports or changes the signature of a symbol
changes what a later item's pins import and patch. A pin written against the old location
then passes or fails for the wrong reason. For each item, list the symbols and patch
targets its pins will name, and search the earlier items' planned changes for them. On a
hit, record the earlier item in **pins after**: that item's pins are written, or rerun and
re-read, only once the earlier item has landed. An empty cell means you checked and found
none; write `-` only after checking.

## Maintain one cross-reference table

Several naming systems will otherwise coexist and *"has S9 been done?"* becomes answerable
only by someone who read all of it. The identifiers are:

* **S-number** (`S1`, `S2`, …) — a finding in one `smell-detect` report. Local to that
  report: a rerun renumbers.
* **finding key** — `<smell-slug>:<repo-relative-path>:<symbol>`, emitted by `smell-detect`
  with each finding. Stable across runs and sessions; use it whenever you refer to a
  finding outside the report that numbered it.
* **item** (`W1`, `W2`, …) — a unit of work in this triage: one or more findings fixed by
  one step. Items, not findings, carry dependencies and order.
* **T-number** — the project's own task or tracker ID for the item, if it has one; `-` if
  not. Never invent one.

| item | findings (S-number and key) | T-number | status | selected? | depends on (HARD only) | pins after |
|---|---|---|---|---|---|---|

Every finding in the report appears in exactly one row, selected or not.

⚠️ The dependency column carries **HARD** edges only. A soft ordering belongs in the
narrative, never in the table — a preference written into a dependency column is read as a
constraint by everyone downstream, which is how the measured failure propagated.

Emit this table; keep it in the journal. It is cheap to maintain and expensive to reconstruct.

## Record the operator's selection as the authority

The operator's selection and ordering are **binding direction**, not advice. Record them with
the PR numbers that carry them.

⚠️ **Note explicitly which detected smells were _not_ selected**, so their absence never reads
as an oversight later. A smell that was considered and declined is a decision; a smell that
silently vanished is a hole.
