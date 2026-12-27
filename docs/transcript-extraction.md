# Transcript Extraction — the one authoritative recipe

How to locate a Claude Code session's raw `.jsonl` transcript and recover semantics from
it **without overflowing the context you are trying to protect**.

This file is the single source for that recipe. Consumers:

| consumer | uses it for |
|---|---|
| `~/.claude/commands/handoff.md` § Step 0 | locating the live transcript to gauge headroom |
| `~/.claude/commands/handoff.md` § Step E | copying raw material into an emergency tranche |
| `~/.claude/commands/recover.md` § Step 1E | reconstructing a canonical doc from a tranche |
| `~/.claude/commands/handoff-from-transcript.md` | **post-compaction** handoff |

⚠️ Those commands currently still carry inline copies of parts of this recipe. De-duplicating
them (replacing the inline blocks with a citation) is a **separate, verifiable change** —
they are live, load-bearing commands and gutting them without testing is how both break at
once. Until that lands, **this file wins on any disagreement.**

---

## 1. Where the transcript is

One `.jsonl` per session, under a directory keyed by the **munged cwd** — `/`, `_` and `.`
all mapped to `-`:

```bash
# THIS project's session dir; newest .jsonl in it is the live session.
_cwd="$PWD"; command -v cygpath >/dev/null 2>&1 && _cwd="$(cygpath -w "$PWD")"   # Git Bash: D:\x
D=~/.claude/projects/"$(printf '%s' "$_cwd" | sed 's#[:\\/_.]#-#g')"
T=$(ls -t "$D"/*.jsonl 2>/dev/null | head -1)
[ -z "$T" ] && T=$(ls -t ~/.claude/projects/*/*.jsonl 2>/dev/null | head -1)
echo "transcript: $T"; echo "bytes: $(wc -c < "$T" 2>/dev/null)"
```

⛔ **Never use a bare `ls -t ~/.claude/projects/*/*.jsonl`.** It returns whichever *other*
session was written most recently — not yours. The global glob is a last-resort fallback
only, and reading the wrong session's transcript fails **silently**: you get a real,
plausibly-formatted document about somebody else's work.

### Measured properties (2026-10-16, analytic_signal_sst)

- **One file per session**, named by session UUID; 3 sessions ⇒ 3 files.
- **Append-only, full history**: a long session's file held the entire session
  (6,456,994 bytes / 3,478 lines) with its last record timestamped at the moment of
  measurement.
- **Exact identity:** `$CLAUDE_CODE_SESSION_ID` equals the live session's `.jsonl`
  basename, so `"$D/$CLAUDE_CODE_SESSION_ID.jsonl"` names the transcript with no mtime
  guess. Prefer it over `ls -t` wherever the env var is set.
- **Survival across compaction: MEASURED (3/3), on operator-UNISSUED compactions.**
  Compaction writes a `{"type":"system","subtype":"compact_boundary"}` record into the
  *same* file. On three compacted sessions (boundary at line 804/890, 1100/1343,
  1566/1833) every pre-boundary record was intact and the file carried one `sessionId`.
- 🪤 **`compactMetadata.trigger` is NOT evidence of who compacted.** All three record
  `"manual"`, yet the operator issued no `/compact` in any of them (stated for feature-dt,
  2026-10-16), and the transcripts agree: no `/compact` command precedes any boundary,
  only metadata records and then the "ran out of context" continuation message. Two are
  preceded by an `away_summary` (idle) record ~52 min earlier, which matches the reported
  idle misfire. Never label a compaction manual/auto from this field. Look for an actual
  `/compact` user record before the boundary, or ask.

### What is NOT in it

Sub-agent transcripts and background-command logs live **only** here — the main transcript
holds only the relayed summaries:

```bash
_cwd="$PWD"; command -v cygpath >/dev/null 2>&1 && _cwd="$(cygpath -w "$PWD")"   # Git Bash: D:\x
P="$(printf '%s' "$_cwd" | sed 's#[:\\/_.]#-#g')"
_tmp=/private/tmp; [ -n "${TEMP:-}" ] && command -v cygpath >/dev/null 2>&1 && _tmp="$(cygpath -u "$TEMP")"
TASKS=$(ls -dt "$_tmp"/claude-*/"$P"/*/tasks 2>/dev/null | head -1)
[ -z "$TASKS" ] && TASKS=$(ls -dt "$_tmp"/claude-*/*/*/tasks 2>/dev/null | head -1)
```

A reconstruction that ignores `tasks/` loses every workflow and subagent result.

---

## 2. Bounded extraction — never read it whole

A multi-MB `.jsonl` read whole will overflow. Extract targeted slices:

```bash
# (a) human-readable conversation backbone: user + assistant TEXT only, skipping the
#     large tool_result blocks that dominate the byte count.
jq -r 'select(.message.role=="user" or .message.role=="assistant") | .message.content?
       | if type=="array" then (map(select(.type=="text").text) | join("\n")) else . end' \
   "$T" 2>/dev/null | tail -400

# (b) anchors: branches, PRs, rulings, next steps
grep -aoiE "chore/[a-z-]+|fix/[a-z-]+|feature/[a-z-]+|#[0-9]{2,4}|decided|ruling|next[: ]" \
   "$T" | sort -u | tail -60
```

⛔ **`tail -400` and `tail -60` are CAPS, and silent truncation reads as "covered
everything".** On a 3,478-line transcript, `tail -400` discards ~88 % of the conversation —
most of it the *early* decisions, which are usually the load-bearing ones. **Say what was
dropped**, in the output and in any document produced from it. Widen the window
deliberately (e.g. `tail -1200`, or a `sed -n` range) when the early session matters.

---

## 3. Three rules for anything built on this

**(a) Label provenance per claim.** A reconstruction mixes three epistemic classes, and
collapsing them is the failure mode that matters:

- **WITNESSED** — still in live context; you saw it this turn.
- **RECONSTRUCTED** — recovered from the transcript; you are reading, not remembering.
- **ABSENT** — could not be determined; say so rather than inferring.

The transcript holds every message but **not the reasoning about what mattered** — that is
exactly what compaction evicts. So a transcript-sourced handoff is better than a
post-compaction live one and *worse* than a pre-compaction one. An unlabelled document
reads as authoritative and the next `/recover` will consume it at full confidence.

**(b) Refuse rather than resolve.** If the session's transcript cannot be *uniquely*
identified, stop and list the candidates. Do not fall back to a lexical or mtime guess —
see the silent-failure note in §1.

**(c) Secret hygiene.** Raw `.jsonl` may contain credentials, tokens and private paths.
**Summarize; never paste raw log lines** into a committed document. An emergency tranche is
raw material and must not linger:

```bash
rm -rf "$S" && echo "deleted emergency tranche $S"
```

---

## 4. Output convention

A reconstruction produces the **same artifact a normal `/handoff` would**: a crafted,
compressed `docs/handoffs/handoff_<UTC-date>_<slug>.md` (`date -u +%Y-%m-%d`) carrying the
`**Seat:**` provenance line that `/recover`'s seat check reads — objective, state of play
verified against live `git`/`gh`, the single next action, undocumented rulings, open risks.

**Verify against live state before writing.** A transcript is a record of what was *said*;
a PR it calls in-flight may since have landed, failed, or moved.

```bash
git add docs/handoffs/ && git commit --no-verify \
  -m "docs(handoff): <slug> (reconstructed from transcript)" -- docs/handoffs/
```
