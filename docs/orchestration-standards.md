# Orchestration Standards — Workflows, Subagents, Model & Effort Selection

Cross-project standard for **how work is distributed across agents**, and **which model and
reasoning effort each lane gets**. Loaded by reference from `~/.claude/CLAUDE.md`
§ "Orchestration — Workflows, Subagents, Model & Effort Selection".

Scope: every project on this machine. Project `CLAUDE.md` files may add lane-specific
defaults; they do not redefine the rulings below.

⚠️ **Provenance discipline.** Every ⛔ rule here quotes the operator's own words with a date.
When you restate one into a workflow's `RULINGS` block, **paste the quoted sentence
verbatim from this file** — do not paraphrase from recollection. A wrong contract makes
every downstream verifier's green worthless (see § Relay discipline).

---

## 1. Standing authorization — no need to ask

⛔ **Explicit opt-in to multi-agent orchestration is STANDING for this operator.**

> "Use workflows and subagents advantageously: spawn Opus models for complex mechanistic
> tasks; consider Sonnet or Haiku for simpler tasks."
> — operator, 2026-09-14, reaffirmed 2026-09-15
>
> "Use workflows with appropriate selection of model/effort wherever advantageous."
> — operator, 2026-09-15

The `Workflow` tool's own description requires explicit opt-in per invocation. **This
operator's opt-in is durable and pre-granted**, so orchestrate without asking first. What
still warrants a check-in is *scale* far beyond the task (dozens of agents for a two-file
change), not the decision to orchestrate at all.

⛔ **Fan out to conserve the main-loop context whenever safe** (operator, 2026-07-02:
"Fanout subagents to conserve context when safe to do so"). The main thread holds the plan,
the decision, the verdict, and anything the operator must ratify — never the raw greps,
file dumps, and drafts used to reach them. "When safe" = well-scoped and independent; do
**not** delegate load-bearing git/PR/land steps or HPC submissions that need the main
session's exact state.

---

## 2. Model selection by lane

Choose by **what the lane demands**, not by what the session happens to be running.

| Lane | Model | Effort | Why |
|---|---|---|---|
| Mechanistic / mathematical / statistical / geometric **build** | **Opus** | high | the reasoning is the deliverable |
| **Adversarial verification** (independent recomputation) | **Opus** | high | must be able to out-think the builder |
| Ports, layout fixes, plumbing, fetch/aggregate, driver wiring | **Sonnet** | medium | mechanical; premium reasoning buys nothing |
| **Enumeration / extraction / survey** — read N files and list excerpts, grep a tree for mentions, tabulate JSON fields | **Haiku** | low | token-bound, not thought-bound |
| Synthesis of an enumeration into a table or prose | **Sonnet** | medium | one pass over already-extracted material |
| Judgement that *consumes* an enumeration | Opus / Fable | high | the only place premium tokens belong |

### 2.1 ⛔ The Fable token-throughput rule

> "The enumeration of text for captions will be better done using workflows that use
> non-fable models that are more sparing with tokens." — operator, 2026-09-17

**This is the rule that matters most while the governing session model is Fable.** Fable is
provisioned for high token throughput, and that is exactly why it must not be spent on
plumbing:

⛔ **Do NOT reach for the `Agent` tool for extraction/enumeration work.** A fresh `Agent`
**inherits the parent session's model** unless you override it or a default subagent model is
configured — so under Fable, every enumerator silently runs on Fable. `subagent_type: "fork"`
is worse for this purpose: it *always* inherits the parent model and **ignores a `model`
override entirely**.

✅ Author a `Workflow` instead, and set the model per agent:

```js
// parallel Haiku readers → one Sonnet synthesizer
const groups = await parallel(SOURCE_GROUPS.map(g => () =>
  agent(`List verbatim excerpts matching … from ${g.paths}`,
        { label: `read:${g.key}`, phase: 'Enumerate',
          model: 'haiku', effort: 'low', schema: EXCERPTS_SCHEMA })))
const table = await agent(`Synthesize these excerpts into one table: ${JSON.stringify(groups)}`,
        { label: 'synthesize', phase: 'Synthesize', model: 'sonnet' })
```

If you must use `Agent` for a mechanical lane, pass `model:` explicitly — never rely on the
default.

### 2.2 ⛔ Build-heavy worktrees run Opus

