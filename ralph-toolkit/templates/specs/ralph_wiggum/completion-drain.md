---
title: "Completion-Drain — Programmatic Stop on Spec Completion"
description: >
  Protocol by which a Ralph Wiggum supervisor decides to stop looping
  when the autonomous work it is driving has no remaining items. The
  primary signal is a drain marker file that the Claude CLI writes at
  the end of an iteration in which it concludes that no further work
  exists in the IMPLEMENTATION_PLAN or any spec it transitively depends
  on. A secondary fail-safe parses the IMPLEMENTATION_PLAN's YAML
  frontmatter and halts when ``completion: complete`` is observed for
  two consecutive iterations. Both paths drain cleanly — the current
  iteration always completes before the supervisor exits.
status: draft
completion: complete
spec_type: reference
about:
  - infrastructure
  - specification quality
keywords:
  - completion drain
  - drain marker
  - IMPLEMENTATION_PLAN completion field
  - iteration termination
  - programmatic stop
  - spec transitive closure
  - two-iteration confirmation
code_keywords:
  - .supervisor/drain-on-complete
  - SUPERVISOR_DRAIN_MARKER
  - completion
  - PROMPT.md
  - supervisor.sh
  - update-specs-lookup
related_specs:
  - depends_on: ralph_wiggum/supervisor.md
  - depends_on: ralph_wiggum/iteration-hangs.md
---

# Completion-Drain — Programmatic Stop on Spec Completion

## 0. Conformance notation

The key words **MUST**, **MUST NOT**, **SHALL**, **SHALL NOT**, **SHOULD**,
**SHOULD NOT**, **MAY**, **REQUIRED**, **RECOMMENDED**, and **OPTIONAL** in
this document are to be interpreted as described in RFC 2119 and RFC 8174
when, and only when, they appear in all capitals.

---

## 1. Scope and motivation

A Ralph Wiggum supervisor runs an unbounded `while :; do claude ...;
done` loop. In the absence of an external stop signal, it will keep
invoking Claude after every acceptance criterion in the target
IMPLEMENTATION_PLAN has been marked ✅ — empirically, Claude picks up
adjacent work (refactors, child specs, reformatting passes) and the
loop continues to churn, consuming tokens and wall-clock on
diminishing-value work.

`supervisor.md` §5.5 already specifies an **operator-driven** drain
via a second Ctrl-C: the supervisor sets `DRAIN=1`, completes the
current iteration, and exits. This specification defines the
**programmatic** analogue — a drain that Claude triggers itself when
it concludes that no further work exists, without requiring the
operator to be present. The two drain paths are architecturally
identical ("complete current iteration, then exit"); they differ only
in who raises the signal.

**Non-goals.**

- Detecting *wedged* iterations — that is `iteration-hangs.md`. This
  spec concerns *successful* iterations that have simply run out of
  work.
- Deciding *when* a spec is complete — that is the spec author's /
  Claude's judgement, recorded via the `completion` frontmatter field
  and ✅ marks on acceptance criteria. This spec defines only the
  protocol by which that judgement reaches the supervisor.
- Multi-spec scheduling — the mechanism here is per-supervisor,
  per-IMPLEMENTATION_PLAN. A supervisor running against a tree of
  interrelated specs stops when the root plan and all reachable
  transitive dependencies are complete; fan-out / priority /
  multiplexing across unrelated plans is out of scope.

---

## 2. Definitions

For the purposes of this specification:

- **IMPLEMENTATION_PLAN.** The spec file named in `PROMPT.md` as the
  authoritative work list for the current supervisor run. One spec,
  named by path (e.g., `specs/cp1_phase/SPEC_cp1_falsification_tests.md`).

- **Transitive spec closure.** The set of spec files reachable from
  the IMPLEMENTATION_PLAN via `related_specs.depends_on` in YAML
  frontmatter, computed recursively until fixpoint. Cycles are
  treated as single vertices (no infinite recursion).

- **Drain marker.** A sentinel file at a supervisor-configured path
  (default `.supervisor/<slug>/drain-on-complete`, per-slug). Its
  presence signals "Claude has determined that no further work exists
  in the transitive spec closure." The file contents are ignored; only
  presence matters. Per-slug isolation prevents a stale marker from a
  prior loop on slug A from biasing the drain-vote of a subsequent
  loop on slug B. The legacy slug-agnostic path
  `.supervisor/drain-on-complete` is supported as a fallback for
  backward compatibility but **SHOULD** be migrated; any new project
  adopting this spec **MUST** use the per-slug path.

