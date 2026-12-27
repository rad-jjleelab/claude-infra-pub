---
name: fault-repair
description: >
  Repair a defect that was pinned during refactoring, one fault per commit, without
  breaking behaviour that clients depend on. Use when an xfail(strict) defect pin is ready
  to go green, when asked to "fix the bug we pinned", or when a repair might break a
  consumer that depends on the faulty behaviour.
---

# Fault repair — phase 2

Entered only when the pin ledger holds at least one `RULING_*` DEFECT pin.

## R1 — Precondition

Refuse to repair into un-refactored code. If the repair cannot be expressed as a **small
change to one function**, return the region to phase 1. Refuse also if the working tree is
dirty, or the bar is not green.

⛔ Refuse also until the **dependents list** of R7 is written. It is an input to R2, not a
review afterwards: a dependent found after the edit means the repair was a migration.

## R2 — Predict, then observe

⛔ **Write down `Δ̂` before editing** — the exact set of pins expected to flip, and their new
values. Then run the repair and compare with the observed `ΔP`:

| difference | meaning | action |
|---|---|---|
| `ΔP \ Δ̂` — a surprise | either an undiscovered instance of the same fault, or a contract about to break | ⛔ **HALT.** Fold it in, or stop and re-rule at Gate 2 |
| `Δ̂ \ ΔP` — a no-show | the fix did not take, or the fault has a second source | investigate before proceeding |

A prediction written *after* the run is not a prediction. The point is that an unpredicted
flip means the model of the fault was wrong, and continuing propagates a misclassification.

⛔ **Derive `Δ̂` from the pin set that exists AT THE MOMENT OF THE EDIT, not from the plan.**
Enumerate the pins mechanically — `pin_ledger.py`, or `ast` over the test files — and ask of
each whether the repair touches what it asserts. The ruling's **as-is pin** is always in
`Δ̂`: it asserts the behaviour being repaired, so it is removed or inverted in this commit.

Then check the prediction mechanically, not by eye. Record `<before.xml>` with
`pytest --junitxml` before the edit, `<after.xml>` after it, and run
`python ${CLAUDE_PLUGIN_ROOT}/scripts/bar_compare.py <before.xml> <after.xml> --expect "<id>=<outcome>" ...`
once, with one `--expect` per flipping element of `Δ̂`. It exits 0 only when the observed
flips equal the predicted set: a surprise and a no-show both fail it. Keep both reports and
`Δ̂` where `refactor` Gate 4 says, outside the tree: the adherence audit reruns this command.

- `<id>` is the JUnit identity `classname::name`, e.g. `tests.test_x::test_pin_y[case]`.
  Run the comparison once without `--expect` to read the exact ids from its output.
- Record `<after.xml>` **after** dropping the `xfail` marker and dealing with the as-is pin
  (R9), so a repaired pin is predicted as `=passed`. Recorded before, it shows as
  `=xpassed` and `bar_report.py --check` fails.
- A pin the commit **removes** is predicted as `=missing`. An as-is pin **inverted** in
  place keeps its id and stays `passed`, which is no flip: list it in `Δ̂` in prose and do
  not pass it to `--expect`. Renaming it instead shows as one `missing` and one new test. A `Δ̂` assembled from the two or three pins
you already had in mind predicts *your prior model*, not the system.

⚠️ Measured, twice in one session. Second time: a plan-blind pinner had reported **26 new
pins minutes earlier**, several of them exercising the exact branch about to be removed, and
`Δ̂` was still written against the two pins the author was already thinking about. Predicted
2 flips; observed 6. All six were the same fault — so the repair was right — but five of them
arrived as surprises that had to be classified under HALT, and a surprise you could have
predicted spends the same attention as one you could not.

🔑 **The failure is not carelessness, it is recency.** The evidence had arrived, been read,
and not been folded back into the prediction. ⇒ Re-read the pin list *while writing* `Δ̂`.

## R3 — Report the bar as three counts

`N passed / M xfailed / K XPASS` — **never** as "tests pass". The count *is* the check.
Produce it with `python ${CLAUDE_PLUGIN_ROOT}/scripts/bar_report.py --check -- pytest -q ...`, which also fails on an error or
an empty run; "the bar is green" in R1 means that command exits 0.

pytest prints a strict XPASS as `FAILED ... [XPASS(strict)]`, not as `xpassed`. Before the
marker is dropped the repaired pin therefore shows as a failure in pytest's own summary;
`bar_report.py` counts it under XPASS.

⚠️ A step billed behaviour-preserving that turns a `RULING_*` pin green **has changed
behaviour**, whatever the diff looks like.

## R4 — One behaviour change per revert unit

Do not fold an unrelated improvement into a repair, however small and however obviously
correct. Scope creep here is not untidiness — it **destroys bisectability**. Measured: one
repair closed a 132-session failure and deliberately did *not* also remove an addressing
default, precisely so the revert unit stayed single-purpose.

## R5 — Widen, never narrow

Where a predicate changes, prefer **supplementing** to **replacing**, and assert the widening
directly rather than arguing it: *every pair that matched before still matches.*

⚠️ Keep the surprise on the loud side. **A too-wide pattern over-refuses loudly; a too-narrow
one returns defective data silently.** Measured: replacing text comparison with identity
comparison — rather than trying text first — would have bought a fix for one family and an
outage in another.

## R6 — Bound the widening and measure its soft edges

Pin the bound; do not argue it. State what the widened predicate now admits that it did not
before, and pin the nearest case it still refuses.

## R7 — De facto contracts

Before repairing (R1), **search for dependents** and write the result down as the
dependents list, which goes to Gate 4 with `Δ̂`:

1. Every call site of the function being repaired, and of each function that returns its
   result: `git grep -nw <name>` over every root, tests included. `public_surface.py` does
   not list call sites; it reports only names that dangle.
2. For each site, one line: the site, and whether it reads the value the repair changes
   (branches on it, stores it, compares it, passes it on). Mark a site you could not decide
   as `unknown`.
3. Logs, persisted artefacts or telemetry that record the faulty value, if the project has
   them; say `none exist` rather than omitting the line.

⚠️ This is not mechanical. `git grep` finds names; whether a caller depends on the faulty
*value* is read, not computed, and names reached by `importlib`, `getattr` or across a
process boundary are not found. Say so on the list rather than presenting it as complete.

If any site depends on the faulty value, or is `unknown`, the fault has become a contract,
and the repair is not a flip but a migration:

1. **expand** — add the correct behaviour alongside the faulty one;
2. **migrate** — move consumers;
3. **contract** — remove the faulty path.

⛔ Never a unilateral flip. Where divergence is measurable in production, run old and new in
parallel and log the difference until it matches prediction.

## R8 — An implementer ruling can be invalidated by the refactor itself

Before acting on a mid-refactor ruling, **re-verify that the artifact it ruled on still
exists.** Measured: one ruling was correct when made and structurally moot two commits later.

## R9 — On landing

- Drop the `xfail` marker **in the same commit as the repair**.
- Remove the ruling's as-is pin, or invert it to assert the old value is gone, in that
  commit too.
- With the marker gone the pin is an ordinary CONTRACT pin. Keep the `RULING_*` constant
  in its test or docstring so the ruling stays traceable, and confirm with `pin_ledger.py`
  that it no longer lists the pin as a DEFECT.
- Keep the fault register durably.

⚠️ **A fault that recurs means the structural cause survived — that is a phase-1 failure, not
a phase-2 one.** Re-repairing it is treating the symptom.
