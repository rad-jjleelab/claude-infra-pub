---
name: pin-classification
description: >
  Write characterization pins and classify each pinned behaviour as CONTRACT or DEFECT.
  Use when installing pinning tests before a refactor, when asking "is this behaviour a
  contract or a bug?", when a pinned test appears to freeze a known defect, or when
  encoding an operator ruling as xfail(strict=True). Launches the pinner plan-blind and
  checks that each pin goes red when the code it pins is broken.
---

# Pin and classify

The load-bearing skill. Everything else in this plugin arranges for this step to be possible.

## P1 — Pin the divergence as-is; do not normalise it

Where two code paths disagree, pin **both**, separately, in contradictory assertions — even
where they obviously ought to agree.

⛔ **Never tidy two pins asserting contradictory outcomes for the same input into one.**
*The contradiction is the measurement.* A suite that quietly asserts the intended behaviour
goes green after a refactor that changed semantics, and nothing anywhere says so.

## P2 — Launch the pinner plan-blind

Launch a **generic** subagent (`Agent` / `Task`, `subagent_type: general-purpose`) whose
**entire prompt** is `${CLAUDE_PLUGIN_ROOT}/reference/brief-pinner.template.md` with
`{{FILES}}` and `{{SYMBOLS}}` substituted. `SYMBOLS` is chosen by you, and it is every
function, method and property the step will move, rename or edit, **private helpers
included**: a helper left off the list is a helper no pin is asked to hold.

⛔ **The smell report, the triage table, the T-number, and any description of the intended
end state MUST NOT appear in that prompt.** Not as context, not as motivation, not as a
parenthetical.

A skill cannot supply isolation by existing — it runs in the calling context, so the pinner
is a separate agent. But the prompt is not the pinner's whole context: it also receives the
project's instruction files and memory, and it can read the repository, which is where this
plugin writes the plan (journals, smell reports, triage tables, findings logs, `STRUCTURAL:`
reasons that name the flipping step, history). Reduce the exposure:

1. Keep the plan out of the project's instruction files and memory while pins are written.
2. Where plan artefacts or pin files with `STRUCTURAL`/`RULING_`/`PROVENANCE` reasons sit in
   the working tree, launch the pinner in a disposable worktree with them deleted, and copy
   back only its new test file.
3. On return, reject the pins and relaunch if the pinner reports a STOP, if its list of files
   opened names a plan artefact or an existing test file, or if either
   `grep -nE 'RULING_|STRUCTURAL|PROVENANCE' <new test file>` or
   `grep -nwFf <plan-terms> <new test file>` prints anything. `<plan-terms>` is a file
   outside the tree holding, one per line, this session's actual T-numbers and finding keys
   from the triage table and the smell names from the report. A generic pattern such as
   `T[0-9]+` is wrong both ways: it hits ordinary identifiers (`T1`, `T2w` in imaging code)
   and misses tracker IDs such as `PROJ-123`.

⚠️ This is reduction, not enforcement. Nothing stops a pinner reading a file it was told not
to, the files-opened list is its own report, and `git` history stays readable in a worktree.
Plan-blindness is held by the brief, the boundary and these checks together, and none proves
it. Say so at Gate 2 rather than calling the pins plan-blind.

## P2b — Prove the pins bite, before the ruling

"Green before and after" is satisfied by a pin that measures nothing: one that mocks its
target, compares `f(x) == f(x)`, or checks only that something came back. Before Gate 2 run

```
python ${CLAUDE_PLUGIN_ROOT}/scripts/pin_mutation_probe.py --symbol <module:qualname> ... <new pin files>
```

with one `--symbol` per entry of `SYMBOLS`. Each symbol is replaced in turn by a version that
raises and one that returns a fixed constant. Exit 0: every symbol had at least one pin go
red under its constant mutant, and every pin went red under some mutant. Exit 1 lists
`SURVIVOR` pins (green under every mutant), `INSENSITIVE` symbols (some pin red when it
raises, none when it returns a constant: every pin of it checks only that the call
happened) and `UNPINNED` symbols (no pin red at all). `[NOTE]` lines name a pin that is
insensitive to a symbol another pin already holds, usually a setup call; they are
information and do not fail the probe. Relaunch the pinner with the finding's test and
symbol names (they carry no plan) to rewrite or add pins; present any that remain at Gate 2,
where each is fixed or accepted by the operator with a reason.