- **Drain-vote counter.** A supervisor-local integer that increments
  each consecutive iteration in which the drain condition is
  observed, and resets to zero on any iteration in which the
  condition is not observed.

- **Drain condition.** Any of:
  1. The drain marker exists at the configured path.
  2. The IMPLEMENTATION_PLAN's YAML frontmatter field
     `completion` equals `complete` AND the git working tree has no
     uncommitted changes on tracked files.

  Both sub-conditions are OR'd — either suffices. This is the
  Option B primary + Option A backstop combination.

- **Drain fire.** The transition from "drain-vote counter ≤ N−1" to
  "drain-vote counter ≥ N" triggering supervisor exit 0, where N is
  the `SUPERVISOR_DRAIN_QUORUM` value (default 2).

- **Supervisor epilogue.** The message the supervisor prints
  immediately before exiting on drain fire, carrying enough state
  for the operator to reconstruct the decision: the IMPLEMENTATION_PLAN
  path, the `completion` field value read, the drain-marker path and
  mtime (or "absent"), and the drain-vote counter history.

---

## 3. Prompt-side contract (Option B primary)

### 3.1 Closing-paragraph clause (MUST)

`PROMPT.md` **MUST** carry a final paragraph — after the
`/update-specs-lookup` instruction — that defines the drain-marker
protocol. The paragraph **MUST** require Claude to:

1. At the end of an otherwise-successful iteration (after all tests
   pass, after IMPLEMENTATION_PLAN has been updated, after
   `/commit --no-push --yes`, after `/update-specs-lookup`),
   **evaluate** whether any remaining work exists in IMPLEMENTATION_PLAN
   or any spec reachable through `related_specs`.
2. If and only if no remaining work exists, create the drain marker:
   `mkdir -p "$(dirname <path>)" && touch <path>`, where `<path>` is
   the project-specific marker path (defaulting to
   `.supervisor/<slug>/drain-on-complete`, with the legacy
   slug-agnostic `.supervisor/drain-on-complete` accepted for backward
   compatibility only). When PROMPT.md is rendered through a
   substitution layer that knows the slug (e.g., supervisor.sh's
   `{{SLUG}}` placeholder), the rendered path is concrete; otherwise
   the prompt **MUST** instruct Claude to derive the slug from the
   IMPLEMENTATION_PLAN file path.
3. The marker write **MUST NOT** be staged or committed — it is
   supervisor-local ephemeral state.

### 3.1a State-based marker-cleanup clause (MUST)

`PROMPT.md` **MUST** require Claude to gate marker deletion on
**observable post-iteration git state**, not on stated intent. At
iteration START Claude **MAY** read the marker's presence for
situational awareness, but **MUST NOT** delete it on the basis of
"I'm about to do genuine work" — that intent may not materialize,
and a premature delete resets the supervisor's drain quorum on a
false signal.

The deletion gate runs AFTER `/commit --no-push` succeeds, keyed to
whether HEAD moved this iteration:

1. **HEAD moved AND the §3.2 four-condition conjunction is now
   FALSE** (real work was committed that introduced new unresolved
   items, flipped frontmatter from `complete`, etc.) → delete the
   marker: `rm -f <project-marker-path> <legacy-marker-path>`.
2. **HEAD moved AND the four-condition conjunction still holds**
   (the commit closed a gap and the spec is genuinely done) →
   create the marker per §3.1.
3. **HEAD did NOT move** (a true no-op iteration) → leave the
   marker untouched. The supervisor's PRE-iteration check on the
   next pass will count a second vote and the quorum will fire.

**Why state-based, not intent-based.** Two historical race patterns
motivate this design:

- **Opening-delete-on-intent (2026-05-18 iter 64).** The earlier
  PROMPT.md required Claude to delete the marker at iteration START
  if it intended to do genuine work. In iter 64 of
  `phase3_provenance`, Claude declared the intent, removed the
  marker, then exited the iteration with zero commits. The quorum
  reset for no reason and the next iteration's quorum had to
  re-accumulate from scratch — adding 2 iterations of compute for
  no work delivered.
- **Closing-delete-on-no-marker-write (2026-04-23 iter
  1776989009).** The original PROMPT.md required Claude to delete
  the stale marker at iteration END only if it was not writing a
  new marker. `/commit` exhausted the 50-turn budget mid-phase,
  exited the iteration before the close-out ran, and the stale
  marker persisted. Supervisor's PRE-check the next iteration
  voted on the stale marker; quorum fired and drained on a
  productive iteration.

