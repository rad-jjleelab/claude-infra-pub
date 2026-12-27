# Smell catalogue — six categories of Fowler smells and their named moves

Migrated verbatim 2026-08-20 from the `smell-detector` agent, which this catalogue and the
`smell-detect` skill replace. The agent file has since been deleted from claude-infra; git
history keeps it.

Extended 2026-12-03 to cover all 24 smells of *Refactoring*, 2nd edition: seven were added
(Mysterious Name, Global Data, Mutable Data, Loops, Temporary Field, Data Class, Comments)
and the second-edition names were added to the entries that already covered them, first
where the two editions differ, since an entry's first name is its slug. Two entries are **not** among the 24 and are kept as extras: Parallel Inheritance
Hierarchies (first edition only) and Dead Code (a refactoring in the second edition, *Remove
Dead Code*, not a smell).

Refactorings are named as in the second edition. Where the first edition used another name,
it follows in brackets once, e.g. *Move Function* [Move Method]; treat the two as one move.

Consumed by the `smell-detect` skill. Kept as a separate reference rather than inlined into
`SKILL.md` so that adding a smell is a data edit, not a skill edit — the same
extension-point discipline the plugin applies to domain profiles.

An entry's slug is its first name in kebab-case, unless a `Slugs:` line under it lists its
slugs; `scripts/findings_log.py` reads the headings and `Slugs:` lines, so a renamed heading
is a renamed slug.

An edit here is checked against the seeded corpus before it lands:
`${CLAUDE_PLUGIN_ROOT}/reference/smell-eval.md`.

⚠️ **A category is not a verdict.** The profile's *Not smells — intentional design* list is
consulted **before** anything here is reported; a construct named there is by definition not
a finding, however well it matches a category below.

⚠️ **`Not a finding:` lines are conditional.** One applies only when every condition it
states holds, including its `unless` clause; `smell-detect` lists each construct it exempts
this way in its report, with the conditions it checked.

## Smell Catalog

Analyze for these smells, grouped by category:

### Bloaters
- **Long Function / Long Method**: Function body has more code lines than the
  `function_lines` threshold, or requires scrolling to comprehend. `scripts/smell_metrics.py`
  defines what counts as a code line and holds the default; a profile may override it.
  Refactorings: Extract Function, Replace Temp with Query, Introduce Parameter Object,
  Decompose Conditional.
- **Large Class**: Class has too many fields, methods, or lines of code, indicating
  multiple responsibilities. Measured by `class_methods` and `class_lines` in
  `scripts/smell_metrics.py`. Refactorings: Extract Class, Extract Superclass, Replace Type
  Code with Subclasses [Extract Subclass].
- **Long Parameter List**: Function takes more parameters than the `parameters` threshold:
  positional plus keyword-only, not counting a first `self`/`cls`, `*args` or `**kwargs`
  (defined, with its default, in `scripts/smell_metrics.py`).
  Refactorings: Replace Parameter with Query, Introduce Parameter Object, Combine
  Functions into Class.
- **Data Clumps**: The same group of variables appears together in multiple places.
  Refactorings: Extract Class, Introduce Parameter Object.
- **Primitive Obsession**: Overuse of primitives instead of small objects (e.g., using
  a string for a file path, an int for a temperature).
  Refactorings: Replace Primitive with Object, Replace Type Code with Subclasses,
  Replace Conditional with Polymorphism.

### Object-Orientation Abusers
- **Repeated Switches / Switch Statements / Long Conditionals**: Complex conditional logic
  that selects behavior based on type or state, especially the same selection repeated in
  more than one place. Report the *selection* and the *ownership* separately
  (`smell-detect` reporting rule 1).
  Refactorings: Replace Conditional with Polymorphism, Replace Type Code with
  Subclasses, Introduce Special Case.
  Slugs: `repeated-switches-selection`, `repeated-switches-ownership`.
- **Parallel Inheritance Hierarchies**: Every time you subclass one hierarchy, you must
  subclass another.
  Refactorings: Move Function [Move Method], Move Field to collapse one hierarchy into the
  other — only when the two mirror each other class for class. When they overlap on one
  method, that is an ownership finding, cured by Move Function / Remove Middle Man, not by
  a collapse (`smell-detect` reporting rule 1).
- **Temporary Field**: A field that is set and meaningful only in some circumstances
  (during one algorithm, in one mode) and is empty or stale the rest of the time.
  Refactorings: Extract Class, Move Function, Introduce Special Case.
- **Refused Bequest**: A subclass uses only a fraction of inherited methods/fields.
  Refactorings: Replace Subclass with Delegate, Push Down Method, Push Down Field.
- **Alternative Classes with Different Interfaces**: Two classes do similar things but
  have different method signatures.
  Refactorings: Change Function Declaration [Rename Method], Move Function, Extract
  Superclass.

