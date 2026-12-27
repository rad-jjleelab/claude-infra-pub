---
name: refactor-adherence-audit
description: >
  Audit a completed refactoring step against the discipline it claimed to follow. Use at a
  landing gate, before merging a refactor PR, or when asked "did we actually follow the
  process". Produces a held/violated list, foot-gun entries, and explicit dispositions.
---

# Adherence audit

## Who runs it, on what

⛔ **A fresh subagent that did not perform the step runs the audit.** Not the refactoring
agent, not a fork of its context: the orchestrator launches it with `Agent` / `Task`
(`subagent_type: general-purpose`, explicit `model`), as `refactor`'s Landing gate states.
Give it only:

- the commit range (`<base>..<head>`) and the `<feature>-v0` tag;
- the artefacts: the `pin_ledger.py` output, the per-step `--junitxml` reports
  (`step-<n>-before.xml` / `step-<n>-after.xml`, and the repair reports with their recorded
  `Δ̂`), the gate rulings as recorded (`gates.md`), each pinner brief as sent with its
  files-opened list, the `pin_mutation_probe.py` reports, and the journal's path;
- this skill and `reference/refactoring-standards.md`.

It never receives the session's own summary of what it did. A claim the session made is a
thing to check, not evidence.

**Limit, stated:** nothing here can prove the auditor saw no session context. The
orchestrator's prompt to it is the only control; quote that prompt in the audit header.

## Evidence: every row cites a command and its result

A rule goes under **Held** only with the command that checked it and its exit status or
output. No evidence, no Held: a rule that could not be checked goes under **Unverified**,
never Held.

| rule | check |
|---|---|
| bar green before and after every commit (P1) | `scripts/bar_report.py --check -- pytest ...` at each commit in the range: exit 0 |
| bar reported as `N passed / M xfailed / K XPASS` | the recorded bar line matches `bar_report.py` output at that commit |
| step changed no outcome | for each committed step *n*: `scripts/bar_compare.py step-<n>-before.xml step-<n>-after.xml`: exit 0 |
| pin ledger complete (strict, vocabulary, as-is pin or waiver) | `scripts/pin_ledger.py <tests>`: exit 0 |
| pins bite | each `pin_mutation_probe.py` report ends `result: PASS`, or every finding and unprobed symbol left has the operator's acceptance in `gates.md` |
| pins committed before the step they check | `git log --format='%h %s' <range> -- <tests>`: every pin commit precedes the step |
| a refactoring step touches no test file | `git diff --name-only <c>^ <c> -- <tests>` is empty for each refactoring commit, except a commit whose subject says `patch-retarget` |
| a patch-retarget commit changed only patch targets and imports | `git diff -U0 <c>^ <c> -- <tests>`: every `-`/`+` line is an import line, or a `-` line that becomes its paired `+` line under the replacements declared in `gates.md` for that step |
| no pin edited during the step it checks | the two rows above, plus `bar_compare.py` shows no pin changed outcome |
| refactor and new behaviour / repair in separate commits (P2) | `git log --format='%h %s' <range>`: each commit has one type; a `refactor:` commit's diff adds no behaviour (`bar_compare.py` exit 0 with no `--expect`) |
| one repair per commit | one `RULING_*` constant per `fix:` commit: `git show <c> -- <tests>` touches the pins of exactly one ruling; and `bar_compare.py repair-<RULING>-before.xml repair-<RULING>-after.xml --expect <id>=<outcome> ...`, with one `--expect` per flipping element of that commit's recorded `Δ̂` (the repaired pin `=passed`, a removed as-is pin `=missing`, any further flips of the same fault; an as-is pin inverted in place is no flip and is not passed), exits 0 |
| characterization fixture committed at the v0 tag | `git tag --list '<feature>-v0'` non-empty and `git merge-base --is-ancestor <feature>-v0 <head>` |
| public surface unchanged by a move | `scripts/public_surface.py <module> --roots ... --source-from-git <base>` vs the same at `<head>` |
| one smell per step | the commit subjects in `git log` name one smell each; judgement, say so |
| gate answered after it was presented; no commit across an open gate | each commit in the range appears in `gates.md` after the answer it follows; a pin, step or repair commit with no gate entry is a violation. The entries are the orchestrator's own record: judgement, say so |
| Gate 2 ruling recorded with rationale | the ledger's `RULING_*` constants each carry a rationale string |
| pinner prompts were plan-blind (reduced, not proven) | the pinner brief as sent names no smell, T-number, finding key or end state; its files-opened list names no plan artefact or existing test file; the `pin-classification` P2 step 3 greps print nothing on the new pin file. A missing brief or list is **Unverified** |
| findings log opened only after the last pins (when the session recorded one) | the run whose `run_id` `gates.md` notes (`<run_id>.jsonl` in the findings log) has a run record `utc` later than the committer date of the last pin commit (`git log -1 --format=%cI <c>`), and the held Gate 1 entry in `gates.md` follows that commit |
| briefs name neither the findings log nor the session directory | no pinner or property-tester brief as sent contains `fowler-refactoring/findings`, the value of `FOWLER_FINDINGS_DIR`, or the session directory's path |
| operator rulings quoted verbatim with date and source | each binding ruling in the journal quotes a source the auditor can open; one that does not is a violation |
| journal corrected in place, never silently edited | `git log -p --format=%h <base>..<head> -- <journal>`: no commit's diff has a `-` line other than its `---` header. Limit: a rewrite squashed or rebased away before `<head>` leaves no trace |
| one-site static check at the variant-dispatch commit | the grep or analysis the commit cites; none cited is a violation |