State-based deletion sidesteps both: the trigger condition (HEAD
movement during this iteration) is observable git state that
cannot be falsely declared and cannot fail to land if a commit
landed. The `/commit --no-push` exhaustion mode in §5.5 is
mitigated independently by setting `MAX_TURNS ≥ 80` so the
post-`/commit` cleanup phase reliably runs.

### 3.2 Definition of "no remaining work" (SHOULD)

The prompt **SHOULD** define "no remaining work" as the conjunction:

- The IMPLEMENTATION_PLAN's YAML frontmatter `completion` field is
  `complete`.
- Every acceptance criterion in IMPLEMENTATION_PLAN's §8 (or
  equivalent section) is marked ✅.
- For every spec reachable via `related_specs.depends_on`, the same
  two conditions hold recursively.
- The iteration did not add new bullet points to IMPLEMENTATION_PLAN
  (i.e., no "unresolved" work was introduced).

Prompts **MAY** elaborate the definition with project-specific
criteria (e.g., "the aggregate report shows no 'inconclusive' rows").

### 3.3 Idempotence (MUST)

Claude **MUST** treat the marker file as idempotent — writing a
marker that already exists is a no-op. Claude **MUST NOT** stat or
compare marker ages; any further-work decision is made fresh each
iteration from the spec state.

### 3.4 Non-goals for Claude (MUST NOT)

Claude **MUST NOT**:

- Exit the iteration prematurely on detecting "nothing to do." The
  iteration still runs, performs whatever minor cleanup is
  appropriate, and commits the marker-write as the only change if
  that is the sole action.
- Delete the marker at iteration START on the basis of stated
  intent to do work. Marker deletion is gated on observable
  post-iteration git state per §3.1a — HEAD must actually have
  moved during the iteration.
- Walk `related_specs.informs` when computing the transitive spec
  closure (§2 definition). `informs` is a forward-pointing
  relationship to downstream consumers whose completion state is
  governed by their own supervisor loops; walking it would block
  every leaf spec from draining until every downstream consumer
  also closed. Only `related_specs.depends_on` is in scope.
- Write the marker before `/update-specs-lookup` completes — that
  command's output informs the completeness decision (e.g., it
  surfaces stale related-specs references that might indicate
  unfinished work).

---

## 4. Supervisor-side contract

### 4.1 Pre-iteration check (MUST)

At the top of every loop iteration, **before** spawning `claude -p`,
the supervisor **MUST** evaluate the drain condition (§2 definition)
and increment or reset the drain-vote counter.

Pseudocode:

```
voted=0
loop:
    if drain_condition:
        voted = voted + 1
        if voted >= SUPERVISOR_DRAIN_QUORUM:
            print epilogue
            exit 0
    else:
        voted = 0
    run_iteration_with_watchdog
    sleep SLEEP_BETWEEN
```

The check runs **after** any sleep interval and **before** the
setsid pipeline spawn of §5.1 of `iteration-hangs.md`, so the
supervisor never wastes an iteration spawning Claude only to exit
immediately after.

### 4.2 Drain-marker path (SHOULD)

The marker path **SHOULD** be configurable via
`SUPERVISOR_DRAIN_MARKER` environment variable, defaulting to
`.supervisor/<slug>/drain-on-complete` (repo-relative, per-slug).
Per-slug isolation prevents cross-loop bleed: the marker for slug A
lives under `.supervisor/A/`, and a subsequent loop on slug B reads
`.supervisor/B/drain-on-complete` without seeing A's leftover.

The legacy slug-agnostic path `.supervisor/drain-on-complete` **SHOULD**
be supported as a fallback drain signal (so older tooling that writes
the legacy path still drains correctly), but supervisor implementations
**SHOULD** prefer the per-slug path on writes and treat the legacy path
as deprecated. Operator tooling (e.g., `supervisor-finalize.sh`)
**SHOULD** sweep both paths on cleanup actions to prevent stale
markers from persisting after a finalize.

Implementations **MAY** use a different default that matches project
conventions (e.g., `logs/supervisor/<slug>/drain-on-complete` in repos
where `logs/supervisor/` is the established supervisor-state home and
is gitignored), but **MUST** document the default in the supervisor's
banner output.

### 4.3 Completion-field backstop (SHOULD)