> "The new worktree must use Opus." — operator, 2026-09-18
> (on `feature/fig-F4-connection`, S-F4-A gauge-potential panel)

**Generalised:** when the operator opens a new worktree for a build-heavy math or rendering
lane, that session runs `/model opus` — not Fable. Build lanes Opus high, verification Opus
high; plumbing inside it may still be Sonnet. **Say which model the seat runs in the
handoff**, so `/recover` restores the right one.

### 2.3 Model roster — name roles, don't pin stale IDs

Current family: **Claude 5** (Fable 5.1, Opus 5, Sonnet 5) plus **Haiku 4.5**. IDs:
`claude-fable-5-1`, `claude-opus-5`, `claude-sonnet-5`, `claude-haiku-4-5-20251001`.

⚠️ **Prefer the role aliases** (`'opus'`, `'sonnet'`, `'haiku'`) in scripts and configs.
A pinned dated ID goes stale silently and keeps working — the job runs, just on last
season's model. Verify the roster before pinning a full ID anywhere durable, and when you
find a stale pin in committed config, flag it rather than leaving it to rot.

---

## 3. Default workflow shape

`pipeline` / `parallel` over:

1. **build** — Opus high for math/stat/geometry; Sonnet for ports/layout/plumbing
2. **verify** — Opus high, **adversarial**, by **INDEPENDENT recomputation**. ⛔ A verifier
   **MUST NOT** import the builder's module for any number it is checking; re-derive it.
3. **fix** — same tier as build
4. ≤ **3 rounds**, then stop and report rather than looping

**Why this shape:** the F2 rev11 campaign (2026-09) caught a real defect in every lane —
a gauge-dependent lag statistic, a mislabelled S-4 exclusion, a mean-zero calibration row,
and a seam off-by-one already in shipped code. The independent-recomputation verifiers
(747 numeric checks) are what let figures ship without hand-checking.

**Perspective-diverse verifiers** when a deliverable can fail in more than one way — a
linear lens and a circular lens on the same statistic worked for F2c/d.

**Lane hygiene:** keep lanes on disjoint files; use a separate git worktree for work
destined for a different PR (and see each project's multi-session discipline doc — two
git-capable sessions never share one clone).

**Long external waits are NOT workflow stages.** A SLURM job is not a lane: arm a `Monitor`,
launch the next workflow on the terminal event, and stage the script in the scratchpad
meanwhile. A stage that sleeps burns a slot and a context window for nothing.

**Size:** the session's workflow-size guideline (default *medium*, keep under ~15 agents)
is a guideline, not a limit — the operator raises or removes it via "Dynamic workflow size"
in `/config`. Scale to the task, not to the cap.

---

## 4. Relay discipline — quote the source, not your memory of it

⛔ **When a workflow contract restates an operator ruling, paste the ruling's SOURCE text
verbatim** (from the `AskUserQuestion` answer, the handoff, or the memory file), with its
provenance. Add interpretation as a separate, clearly-marked line.

**Why (2026-09-22, measured):** a ruling — "δ_Q = 0 is IMPLIED by ε_Q ≤ 0.05; keep verbatim,
add a note" — was paraphrased into a `RULINGS` block from recollection and **inverted**
("does NOT imply"). The docs agent wrote the inversion into a spec section, the code agent
into an artefact's pass-rule string *and* a test, and the docs verifier **"confirmed" it** —
because it checked against the relayed text, not the source. Only a refuter told to
re-derive δ_Q's definition from first principles caught it.

Therefore:
- Give at least one verifier **the SOURCE**, not just the relayed contract, and ask it to
  check the contract against the source.
- When a verifier's refutation contradicts the contract, **check the contract before the
  code.**

---

## 5. Related

- `~/.claude/docs/SPEC_development_workflow.md` — PR/audit control plane (a different sense
  of "workflow": branch and merge process, not agent orchestration).
- `~/.claude/docs/SPEC_hierarchical_testing.md` — the T0–T4 tier contract a verify lane targets.
- `~/.claude/docs/ralph-toolkit-reference.md` — the **autonomous** loop's own model default,
  set per-devcontainer via `CLAUDE_MODEL` / `ANTHROPIC_MODEL`. Governed separately from the
  interactive rules here.
- The `workflow-authoring` skill — script API, gotchas, resume, worked examples. Load it
  before writing a `Workflow` script; it does not authorize running one (§1 does).
