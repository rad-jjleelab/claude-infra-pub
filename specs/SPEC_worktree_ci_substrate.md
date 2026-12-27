---
title: Worktree-lifecycle + HPC-CI orchestration substrate
status: active
rfc2119: true
scope: claude-infra worktree-* commands/scripts and their interaction with the
  per-project Pattern A′ HPC-CI plane (hooks/pre-push, hpc/ci_pr.sh,
  hpc/post_pr_status.py, hpc/fanout_main.sh).
last_reviewed: 2026-06-24
applies_to:
  - bin/worktree-push.sh
  - bin/worktree-commit.sh
  - bin/worktree-close.sh
  - bin/worktree-status.sh
  - bin/worktree-pop.sh
  - bin/worktree-merge-pr.sh
  - bin/worktree-merge-pr-changelog.py
  - bin/worktree-session-lock.sh
  - commands/worktree-*.md
---

# SPEC — Worktree-lifecycle + HPC-CI Orchestration Substrate

The key words **MUST**, **MUST NOT**, **SHOULD**, **SHOULD NOT**, and **MAY**
are to be interpreted per RFC 2119.

## §0 Scope

This spec is **normative** for the `claude-infra` *worktree substrate*: the
`/worktree-push|commit|close|status|pop|merge-pr` command family, the
`worktree-session-lock` mechanism, and their interaction with a host project's
**Pattern A′** HPC-CI plane (`hooks/pre-push`, `hpc/ci_pr.sh`,
`hpc/post_pr_status.py`, `hpc/fanout_main.sh`, `hpc/docs_only.sh`).

**Out of scope** (no normative contract here; documented as inventory only):
the `marker`/`pdf-*` skills, `deep-research`, `refactor*`, agent definitions,
and the `hpc-toolkit/` installer. These have not surfaced cross-cutting
responsibilities or vulnerabilities and **MAY** be specified separately later.

`claude-infra` is a private git repo whose only remote is the allowlisted one in
`bin/claude_infra_remote.conf` (local-only until 2026-11-03; see
`docs/claude-infra-remote.md`), symlinked into
`~/.claude`. Edits to a substrate script are live immediately for every project
on the host; therefore changes **MUST** preserve the invariants in §2.

## §1 Topology & definitions

- **Primary worktree** — the canonical project clone (e.g.
  `~/PycharmProjects/<repo>/`). The first `git worktree list` entry.
- **Secondary worktree** — a sibling `../<repo>-<branch>/` created by
  `/worktree-push`, hosting one concurrent Claude session.
- **Session-lock** — a per-worktree-git-dir `claude-session.lock`
  (`worktree-session-lock.sh`) recording the owning session id + PID; the
  *deterministic* "a live session owns this worktree" signal.
- **IN_USE (lsof)** — the *blunt* signal: any process holding an open handle
  under the worktree dir (`lsof +D`). A superset of session-lock that also
  catches editors/shells git cannot see.
- **Pattern A′** — trunk-based development where every change lands via a
  squash-merged PR whose required `hpc-ci` status is produced by HPC SLURM
  (not GitHub Actions). The substrate's automation only makes sense under it.
- **Fanout** — mirroring `main` from `origin` to the `chpc`/`ris`/`sandbox`
  remotes (`hpc/fanout_main.sh`).

## §2 Responsibilities (normative)

### §2.1 Worktree lifecycle

- R1. `/worktree-push <branch>` **MUST** create exactly one secondary worktree
  per branch and, under Pattern A′, **MUST** reject any branch prefix outside
  `{feature,fix,experiment,chore}/`. Doc-only work **MUST** use `chore/`
  (there is no `docs/` prefix).
- R2. Each command **MUST** run from the correct vantage: `push|pop|status|
  merge-pr` from the **primary**; `commit|close` from the **secondary**.
  Running from the wrong vantage **MUST** refuse (distinct exit code), never
  silently mutate.
- R3. `/worktree-pop` and `/worktree-merge-pr` **MUST NOT** remove a worktree
  that holds uncommitted work, a live session-lock, or (absent an explicit
  override) any live process handle. Removal **MUST** preserve a rescue ref
  (`refs/worktree-trash/<basename>`) so the tip is recoverable.