## Output shape — four sections, always

1. **Held.** Each rule checked, with its command and result.
2. **Unverified.** Each rule that could not be checked, and what artefact was missing.
3. **Violated.** Named `FG-n` so they are referenceable later. A violation without a name
   cannot be cited in the next audit.
4. **Dispositions.** What happens to each `FG-n`.

⛔ **An audit without a dispositions section is not finished.** A later reader must never have
to reconstruct which items were left open.

⛔ **The auditor proposes a disposition; the operator sets it.** Every `FG-n` is open until the
operator records a disposition at the landing gate. **An open `FG-n` blocks landing.** The
auditor never marks a ruling "confirmed": a ruling is confirmed only if the operator's words
are quoted with date and source.

## Disposition: test revision, or prose only?

For each foot-gun, propose deliberately; the operator decides.

⚠️ **A foot-gun answered only by prose is a foot-gun that recurs.** Prose does not fail a
build.

⚠️ **But writing a test to encode a ruling the operator has not confirmed makes it HARDER to
overturn, not easier.** An unconfirmed ruling gets **provenance and a named revert commit**,
not a test. Encoding an unconfirmed judgement as a green test converts a reversible opinion
into infrastructure.

| situation | disposition |
|---|---|
| confirmed ruling, recurrence likely | test revision |
| confirmed ruling, one-off | prose + journal entry |
| **un**confirmed ruling | `PROVENANCE` block + named revert commit — **never** a test |

## Attribute the constraint, THEN surface the conflict

⚠️ **Correction 2026-08-21.** This section previously read: *"Measured (FG-1): a
session-level instruction and a project-level discipline could not both be satisfied. The
implementer chose one and said nothing."* **That is not what FG-1 measured**, and shipping
it as tooling generalised the wrong half.

What actually happened: there was **no session-level instruction**. The restriction was a
line in the **assistant's own harness prompt** that the implementer attributed to the
operator — and it ran *against* a recorded operator preference pointing the other way. The
conflict was manufactured, then reported in good faith, then believed for four PRs.

⇒ **Two rules, in this order.**

1. ⛔ **Attribute the constraint before you obey it.** Whose rule is it — the operator's, the
   project's, or the harness's? Where is it written? A harness constraint promoted to an
   operator instruction produces a conflict that does not exist, and the reasoning from it
   is impeccable.
2. **Then, if it really does conflict: surface it.** Report the conflict, state which was
   followed, and say why — then let the operator adjudicate. **The silence is an error, but
   it is the second error.** Rule 2 without rule 1 fires on conflicts that are not there.

## What counts as a violation

Not only broken rules. Every row of the evidence table above that fails is a violation. Also:
a claimed dependency with no stated reason; a `RULING_*` DEFECT with neither an as-is pin nor
a waiver; a step accepted without `bar_compare.py` agreeing; an `Unverified` rule the session
claimed as kept. The table is not exhaustive: a rule the standards state and the table omits
is still checked, and the omission noted.
