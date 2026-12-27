---
name: extract-class-safely
description: >
  Split a large module into extracted classes or modules without silently breaking callers.
  Use when performing Extract Class, Move Function or Move Method across module boundaries,
  when a module "changes for more than one reason", or when a facade re-exports symbols that
  tests patch.
---

# Extract class safely

Six hazards. Each is silent — none announces itself as the thing that broke.

## 1 ⛔ A facade is not transparent

A re-export is a **second name for the same object**. Rebinding one does not rebind the other.

A test patching `facade._LEAF_OPS` patches something the evaluator never reads, so the patch
**silently does nothing**. Where the patched value feeds an assertion, the test then fails as
a *different* bug, not as *your patch missed* — that misdirection is the expensive part.
Where the patch only stubs a side effect (a file write, an email, a DB call), **nothing
fails**: the test stays green and the real side effect runs.

⇒ **Assert non-transparency directly**, as a stated contract, so the trap is documented
rather than rediscovered.

⇒ **Retarget every patch of a moved name** to the module whose code now looks it up:
`patch("pkg.new.NAME")`, not `patch("pkg.facade.NAME")`. `public_surface.py` (§3) does not
catch this: the facade still re-exports the name, so the old target resolves and reports
clean. Before the move, list the candidates with `git grep -nw NAME -- tests` for each moved
name and read every `patch` / `setattr` hit, including `patch.object(facade, "NAME")`. If
any hit, the move is a **patch-retarget** step (`refactor` Phase 3, Step types): the move and
the retargeting happen in that one declared step, its test diff is limited to patch-target
strings and import lines, and it is reviewed at Gate 3 and committed as its own commit. Not
as a later test edit, and not by the refactorer in an ordinary step.

⇒ **Every side-effect stub asserts it was reached** (`stub.assert_called()`), so a patch
that misses fails instead of running the real effect. Add these assertions with the pins,
committed before the move: the patch-retarget step may not add them.

## 2 `logging.getLogger(__name__)` derives its channel from where code lives

Moving a function **renames the channel it logs to**, breaking operator log configuration and
any `caplog` binding. Neither fails loudly.

⇒ Every extracted module **keeps the facade's channel explicitly** rather than inheriting a
new one from its new home.

## 3 Build the public-surface net first, by parsing real callers

Run `python ${CLAUDE_PLUGIN_ROOT}/scripts/public_surface.py <path/to/module.py> --roots src
tools scripts tests` **before moving any symbol**. Never a hand-maintained list — that goes stale and then
passes for the wrong reason.

This pays for itself before the first move. Measured: it surfaced **three dangling
references**, one a **live crash** in a diagnostic — `_dataobject_names` never existed, and
the call sat inside a `try/except OSError` that cannot catch `AttributeError`.

⚠️ **Aliases are the whole game.** Those three were spelled `de.<attr>`; a matcher keyed on
the module name alone reports a clean surface. The shipped script resolves aliases and strips
docstrings/comments — verify any replacement does both, or it will report clean and be wrong.

Run it again **after each move**, on the module the symbol left, and on the facade by naming
its `__init__.py`. It follows `from`-imports, module aliases, and the string targets of
`mock.patch("pkg.mod.NAME")` and `monkeypatch.setattr`, so a patch left pointing at the old
home is reported instead of silently patching nothing. Exit 1 is a dangling reference; exit
2 means the audit did not happen (no root scanned, or the module did not parse) and is not a
clean result. Read its `[NOTE]` lines: a root it did not find, a caller it could not parse,
and a caller that star-imports the module were **not checked**. It cannot see names reached
through `importlib`, a module `__getattr__`, or a target string built at run time.

## 4 Banner sections are a map, not an order

Dependency order between seams only appears when you attempt the **second** one.

⇒ **Extract exceptions before anything that raises them**, or each extraction imports the
module it is being extracted from.

⇒ After each move, import each side of the seam **first, in a fresh interpreter**:
`python -c "import pkg.new"` and `python -c "import pkg.mod"`. A cycle often fails in one
order only, and the test suite imports in whichever order it happens to.

## 5 A moved class changes its identity

`cls.__module__` follows the class to its new home. Pickle, joblib caches and any registry
keyed on `f"{cls.__module__}.{cls.__qualname__}"` change format; an old checkout (a deployed
release, an HPC worker) cannot load what the new code writes. The facade re-export hides this
from `isinstance` pins and from `public_surface.py`.

⇒ Before the move, pin `(cls.__module__, cls.__qualname__)` for each class that moves. If
anything persists instances or keys on that string, either set `__module__ = "<old.module>"`
in the class body (the facade's re-export then keeps pickles loadable both ways), or rule the
format change as a behaviour change and land it separately. Pin a pickle written by the
pre-move code and assert it still loads.

## 6 `__all__` governs star-importers

A name moved out and re-exported is dropped from `from facade import *` when the facade's
`__all__` does not list it. `public_surface.py` reports star-importers as `[NOTE] ... NOT
checked`, so this is never caught by it.

⇒ Before the first move, pin the facade's star-export set — `ns = {}; exec("from pkg.mod
import *", ns)` then `sorted(k for k in ns if k != "__builtins__")` — and keep the pin green
after every move.

## Stopping rule — two tests, and the second one is the durable one

✅ **"Stop here" is a valid output of this skill.** Say it plainly, and say which test it
rests on.

**Test 1 — has the Divergent Change gone quiet?** When the reasons that made it *active* have
already been removed by earlier items, the remaining split may be worth less than the next
thing on the list.

⚠️ **Measure this; do not assert it.** Measured 2026-08-21: a stop was recommended on the
grounds that the divergence was *"far less active than the smell list implies"*, and the
module turned out to be **12 days old with 18 commits**, of which **9 of 13** touched exactly
**one** remaining seam. Active *and* localisable — the pattern a split relieves. The
recommendation was right; two of its three supporting facts were false.

⇒ Count commits per seam before claiming quiet. `git log` over the file, boundaries
re-derived **per commit** so a seam that moved is still attributed correctly.

**Test 2 — is the remaining seam the TRUNK?** ⛔ Fowler's Extract Class takes a **subset** of
data and behaviour that has **its own** reason to change. A section that every other section
exists to serve is not a subset; extracting it leaves a facade around a module, which is a
**rename priced as a refactor** — and it pays the facade-non-transparency hazard (§1) across
the module's busiest code.

Measured: the remaining seam was **715 lines, 37% of the module**, and was what the module
*was*. Extracting it would have left a 1200-line facade around a 715-line module.

🔑 **Prefer Test 2 when the two disagree.** Test 1 depends on an activity level that changes
with the next commit; Test 2 depends on the shape of the code. A stop that rests on activity
must be revisited whenever activity moves — and will be, by someone who re-measures and
reaches the opposite conclusion in good faith.

## Record the residual, with a reopen gate

⛔ **"Partial, unlanded" is a status that never terminates** — it stays on every list and is
re-triaged by every reader. A stop is a disposition: say which seams landed, which are
closed and will not be attempted, which are deferred and behind what, and **what would
reopen it** (a line-count threshold, an inverted co-change ratio). A deferral with no gate is
an abandonment.

⚠️ A seam that was **identified, priced and declined** must be recorded as declined, never
omitted — otherwise its absence reads as an oversight and the next reader re-derives it.
