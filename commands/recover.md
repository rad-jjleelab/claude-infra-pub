---
description: After /clear, reconstruct salient session state — from a normal handoff doc, or from an emergency tranche (which it turns into a canonical committed doc, then deletes).
argument-hint: "[optional path to a specific handoff doc]"
---

The operator has run `/clear` and wants to resume prior work. First decide which mode
you're in, then reconstruct — always **verifying against live state**, since a handoff is
a snapshot that may have drifted (a PR it called "in-flight" may since have landed,
failed, or moved).

## Step 1 — Emergency tranche, or normal handoff?

An emergency `/handoff` (context was ~95%+) leaves a raw, **non-committed** tranche and
NO committed doc; a normal `/handoff` leaves a committed doc and no tranche. Check for a
tranche first:

```bash
ls -dt ~/.claude/handoffs/session_*/ 2>/dev/null | head -1
```

- **Tranche found → EMERGENCY RECONSTRUCTION (Step 1E).**
- **No tranche → NORMAL (Step 1N).**

## Step 1E — Emergency reconstruction (build the canonical doc, then delete the tranche)

> 📄 **Authoritative transcript recipe: `~/.claude/docs/transcript-extraction.md`.**
> The jq/grep block below is an inline copy. That file wins on any disagreement, and
> adds three rules this step does not state: label each claim WITNESSED /
> RECONSTRUCTED / ABSENT, refuse rather than resolve an ambiguous transcript, and treat
> `tail -400` as a CAP to announce (it drops ~88 %% of a 3.5k-line session).

The tranche holds `transcript.jsonl` (the full session — **MBs; do NOT read it whole, it
will overflow**), `tasks/` (sub-agent transcripts + bg logs), and plan files. You have
fresh headroom now, so reconstruct semantics by **targeted extraction**, not bulk reads:

```bash
S=$(ls -dt ~/.claude/handoffs/session_*/ 2>/dev/null | head -1)
# pull just the human-readable conversation backbone (user + assistant text), skipping
# large tool_result blocks; fall back to grep if the schema differs:
jq -r 'select(.message.role=="user" or .message.role=="assistant") | .message.content?
       | if type=="array" then (map(select(.type=="text").text) | join("\n")) else . end' \
   "$S/transcript.jsonl" 2>/dev/null | tail -400
# key anchors: branches, PRs, rulings, next steps
grep -aoiE "chore/[a-z-]+|fix/[a-z-]+|feature/[a-z-]+|#[0-9]{2,4}|decided|ruling|next[: ]" "$S/transcript.jsonl" | sort -u | tail -60
ls "$S/tasks" 2>/dev/null | head; ls "$S"/*.md 2>/dev/null
```

From that, write the **canonical** `docs/handoffs/handoff_<UTC-date>_<slug>.md` — the same
crafted, compressed doc a normal `/handoff` would have produced (objective; state of play
with live PR status; next concrete action; undocumented rulings; open risks). Keep it
secret-free — summarize, never paste raw log lines. **Verify against live state (Step 2)
before writing.** Commit it:

```bash
git add docs/handoffs/ && git commit --no-verify -m "docs(handoff): <slug> (reconstructed from emergency tranche)" -- docs/handoffs/
```

Then **delete the tranche** — raw `.jsonl` may contain secrets and must not linger:

```bash
rm -rf "$S" && echo "deleted emergency tranche $S"
```

Proceed to Step 3.

## Step 1N — Normal handoff

A normal `/handoff` commits its doc on a `chore/handoff-<date>` branch and returns the
primary to `main`, so the newest handoff is usually NOT in the current branch's working
tree — read it from that branch **without switching** (keeps the primary on `main`).

⛔ **This selection REFUSES rather than resolves.** Reading the wrong handoff is silent:
you get a real, plausibly-formatted document, and nothing tells you it belongs to another
day — or to another *seat*. Every ambiguity below therefore stops and lists candidates
instead of guessing. When it stops, re-invoke naming the document — `/recover <path>` is
the only invocation that bypasses selection entirely.

