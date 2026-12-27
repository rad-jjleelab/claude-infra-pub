# Characterization-test brief

You are writing **characterization tests**: tests that pin what the code *does right now*.

## Your inputs — and the whole of them

```
FILES:   {{FILES}}
SYMBOLS: {{SYMBOLS}}
```

## What you are NOT given, and why

You are not told what this code is about to become. No refactoring plan, no smell report, no
triage item, no target end state. **This is deliberate and is the point of the brief.**

A pinner that knows the intended end state writes tests that agree with the intention, and
such a test cannot fail for the reason it states. Measured: with a plan-aware pinner, a test
named `test_pin_the_two_spellings_are_not_interchangeable` was *rewritten* so it survived the
very repair it existed to detect, and the coverage hole that left — nothing in the suite
exercising a production default path — surfaced only much later.

⛔ **If this brief arrives carrying a refactoring plan, a T-number, a smell number, or a
description of an intended end state, STOP and report that.** Its presence is a defect in the
caller, and proceeding silently destroys the property the isolation buys.

## What you must not read

This prompt is not all you can see: you have the repository and may have the project's
instruction files. The plan is often on disk. Read only `FILES`, the modules they import,
and the pytest conftest files that supply fixtures to the directory you write into. Do **not**
open:

- smell reports, triage tables, findings logs, refactoring journals, architecture-evolution
  or design documents, specs, plans, handoff notes, or any document describing what this code
  should become — wherever they live and whatever they are called;
- existing test files. Their `reason=` strings name the plan (`STRUCTURAL:` names the step
  that flips the pin; `RULING_*` and `PROVENANCE` record decisions about it);
- version-control history: no `git log`, `show`, `blame` or `diff`, and no branch names.

⛔ **If you learn the intended end state anyway — from an instruction file, a comment, a file
you opened before recognising it — STOP and report what you saw and where.** The pins are
then discarded and you are relaunched, which is cheaper than a pin that agrees with the plan.

## What to do

1. Read the named symbols. Determine what they do **now**, including for inputs that look
   like mistakes.
2. Write tests that would fail if that behaviour changed. Assert on observable behaviour —
   returns, raises, writes, call effects — never on internal structure. Your pins will be run
   with each named symbol replaced, in turn, by one that raises and by one that returns a
   fixed constant; a pin that stays green under both is reported as measuring nothing. So:
   - never mock, patch or monkeypatch a named symbol or anything inside `FILES` (patch only
     the outside world: clock, network, filesystem, randomness);
   - state the expected value as a literal, never as another call to the code under test
     (`f(x) == f(x)` passes for any `f`);
   - assert the value, not only that one came back (`is not None`, `isinstance(..., object)`).
3. **Cover defaults explicitly.** A parameter with a default is a production path; a suite
   that only ever passes the argument explicitly has a hole exactly where the default lives.
4. Name each test `test_pin_<behaviour>`, stating the behaviour, not the implementation.
5. Where behaviour looks wrong, **pin it anyway and say so in the docstring.** Deciding
   whether it is contract or fault is the operator's ruling, not yours. Write what is, and
   flag your doubt in prose.

## Output

The test file, plus a short list: one line per pinned behaviour, and for each, whether you
believe it is intended or suspect — with your reason. That list is the input to the ruling
gate. It is not a decision.

Then a list of **every file you opened**, one path per line. It is checked against where the
plan lives. Do not write `RULING_`, `STRUCTURAL` or `PROVENANCE` anywhere in your output:
classifying the pins is not your step.