The supervisor **SHOULD** read the IMPLEMENTATION_PLAN's YAML
frontmatter on every iteration and treat `completion: complete` as
an independent drain signal. This is the **Option A backstop** —
it catches the case where an operator manually flips a spec's
completion field outside of Claude's control (e.g., via
`supervisor-finalize.sh --flip-spec`).

The backstop **MUST** additionally verify `git status --porcelain`
is empty on tracked files before treating the completion field as
a drain signal — an in-flight uncommitted change is prima facie
evidence that work remains.

### 4.4 Quorum of 2 (MUST)

`SUPERVISOR_DRAIN_QUORUM` **MUST** default to 2 (two consecutive
iterations with the drain condition present). Rationale: a single
iteration marking completion could be a false positive from stale
frontmatter, a bug in Claude's completeness-evaluation, or a
concurrency race (e.g., the marker was written by a previous run
and never cleaned up). Two consecutive votes materially reduce the
false-positive rate — the second iteration re-reads state fresh
and either confirms or disconfirms the first vote.

Implementations **MAY** expose `SUPERVISOR_DRAIN_QUORUM` as an
environment variable. Values < 1 **MUST NOT** be honored (1 disables
confirmation and is a supported choice; 0 would disable drain
entirely, which defeats the purpose).

### 4.5 Drain epilogue (MUST)

On drain fire, the supervisor **MUST** print a diagnostic block
immediately before `exit 0` containing at minimum:

- Literal `"=== Supervisor draining — spec completion reached ==="`
- IMPLEMENTATION_PLAN path
- IMPLEMENTATION_PLAN `completion` field value read this iteration
- Drain-marker path + mtime (or `"absent"`)
- Drain-vote history: ≥ the last `SUPERVISOR_DRAIN_QUORUM` counter
  values and the iteration logs they correspond to
- Total iterations run this supervisor session
- Timestamp (UTC, ISO-8601)

The block **SHOULD** be surfaced to the operator's primary visible
channel — in `supervisor.md`'s model, this means:

- Print to the self-log (`logs/supervisor/supervisor.log` or
  equivalent).
- On projects with ralph_wiggum's sandbox bare-repo bridge, push a
  `refs/sandbox-lock/<slug>/drain-reason` ref annotation so the host
  sees the drain decision without inspecting the container.

### 4.6 Cleanup responsibilities

The supervisor faces a tradeoff on drain fire: **remove** the
marker (eliminates back-to-back false-positive risk; loses forensic
trail) or **leave** it in place (preserves forensic trail; exposes
operator-restart false-positive surface). Implementations **MAY**
pick either strategy; spec §5.2 defines the operator-discipline
rule that protects the "leave" strategy.

Regardless of marker-cleanup choice, the supervisor **MUST NOT**
remove other supervisor-state artifacts (`.supervisor/*` siblings,
iteration logs, self-log). They remain valuable for forensic review
and are rotated by whatever cleanup policy the project applies.

#### 4.6.a Leave-in-place strategy (default, RECOMMENDED)

Preserves the forensic trail — an operator investigating why the
supervisor drained can stat the marker file for its write time and
cross-reference against the last iteration log. The drain epilogue
in the self-log (§4.5) carries the full decision record even after
the marker is eventually removed, so losing the file is not
catastrophic.

**Trades for** a back-to-back false-positive hazard: if the operator
restarts the supervisor without first cleaning the marker, PRE-check
on iteration 1 observes it and votes. Combined with the §3.1a
state-based delete, this is safe — Claude's iteration 1 will only
delete the marker if it produced a real commit, and the supervisor's
quorum-of-2 requires a second vote anyway, so a single stale-marker
observation cannot fire drain on its own.

Implementations choosing this strategy **MUST** pair it with the
§3.1a state-based-delete clause AND the §5.2 operator-discipline
guidance.

#### 4.6.b Auto-delete-on-drain strategy (OPTIONAL)

On drain fire, the supervisor's `_print_drain_epilogue()`
immediately `rm -f`s the marker. Eliminates the back-to-back
false-positive surface entirely: every supervisor restart starts
from a clean slate. The drain epilogue in the self-log carries all
forensic information that the marker file itself carried (and
more — mtime, quorum history, iteration count).

Implementations **MAY** prefer this strategy when operator
discipline around restart is unreliable, at the cost of the
post-mortem convenience of "is the marker file still there?"
grep. Given that `supervisor.log` is always written and always
carries a timestamped `Supervisor draining — spec completion
reached` block, the operator never actually needs the marker file
itself as a state anchor.

### 4.7 Interaction with operator Ctrl-C drain (MUST)

