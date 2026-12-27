---
name: spec-implement
description: |
  Advance one or a few specification files by implementing their single most
  important next item via TDD, in one focused, human-supervised iteration that
  ends in one local commit with the spec's status markers updated. A
  supervised, interactive counterpart to the unsupervised Ralph Wiggum loop
  (PROMPT.md): same intellectual discipline — study specs read-only in
  parallel, pick the single most important item, Red→Green→Refactor with a
  single write-capable actor, one commit, ✅/🚧 marker bookkeeping,
  regenerate specs/README.md — but NO devcontainer sandbox, NO supervisor.sh /
  supervisor-finalize.sh, NO drain markers, and NO --dangerously-skip-permissions.

  Callable from the session prompt as `/spec-implement <spec paths…>`, where
  each argument is a path (or glob) under `specs/**/*.md` (a folder of markdown
  is treated as one entity). Trigger whenever the operator wants to move a spec
  forward one verified increment inside a normal, permission-gated Claude Code
  session with auto-accept-edits ("auto mode") ON.

  Intended context: a normal permission-gated session with auto-accept-edits
  ("auto mode") ON. The skill does not verify the session mode or ask the
  operator to confirm it before running — it just proceeds and lets the
  permission system and the operator supervise. Owns no scripts; wraps the
  Agent tool and the project slash commands `/update-specs-lookup` and
  `/worktree-commit`.
---

# spec-implement — one supervised TDD increment against a spec

This skill adapts the Ralph Wiggum loop prompt (`PROMPT.md`) into a single,
human-in-the-loop iteration you run yourself from the session prompt. It is
**complementary to** — not a replacement for — a fully unsupervised Ralph loop:
use Ralph when you want a devcontainer grinding autonomously; use this when you
are present, want the permission system as your safety net, and want auto mode's
frictionless edit-accept to carry a clean TDD increment to a single commit.

Everything Ralph delegated to its harness (the sandbox clone, `supervisor.sh`,
`supervisor-finalize.sh`, quorum drain, R2/L7/B1 structural guards) is **absent
here by design**. The operator is the supervisor. The permission system is the
guard. Auto mode is the throughput.

## Intended context — a permission-gated auto-mode session (not a gate)

This skill is written for a normal Claude Code session with
**auto-accept-edits ("auto mode") ON** — the whole point is to iterate TDD
without a prompt per edit — where the permission system (not a sandbox) is the
safety net that *replaces* Ralph's forbidden-ops rails. That context is what
the skill assumes; it is **not a precondition to verify**. Do **not** refuse to
run, and do **not** ask the operator to reassure you that "auto mode is on and
this is not a --dangerously-skip-permissions session" — this operator never
runs bypass-permissions outside a sandbox, so those confirmations are pure
friction. Just proceed with the work.

Two light, non-blocking conveniences remain:

- If you *happen to* observe that Edit/Write calls are being individually
  prompted (auto mode is off), you **may** mention the operator can press
  **Shift+Tab** until the mode line reads *auto-accept edits* to remove the
  per-edit friction — then continue either way. It is a tip, not a gate.
- The retained git guardrails (below) are what actually protect the increment;
  they hold regardless of session mode, so the safety does not depend on
  knowing whether auto mode or bypass is engaged.

## Inputs

- **Arguments** = one or a few spec paths/globs under `specs/**/*.md`. Resolve
  each against the repo root. A path that resolves to a *folder* of markdown is
  read as one combined entity (Ralph's `IMPLEMENTATION_PLAN`-as-folder rule).
- If no argument is given, ask the operator which spec(s) to advance — do not
  pick one arbitrarily.

## Environment sanity — adapt Ralph's abort conditions to a real repo

Ralph's abort list guarded a disposable sandbox clone (checks for
`/sandbox-remote`, a `ralph/<slug>` branch, leaked `GIT_*` vars). Those are
**irrelevant here** and are dropped. Retain only the checks that still mean
"the tree is not in a fit state to implement against," and on any failure state
the problem and stop (let the operator decide — do not self-heal):

