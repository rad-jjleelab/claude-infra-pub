---
description: Post-compaction handoff — reconstruct a faithful handoff doc from this session's raw .jsonl, not from the lossy compacted context.
argument-hint: "[optional slug] [--transcript <path-or-session-uuid>]"
---

You are writing a handoff **after a compaction has already happened**. Your live context
is now a summary; the session's raw `.jsonl` transcript still holds everything that was
said. This command is a **mode of `/handoff`**, not a third copy of its machinery:

| part | lives in — cite it, do not re-implement it |
|---|---|
| locating + extracting the transcript, caps, secret hygiene, the three rules | `~/.claude/docs/transcript-extraction.md` (**authoritative**) |
| seat tag, `chore/handoff-<date>-<seat>` branch, one-doc-per-branch guard, commit, `RESUME WITH` line | `~/.claude/commands/handoff.md` § Step N |

Read both before starting. This file adds only what neither covers: the trigger, an
**exact** transcript identity, and a reconstruction scoped to what compaction evicted.

## Step 0 — Preconditions

Use this command when **all** hold:

- a compaction has fired in this session (auto or manual) — your context opens with a
  compaction summary, or the operator says so;
- **no emergency tranche** exists for it (`ls -dt ~/.claude/handoffs/session_*/`); a
  tranche means `/recover` Step 1E is the right path instead;
- the operator wants state captured before the restart that global `CLAUDE.md`
  § Auto-Compaction Policy orders.

If no compaction happened, use plain `/handoff` — live context is better than any
reconstruction.

## Step 1 — Transcript identity, with refusal

⛔ **Never pick by mtime or lexical order.** Reading another session's transcript fails
silently: you get a real, plausibly-formatted document about someone else's work.

Resolution order: **explicit `--transcript` argument → `$CLAUDE_CODE_SESSION_ID` → refuse.**

```bash
ARG_T=""   # ← the --transcript value, if given (a path, or a bare session UUID)
_cwd="$PWD"; command -v cygpath >/dev/null 2>&1 && _cwd="$(cygpath -w "$PWD")"   # Git Bash: D:\x
D=~/.claude/projects/"$(printf '%s' "$_cwd" | sed 's#[:\\/_.]#-#g')"
case "$ARG_T" in
  ("")    SID="${CLAUDE_CODE_SESSION_ID:-}"; T="${SID:+$D/$SID.jsonl}";;
  (*/*)   T="$ARG_T"; SID=$(basename "$T" .jsonl);;
  (*)     SID="$ARG_T"; T="$D/$SID.jsonl";;
esac
if [ -z "$T" ] || [ ! -f "$T" ]; then
  echo "⛔ REFUSES: cannot identify this session's transcript (SID='${SID}', T='${T}')."
  echo "   Candidates in $D (newest first) — re-invoke with --transcript <one of these>:"
  ls -lt "$D"/*.jsonl 2>/dev/null | head -8 | sed 's/^/     /'
  exit 1 2>/dev/null || false
fi
# The file's own records must name the same session — a mis-keyed path fails here.
NSID=$(jq -r '.sessionId // empty' "$T" 2>/dev/null | sort -u | grep -c .)
FSID=$(jq -r '.sessionId // empty' "$T" 2>/dev/null | sort -u | head -1)
[ "$NSID" -eq 1 ] && [ "$FSID" = "$SID" ] && echo "transcript OK: $T ($(wc -l < "$T") lines)" \
  || echo "⛔ REFUSES: $T holds sessionId(s) '$FSID' (n=$NSID), expected '$SID'."
```