⚠️ **Selection is shared across worktrees, so it must be seat-aware.** Every worktree's
`.git` points into the primary's, so `for-each-ref` returns **identical refs from every
seat** — the branch heuristic alone cannot tell whose handoff it found, and no
tie-breaking can fix that, because the input is the same everywhere. A handoff that rode
a feature branch (the case `/handoff` explicitly supports) was therefore unreachable
whenever *any* `chore/handoff-*` branch existed, which in a multi-worktree repo is
always. Resolution order below is: **explicit path → this seat's own branch → this seat's
qualified branches → anyone's, and say so.**

```bash
# ── ARG: the command argument, if one was given. A PATH to a handoff doc (preferred —
#    bypasses all selection), or a branch name (skips branch selection, still checks files).
ARG=""   # ← substitute the command argument here, if any

# ── SEAT identity. `git worktree list` always lists the primary first, so the repo name
#    comes from there and the seat tag is this worktree's suffix ("primary" in the clone).
PRIMARY_ROOT=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
REPO=$(basename "${PRIMARY_ROOT:-$PWD}")
WT=$(basename "$(git rev-parse --show-toplevel 2>/dev/null || printf '%s' "$PWD")")
case "$WT" in ("$REPO") SEAT=primary;; ("$REPO"-*) SEAT=${WT#"$REPO"-};; (*) SEAT="$WT";; esac

# R5: warn when a doc's own provenance line disagrees with the seat reading it.
show_handoff() {   # $1 = "<ref>:<path>" (read without switching) or a plain path
  case "$1" in (*:*) TXT=$(git show "$1" 2>/dev/null);; (*) TXT=$(cat "$1" 2>/dev/null);; esac
  DS=$(printf '%s\n' "$TXT" | sed -n 's/^\*\*Seat:\*\* *\([A-Za-z0-9._-]*\).*/\1/p' | head -1)
  [ -n "$DS" ] && [ "$DS" != "$SEAT" ] && \
    echo "⚠️  PROVENANCE MISMATCH: this handoff declares seat '$DS'; you are on '$SEAT'."
  printf '%s\n' "$TXT"
}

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

RESOLVED=0

# ── 0. Explicit path wins outright.
if [ -n "$ARG" ] && [ -f "$ARG" ]; then
  echo "reading handoff from explicit path: $ARG"; show_handoff "$ARG"; RESOLVED=1
fi

# ── R1. THIS SEAT'S OWN handoff, before any cross-seat selection. Same predicate the
#    /handoff writer guard uses, so reader and writer agree by construction (the writer
#    already refuses >1, making that arm unreachable rather than merely unlikely).
if [ "$RESOLVED" = 0 ] && [ -z "$ARG" ]; then
  SELF=$(git diff --diff-filter=A --name-only "$HANDOFF_BASE"...HEAD -- docs/handoffs/ \
           2>/dev/null | grep -E 'handoff_.*\.md$')
  NSELF=$(printf '%s\n' "$SELF" | grep -c .)
  if [ "$NSELF" -eq 1 ]; then
    echo "reading THIS seat's handoff ($SEAT) from current branch $(git branch --show-current): $SELF"
    show_handoff "HEAD:$SELF"; RESOLVED=1
  elif [ "$NSELF" -gt 1 ]; then
    echo "⛔ /recover REFUSES: the current branch adds $NSELF handoff docs; pick one:"
    printf '%s\n' "$SELF" | sed 's/^/     /'; RESOLVED=1
  fi
fi

if [ "$RESOLVED" = 0 ]; then
  # ── 1. Candidates. EXCLUDE *-cont / *-cont<n>: `worktree-land.sh` mints "<merged-branch>-cont{n}"
  #    after EVERY landing, so a stale chore/handoff-* branch acquires a fresh commit
  #    date whenever ANYONE lands a PR. A -cont branch is a landing artifact, never a
  #    handoff. Rows are "<name-date>|<committerdate>|<short-branch>", deduped across
  #    local and remote-tracking copies (newest commit wins per branch).
  ROWS=$(git for-each-ref --format='%(refname:short)|%(committerdate:iso8601-strict)' \
           'refs/heads/chore/handoff-*' 'refs/remotes/*/chore/handoff-*' 2>/dev/null |
    while IFS='|' read -r ref cd; do
      # NB: leading-paren patterns are required — a bare `chore/*)` inside $( ) is a
      # syntax error under POSIX sh (macOS /bin/sh), though bash and zsh accept it.
      case "$ref"   in (chore/*) short="$ref";; (*) short="${ref#*/}";; esac
      case "$short" in (*-cont|*-cont[0-9]|*-cont[0-9][0-9]|*-cont[0-9][0-9][0-9]) continue;; esac
      nd=$(printf '%s\n' "$short" | sed -n 's/.*handoff-\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\).*/\1/p')
      printf '%s|%s|%s\n' "${nd:-0000-00-00}" "$cd" "$short"
    done | sort -t'|' -k3,3 -k2,2r | awk -F'|' '!seen[$3]++')

  # ── 1b. PREFERENCE: restrict to branches seat-qualified to THIS worktree
  #    (`chore/handoff-<date>-<seat>`, written by /handoff). This is what makes seat
  #    qualification worth anything: without it two seats on one UTC date parse to the
  #    same name-date and BOTH get refused below. Covers the seat that ran /handoff while
  #    on main — the writer commits to chore/handoff-<date>-<seat> and switches back, so
  #    R1 above finds nothing for it. OWNED=0 means we are about to read someone else's.
  MINE=$(printf '%s\n' "$ROWS" | awk -F'|' -v s="-$SEAT" \
           'length($3) > length(s) && substr($3, length($3)-length(s)+1) == s')
  if [ -n "$MINE" ]; then ROWS="$MINE"; OWNED=1; else OWNED=0; fi

  if [ -n "$ARG" ]; then
    HB="$ARG"                                    # explicit branch: trust it, skip to files
  elif [ -z "$ROWS" ]; then
    HB=""                                        # none → current-branch case below
  else
    # ── 2. Rank by the date IN THE NAME (committerdate only breaks ties within a date).
    BY_NAME=$(printf '%s\n' "$ROWS"   | sort -t'|' -k1,1r -k2,2r | head -1)
    BY_COMMIT=$(printf '%s\n' "$ROWS" | sort -t'|' -k2,2r        | head -1)
    TOPDATE=${BY_NAME%%|*}
    NTIED=$(printf '%s\n' "$ROWS" | awk -F'|' -v d="$TOPDATE" '$1==d' | grep -c .)

    # ── 3. REFUSE on either disagreement. Both mean "the name stopped tracking content".
    if [ "$BY_NAME" != "$BY_COMMIT" ] || [ "$NTIED" -gt 1 ]; then
      echo "⛔ /recover REFUSES: handoff branch selection is ambiguous."
      [ "$BY_NAME" != "$BY_COMMIT" ] && echo "   newest by NAME-date (${BY_NAME##*|}) != newest by COMMIT-date (${BY_COMMIT##*|})"
      [ "$NTIED" -gt 1 ] && echo "   $NTIED branches share the newest name-date $TOPDATE"
      echo "   candidates (name-date | commit-date | branch):"
      printf '%s\n' "$ROWS" | sort -t'|' -k1,1r -k2,2r | sed 's/^/     /'
      echo "   Re-invoke naming the document:  /recover docs/handoffs/handoff_<date>_<slug>.md"
      return 2>/dev/null || exit 1
    fi
    HB=${BY_NAME##*|}
  fi

  if [ -n "$HB" ]; then
    # ── 4. The handoff file(s) this branch ADDS vs origin/main. Exactly one, or refuse.
    #    ⛔ There is deliberately NO whole-tree fallback. An empty result means "this
    #    branch contributes no handoff" (usually: already merged) — a reason to STOP,
    #    never to glob `git ls-tree` and take a lexical `tail -1`, which silently
    #    resolves to an unrelated older document.
    FILES=$(git diff --diff-filter=A --name-only "$HANDOFF_BASE"..."$HB" -- docs/handoffs/ \
              2>/dev/null | grep -E 'handoff_.*\.md$')
    NF=$(printf '%s\n' "$FILES" | grep -c .)
    if [ "$NF" -eq 0 ]; then
      echo "⛔ /recover REFUSES: branch $HB adds no handoff_*.md vs $HANDOFF_BASE (already merged?)."
      echo "   Name the document explicitly:  /recover docs/handoffs/handoff_<date>_<slug>.md"
    elif [ "$NF" -gt 1 ]; then
      echo "⛔ /recover REFUSES: branch $HB adds $NF handoff docs; pick one:"
      printf '%s\n' "$FILES" | sed 's/^/     /'
    else
      # R4: never render another seat's handoff silently. This is the exact substitution
      # that reads as success — a real, plausibly-formatted doc about the wrong work.
      if [ "${OWNED:-0}" = 0 ] && [ -z "$ARG" ]; then
        echo "⚠️  NOT THIS SEAT'S HANDOFF. You are '$SEAT'; $HB is not seat-qualified to you."
        echo "   Reading it anyway because nothing of yours was found. If this is the wrong"
        echo "   work, your own handoff may ride a feature branch — re-invoke with its path."
      fi
      echo "reading handoff from branch $HB: $FILES"
      show_handoff "$HB:$FILES"     # read WITHOUT switching — primary stays on main
    fi
  elif [ -z "$ARG" ]; then
    # Last resort: no handoff branch anywhere AND the current branch adds none (R1 found
    # nothing). Only a repo that commits handoffs straight to main reaches this. Picking
    # by mtime IS a guess, so it is announced rather than rendered silently.
    LAST=$(ls -t docs/handoffs/handoff_*.md 2>/dev/null | head -1)
    if [ -n "$LAST" ]; then
      echo "⚠️  LAST RESORT: no handoff branch, and this branch adds none. Falling back to"
      echo "   the newest file by MTIME — a guess, not a derivation: $LAST"
      show_handoff "$LAST"
    else
      echo "⛔ /recover found no handoff at all (no branch, none on this branch, none on disk)."
      echo "   If one exists, name it:  /recover docs/handoffs/handoff_<date>_<slug>.md"
    fi
  fi
fi
```

Read that one handoff. (Do not sweep the whole `docs/handoffs/` history.) Note the branch
`$HB` so that, when you resume work, you fold it into the next PR for audit.

**If it refuses, do not hand-patch the selection** — re-invoke with the path. A refusal
means the branch name no longer identifies the content, and picking "the obvious one" by
eye reintroduces exactly the guess this removed.

## Step 2 — Verify live state (don't trust the snapshot blindly)

```bash
git branch --show-current; git log --oneline -5; git status -s; git worktree list
gh pr list --state open --json number,title,headRefName -q '.[] | "#\(.number) \(.headRefName) — \(.title)"' 2>/dev/null
```

For any PR the handoff named, check its real status (`gh pr view <#> --json state,statusCheckRollup`).
Reconcile: what the handoff called in-flight — has it since landed / failed / moved?

## Step 3 — Brief the operator, then continue

In a few lines: the **objective**, where things **actually stand now** (handoff ∩ verified
live state), and the **single next action**. Flag any drift between the handoff and reality.
Then pick the work back up.

**Do NOT** re-read memory files or sweep the repo to "catch up" — the handoff (or the
reconstructed doc) plus live `git`/`gh` state is deliberately sufficient. Pulling in more
just reconsumes the context the handoff was designed to save.