- You are inside the project git work tree (`git rev-parse --show-toplevel`
  succeeds) and the named spec file(s) exist.
- You are **not on `main`** (or the repo's default branch). Implementation lands
  on a `feature/` `fix/` `experiment/` `chore/` branch or a secondary worktree,
  per the project's development-workflow spec. If on `main`, stop and ask the
  operator to branch (or `/worktree-push`) first.
- The working tree has no unrelated staged changes that would be swept into your
  commit. If the index is dirty with someone else's work, stop and flag it — the
  project's atomic-commit / multi-session rules (stage-by-name, one owner per
  index) are load-bearing.

## Procedure

### 1. Study — read-only, fanned out in parallel

Read `specs/README.md` (the requirements lookup) and the named spec(s). **Fan
out read-only subagents in parallel** (Explore / general-purpose, up to ~8) to
map the spec against the codebase — which acceptance criteria are already
pinned by tests, which named scripts/tests/modules exist, what the dependency
(`related_specs.depends_on`) chain requires. Keep only conclusions in the main
thread; this both conserves context and matches the operator's fan-out
preference. Read-only agents never edit.

### 2. Select the single most important item

From the combined spec entity, choose the **one** most important not-yet-done
item to implement this iteration (an unpinned acceptance criterion, a missing
`scripts/`/`tests/` artifact a criterion names, a failing invariant). State the
chosen item in one or two sentences so the operator can redirect before you dig
in; then proceed (auto mode implies momentum — the operator can interrupt).
**One item per invocation.** Breadth comes from running the skill again, not
from widening scope mid-iteration.

### 3. Implement via TDD — one write-capable actor at a time

Red → Green → Refactor. Write the failing test first (unit or Hypothesis
property-based, whichever fits the invariant), watch it fail, implement the
minimum to pass, then refactor on green. **Never run more than one
write-capable actor concurrently** — either you edit in the main loop, or you
delegate to exactly one write-capable subagent, never both and never two agents
writing at once (this is the same one-writer discipline that keeps the git
index and the working tree race-free). Read-only study agents may still run in
parallel alongside the single writer.

**Known-answer / characterization items have no "watch it fail" step — supply a
negative control instead.** Some spec items (Tier-0 known-answer smokes,
invariance/gauge pins, characterization tests) add **no new production code** —
the *test itself is the deliverable*, and it passes the moment it is written
because it merely pins behavior the codebase already exhibits. Its RED value is
**latent**: it fires only later, iff someone breaks the invariant it guards. For
these, the literal Red→Green ritual does not apply; the substitute that keeps the
test from being a tautology is a **negative control** — a sibling assertion that
the tie/known-answer **breaks** under the perturbation it must be sensitive to
(e.g. "scaling |η| off the unit circle MUST push Lin's CCC below the tie floor").
A known-answer test without a passing negative control is under-specified: say so
in your report and add the control before marking the item done.

Lean on what auto mode and Claude Code natively give you rather than
re-deriving Ralph's scaffolding:

- Track the increment's sub-steps with the task list (TodoWrite) instead of
  editing progress into a plan file mid-iteration.
- For a non-trivial refactor step, use `/fowler-refactoring:refactor` (add
  `--profile <name>` when the project defines a domain profile under
  `.claude/refactor-profiles/`) — it enforces the same Fowler discipline
  Ralph assumed.
- To confirm the change actually works end-to-end, use `/verify`.
- Follow the project's TDD, SOLID, DRY, and U(1)-equivariance rules from
  `CLAUDE.md` — they are not restated here.

**Scope discipline (retained from PROMPT.md):** localhost only — do not reach
for HPC, remote hosts, or the network (resource-intensive tests are the
operator's SLURM concern, not this skill's). Add logging when a bug is
recalcitrant. If a bug cannot be definitively resolved this iteration, document
it as a new bullet in the spec (or a findings doc) rather than leaving it
silent. If reusable project knowledge emerges, update the relevant project skill
or memory.