### §2.2 Concurrency & in-use gating

- R4. A **live session-lock** held by a *different* session **MUST** be a hard
  block on pop/merge (`session_lock`); it **MUST NOT** be bypassable by
  `--allow-editor` (it denotes an active writer). `--force` **MAY** override.
- R5. The `IN_USE` (lsof) signal **MUST** be reported with **named holders**
  (`PID|command`), not a bare count, so an operator can distinguish an idle
  editor from an active job (✅ `258731b`).
- R6. Editor-only holders (VS Code / Jedi / Pylance / JetBrains, classified by
  command **and** process-ancestry) on a clean tree with no session-lock
  **SHOULD** be bypassable via an explicit `--allow-editor` (operator asserts
  no unsaved buffers), so a passive editor handle does not force a full editor
  quit (✅ `65d25f8`). A **non-editor** holder (shell/job) **MUST NOT** be
  bypassed by `--allow-editor`.
- R7. Leftover **shells** whose cwd is the worktree **MAY** be reaped via
  `/worktree-close --reap-shells`, but only after operator confirmation and
  with hard rails: never the invoking session's own ancestry, never a
  non-shell, never a cwd outside the worktree (✅ `7dd9dd0`).

### §2.3 PR landing (Pattern A′)

- R8. `/worktree-merge-pr` **MUST** be the squash-merge-only path: rebase onto
  `origin/<default>` → ensure `hpc-ci` → squash-merge → pull → fanout → pop.
- R9. It **MUST** be **idempotent / resumable** via
  `~/.claude/state/worktree-merge-pr/<PR>.json`; re-invocation after an
  interrupted run **MUST** resume without double-merging.
- R10. The **CHANGELOG/fast-path** (push with `SKIP_HPC_CI=1` + post a fresh
  `hpc-ci=success` instead of running CI) **MUST** be taken only when the new
  tree is byte-identical — modulo `CHANGELOG.md` — to a SHA that **already
  carries a green `hpc-ci`**. It **MUST NOT** be inferred from a no-op or
  local pre/post-rebase diff (that admits Stage-3 *evasion*) (✅ `36f84af`).
- R11. Any post of an `hpc-ci` status **MUST** pass `--repo` to
  `post_pr_status.py` (the hardened script refuses to guess) (✅ `b2dfe33`).
- R12. `mergeStateStatus=BLOCKED` with a **missing** `hpc-ci` **MUST** trigger
  an explicit CI fire (not merely advise one); a **present** check
  (pending/failing) **MUST** be reported with its real state (✅ `7447e1c`).

### §2.4 Subprocess & poll hygiene (load-bearing — see §3)

- R13. Any **explicit** `hpc/ci_pr.sh` invocation from a substrate script
  **MUST** be **detached** (`nohup … > logfile 2>&1 & disown`), exactly as
  `hooks/pre-push` does. `ci_pr.sh` spawns a persistent SSH `ControlMaster`
  (`ControlPersist`) that outlives the call; an **attached** invocation leaves
  that master holding the caller's stdio pipe, hanging the next command
  substitution and stalling background-task completion (✅ `eeaf6ee`; the
  regression that motivated this MUST is §3.1).
- R14. Every CI **poll** **MUST** be bounded: each remote/`gh api` call
  **MUST** run under a per-call timeout (`timeout`/`gtimeout`), and the loop
  **MUST** terminate at its wall-clock deadline regardless of a hung call
  (✅ `eeaf6ee`).
- R15. A poll **MUST** distinguish *no status posted* (zero `hpc-ci` statuses)
  from *pending*; it **MUST NOT** wait the full timeout on a SHA that was never
  CI'd (✅ `7447e1c` grace-check).

### §2.5 Environment isolation

- R16. When a project provides `scripts/setup_worktree_env.sh`, `/worktree-push`
  **MUST** emit it (`WT_ENV_SETUP_SCRIPT`) so the env-clone block runs it
  instead of a bare `pip install -e` — `conda create --clone` freezes private
  editable siblings at a stale `setuptools-scm` version that a bare reinstall
  cannot repair (✅ `8393dda`).

