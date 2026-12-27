# Refactoring Standards — Fowler-Discipline TDD

On-demand reference for `~/.claude/CLAUDE.md` § Refactoring Standards.

This file captures the universal schema for any refactor-and-extend
sequence on this machine, as derived from Martin Fowler's *Refactoring*
(2nd ed.) and operationalised under the project's TDD policy. It is
*project-agnostic* — every project that performs a non-trivial refactor
follows this discipline; project-specific playbooks instantiate it.

---

## 1. Three principles that govern every refactor

**P1 — No refactoring step changes externally observable behavior.**
Every refactor commit is preceded by a green test suite that captures the
current behavior, executed against the unrefactored code, and is followed
by the same green test suite executed against the refactored code. The two
green-bar transitions sandwich the refactor; any divergence between them
is a bug introduced by the refactor and must be reverted before
proceeding.

**P2 — Adding new behavior is a separate operation from refactoring.**
Each commit is *either* a refactor (no new behavior) *or* a new-behavior
addition (no refactoring) — never both. When a project requires both,
interleave them across commits in the order: "make the change easy
(refactor), then make the easy change (new behavior)." This is a
commit-granularity discipline, not a wall-clock or branch-granularity
one.

**P3 — The test suite is the architecture.**
- *Characterization tests* pin the current numerical / observable
  behavior of the unrefactored code as a contract.