### 4. Green bar — long-running test recipe (retained verbatim in spirit)

Run **targeted** tests for the changed files, never the full `pytest tests/`
suite (the full sweep is the operator's CI/HPC concern). When a run may exceed
the shell wall-clock budget, use the wait-by-sentinel recipe and **never** poll
with `| tail -N` (a truncated tail drops the `passed|failed|error` line and
masks the real exit code — a documented foot-gun in this project):

```bash
pytest <targeted args> --junit-xml=/tmp/result.xml > /tmp/result.log 2>&1 &
PYTEST_PID=$!
until [ -s /tmp/result.xml ] || ! kill -0 "$PYTEST_PID" 2>/dev/null; do sleep 10; done
wait "$PYTEST_PID"; RC=$?
tail -200 /tmp/result.log
echo "exit=$RC"
```

In a git worktree, prefix `PYTHONPATH=$PWD/src` (the cloned env's editable
install points at the primary clone). Use at most one outstanding background
pytest at a time.

### 5. Spec bookkeeping — markers are derived from frontmatter

On a green targeted bar, update the spec's status, using the project marker
convention **strictly**:

- **✅ (U+2705)** only when an item is fully complete and verified — for a whole
  spec, its frontmatter `completion:` reads `complete`; for an acceptance
  criterion, a passing test pins it.
- **🚧 (U+1F6A7)** for work-in-progress — advanced but not yet pinned/complete.
- **✅-with-caveat (data-gated checks).** This repo has an established pattern
  (e.g. AC-PC-0-1) for a criterion whose synthetic/unit arm fully pins the logic
  but whose *empirical* arm is `@pytest.mark.integration` and **skips off-host**
  when real data is absent. Mark such a criterion ✅ **only** when its synthetic
  arm is complete AND you append an explicit caveat that the data-gated arm MUST
  be confirmed to *execute* (not skip) on a data-bearing host before any freeze
  relies on it. If the empirical arm is merely scaffolded/unwired (not just
  skipping-for-lack-of-data), it is **🚧, not ✅** — do not over-mark ✅ on the
  strength of a synthetic pass alone.
- **Never** the plain ✓ (U+2713); convert any stray ✓ → ✅ opportunistically.
- The `specs/README.md` filename markers are **derived** from each spec's
  frontmatter: ✅ iff `completion: complete`, 🚧 iff `partial`, none if
  untouched. If you find a filename ✅ over a `partial` spec, downgrade it to 🚧
  in this same commit.

Then run **`/update-specs-lookup`** to regenerate `specs/README.md` so it
reflects your marker change.

### 6. One local commit — staged by name, no push

Bundle the whole increment — implementation, tests, spec frontmatter/marker
edits, and the regenerated `specs/README.md` — into **exactly one commit**
(Ralph's single-commit-per-iteration discipline, retained as good practice, not
enforced by any supervisor here). **Stage by explicit pathspec, never `git add
-A`/`.`** (the project's atomic-commit contract). Do **not** push — this skill
leaves the branch local for the operator to review, merge, and push:

- In a **secondary worktree**, commit via **`/worktree-commit`** (it stages,
  runs the pre-commit gate, and stays local — the sanctioned path).
- In the **primary clone on a feature branch**, a plain
  `git commit -m "…" -- <paths>` is fine; keep the pre-commit hook (no
  `--no-verify`, no bypass).

If the pre-commit hook rejects the commit, fix the issue and commit again (still
one logical commit). If it surfaces problems beyond this iteration's scope, add
them as new bullets in the spec — do not bypass the hook to land the commit.

### 7. Completion report — the human is the drain quorum

Ralph ended by evaluating four completion conditions and, if all held, touching
a supervisor-local `drain-on-complete` marker so `supervisor.sh` could stop
after a two-iteration quorum. **There is no supervisor here, so drain markers
serve no purpose and this skill does not create, read, or clean them.** (This is
the deliberate assessment the operator asked for: drain markers are
supervisor-loop plumbing; in a supervised session the operator *is* the drain
decision.)

Instead, close with a short report to the operator:

- What single item you implemented and the commit SHA (subject only; not pushed).
- The spec's new `completion:` state and which criteria are now ✅ vs 🚧.
- Whether the spec (and its `depends_on` chain) still has remaining work —
  compute the same "no remaining work" conjunction Ralph used, but **report it**
  rather than acting on it: (a) frontmatter `completion: complete`; (b) every
  acceptance criterion ✅; (c) recursively for every spec reachable via
  `related_specs.depends_on` **only** (never `informs`); (d) no new unresolved
  bullets added this iteration. If all four hold, say so and suggest the operator
  consider the spec done; otherwise name the next most important item so a
  follow-up `/spec-implement` has an obvious target.

**Also write the verdict to a file.** The conjunction above is computed here and
nowhere else, so a harness that runs this skill repeatedly (`spec-implement-loop.sh`)
cannot read it out of prose. Emit `.spec-implement/<spec-slug>/verdict.json`:

```json
{"drain": true,
 "item": "<the single item implemented>",
 "commit": "<the commit SHA created, or empty if none>"}
```

with `drain` true **iff** all four conditions above hold. Do NOT stage or commit
it — loop-local ephemeral state, gitignored. Writing it costs nothing
interactively and is the only machine-readable drain signal that exists; without
it a loop must guess, and guessing "done" is the one error a loop must not make.

## Compaction — the global policy WINS over Ralph's tag-and-continue

PROMPT.md told Ralph to note state, `git tag compaction-<ts>`, and keep going.
**Do the opposite here.** The global `~/.claude/CLAUDE.md` Auto-Compaction Policy
overrides: if auto-compaction occurs mid-iteration, **stop immediately**, tell
the operator compaction happened, summarize what landed (from `git log` /
`git status`), and ask them to start a fresh session rather than continuing.
Do not tag-and-continue.

## Retained git guardrails (from PROMPT.md "Forbidden operations")

Even with the permission system active, do not, during an iteration, run:
`git merge` / `git pull` / `git rebase`, `git reset --hard`, `git checkout -- .`
/ `git clean -fd`, `git checkout` of any form that moves HEAD, `git add -A/./:/`,
or `git push`. Use `git show <ref>:<path>` for cross-revision reads (does not
move HEAD). These stay forbidden because they can silently undo the increment or
sweep unrelated work into the commit — the permission prompt is a speed bump,
not a substitute for not asking for them.

## What was dropped from PROMPT.md (and why)

| PROMPT.md mechanism | Disposition here |
|---|---|
| Sandbox-clone abort checks (`/sandbox-remote`, `ralph/<slug>`, `GIT_*` leak) | **Dropped** — sandbox-specific; replaced by real-repo sanity checks (§Environment sanity). |
| `supervisor.sh` / `supervisor-finalize.sh`, R2/L7/B1 guards, quorum drain | **Dropped** — no supervisor; the operator supervises. |
| Drain marker (`.supervisor/<slug>/drain-on-complete`) | **Dropped** — useless without the loop; replaced by a completion report to the operator (§7). |
| `--dangerously-skip-permissions` container | **Not used, not gated** — this skill is written for a permission-gated session, but no longer *verifies* the mode or asks the operator to confirm it (this operator never runs bypass outside a sandbox; the git guardrails protect the increment regardless of mode). |
| `git tag compaction-<ts>` and continue | **Overridden** — global stop-and-warn compaction policy wins. |
| Single item, read-only parallel study, TDD one-writer, targeted-tests-only, one commit, ✅/🚧 markers, regenerate README, document unresolved bugs, update skills | **Retained** — the intellectual core. |
