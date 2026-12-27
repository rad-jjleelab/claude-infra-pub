---
name: refactor-journal
description: >
  Write or update a living architecture-evolution document for a refactoring arc. Use when
  asked to document why a subsystem is shaped the way it is, to record an operator ruling as
  binding direction, or to correct a claim in an existing design document.
---

# Refactoring journal

The document genre. A journal is not a changelog: it records *why the subsystem is shaped
this way*, and what the discipline caught.

## Measure, do not argue

Every claim of fact carries **the date it was measured and the command or test that measured
it**. Where a document argues from source, say so — then execute it and report whether it
reproduces.

## Correct in place, visibly

⛔ A superseded claim gets a **dated ⚠️ correction beside the original**, never a silent edit.

The rationale, which belongs in the document itself: *a reader who checks a claim, finds it
false, and discards the surrounding argument is behaving correctly.* Silent deletion protects
the document's appearance at the cost of its credibility.

The journal is committed, and its history is the check, **commit by commit**:
`git log -p --format=%h <base>..<head> -- <journal>` shows, in every commit's diff, no `-`
line other than the `---` header. A correction is new text beside the original, which stays.
A removed or rewritten line is a silent edit, and the adherence audit reports it. Comparing
only the end points (`git diff <base>..<head>`) is not the check: a line added and then
rewritten inside the range never shows there. Never amend, squash or rebase a commit that
touched the journal before the audit has read the range. **Limit, stated:** history is the only record, so a rewrite squashed,
amended or rebased away before the audit reads `<head>` leaves no trace; this rule cannot
see it.

## Separate assess from decide

Sections that **assess** are advisory. A section recording **operator preferences is binding
direction**, and must say so in those words. A reader must never have to infer which kind of
section they are in.

⛔ **An operator ruling is quoted verbatim, never paraphrased**, with its date and source
(the message, PR comment or ruling constant it came from). A ruling that cannot be quoted
from a source is not a ruling: record it as the implementer's judgement, in the `PROVENANCE`
form of `reference/pin-vocabulary.md` (author, rationale, named revert commit), and leave it
outside the binding section.

## "Secondary" does not mean free

A deferred decision gets its landing options **enumerated with their costs**, and **the gate
at which the answer must be recorded**. A deferral with no gate is an abandonment.

## Record what the discipline caught

Not only what was built. The value of the pins is most legible at the moment three of them
fire at once — write that down when it happens, because it is unreconstructable later.

## Lock claims that cannot be re-verified

When the compared-against path no longer exists, a **forward-locking test with literal
assertions** replaces the lost evidence. Prose asserting a vanished comparison is not
evidence; it is a memory.