- *Structural tests* pin invariants the refactor introduces (e.g. "there
  is exactly one site where X happens").
- *Within-feature invariance tests* operationalize correctly-scoped
  theorems about what should *not* change.
- *Cross-variant comparison tests* characterize the new behavior in terms
  of the old.

Together, these tests are the design document. If any of them fails after
the refactor, the design has been violated and the failure is
informative, not noise.

---

## 2. Pre-flight: characterization fixture

Before any code or test changes, select and commit a canonical fixture
that exercises every code path you intend to refactor. The fixture must
include:

- representative inputs for the **happy path**;
- inputs that trigger every **edge case** the refactored code must
  preserve (boundary conditions, masking branches, error paths, schema
  upgrades, etc.);
- the **smallest size** that still covers the above — fixture size is
  the determining constraint on iteration speed during the refactor.

Generate the reference outputs *once*, against the unrefactored code at a
tagged git commit (e.g. `<feature>-v0`), and commit them alongside the
fixture. The tag is referenced by the test harness and serves as the
immutable origin of the contract; it also enables full rollback if the
refactor must be abandoned.

If the fixture is too large the feedback loop is too slow and the refactor
will accumulate commits that cannot easily be re-tested. Target full
fixture-driven test runs in under thirty seconds on a developer machine.

---

## 3. Generic commit schema

The schema below is the canonical sequence a refactor-and-extend project
follows. Not every project needs every step; project-specific playbooks
prune or expand individual commits, but the *order* and the
*single-responsibility-per-commit* rule are invariant.

| # | Commit | Type | Responsibility |
|---|---|---|---|
| 1 | Install characterization tests against current code | refactor-only | Pin existing observable behavior as the contract |
| 2 | Introduce the new abstraction *alongside*, not replacing | refactor-only | Define the new function/enum/class, with old code path unchanged; unit-test the new abstraction matches the inline behavior |
| 3 | Wire the new abstraction in at the existing decision site | refactor-only | Replace the inline code with a default-argumented call; characterization tests must remain green bit-for-bit (within tolerance) |
| 4 | Implement the new behavior branch | new-behavior-only | Replace `NotImplementedError` (or equivalent) with the real implementation; add unit tests for the new branch |
| 5 | Schema / serialization additions if required | mixed allowed only here, with explicit tests | Round-trip tests, legacy-upgrade tests, malformed-input negative tests |
| 6 | Thread the variant through callers | refactor-only | Propagate the new parameter through entry points and CLIs; lower-level kernels remain variant-agnostic by design |
| 7 | Cross-variant / equivalence test suite | new-behavior-only | Within-variant invariance tests AND cross-variant comparison tests as two distinct categories addressing two distinct questions |
| 8 | Documentation and validation report; place a git tag | docs-only | Update in-situ documentation; render the validation report; tag `<feature>-v1` on the merge commit |

Two structural rules apply to this schema:

- **Static-analysis check for the structural invariant** ("exactly one
  site of X") is added in commit 3 and runs in CI from that point on.
- **Lower-level kernels are not touched** when threading a variant
  through. They operate on whatever the caller passes; they have no
  notion of the variant. Verify by code review and by static analysis.

---

## 4. Branching and review discipline

- Each commit above is a separate pull request against the main branch.
  Each PR is reviewed independently and is merged before the next branch
  is opened.
- This is more administrative overhead than a single large PR but
  enforces the single-responsibility scope per commit and preserves the
  option to revert any individual step without disturbing the others.
- The reviewer for each PR confirms **two things explicitly** in the PR
  comment thread before approving: (a) the test suite is green; (b) the
  diff is consistent with the single-responsibility scope of the commit
  (refactoring only, or new behavior only — but not both).
- In a one-developer project, the developer plays the reviewer role on a
  *deliberately deferred re-review at least one day after writing*.
- The load-bearing commits — typically commits 1, 4, and 7 in the schema
  above (contract installation; new-behavior implementation;
  cross-variant test suite) — receive senior review or, in a solo
  project, a second deferred re-review.

---

## 5. Named Fowler refactorings to deploy by default

These are the patterns from *Refactoring* (2nd ed.) that recur in every
strategy-pattern installation; reach for them by name.

**Extract Function** — lift the inline code into a named function.
This is the canonical "give the lump of code a name" move and is a
precondition for every subsequent step.

**Introduce Parameter Object** — often as a small `Enum` carrying the
variant tag. The enum is the parameter object even when it carries one
piece of information, because typo-resistance at the call site and
self-documentation of legal values are worth the small ceremony.

**Replace Type Code with Polymorphism** — *deliberately not always
deployed*. For a one-line decision, an enum-and-function pattern is
preferable to a class hierarchy with two concrete subclasses. The choice
to *not* deploy this pattern is itself a design decision that must be
recorded in the spec.

**Move Function** — when extracted logic belongs in a different module
than where it was first written (e.g. legacy-upgrade logic into a
`*_corrections.py` module rather than inline in the reader). Respect the
project's existing module organization; do not invent new modules
without justification.

**Introduce Assertion** — every assertion in test or production code has
a docstring (or comment) naming the mathematical / structural claim
being tested. Assertions are operationalizations of named invariants,
not anonymous numerical checks.

---

## 6. Risks, diagnosis, and rollback

**Characterization-test failure introduced by an apparently innocuous
refactor** (commit 3 most likely). Diagnose by:
1. bisection of the commit;
2. running the characterization tests under increased verbosity;
3. hand-instrumented computation at a single fixture point if needed.

Rollback to the prior green commit is always available because each
commit is a separate PR.

**Unexpected outcome of a comparison or invariance test in commit 7.**
Both within-variant invariance violations and cross-variant difference
distributions that diverge qualitatively from prediction are
*potentially publishable findings rather than bugs*. The response is to
**halt the refactor and write an analysis note before any further code
change**. The most likely benign cause is floating-point conditioning
near boundary regimes; a more interesting cause would be a gap in the
underlying theory that the empirical measurement reveals.

**Full-rollback contract.** A rollback to the `<feature>-v0` git tag
(placed at the merge commit of commit 1) returns the repository to the
unrefactored state with characterization tests in place. The tag exists
exactly to support this rollback if the refactor must be abandoned.

---

## 7. Effort estimation rule of thumb

Per the eight-commit schema, expect roughly:

- Commit 1: ~1 developer-day (dominated by fixture preparation).
- Commits 2–4: ~½ day each.
- Commit 5 (schema): ~1 day.
- Commit 6 (threading): ~1 day.
- Commit 7 (comparison tests): ~2 days, with reserve for failure
  investigation.
- Commit 8 (docs & validation report): ~3 days.

Total: roughly **ten developer-days** for the implementation portion of
a typical strategy-pattern install with one new variant. Computational
runs of the production corpus are separate from this estimate and are
paced by SLURM queue depth or equivalent infrastructure throughput.