The programmatic drain in this spec and the operator Ctrl-C drain
in `supervisor.md` §5.5 **MUST** be independent state machines.
Either can trigger in isolation; both can fire during the same
iteration without ambiguity. The operator drain takes precedence if
both trigger: an explicit Ctrl-C reflects operator intent and
**MUST NOT** be overridden by a programmatic completion decision.

---

## 5. False-positive hazards and mitigations

### 5.1 Premature ✅-marking by Claude (identified)

Claude has been empirically observed to place ✅ marks on
acceptance criteria whose actual verification requires external
evidence (e.g., "cohort run completes within wall-clock budget" —
unverifiable from code alone). If such ✅-marks propagate into a
spec's `completion: complete` field, the supervisor drains before
real-data verification.

**Mitigation.** Spec authors **SHOULD** gate the `completion:
complete` transition on having *at least one* acceptance criterion
explicitly marked "manual-test" or "external-evidence" in a way
that is structurally distinct from the ✅-by-Claude path. The
quorum-of-2 rule (§4.4) is a statistical mitigation; an
acceptance-criterion typology is a structural one.

### 5.2 Stale drain marker from a prior run

If an operator restarts a supervisor after a previous drain, the
marker still exists (under the §4.6.a leave-in-place strategy). On
iteration 1 the supervisor votes; on iteration 2 it votes again (if
Claude does not delete the marker after finding new work); on
iteration 2 (since quorum is default 2) the supervisor drains
without having done any work.

**Mitigation (layered, in priority order).**

1. **Supervisor-side (if using §4.6.b auto-delete-on-drain).** The
   hazard does not exist — the marker is removed on each drain
   fire. No further mitigation needed.

2. **Prompt-side (if using §4.6.a leave-in-place).** Claude's §3.1a
   state-based clause deletes the stale marker AFTER `/commit
   --no-push` succeeds, but only when HEAD actually moved during
   this iteration. This closes both the original iteration-close
   race (mitigated independently via §5.5 MAX_TURNS ≥ 80) AND the
   2026-05-18 iter 64 race where the prior opening-on-intent
   delete fired without genuine work materializing.

3. **Operator-side.** Operators using §4.6.a **MUST** delete the
   marker manually before restart if they have added new work:
   `rm -f .supervisor/drain-on-complete`. This **MUST** appear in
   the project's supervisor runbook / restart procedure.

