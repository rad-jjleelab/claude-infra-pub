# Pin vocabulary — three kinds of pin, kept lexically distinct

> **Extracted, not composed.** Every form below is taken from
> `tests/test_pin_session_key_ownership.py` and `tests/test_pin_adapter_selection.py`, which
> carry all three in working use. The three-way split exists **because FG-3 fired** — it is
> evidence, not a design. Do not "tidy" it into a symmetry the originals do not have.

Three different things get pinned during a refactor. They differ in **who decided** and in
**whether a flip is allowed**, so they must never share a naming space.

| form | who ruled | what it means | may flip inside a behaviour-preserving commit? |
|---|---|---|---|
| `RULING_<A..E>` — a module-level constant | the **operator** | a ruled defect; the assertions state the **repaired** behaviour | ⛔ **no** — a flip means the step changed behaviour |
| `STRUCTURAL` — a module-level string **prefix** | the **plan** | an end-state pin tracking the refactor's own progress | ✅ **yes, by design** |
| `PROVENANCE` — a **module-docstring block**, *not* a constant | the **implementer** | a judgement call, explicitly open to being overturned | n/a — carries its own revert path |

⚠️ **The third row is not shaped like the first two, and that asymmetry is deliberate.** An
implementer ruling carries **no `RULING_*` constant at all**. It is stated in the module
docstring, in prose, naming the author, the reasoning, and **the commit to revert if it is
overturned** — because that is what makes it cheap to overturn. Giving it a constant would
make it look like the operator's, which is FG-2.

Worked original — `tests/test_pin_adapter_selection.py`:

> ⚠️ **PROVENANCE — two rulings in this branch are the IMPLEMENTER's, not the operator's.**
> […] Both are recorded as such and are **open for the operator to overturn**. Neither is
> encoded as an operator ruling: no `RULING_*` constant carries them, and each states its own
> reasoning in place. If either is overturned, the commit that acted on it is the unit to
> revert (`47d76713` and `8ccf572e`).

## The as-is pin: what a ruled defect does today

A `RULING_*` xfail states the repaired behaviour. On its own it leaves today's behaviour on
that path unpinned, so every ruled defect also has an **as-is pin**: an ordinary passing
test, in the same file, that asserts the current output and cites the ruling by name
(`assert parse("") == -1, RULING_A`). It carries no mark and no vocabulary prefix of its
own; the cited constant is the link, and `scripts/pin_ledger.py` checks it.

| moment | as-is pin | `RULING_*` xfail |
|---|---|---|
| during the refactor | passes; a change on the defective path fails it | xfailed |
| in the repair commit | removed, or inverted to assert the old value is gone | marker dropped, now passes |

`<RULING>_AS_IS_WAIVER = "<why>"` at module level records that today's behaviour cannot be
pinned. It is a statement to the operator, not a convenience.

## A fourth state: a RETIRED ruling constant

A `RULING_*` whose pin has been repaired and removed is **kept, annotated, and left
unreferenced** — the audit trail outlives the pin:

```python
#: ✅ CLOSED at T3 — kept for the audit trail; no pin carries it any more.
RULING_A = (
    "ruled DEFECT 2026-08-19 (a): a GovernedStore selects ZERO records for a file its "
    "own register governs — the live 132-session failure. CLOSED at T3, when identity "
    "comparison moved off strings onto ProductId (§8.2 landing (a))."
)
```

⛔ Do not delete a retired constant to satisfy a lint. Its value is that a reader who finds
the ruling cited in a PR body can still resolve it.

## Why the distinction is load-bearing (FG-3)

A structural end-state assertion was once filed under `RULING_B`. The
contract-vs-fault check then fired **spuriously** — correctly, given the label — and was
talked past. It went on firing, and being overridden, until the override became routine.

⛔ **A check one learns to override is worse than no check**, because it costs attention and
buys nothing, and it trains the reader to dismiss the next true positive from the same
source. Keeping the three names lexically distinct is what stops that.

⇒ `pin-classification` **MUST refuse** to file a structural end-state assertion under a
`RULING_*` constant. That refusal is the skill's own instance of the rule.

## Writing the `reason=` string (FG-2)

The `reason=` is read out of context, next to its siblings, months later.

⚠️ A `reason=` opening *"ruled a defect of the REGEX"*, in a file whose sibling constants
carry **operator** rulings, **will be read as an operator ruling** — whoever actually made
it. Attribution is not decoration.

- Operator ruling → `RULING_<X>: <behaviour>. Ruled <date>.`
- Implementer ruling → a `PROVENANCE` docstring block; name the author and the revert commit.
- Structural → begin with `STRUCTURAL:` and name the step whose completion flips it.

⚠️ **The constant is passed by NAME, not inlined** — `@pytest.mark.xfail(strict=True,
reason=RULING_B)`. That is the whole point of hoisting it: one ruling, one text, many pins.
Any tool reading `reason=` must therefore **resolve a module-level `ast.Name`** — and then
**classify on the cited identifier, not on the resolved value**, because the value need not
repeat the token.

Measured 2026-08-21 on the originating repo: `RULING_B`'s value opens *"ruled DEFECT
2026-08-19 (b): …"* and carries no vocabulary token, so the file that **originated** this
vocabulary scored **1 pin, 0 classified**, while a newer file writing `"RULING_A:
<behaviour>"` inline scored **10 of 10**. ⛔ Gate 4 is entered only when the ledger holds a
`RULING_*` DEFECT pin, so a ruling hoisted to a named constant — which this document
*prescribes* — failed the check for following the rule.

## Counting pins — marks are not instances

⛔ **Never count pins with `grep`.** Two independent reasons, both measured:

1. A `@pytest.mark.xfail(...)` spanning several lines is not matched by a single-line
   pattern.
2. A `@parametrize`d pin is **one mark and many instances**. Measured: a file with **3**
   `xfail(strict=True)` decorators — two parametrized over an 8-case list — produced
   **17** xfailing instances. A `grep` for `strict=True` returned 4, one of which was the
   module docstring.

⇒ Marks come from `scripts/pin_ledger.py`, which reads every form of the mark (decorator,
class decorator, `pytest.param(marks=...)`, `pytestmark`, a mark bound to a name); instances
come from `pytest --collect-only` or the bar. **Prose quoting a pin count MUST say which of the two it means**, or it will be read as
whichever one the reader can measure — and then judged wrong.

## Inversion candidates

A pin characterizing something the plan intends to **remove** is not a defect pin. On
landing it is **inverted** to assert the absence, so a regression fails loudly instead of
accumulating quietly. Mark such pins at creation; deciding later means re-deriving intent
that was obvious at the time.

⚠️ An inversion is **not** a silent rewrite. Measured: two pins that had recorded a
divergence *as though it were contract* were inverted rather than deleted — each flagged in
the PR body as "one revert if read differently", so the judgement stays visible and cheap to
reverse.
