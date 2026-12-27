---
description: Write a compressed, audit-committed handoff doc before /clear (context-aware; emergency-safe).
argument-hint: "[optional short slug for the handoff filename]"
---

You are writing a **handoff document** so that, after the operator runs `/clear`, a
fresh session can resume this work with the least reconstruction. A handoff does **not**
save session state — it is *crafted, compressed* information: what a competent successor
most needs, and nothing that merely duplicates the repo. Follow this procedure.

## Step 0 — Gauge context headroom (this decides Normal vs Emergency)

> 📄 **Authoritative transcript recipe: `~/.claude/docs/transcript-extraction.md`.**
> The locate-the-transcript block below (and the tranche copy in Step E) are inline
> copies. On any disagreement that file wins — it also records what is NOT in the main
> transcript (subagent + background logs), the extraction caps, and the secret-hygiene
> rules. De-duplicating these inline blocks is a separate, verifiable change.

Estimate remaining context. Prefer the operator's own `/context` reading if they've
shared one this session (you cannot invoke `/context` yourself — it is operator-typed).
Otherwise take a cheap proxy from the live session transcript (the active session's
`.jsonl` is rewritten on every turn, so the freshest one is this session):

```bash
# Scope to THIS project's session dir — Claude Code keys ~/.claude/projects/<dir> by the
# cwd with / _ . all mapped to '-'. The newest .jsonl in that dir is the live session
# (it's rewritten every turn). Fall back to global most-recent only if the dir is absent.
# (Do NOT use a bare `ls -t ~/.claude/projects/*/*.jsonl` — it grabs whichever OTHER
#  session was written most recently, not yours.)
_cwd="$PWD"; command -v cygpath >/dev/null 2>&1 && _cwd="$(cygpath -w "$PWD")"   # Git Bash: D:\x
D=~/.claude/projects/"$(printf '%s' "$_cwd" | sed 's#[:\\/_.]#-#g')"
T=$(ls -t "$D"/*.jsonl 2>/dev/null | head -1)
[ -z "$T" ] && T=$(ls -t ~/.claude/projects/*/*.jsonl 2>/dev/null | head -1)
echo "transcript: $T"; echo "bytes: $(wc -c < "$T" 2>/dev/null)"
```

Decide: if you are clearly context-starved — the operator says ~95%+ used, or this has
been a very long, tool-heavy session — take the **EMERGENCY PATH (Step E)**. Otherwise
take the **NORMAL PATH (Step N)**. When unsure: comfortable headroom → Normal; thin
headroom → Emergency. A truncated-but-safe handoff beats losing information to an
auto-compaction that fires while you're still writing.

## Step N — Normal path (crafted, compressed)

Write `docs/handoffs/handoff_<UTC-date>_<slug>.md` (`date -u +%Y-%m-%d`; slug from the
command argument, else a 3–5 word kebab summary of the current focus).

**First line of the document must be the provenance line**, exactly:

```markdown
**Seat:** <seat-tag> · **Branch:** <branch-at-write-time>
```

where `<seat-tag>` is `primary` in the main clone, else the worktree basename with the
repo-name prefix stripped (`analytic_signal_sst-feature-fig-F3` → `feature-fig-F3`); the
block below computes it as `$SEAT`. `/recover` parses this and warns when a seat reads a
handoff another seat wrote — the one cheap check that catches every variant of a
cross-seat mix-up. Then the sections — keep each tight and high-signal:

- **Objective** — the one thing being worked on now, 1–2 sentences.
- **State of play** — DONE vs IN-FLIGHT. Name branches, PRs (with `#` and their *live*
  `hpc-ci`/merge status), and any background jobs. Verify against `git`/`gh` — do not
  guess.
- **Next concrete action** — the single next step, specific enough to execute cold.
- **Decisions & rulings this session** not yet written into a spec/doc/PR — the
  reasoning a successor would otherwise have to re-derive.
