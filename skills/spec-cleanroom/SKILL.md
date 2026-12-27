---
name: spec-cleanroom
description: >
  Re-engineer a long, layered specification into Cleanroom form (Linger 1994): a hierarchy of
  box-structured functional specifications (black box, state box, clear box), a usage
  specification that tests are sampled from, an increment plan, and a certification record.
  Think of it as decompiling or de-obfuscating a spec: recover the function the document actually
  defines, restate it in a structure that prevents defects, and verify the restatement is
  functionally equivalent to the original. Token reduction follows from the structure; it is
  not the goal. Callable as `/spec-cleanroom <spec path> [--versions sha1,sha2,...]
  [--stage survey|structure|verify|certify]`. Trigger when the operator says a spec "has grown
  enormous", "consumes excessive context", is "obfuscated", or asks to clean up, consolidate,
  decompile or restructure a spec, or to put a spec under cleanroom engineering. Runs
  multi-agent (the operator's standing orchestration authorization covers it) in a normal
  permission-gated session; no destructive git. Status: DRAFT 2026-11-10, revised the same day
  after a first exercise on idif2026 `specs/SPEC_phi_broker.md` (see "First exercise").
---

# spec-cleanroom

## Why

A spec edited by many agent sessions degrades the way craft-built code does. Each session
appends: an amendment beside the sentence it changes, a provisional marker, a verification log,
a build narrative, another open question. The result is a document whose function can only be
recovered by reading all of it, and every later session pays that cost. Removing the residue
helps a little (first exercise: 457 KB to 361 KB) and does not last, because the structure that
let the residue accumulate is unchanged.

Cleanroom software engineering replaces defect removal with defect prevention: specify
formally, build in increments, verify correctness before first execution, and certify quality
statistically. This skill applies that process to the specification itself and leaves the spec
in a form that the same process can then implement.

Sources: R. C. Linger, "Cleanroom Process Model", IEEE Software, March 1994 (the project's
`refs/` copy); Mills, Linger and Hevner on box structures; the Cleanroom article on Wikipedia;
G. Huntley, "Yes, Claude Code can decompile itself. Here's the source code." (ghuntley.com,
2025-03-01).
The Cobol Structuring Facility in Linger's paper is the direct precedent: it transformed
unstructured programs into functionally equivalent structured ones, and its acceptance test was
that every program behaved identically before and after.

## Decompilation as the working method

G. Huntley, "Yes, Claude Code can decompile itself" (2025), shows the mechanics this skill
borrows: a model can turn a 5 MB minified bundle, far larger than its context, into readable
structure by working in three moves. The article offers no check that the result is faithful
("we won't know how accurate it is"); Cleanroom verification and certification supply that.

1. **Specification library first.** Before rewriting anything, state what the artefact does as
   a library of feature specifications, and print the directory layout of the result.
2. **One file per domain.** The output is split into separate files per domain, so no later
   reader needs the whole. For a spec this means a library: an index holding the charter,
   usage hierarchy, increment plan and registers, and one file per box. A session loads the
   index and the boxes it is working on.
3. **Gap loop until dry.** Repeat one instruction: compare the library, the output so far and
   the source, and add whatever the source has that the output lacks. Stop when a full pass
   adds nothing. This is the completeness condition run as a loop, and it is how a source larger
   than context gets covered.

The implemented code and its tests are a second source to decompile from. Where the spec text
and the code disagree about a behaviour, that is a finding for the operator, not a choice for
the writer.

## Principles, in order of weight

1. **Formal structure.** The spec is a usage hierarchy of boxes. Each box has three forms with
   identical external behaviour:
   - **Black box**: a table. Each row gives a stimulus, a condition on stimulus history, and the
     required response. It covers every circumstance of use, including erroneous and unexpected
     stimuli, and names no internals.
   - **State box**: the data that must be retained between stimuli to produce that behaviour
     (closed vocabularies, switches and defaults, registries, versions, counters).
   - **Clear box**: the procedure, stated only where the spec must prescribe one (a formula, an
     ordering, an invariant such as decay correction). Otherwise it is one pointer to the module
     that implements the state box.
2. **Referential transparency.** A box's text is sufficient to define its refinement without
   reading any other box's implementation. Each rule is stated once, in the box that owns it;
   every other mention is a reference by id. A rule stated twice is a defect, because the two
   copies will drift.
3. **Incremental development.** Acceptance criteria are increments that accumulate into the
   system, highest level first, so later increments are constrained by ones already executing.
   An increment names the boxes it realises, and carries two separate states: verified
   (correctness argued against the black box before first execution) and certified (statistical
   test result).
4. **Statistical quality control.** The spec carries a usage specification: the classes of
   stimuli with their expected frequencies, plus alternate distributions for rare
   high-consequence use. Tests are sampled from it, mechanically and with a seed. Quality is a
   measured number with a confidence, never a count of tests that passed.
5. **Defect prevention.** A defect found in verification or certification returns the box to
   design. It is never patched in place with an explanatory layer. All defects are counted from
   first execution; there is no private debugging.

History, provenance and argument are not specification. Git holds the history; registers and
evidence files hold the rest (see "What moves out").

## Target form of the document

| Part | Content |
|---|---|
| Charter | Purpose, scope, authority, glossary. One paragraph each. |
| Usage hierarchy | The boxes, and which box uses which. One table or diagram. |
| Boxes | Per box: black-box table, state, clear-box procedure or module pointer, the correctness conditions a verifier checks. |
| Usage specification | Stimulus classes and probabilities; high-consequence alternate distributions; the seedable generator that samples them. |
| Increment plan | One row per acceptance criterion: boxes realised, depends on, verified, certified, evidence pointer. |
| Certification record | Per increment: sample size, failures, the resulting bound and confidence. Numbers only. |
| Registers | Rulings and open questions, one line each (see below). |

Rules for the form:

- The document is a library, not one file: `specs/<name>/README.md` (charter, usage hierarchy,
  increment plan, registers) and `specs/<name>/<box>.md` per box. The original path keeps a
  short stub pointing at the library while consumers still read it.

- Normative content lives in tables and closed lists that a parser can read. If code or tests
  already parse a table from the spec, that table is part of the formal structure: keep it
  byte-stable and extend the parser rather than describing the table in prose.
- An undecided point is not prose. It is a black-box row whose response is the default in force,
  marked with the open-question id. The spec stays total while the question is open.
- Section numbers that other documents cite are kept, or a one-time map from old to new numbers
  is committed with the restructure.

## What the substance of the original must still supply

The first draft of this skill treated the following as text to preserve. They are requirements
on the boxes instead: their substance survives, their original wording need not.

- **Operator rulings** become black-box rows or state values. Each carries the ruling id. The
  verbatim text, date and provenance live in a rulings register file beside the spec
  (`<spec>_rulings.md`), append-only, never paraphrased there. A workflow that needs the exact
  words reads the register, not a recollection.
- **Open questions** are a register of one line each: id, question, default in force, the row
  that carries it. A reading that an agent adopted while building is a default, not a new
  question; raise a question only when two defensible defaults lead to different responses.
- **Gate and check rules** are black-box rows: stimulus class, condition, response (pass, refuse
  with reason name, could not run).
- **Closed vocabularies and pinned counts** are state.
- **Risks and known limits** are rows too: a limit is a stimulus class whose response is
  explicitly "not detected" or "refused"; a risk names the box it threatens.
- **Acceptance criteria** are increments. Their oracle is the set of black-box rows they
  realise plus the sampling plan; a prose oracle that repeats those rows is deleted.

## What moves out

| Material | Destination |
|---|---|
| Amendment layers, review ids, round logs, fixer and build narratives | `docs/evidence/<spec>_revision_log.md`, with commit shas |
| Verbatim rulings | `<spec>_rulings.md` register |
| Answered questions' options and recommendations | the revision log; the ruling stays in the register |
| How the code implements a rule, symbol listings | nowhere; the code is the record |
| Rationale longer than one sentence | `docs/DESIGN_DECISIONS.md` or the project's equivalent |

## Procedure

Stages are separate runs; read each result before starting the next. Long waits are not
workflow stages.

0. **Freeze and measure.** Nothing else edits the file. Record the starting sha, bytes, bytes
   per section, and the consumers of the spec text (tests and source that parse it, found by
   grep). Run those consumers once for a baseline.

1. **Survey (decompile).** Recover what the document actually defines.
   - Mechanical: a script extracts ids, tables, vocabularies, quoted rulings and pinned counts,
     and compares two versions of the spec. Write it once per project and keep it.
   - Analytical: readers per section list the stimulus classes, responses, retained state and
     prescribed procedures they find, each with the lines it came from, and list every rule
     stated in more than one place and every pair of statements that conflict.
   The product is a box inventory: the proposed usage hierarchy, and for each box the source
   lines that feed it. Conflicts and gaps go to the operator before any rewriting; a box
   structure usually exposes omissions that prose hid, and those are findings, not things to
   fill in.

2. **Structure.** One writer per box, working from the inventory and the source lines, writes
   the black box first, then the state, then the clear box or pointer. A writer changes no
   behaviour and resolves no conflict. Rows it cannot source are not written. Material from
   "What moves out" goes to its destination file in the same step. Then run the gap loop: a
   reader per source section lists anything the source states that no box carries, the owning
   writer adds it, and the loop ends when a full pass over every section adds nothing.

3. **Verify equivalence.** This is correctness verification, done before anything executes
   against the new text. The verifiers are independent of the writers and see only an old
   version and the new one. The correctness conditions are finite and are checked per box:
   - completeness: every stimulus class the old text answers has a row;
   - consistency: each row's response is the response the old text gives;
   - closure: no row, state value or procedure lacks a source in the old text;
   - transparency: no rule appears in two boxes; every reference resolves.
   Check against several git versions, because a rule can be lost in an earlier layer and the
   loss copied forward. High-consequence strata (rulings, refusal rules, invariants a wrong
   number would silently violate) are checked by census. The remainder may be sampled, with the
   sample size and the resulting bound stated. Verification is by agreement of independent
   verifiers; a condition one verifier rejects is a defect.

4. **Certify.** Run the spec's consumers and the usage-sampled tests against the new text.
   Behaviour must be identical to the baseline. For sampled tests report the bound, not the
   pass count: with zero failures in N independent usage-sampled trials, the failure probability
   per use is at most 1 - (1 - C)^(1/N) at confidence C (about 3/N at 95%).

5. **Quality control on the transformation itself.** Count defects per box from stages 3 and 4.
   A box with a defect in a high-consequence stratum, or more than a small agreed number
   elsewhere, goes back to stage 2 and is rewritten from its inventory. It is not patched
   finding by finding. If many boxes fail, the inventory was wrong: return to stage 1.

6. **Commit** the spec, registers, revision log and regenerated lookup tables together, with the
   sizes, the versions verified against, the defect counts and the certification numbers in the
   body. Add the standing rule to the charter: the document states current behaviour only; an
   edit replaces the row it changes; history is in git; evidence is in `docs/evidence/`.

## Keeping it clean afterwards

- New work enters as a row, a state value or an increment. A session that needs to explain
  itself writes to the evidence file.
- `spec-implement` builds one increment at a time against the black box, verifies before first
  execution, and records the certification numbers in the increment plan.
- Treat size per box as a control chart. A box that grows past its limit without gaining rows is
  accumulating residue; restructure that box alone.

## Guard rails

- Never run while another workflow may edit the file; never `--no-verify`.
- The rulings register is append-only and verbatim. Relaying a ruling into a workflow contract
  means copying it from the register with its provenance.
- A verifier never receives a writer's summary.
- A lost or altered behaviour is restored and re-verified, not argued away.
- Absent is not passing: an agent that did not run, a section that was not covered and a
  stratum that was not sampled are each reported as such, never as clean.
- If tests parse the spec, changing a parsed table is a behaviour change to the code and needs
  its own commit and its own tests, separate from the restructure.

## First exercise (2026-11-10, idif2026 `specs/SPEC_phi_broker.md`)

Run under the earlier residue-removal draft of this skill. Measured results worth keeping:

- Removing residue alone took 457 KB to 390 KB; removing build narratives and symbol listings
  from the acceptance criteria took it to 361 KB. The target was 120 KB. What remained was
  current content, much of it adopted readings restated in three places (the gate section, the
  open question, the acceptance criterion). Only restructuring removes that.
- Per-section writers cannot cut duplication, because each must assume the other sections keep
  their copy. Ownership has to be decided in the inventory, before writing.
- Tests and source parsed the spec text in about fifty places, including line-break positions.
  Find the consumers before writing, and hand every writer the list.
- A whole-file verifier cannot hold a 450 KB original and a 360 KB rewrite. Verify per section,
  and say which sections each verifier covered.
- An invariant extractor and comparator took one cheap agent to write and caught regressions
  immediately. Its "quoted text" heuristic produced false positives on commentary between
  quotations; classify by kind before acting on its report.

Stage 1 (survey) on the same spec, same day:

- 13 section readers, a code map, one architect and one critic produced a 21-box inventory with
  an estimated library of about 206 KB (from 368 KB), 34 conflicts and 16 gaps.
- The ownership map failed its critic three times for one reason: text that is a side of an
  unsettled conflict was listed as a copy to be replaced by a reference, which would settle the
  conflict silently. Settle conflicts with the operator before building the ownership map, or
  build the map only over rules that no conflict touches. Patching the map finding by finding
  did not converge, which is the stage-5 rule applied to the survey itself.
- The first inventory misstated the trust boundary (it missed two paths from the protected
  zone). Have the critic enumerate every path across a boundary from the text, not from the
  architect's diagram.
- Text that code parses can also be a conflict side or a restatement. It stays byte-stable
  regardless; mark it so in the inventory before any ownership is assigned.

## Open items

- The usage-specification format (stimulus classes, weights, generator) is not yet fixed;
  settle it on the first spec that is restructured, and prefer a form the existing seeded
  generators and property tests can consume.
- Defect thresholds for stage 5 are placeholders until two or three runs give a baseline rate.
- Decide whether `docs/` files (handoffs, briefs) get a lighter variant of this treatment.
- Measure tokens with the model's tokenizer rather than bytes divided by four.
