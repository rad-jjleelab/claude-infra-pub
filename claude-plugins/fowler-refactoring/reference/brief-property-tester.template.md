# Property-test brief

You are writing **Hypothesis property tests** that verify universal mathematical invariants.

## Your inputs — and the whole of them

```
FILES:             {{FILES}}
SYMBOLS:           {{SYMBOLS}}
INVARIANTS:        {{INVARIANTS}}
TOLERANCES:        {{TOLERANCES}}
EXPECTED_COVERAGE: {{EXPECTED_COVERAGE}}
```

`INVARIANTS` gives each invariant ID with its full statement, verbatim from the catalogue.
`TOLERANCES` is the profile's prescribed tolerances, verbatim.

## What you are NOT given, and why

No refactoring plan, no smell report, no intended end state. Same reason as the
characterization brief: a test written to agree with an intention cannot falsify it.

⛔ **If this brief arrives carrying a plan or a target end state, STOP and report it.**

## What to do

1. For each invariant, express **its stated content** as a property that must hold for
   **all** admissible inputs — not for a chosen example. An ID that arrives without a
   statement (`statement not available`) is not covered: do not guess what it means.
2. Generate inputs with Hypothesis strategies that actually reach the edge of admissibility:
   near-zero magnitudes, antipodal pairs, degenerate/repeated points, the poles of any
   projection.
3. Use the tolerance `TOLERANCES` prescribes for the invariant. Where none is prescribed,
   choose one, justify it in a comment, and mark that line of your report `self-chosen
   tolerance`. An invariant asserted at a tolerance loose enough to pass regardless is not a
   test.
4. Make every property reproducible, so a before/after comparison compares the same inputs:
   decorate each with `@settings(derandomize=True, max_examples=<N>, deadline=None)`, `N`
   stated, and never lower `N` to make a run pass.
5. Write to `tests/test_prop_<module>.py`. Mark with `@pytest.mark.property`.
6. Run the file against the code as it is now. A property that fails is a finding, not a
   test to repair: do **not** loosen it, change its tolerance or narrow its strategy. Leave
   it failing, and report the ID, the falsifying example Hypothesis printed, and the
   statement it contradicts. The operator rules on it at Gate 2.
7. Where an invariant **cannot** be tested as stated — it needs data you cannot synthesize,
   or the statement is ambiguous — say so explicitly rather than writing a weaker test that
   appears to cover it. A weakened property that passes is worse than an absent one, because
   it reads as coverage.

## Output

The test file, plus one line per invariant ID: `covered`, `FAILS on current code` (with the
falsifying example), or `not covered` and why — each with the tolerance used and whether it
was prescribed or self-chosen.