Exit 2 means the probe could not answer: fix the baseline or the symbol name and rerun. For
`unsupported symbol kind` (a class, or a non-callable value), probe its methods instead
(`Class.method`, `Class.__init__`); a symbol that still cannot be probed is listed at Gate 2
as **unprobed**, and only the operator's recorded acceptance takes it off `SYMBOLS`. Never
drop a symbol silently to get exit 0.

⚠️ The probe works per symbol. It does not see a branch inside a symbol that no pin reaches,
nor a reference to the symbol captured before it loads (a default argument, a registry, a
decorator that kept the original); its docstring lists the rest.

## P3 — Present the divergences and take the ruling

The mechanical reason this is an operator ruling and not an implementation detail:

> **A characterization test that pins a defect blocks its own repair.** Left as an ordinary
> passing test, the defect is frozen by the very suite meant to enable change.

Present each divergence with what the code does now, and your own suspicion — as suspicion.
Do not decide.

## P4 — Encode the ruling

| ruling | encoding | meaning |
|---|---|---|
| CONTRACT | ordinary passing test | correct as it stands; a refactor MUST preserve it |
| DEFECT | **two pins**: the **as-is pin**, an ordinary passing test of what the code does *today* that cites the ruling; and `@pytest.mark.xfail(strict=True, reason=RULING_X)` whose assertions state the **repaired** behaviour | the as-is pin holds the defective path still during the refactor; the xfail fails today by construction and goes green when the repair lands |

⛔ **A DEFECT ruling does not delete the pinner's pin of the current behaviour. It keeps it.**
The xfail states only the repaired behaviour, so it stays xfailed whatever the defective path
does: a refactor can change `-1` to `None`, or to a crash, and the bar does not move.
Measured 2026-12-03: three versions of a ruled-defect path, three identical bars. Code that
depends on the wrong value (`fault-repair` R7) then breaks inside a commit billed as
behaviour-preserving.

```python
def test_pin_empty_input_as_is():
    assert parse("") == -1, RULING_A          # today's behaviour, held until the repair

@pytest.mark.xfail(strict=True, reason=RULING_A)
def test_pin_empty_input_raises():
    with pytest.raises(ValueError):           # the repaired behaviour
        parse("")
```

The as-is pin cites the ruling by name so the link is checkable: `pin_ledger.py` exits 1 for
a `RULING_*` DEFECT unless a collected test in the same file, carrying no xfail or skip,
names the ruling in its code and makes a real check (an `assert` on something other than a
constant, or `pytest.raises` / `pytest.warns`). A docstring mention, `assert True`, a helper
and a fixture do not count. That proves the link exists, not that the test asserts today's behaviour: the
assertion is yours to write and the operator's to read. Where today's behaviour cannot be
pinned (it is nondeterministic), say so in a module-level
`RULING_A_AS_IS_WAIVER = "<why>"` with a non-empty reason; that is the only way past the
check. The as-is pin is
removed or inverted **in the repair commit**, and it belongs in the predicted flip set.

⛔ **`strict=True` is mandatory, not stylistic.** An XPASS is precisely the signal that the
repair landed and the marker must come off. Non-strict `xfail` lets a completed repair pass
unnoticed and makes a half-landed repair look identical to no change.

## P5 — Keep the three vocabularies lexically distinct

`RULING_<A..E>` (operator) · `STRUCTURAL` (plan) · `PROVENANCE` (implementer). Full table and
rationale: `${CLAUDE_PLUGIN_ROOT}/reference/pin-vocabulary.md`.

⛔ **Refuse to file a structural end-state assertion under a `RULING_*` constant.** Doing so
makes the contract-vs-fault check fire spuriously; the override then becomes routine, and a
check one learns to override is worse than no check (FG-3).

## P6 — Record the ruling where it survives the conversation

Docstring **and** `reason=`. A `reason=` is read out of context, months later, beside its
siblings — see the attribution rules in `pin-vocabulary.md`. An implementer ruling gets an
explicit `PROVENANCE` block naming its author and a named revert commit.

## P7 — Note the inversion candidates

A pin characterizing something the plan intends to **remove** is not a defect pin. Mark it at
creation; on landing it is inverted to assert the absence, so a regression fails loudly
instead of accumulating quietly.

## P8 — Do not re-weave the net

Pins for step *n* MUST be committed **before** the refactor they check, and left untouched
by it. A pin edited during the step it checks has stopped being evidence, and an uncommitted
pin is destroyed by the rollback of the first step that fails. The one exception is a
declared **patch-retarget** step (`refactor` Phase 3), whose test diff may change only
patch-target strings and import lines, never an assertion.

Where a claim cannot be re-verified afterwards — the compared-against path no longer exists —
**lock it forward** with literal-string assertions independent of every helper in the file.