4. **Belt-and-suspenders (OPTIONAL).** A timestamp-based staleness
   rule ("marker older than N hours is ignored" or "marker older
   than the most recent commit on main is ignored") **MAY** be
   added as §4.x by implementations that observe repeated stale-
   marker false positives despite the above three layers.

**Reference incidents.**

- **2026-04-23, analytic_signal_sst iter 1776989009 (closing-delete
  race).** Stale marker from a 2026-04-22 18:35 drain was not
  cleaned up by the operator before restart; Claude iteration 1
  did genuine work on `../cp1_phase/SPEC_f5_cohort_runner.md` §6
  and then hit `error_max_turns` (see §5.5) during `/commit`,
  exiting before the iteration-close drain-delete could run;
  supervisor logged "Claude Code exited with code 1, restarting…"
  and on the PRE-check of iteration 2 re-observed the stale marker
  and fired drain at quorum 2/2. An entire iteration of real work
  was lost. The original fix added an opening-clause delete (now
  superseded) and the operator-runbook rule in (3) above. The
  underlying max_turns exhaustion is now mitigated by the §5.5
  `MAX_TURNS ≥ 80` floor.
- **2026-05-18, analytic_signal_sst phase3_provenance iter 64
  (opening-delete-on-intent race).** Claude declared "I'm about to
  do genuine work" at iteration START and deleted the stale marker
  per the (then-current) §3.1a opening clause, but the iteration
  produced zero commits — the agent's "intent" was a misread of
  the spec being already complete. The supervisor's drain quorum
  reset to 0 for no reason and the next iteration had to
  re-accumulate. §3.1a was rewritten to gate deletion on
  post-iteration HEAD movement instead of stated intent — the only
  signal that cannot be falsely declared.

### 5.3 Tracked-file uncommitted changes

The completion-field backstop (§4.3) requires a clean working
tree. An operator who has uncommitted edits in progress and then
manually flips `completion: complete` would see the supervisor
correctly refuse to drain. This is the intended behavior.

### 5.4 Marker path collision

If `SUPERVISOR_DRAIN_MARKER` points at a file that some other tool
writes incidentally, spurious drains result. Supervisors **SHOULD**
document the default path in the banner and **MUST** only check
the file's *presence*, never its content — so a zero-byte file
from another tool triggers drain identically to Claude's write.

### 5.5 Max-turns exhaustion during /commit (identified)

Claude CLI accepts a `--max-turns N` flag (default 50 in the
reference supervisor). `/commit` under `--no-push` consumes 10 +
turns: Phase 1 reconnaissance (4 parallel Bash calls), Phase 2
staging (1–2 turns), Phase 3 commit + pre-commit hook wait (2–3
turns), Phase 3.5 Tier 2 tests (2 min wait → 1 turn), Phase 3.5
differential property tests (1 turn), Phase 3.5 summary (1 turn).
If the substantive portion of an iteration takes ≥ 40 turns, the
`/commit` that follows can exhaust the turn budget mid-phase,
returning `terminal_reason: max_turns, exit 1`.

The supervisor observes exit 1, logs "Claude Code exited with code
N, restarting...", and proceeds to the next iteration. Any
per-iteration post-work — including the §3.1 rule 3 "delete stale
marker if new work found" — is lost. See §5.2 for the stale-marker
consequence.

**Mitigation.** Projects adopting this spec **SHOULD** set
`MAX_TURNS ≥ 80`. Values below 60 are **NOT RECOMMENDED** because
any iteration that invokes `/commit --no-push --yes` after
non-trivial TDD will intermittently hit the ceiling.

The reference incident (§5.2) occurred at `MAX_TURNS=50`; the
analytic_signal_sst supervisor was subsequently bumped to 80 as
part of the post-mortem. No such exhaustion has been observed at
80 across ~50 subsequent iterations.

---

## 6. Acceptance criteria

| ID | Criterion | Test / artifact |
|----|-----------|-----------------|
| D1 | `PROMPT.md` contains the closing drain-marker clause (§3.1) with the project-specific marker path | Manual review of `PROMPT.md` |
| D2 | Supervisor pre-iteration check reads the drain marker and reads the IMPLEMENTATION_PLAN's `completion` field (§4.1, §4.3) | Integration test: spawn supervisor against a stub IMPLEMENTATION_PLAN, write marker, observe drain on the second iteration |
| D3 | Drain-vote counter increments consecutive votes and resets on absence (§4.4) | Integration test: vote / no-vote / vote sequence against default quorum 2 → no drain |
| D4 | Drain does not fire on a single consecutive vote (default quorum) (§4.4) | Included in D2/D3 |
| D5 | Drain epilogue carries all required fields (§4.5) | Parse supervisor log after forced drain; assert fields present |
| D6 | Operator Ctrl-C drain and completion drain are independent and composable (§4.7) | Integration test: Ctrl-C during an iteration where the marker is also present → operator-drain epilogue, not completion-drain epilogue |
| D7 | Completion-field backstop requires clean working tree (§4.3) | Integration test: uncommitted change present + `completion: complete` → no drain |
| D8 | Marker file is not auto-staged or committed (§3.1 rule 3) | After forced drain, `git status --porcelain` reports the marker as untracked |
| D9 | State-based marker delete (§3.1a) fires only AFTER `/commit --no-push` succeeds AND only when HEAD moved during the iteration. Stated intent to do work is NOT a valid trigger. | Simulation: start iteration with stale marker present; if agent declares intent but produces no commit → marker untouched; if agent commits real work → marker deleted post-commit |
| D10 | `MAX_TURNS ≥ 80` set in supervisor configuration (§5.5) | Supervisor banner reports the effective MAX_TURNS value ≥ 80 |

---

## 7. References

- `ralph_wiggum/supervisor.md` §5.5 — operator Ctrl-C two-stage
  drain. Architectural precedent for this spec's "complete current
  iteration, then exit" semantics.
- `ralph_wiggum/iteration-hangs.md` — the complementary concern
  (wedged iterations). Together they define the complete "stop
  looping" surface: hang → watchdog kill → restart (hangs spec);
  completion → drain marker → exit clean (this spec).
- `ralph_wiggum/porting.md` — when porting between supervisor
  architectures, the drain-marker protocol ports orthogonally to
  clone topology and should be preserved across any cutover, same
  as the hang-mitigation stack.
- `ralph_wiggum/README.md` — this spec **SHOULD** be enumerated in
  §1 Contents when adopted, and appear in the dependency graph as
  informing `iteration-hangs.md`.