## §3 Known vulnerabilities / failure modes

Each entry: cause → impact → status. Statuses reference `claude-infra` commits.

- §3.1 **Attached `ci_pr.sh` → SSH-ControlMaster pipe hang.** An explicit,
  *attached* `ci_pr.sh` fire (introduced `7447e1c`) left a persistent SSH master
  holding the wrapper's pipe → the next `$(gh api)` poll hung and the
  background task never signalled completion (2026-06-24 PR #175/#178 stuck
  polls; recovered by `TaskStop` + CLEAN resume). **✅ FIXED** `eeaf6ee` (R13).
- §3.2 **Unbounded poll.** A hung `gh api` froze the poll past its deadline
  (the deadline is only re-checked at the loop top). **✅ FIXED** `eeaf6ee`
  (R14).
- §3.3 **No-status read as pending.** GitHub's combined `.state` is `pending`
  for a commit with *zero* statuses, so a never-CI'd SHA polled to timeout.
  **✅ FIXED** `7447e1c` (R15) + grace-check that fires CI if none appears.
- §3.4 **Auto-fire skip.** Pushing a worktree branch (SHA-dedup, or
  pushed-from-primary) can silently skip the pre-push `hpc-ci` auto-fire,
  yielding a pending PR with no CI. **✅ MITIGATED** `7447e1c` (grace-check
  fires explicitly) — but R13 then made that fire safe.
- §3.5 **CHANGELOG-misclassification → Stage-3 evasion.** A no-op/local
  pre-vs-post-rebase diff was read as "CHANGELOG-only," skipping the real CI
  poll → un-CI'd code merged (PR #172). **✅ FIXED** `36f84af` (R10).
- §3.6 **`post_pr_status` without `--repo`.** Silent status-post failure on the
  hardened script. **✅ FIXED** `b2dfe33` (R11).
- §3.7 **VS Code / Jedi IN_USE trap.** An editor's LSP/file-watcher holds the
  worktree open after the *window* closes, blocking pop/merge until the *app*
  is quit. **✅ MITIGATED** `258731b` (named holders) + `65d25f8`
  (`--allow-editor`); operator-hygiene disposition documented per-project.
- §3.8 **Docs-only-vs-main fast-path (perf).** A docs-only PR that rebases runs
  a full Stage-3 because the gate compares vs the old branch tip, not `main`.
  **✅ FIXED** 2026-06-24 — added a second fast-path lane: when the net delta vs
  the merge target `origin/<default>` is docs-only (a strict allowlist that
  cannot admit code), the PR contributes nothing to CI and fast-paths. The
  merge target is green by branch protection, so no status read is needed. The
  classifier `_docs_only_vs_ref` opportunistically delegates to the project's
  `hpc/docs_only.sh` (present+executable) and otherwise uses a built-in
  allowlist kept in lock-step with it — so the substrate stays project-agnostic
  (no hard dependency). The R10 remote-tip lane is unchanged and runs first; the
  §3.8 lane only fires when R10 did not. Pinned by AC-WT-3b (structural) + the
  `_docs_only_vs_ref` behavioral cases D1–D4 in `worktree-merge-pr.test.sh`.

- §3.9 **`/clear` self-collision (session-lock).** A `/clear` does not restart
  the `claude` process, but the `SessionStart:clear` hook env can lack
  `$CLAUDE_CODE_SESSION_ID`, so `_owner_token()` drifts from the acquire-time
  session-id token. The post-`/clear` session then read its **own** lock as
  foreign → a spurious "WORKTREE SESSION COLLISION" warning, and the
  `/worktree-*` guards refused to act for the non-owning self (exit 6/7/3).
  **✅ FIXED** 2026-06-24 — `_owner_is_self` augments the token match with a
  same-process check: the lock's recorded PID == our live `claude`-ancestor PID
  (same-host, numeric) is recognized as self even when the token drifted. Two
  *genuinely* different sessions are distinct `claude` processes (distinct PIDs),
  so cross-session safety is unchanged. Pinned by `worktree-session-lock.test.sh`
  case 17 (mutation-verified) + a `CLAUDE_WT_LOCK_CLAUDE_PID` test seam.