- **Open questions / risks** — what's unresolved or fragile.
- **Artifacts / links** — any Artifacts you published this session (retrieve them with the
  Artifact tool's `action: "list"`): record each **title + URL**. The published page
  survives `/clear`, but its URL is otherwise lost from context and cannot be updated
  later without it. (PR URLs are already covered under State of play.)
- **Transcript** — the path from Step 0; record it as the fallback source of truth, and
  note it is ephemeral.

**Do NOT**: dump full state, restate git history, re-explain the codebase, or link to
memory files — those accumulate cruft and slow future sessions. Compress the *session*,
don't duplicate the *repo*.

Then commit it (durable across `/clear`; rides into the next PR for audit) without
paying the heavy gate. **Never commit a handoff onto the primary's `main`, and never leave
the primary parked off `main`.** If you're on `main`, auto-create a `chore/handoff-<date>`
branch, commit there, then **switch back to `main`** — the handoff lives on the branch and
`/recover` reads it from there without moving the primary:

⛔ **ONE handoff doc per branch.** `/recover` REFUSES to read a branch that adds two or
more `handoff_*.md`, so a second doc here produces a handoff that cannot be read back
without naming its path. The guard below therefore refuses at the **writer**, where the
fix is cheap, instead of leaving it to be discovered at the reader when someone is
already context-starved. (The `|| git switch "$B"` reuse below is exactly how a branch
silently acquires a second doc: two handoffs on the same UTC date.)

```bash
mkdir -p docs/handoffs
STARTED_ON="$(git branch --show-current)"

# SEAT tag — identical derivation to /recover's, so the two agree by construction.
PRIMARY_ROOT=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
REPO=$(basename "${PRIMARY_ROOT:-$PWD}")
WT=$(basename "$(git rev-parse --show-toplevel 2>/dev/null || printf '%s' "$PWD")")
case "$WT" in ("$REPO") SEAT=primary;; ("$REPO"-*) SEAT=${WT#"$REPO"-};; (*) SEAT="$WT";; esac
echo "seat: $SEAT"      # ← use this in the **Seat:** provenance line of the document

if [ "$STARTED_ON" = "main" ]; then
  # SEAT-QUALIFIED branch. Two seats handing off on one UTC date would otherwise land on
  # the same chore/handoff-<date> name; /recover parses the date out of the name, so they
  # would tie and it would refuse BOTH. The suffix makes each seat's branch selectable —
  # /recover prefers the branch qualified to the reading seat.
  B="chore/handoff-$(date -u +%Y-%m-%d)-$SEAT"
  git switch -c "$B" 2>/dev/null || git switch "$B"   # create, or reuse if it exists
fi

# BASE for "what does this branch ADD?". `main..HEAD` was wrong twice over, and the
# two bugs are INDEPENDENT — both fixes below are load-bearing:
#
#   (a) TWO-DOT IS DIRECTION-BLIND. `A..B` reports files differing in EITHER
#       direction, so a doc present on main but absent here (branch merely BEHIND)
#       reads identically to one this branch ADDS. `--diff-filter=A` restricts the
#       answer to additions.
#
#   (b) LOCAL `main` IS SHARED BY EVERY WORKTREE, AND IT LAGS. Every worktree points
#       into ONE .git, so the primary clone's `main` ref is every seat's `main`. When
#       the primary has not pulled, each seat silently compares against a stale base
#       and counts already-landed handoffs from OTHER seats as its own. Comparing
#       against origin/main is what actually fixes this; the three-dot form then scopes
#       the diff to the merge-base, which is the correct question when the branch is
#       BEHIND as well as ahead.
#
# Measured 2026-08-29: the kinetics seat could not /handoff at all. Against a primary
# `main` four commits stale it saw 2 docs — its own, plus the aortic seat's ALREADY
# LANDED handoff_2026-08-28_standalone-aortic-idif.md — and refused. Against
# origin/main... it saw 1 and proceeded. Its branch was 1 ahead / 0 behind the whole
# time; nothing was wrong in that seat.
# The load-bearing fix is (b): origin/main instead of the shared local ref. That ref is
# only as fresh as the last fetch, so refresh it — best-effort, never fatal. An offline
# stale origin/main still beats local main, which no seat but the primary ever advances.
git fetch --quiet origin main 2>/dev/null || true
HANDOFF_BASE=$(git rev-parse --verify --quiet origin/main >/dev/null 2>&1 \
                 && echo origin/main || echo main)   # no remote -> degrade to local main

# GUARD: does this branch ALREADY commit a handoff doc? Same predicate /recover uses,
# so writer and reader agree by construction. The doc just written is still uncommitted,
# so it does not appear here.
PRIOR=$(git diff --diff-filter=A --name-only "$HANDOFF_BASE"...HEAD -- docs/handoffs/ \
          2>/dev/null | grep -E 'handoff_.*\.md$')

if [ -n "$PRIOR" ]; then
  echo "⛔ /handoff REFUSES: $(git branch --show-current) already carries a handoff doc:"
  printf '%s\n' "$PRIOR" | sed 's/^/     /'
  echo "   A branch gets ONE. Nothing was committed; your new file is still in the"
  echo "   working tree, uncommitted. Preferred fix: FOLD its content into the doc above"
  echo "   (a handoff is 'what a successor needs now', so the newer text supersedes),"
  echo "   then delete the new file and commit the update."
  echo "   ⚠️ Do NOT just branch again with the same date — two chore/handoff-<same-date>"
  echo "   branches TIE under /recover's name-date rule and it will refuse both."
else
  # NEVER pipe `git commit` through head/tail/grep — they exit 0 and mask the real exit
  # code (the 2026-05-15 c230d6c "exit code 0" was exactly this). Redirect, print rc.
  git add docs/handoffs/ && \
    git commit --no-verify -m "docs(handoff): <slug>" -- docs/handoffs/ > /tmp/handoff_commit.log 2>&1
  echo "commit rc=$?"; tail -3 /tmp/handoff_commit.log
fi

HANDOFF_BRANCH="$(git branch --show-current)"
# Restore the primary to main (the primary-stays-on-main invariant) — only if we branched.
[ "$STARTED_ON" = "main" ] && git switch main
echo "handoff branch: $HANDOFF_BRANCH; primary now on: $(git branch --show-current)"

# R2: print the exact re-entry command. Selection is a fallback for when nobody wrote the
# path down — so write it down. This one line makes the whole heuristic optional, and is
# the only invocation immune to every selection failure mode by construction.
# Derived from what actually committed, not from what we intended to write.
HANDOFF_DOC=$(git diff --diff-filter=A --name-only "$HANDOFF_BASE"..."$HANDOFF_BRANCH" \
                -- docs/handoffs/ 2>/dev/null \
                | grep -E 'handoff_.*\.md$' | head -1)
[ -n "$HANDOFF_DOC" ] && echo "RESUME WITH:  /recover $HANDOFF_DOC" \
                      || echo "⚠️ nothing committed — no resume path to give"
```

Tell the operator the **handoff branch** (`chore/handoff-<date>`) and that the primary is
back on `main`. The handoff rides into the next PR for audit — fold that branch in, or land
it, later. (If you were already on a feature/fix branch, no auto-branch happens: the
handoff simply rides into that branch's PR, and the primary is left where it was.)

## Step E — Emergency path (minimal context consumption)

Context is nearly exhausted; spend as few tokens as possible so an auto-compaction does
not fire mid-handoff. Do **not** craft prose, analyze, or commit anything. Just snapshot
the raw session material to a **durable, NON-repo, NON-committed tranche**, then stop:

```bash
TS=$(date -u +%Y-%m-%dT%H%M%SZ); S=~/.claude/handoffs/session_$TS; mkdir -p "$S"
_cwd="$PWD"; command -v cygpath >/dev/null 2>&1 && _cwd="$(cygpath -w "$PWD")"   # Git Bash: D:\x
P="$(printf '%s' "$_cwd" | sed 's#[:\\/_.]#-#g')"   # munged cwd = this project's session-dir key
# (1) main transcript — superset of the live context. Scope to THIS project's session dir
#     (newest .jsonl in it = the live session); fall back to global most-recent. A bare
#     `ls -t ~/.claude/projects/*/*.jsonl` copies the WRONG session's raw log — do not use.
T=$(ls -t ~/.claude/projects/"$P"/*.jsonl 2>/dev/null | head -1)
[ -z "$T" ] && T=$(ls -t ~/.claude/projects/*/*.jsonl 2>/dev/null | head -1)
cp "$T" "$S/transcript.jsonl" 2>/dev/null
# (2) active plan files
cp ~/.claude/plans/*.md "$S/" 2>/dev/null
# (3) sub-agent transcripts + background-command logs — these live ONLY here, NOT in the
#     main transcript (it holds only relayed summaries). Scope to this project's tmp dir
#     (same munge), newest tasks dir; fall back to global.
_tmp=/private/tmp; [ -n "${TEMP:-}" ] && command -v cygpath >/dev/null 2>&1 && _tmp="$(cygpath -u "$TEMP")"
TASKS=$(ls -dt "$_tmp"/claude-*/"$P"/*/tasks 2>/dev/null | head -1)
[ -z "$TASKS" ] && TASKS=$(ls -dt "$_tmp"/claude-*/*/*/tasks 2>/dev/null | head -1)
[ -n "$TASKS" ] && cp -R "$TASKS" "$S/tasks" 2>/dev/null
echo "emergency tranche → $S"; ls -la "$S"
```

⚠️ **Do NOT commit anything to the repo.** The tranche is raw `.jsonl` that may contain
secrets, so it must never enter git. It lives only in `~/.claude/handoffs/session_<TS>/`.
Then tell the operator, in one line: *emergency tranche saved; run `/clear`, then
`/recover`* — `/recover` will reconstruct a clean, secret-free canonical handoff doc from
the tranche, commit **that**, and delete the tranche. Stop — do not elaborate.

## After either path

Tell the operator the handoff file path, whether it committed, and that it's safe to run
`/clear` (then `/recover` in the fresh session).