`$CLAUDE_CODE_SESSION_ID` names the file exactly (verified 2026-10-16: it equals the live
session's `.jsonl` basename). If the env var is absent, the command refuses and lists the
candidates. It does not guess.

## Step 2 — Find the compaction boundary (and check the survival premise)

```bash
jq -r 'select(.type=="system" and .subtype=="compact_boundary")
       | "\(input_line_number)\t\(.timestamp)\tpre=\(.compactMetadata.preTokens)"' \
   "$T"
FIRST_TS=$(jq -r '.timestamp // empty' "$T" | head -1); echo "first record: $FIRST_TS"
```

- **No boundary record** → there was no compaction in this file. Stop and use `/handoff`.
- **Survival check (mandatory, every use):** the first record's timestamp must **predate**
  the boundary's. If it does not, the pre-compaction history is gone from this file.
  Report that and stop; there is nothing to reconstruct from.
- Several boundaries → the session compacted repeatedly. The newest is the one your
  context reflects; everything before it is the reconstruction target.

📏 **Measured 2026-10-16** on 3 compacted sessions: the boundary sat at line 804/890,
1100/1343 and 1566/1833. In each, the pre-boundary records were intact, and every record
carried one `sessionId`. None was operator-issued.

🪤 **Do not read `compactMetadata.trigger`.** All three say `"manual"`, but no `/compact`
preceded any of them; two followed an idle `away_summary`. To say who compacted, look for
a `/compact` user record just before the boundary, or write [ABSENT].

## Step 3 — Bounded extraction, scoped to what was evicted

Follow `transcript-extraction.md` §2. Spend the extraction budget on the **pre-boundary**
span, because that is what your context lost. The post-boundary span is still WITNESSED.

```bash
B=<newest boundary line from Step 2>
# backbone of the EVICTED span: user + assistant text only (no tool_result blobs)
head -n "$B" "$T" | jq -r 'select(.message.role=="user" or .message.role=="assistant")
  | select(.isCompactSummary != true) | .message.content?
  | if type=="array" then (map(select(.type=="text").text) | join("\n")) else . end' \
  2>/dev/null > "$SCRATCH/evicted_backbone.txt"
wc -l "$SCRATCH/evicted_backbone.txt"
# anchors over the WHOLE file
grep -aoiE "chore/[a-z0-9-]+|fix/[a-z0-9-]+|feature/[a-z0-9-]+|#[0-9]{3,4}|ruling|decided|next[: ]" \
  "$T" | sort | uniq -c | sort -rn | head -60
```

(`$SCRATCH` = the session scratchpad directory. Never write extraction output into the repo.)

Read `evicted_backbone.txt` in ranges (`sed -n`), **not** whole if it is large. Read the
earliest part first: early decisions are usually the load-bearing ones, and they are the
first thing a `tail` drops. ⛔ **Announce every cap.** If you read only part of it, say
which lines, both to the operator and in the doc.

Sub-agent and background-command results are **not** in this file (recipe §1 "What is NOT
in it"). Check `/private/tmp/claude-*/<munged>/$SID/tasks` for any workflow whose result
matters.

## Step 4 — Write the doc with per-claim provenance

Same file, branch, provenance line and sections as `/handoff` § Step N
(`docs/handoffs/handoff_<UTC-date>_<slug>.md`, first line `**Seat:** … · **Branch:** …`).
Two differences:

1. **Label every load-bearing claim** with one of these (recipe §3a):
   - **[WITNESSED]**: still in your post-compaction live context;
   - **[RECONSTRUCTED]**: read back from the transcript this turn;
   - **[ABSENT]**: could not be determined. Say so; do not infer.

   Pay particular attention to rulings and decisions. The compaction summary paraphrases
   them, and the transcript has the operator's actual words. Quote rulings **verbatim**
   from the transcript, with timestamp, and never from the summary.
2. **Add a "Reconstruction" line** under Transcript: path, `sessionId`, boundary
   line/timestamp, who compacted (only if a `/compact` record shows it, else [ABSENT]),
   the survival-check result, and exactly which backbone lines
   were read (e.g. "1–900 of 1,412 read; 901–1,412 skimmed by anchor only").

**Verify against live `git`/`gh` before writing** (recipe §4). The transcript records what
was *said*, and a PR it calls in-flight may since have landed, failed, or moved. Live state
outranks both the summary and the transcript.

⛔ **Secret hygiene (recipe §3c):** summarize. Never paste raw `.jsonl` lines, tool
output, tokens or env values into the committed doc.

## Step 5 — Commit exactly as `/handoff` does

Run `/handoff` § Step N's bash block unchanged (seat derivation, seat-qualified branch
when on `main`, one-doc-per-branch guard, `--no-verify` commit with `rc` printed, switch
back to `main`, `RESUME WITH:` line), with the commit message
`docs(handoff): <slug> (reconstructed from transcript)`. Delete the scratch extraction
files afterwards.

Then tell the operator: the doc path, whether it committed, the `RESUME WITH` line, the
claim counts per label (e.g. "12 WITNESSED / 7 RECONSTRUCTED / 2 ABSENT"), and that it is
safe to `/clear`.