### Change Preventers
- **Divergent Change**: One class is commonly changed for multiple different reasons.
  Refactorings: Extract Class, Split Phase.
- **Shotgun Surgery**: A single logical change requires editing many classes.
  Refactorings: Move Function, Move Field, Combine Functions into Class, Inline Function,
  Inline Class.
- **Feature Envy**: A method accesses data from another object more than its own.
  Refactorings: Move Function, Extract Function.

### Dispensables
- **Lazy Element / Lazy Class / Freeloader**: A class or function that does too little to justify its existence.
  Refactorings: Inline Class, Inline Function, Collapse Hierarchy.
- **Speculative Generality**: Abstract classes, interfaces, or parameters that exist
  only for imagined future use cases. An abstraction with zero production callers is one
  (`smell-detect` reporting rule 2, which also lists the public-API checks).
  Refactorings: Collapse Hierarchy, Inline Function, Inline Class, Remove Dead Code.
  Slugs: `speculative-generality`, `zero-production-callers`.
- **Dead Code** (extra; not one of the 24): Unreachable code, unused variables, unused
  parameters, unused imports.
  Refactorings: Remove Dead Code.
- **Duplicated Code**: Identical or near-identical code in multiple locations.
  Refactorings: Extract Function, Slide Statements, Pull Up Method.
- **Data Class**: A class with fields and accessors and no behaviour, while the logic
  that operates on those fields lives in its clients.
  Refactorings: Encapsulate Record, Remove Setting Method, Move Function, Extract
  Function.
  Not a finding: an immutable record that carries a result between phases (a frozen
  dataclass, a named tuple returned by one stage and read by the next) — unless logic
  that validates or derives from its fields is repeated in two or more clients; that
  repetition is the finding.
- **Comments**: A comment that compensates for code which does not explain itself: it
  restates a block, labels a section of a long function, or states an assumption the
  code does not check.
  Refactorings: Extract Function, Change Function Declaration, Introduce Assertion.
  Not a finding: docstrings, and comments that say *why* (a ruling, a measured value, a
  rejected alternative) — unless the comment asserts a condition the code relies on and
  does not check ("x is never None here"); that is a finding whatever else it says.

### Couplers
- **Message Chains**: A client asks one object for another, then asks that object for
  yet another (a.getB().getC().getD()).
  Refactorings: Hide Delegate, Extract Function, Move Function.
- **Middle Man**: A class that delegates almost all its work to another class.
  Refactorings: Remove Middle Man, Inline Function, Replace Superclass with Delegate.
- **Insider Trading / Inappropriate Intimacy**: Two classes access each other's internal details
  excessively.
  Refactorings: Move Function, Move Field, Extract Class, Hide Delegate,
  Replace Subclass with Delegate.

### Names, State and Iteration
The second-edition smells that fit none of the five categories above.
- **Mysterious Name**: A function, variable, field or module whose name does not say
  what it does or holds, so a reader must open it to find out.
  Refactorings: Change Function Declaration, Rename Variable, Rename Field.
  Not a finding: a name that breaks only house style (case, length, prefix), which is the
  linter's job — unless the name misleads or hides a structural fact (it no longer matches
  the behaviour, or one name is used for two things).
- **Global Data**: Module-level variables, class attributes or singletons that any code
  can read and modify, so no caller can know who changed a value.
  Refactorings: Encapsulate Variable.
  Not a finding: a module-level constant that is never reassigned or mutated — checked
  repo-wide, not only in its own module: search every use of the name for assignment,
  item or attribute assignment, and mutating calls (`.append`, `.update`, `.pop`, …). A
  mutable container (dict, list, set) passes only if that search is clean.
- **Mutable Data**: Data updated in place where another holder of the same reference
  still expects the old value: an argument modified by the function it was passed to, an
  array changed through a view, a variable reassigned to mean something new, a stored
  field that could be computed.
  Refactorings: Encapsulate Variable, Split Variable, Slide Statements, Extract
  Function, Separate Query from Modifier, Remove Setting Method, Replace Derived
  Variable with Query, Combine Functions into Class, Combine Functions into Transform,
  Change Reference to Value.
- **Loops**: An explicit loop that filters, maps or accumulates, where a pipeline would
  state the operation directly. In array code this includes a Python loop over array
  elements that a vectorised expression would replace.
  Refactorings: Replace Loop with Pipeline, Extract Function, Split Loop.


## Reporting rules

Not kept here. The single authoritative list — report shape, stable finding ids, severity
scale, and the measured rules (Repeated Switches as two findings; zero-production-caller
abstractions) — is `skills/smell-detect/SKILL.md`, § *Report shape* and § *Reporting
rules*. A copy here would drift from it.
