# Testing Standards — TDD

On-demand reference for `~/.claude/CLAUDE.md` § TDD.

---

## Workflow

```
1. Write a failing test that precisely specifies the desired behaviour
2. Run it — confirm it fails for the right reason
3. Write the minimal implementation to make it pass
4. Refactor — clean up without breaking the test
5. Repeat
```

Never write implementation code without a test that will fail first.

## Test Organisation

- **`tests/unit/`** — fast, no I/O, synthetic data only. Must run locally
  without SLURM in < 30 s total.
- **`tests/integration/`** — may load real data, require SLURM on HPC.
- **`conftest.py` fixtures** — shared synthetic signals with analytically
  computable ground truth. Prefer these over ad-hoc fixture construction
  inside test functions.
- **Parametrize** over input variations rather than writing multiple near-
  identical test functions.
- **One assert per logical claim** — a test that checks five unrelated things
  is five tests that should be separated.

## Markers (project-specific sets vary; universal conventions)

| Marker | Meaning |
|---|---|
| `unit` | Fast, synthetic data, local |
| `integration` | Real data or SLURM required |
| `slow` | > 60 s or > 32 GB RAM |
| `analytical` | Exact solution verification (oracle test) |

## Coverage Targets

- Unit / fast tier: >= 30% (rapid iteration gate)
- Validation / pre-commit: >= 80%
- Integration / pre-release: >= 80%

Coverage is measured automatically by `pytest-cov`. Tests fail if coverage
drops below the tier threshold.

## What to Test

- **Boundary conditions:** empty arrays, single-element arrays, NaN/Inf inputs.
- **Physical invariants:** PLV in [0, 1], phase in [-pi, pi], unit norm.
- **Numerical stability:** behaviour near singularities (|eta| ~ 0, division,
  log of zero).
- **Serialisation round-trips:** write -> read -> compare for HDF5 outputs.
- **Regression:** once a bug is fixed, add a test that would have caught it.

## Open question: property-based testing of claude-infra itself (deferred 2026-12-03)

claude-infra prescribes Hypothesis for the projects it serves (the `property` marker, the
fowler-refactoring plugin's property-tester brief, `bootstrap-scientific-project.sh`), but
its own suite has none: `tests/` is example-based pytest, characterization tests and shell
scripts, and `hypothesis` is not a dependency. The operator deferred adding it on
2026-12-03. Revisit when one of these components is next changed substantially, because
each has an input space that examples sample thinly:

- `bin/guard_bash_exfil.py` and `bin/guard_bash_seat.py`: classifiers over arbitrary shell
  command strings. Candidate properties: the verdict is unchanged by quoting, whitespace and
  path spellings that the shell treats as equivalent; a command that is refused stays
  refused when harmless text is appended.
- `hooks/claude-infra-pre-push` (`mandate_scan`, `email_ok`): no string containing a
  denylisted token passes, whatever surrounds it.
- `tools/find.py` and the lookup generators: ranking is invariant to document order;
  generating twice from the same tree gives identical output.
- `claude-plugins/fowler-refactoring/scripts/check_profiles.py`: a profile built from valid
  parts always validates; any single schema violation is always reported.

Speed is not the obstacle. These functions are fast pure Python or are bound by process
start-up, so rewriting test components in Rust would not shorten a property run; if runs
become slow, reach first for Hypothesis profiles (fewer examples locally, more in CI) and
`pytest-xdist`.