## §4 Acceptance criteria (test anchors)

These **SHOULD** be backed by tests (cf. `worktree-{push,pop,session-lock}.test.sh`).
As of 2026-06-24 they are backed by `bin/worktree-merge-pr.test.sh` (§5).

- AC-WT-1 — no explicit `ci_pr.sh` invocation in the substrate runs attached;
  every one is `nohup … & disown` to a logfile (R13). _grep-assertable._
  **✅ tested** (structural: every fire is `nohup … &` + `disown`; no attached
  invocation; mutation-verified to fail on re-attachment).
- AC-WT-2 — every `gh api` poll call is wrapped in a bounded-time helper (R14).
  _grep-assertable._ **✅ tested** (every `gh -R "$REMOTE_SLUG" api` status poll
  is `_bounded`; helper defined + prefers `timeout`/`gtimeout`).
- AC-WT-3 — the fast-path gate refuses when the comparison base lacks a green
  `hpc-ci`, and when the non-CHANGELOG delta is non-empty (R10). **✅ tested**
  (structural: base is the `ls-remote` tip, `CHANGELOG.md` excluded,
  `CHANGELOG_ONLY=1` nested inside *both* the empty-diff and `=success` guards;
  mutation-verified to fail when the success-gate is removed). _A full mocked-`gh`
  end-to-end classification driver remains a follow-up enhancement._
- AC-WT-4 — `IN_USE` refusals emit `IN_USE_PROCS` (PID|command); `--allow-editor`
  bypasses editor-only but not shell/non-editor or session-lock holders (R5/R6).
  **✅ tested** (structural: named holders; session-lock + non-editor are
  unconditional hard blocks; `editor_only` is the only branch under the
  `--allow-editor` guard).
- AC-WT-5 — `--reap-shells` refuses own-ancestry, non-shell, and cwd-outside
  PIDs (R7). **✅ tested** in `worktree-close.test.sh` (drives the kill path with
  a hand-picked PID set: own-ancestry → `refused|own-session-ancestry`, a
  non-shell → `refused|not-a-shell`, a shell parked outside →
  `refused|cwd-outside-worktree`, a non-numeric token → `skipped|not-a-pid`, and
  a shell parked *inside* a clean tree → actually `terminated`; refused holders
  are asserted still-alive; mutation-verified; also pins the exit-10 primary
  vantage guard).
- AC-WT-6 — pop/merge preserve a rescue ref and never drop uncommitted work
  without `--force` (R3). **✅ tested** (structural: removal is delegated to
  `worktree-pop.sh` — inheriting its rescue ref + guards — with no direct
  `git worktree remove`; plus the R9 per-PR state-file journal).

## §5 Testing requirement (✅ closed 2026-06-24)

`worktree-merge-pr.sh` — the most failure-prone and most-edited substrate
script — previously had **no test harness**, unlike
`worktree-push`/`pop`/`session-lock`. Every 2026-06-24 regression (§3.1–§3.5)
shipped because there was no gate. **`bin/worktree-merge-pr.test.sh` now exists**
and pins AC-WT-1/2/3/4/6 in two layers:

- **Structural (grep-assertable):** the §2.4 detach + bounded-poll invariants,
  the §2.3 fast-path R10 gate (base = CI-green remote tip; CHANGELOG-excluded;
  success-gated), the §2.2 IN_USE gating, and pop-delegation. These are the
  invariants whose absence shipped §3.1/§3.2/§3.5 — each is mutation-verified to
  fail when the invariant is broken.
- **Behavioral:** the early refusal/vantage ladder (R1/R2) — `--help`, missing
  target, not-a-repo, not-primary (exit 10), not-Pattern-A′ (exit 11),
  `gh`-unavailable (exit 15) — driven with no `gh`/network dependency.

A full mocked-`gh` end-to-end driver exercising the §2.3 classification through
an actual rebase+poll **SHOULD** still be added (it would pin AC-WT-3's runtime
behavior, not just its source shape); until then the structural gate stands in.
Changes to `worktree-merge-pr.sh` **MUST** keep this harness green and **MUST**
still be reviewed against §2.4 by hand for anything the grep layer cannot see.
