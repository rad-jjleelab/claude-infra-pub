export const meta = {
  name: 'memory-index-audit',
  description: 'Audit an auto-memory MEMORY.md index for stale entries (classify, adversarially verify deletions); read-only',
  whenToUse: 'MEMORY.md nears the 200-line / 25 KB load cap, or a monthly prune. args: {today, memoryDir, repo, totalLines, [chunk=30], [guidance=false], [dryRun=false]}. Returns per-entry verdicts KEEP/SHORTEN/UNINDEX/MERGE/REMOVE_FILE; the caller re-reads MEMORY.md and applies them by linked filename.',
  phases: [
    { title: 'Classify', detail: 'one reader per line range', model: 'sonnet' },
    { title: 'Verify', detail: 'adversarial check of REMOVE_FILE proposals', model: 'opus' },
    { title: 'Guidance', detail: 'optional: Anthropic memory docs', model: 'sonnet' },
  ],
}
// Usage: Workflow({name: 'memory-index-audit', args: {today: '2026-10-19',
//   memoryDir: '~/.claude/projects/<slug>/memory', repo: '/abs/path/to/repo',
//   totalLines: <wc -l MEMORY.md>}})
// Apply step (main loop, after re-reading MEMORY.md): match each index line by its linked .md
// filename (never by line number — other seats may have edited); SHORTEN -> replace line with
// proposed_hook (wrap as "- [hook](file)" if the link is missing); UNINDEX/MERGE -> drop line
// (MERGE: append "Related: [[slug]]" to the target file); REMOVE_FILE -> drop line and move the
// file to a backup dir; lines not in the audit -> keep. Back up MEMORY.md first.
const A = args || {}
for (const k of ['today', 'memoryDir', 'repo', 'totalLines'])
  if (A[k] === undefined) throw new Error(`memory-index-audit: missing args.${k}`)
const M = A.memoryDir, REPO = A.repo, TODAY = A.today, CHUNK = A.chunk || 30
const RANGES = []
for (let a = 1; a <= A.totalLines; a += CHUNK) RANGES.push([a, Math.min(a + CHUNK - 1, A.totalLines)])
if (A.dryRun) return { dryRun: true, ranges: RANGES }

const ENTRY = {
  type: 'object',
  properties: {
    file: { type: 'string' },
    verdict: { type: 'string', enum: ['KEEP', 'REMOVE_FILE', 'UNINDEX', 'SHORTEN', 'MERGE'] },
    reason: { type: 'string', description: 'for MERGE, name the target memory FILE' },
    evidence: { type: 'string' },
    proposed_hook: { type: 'string', description: 'SHORTEN: full replacement index line "- [title](file) — hook", <=150 bytes; else empty' },
    bytes: { type: 'integer' },
  },
  required: ['file', 'verdict', 'reason', 'evidence', 'proposed_hook'],  // ≤5 required: Sonnet drops fields beyond that
}
const CLASSIFY = { type: 'object', properties: { entries: { type: 'array', items: ENTRY } }, required: ['entries'] }
const VERDICT = { type: 'object', properties: { refuted: { type: 'boolean' }, why: { type: 'string' } }, required: ['refuted', 'why'] }

const classifyPrompt = ([a, b]) => `You are auditing the Claude Code auto-memory index ${M}/MEMORY.md for STALE entries. Today is ${TODAY}.
Read ONLY lines ${a}-${b} (sed -n '${a},${b}p'). For EVERY line in that range that links a memory file (skip headers and prose), open the linked file in ${M}/ and classify:
- REMOVE_FILE: no longer true or useful — an expired time-bounded hold, a RESUME_* snapshot superseded by a newer one for the same seat, a "delete when X" note whose X happened, a retracted ruling whose replacement exists, or a fact fully captured in the repo (CLAUDE.md, a spec, landed code), making the memory redundant. Also a linked file that does not exist (evidence "missing").
- UNINDEX: still true but narrow / seat-local / historical / already relayed into a spec — keep the file, drop the index line.
- MERGE: duplicates another memory; name the target FILE in reason.
- SHORTEN: keep indexed but the line exceeds ~150 bytes; give a full replacement line in proposed_hook.
- KEEP: cross-cutting, current, already short.
Check live state where it decides the verdict, READ-ONLY: git -C ${REPO} log origin/main --oneline | grep …, gh pr view <n> --json state (run from ${REPO}), grep ${REPO}/CLAUDE.md, specs/, docs/. Never ssh, never modify a file, never search outside ${M} and ${REPO}.
Default to KEEP when staleness cannot be established. bytes = byte length of the index line.`

const results = await pipeline(
  RANGES,
  r => agent(classifyPrompt(r), { label: `classify:${r[0]}-${r[1]}`, phase: 'Classify', model: 'sonnet', schema: CLASSIFY }),
  async (res, r) => {
    if (!res) return null
    const removes = res.entries.filter(e => e.verdict === 'REMOVE_FILE')
    if (!removes.length) return res.entries
    const v = await agent(`Adversarially check these proposals to DELETE memory files from ${M} (today ${TODAY}). For each, try to REFUTE: is the fact still true and useful — a hold still open (read the file's tail: it may have been reopened), a trap that still bites, a ruling or incident recorded nowhere else? Read each file; grep ${REPO} (CLAUDE.md, specs/, docs/) and git -C ${REPO} log origin/main to confirm whether it is captured elsewhere. Read-only; no ssh. Default refuted=true when uncertain. One verdict per item, same order.\n\n${JSON.stringify(removes.map(e => ({ file: e.file, reason: e.reason, evidence: e.evidence })), null, 1)}`,
      { label: `verify:${r[0]}-${r[1]}`, phase: 'Verify', model: 'opus', effort: 'high',
        schema: { type: 'object', properties: { verdicts: { type: 'array', items: VERDICT } }, required: ['verdicts'] } })
    let i = 0
    return res.entries.map(e => {
      if (e.verdict !== 'REMOVE_FILE') return e
      const vv = v && v.verdicts[i++]
      if (!vv) return { ...e, verdict: 'UNINDEX', reason: `${e.reason} [no verifier verdict; downgraded]` }
      return vv.refuted ? { ...e, verdict: 'UNINDEX', reason: `${e.reason} [verifier refuted delete: ${vv.why}]` } : { ...e, verify: vv.why }
    })
  },
)

let guidance = null
if (A.guidance) {
  phase('Guidance')
  guidance = await agent(`Summarize what Anthropic officially documents about Claude Code auto memory and MEMORY.md: load limits at session start, index vs topic files vs CLAUDE.md, pruning, and context-engineering guidance. Fetch code.claude.com/docs/en/memory, code.claude.com/docs/en/best-practices, anthropic.com/engineering/effective-context-engineering-for-ai-agents. Cite only pages actually fetched; return a short bullet list with URLs.`,
    { label: 'anthropic-memory-guidance', phase: 'Guidance', model: 'sonnet' })
}

const entries = results.filter(Boolean).flat()
const dropped = results.map((x, i) => (x ? null : RANGES[i])).filter(Boolean)
if (dropped.length) log(`⚠️ ranges with no result (NOT audited): ${JSON.stringify(dropped)}`)
const tally = {}
let freed = 0
for (const e of entries) {
  tally[e.verdict] = (tally[e.verdict] || 0) + 1
  if (['REMOVE_FILE', 'UNINDEX', 'MERGE'].includes(e.verdict)) freed += e.bytes || 0
}
log(`classified ${entries.length}; ${JSON.stringify(tally)}; ~${freed} bytes freed by remove/unindex/merge`)
return { tally, freed_bytes: freed, entries, dropped_ranges: dropped, guidance }
