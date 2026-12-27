# Wiring `tools/find.py` throughout the codebase

`tools/find.py` is a **snippet-first BM25 × PageRank retrieval tool** (see its module
docstring; validated at mean precision@3 = 0.83 vs 0.33 for grep-the-catalog). This doc
says **where to wire it in, which skills benefit, and — equally important — where NOT to
use it**. The claims below are pinned by `tests/test_find_characterization.py` (executable).

## The decision rule (when to reach for what)

| You want to… | Use | Why |
|---|---|---|
| Find the spec/doc/code **about a topic** when you don't know the exact file/symbol | **`find.py`** | semantic recall — matches frontmatter/keywords/symbols even when the query phrase isn't literally present (BENEFIT test 1) |
| Find an **exact known** symbol / string / filename | **`grep` / rg** | far simpler and **faster** — find.py rebuilds the whole index every call (FAILURE test 1) |
| Find **callers / definitions / references** of a symbol | **grep / AST tools** | structural, not semantic — BM25 ranking doesn't model the call graph |
| Read the giant generated catalogs `specs/README.md` (~219k tok) / `docs/README.md` | **`find.py`** (or grep them) | never Read them whole — that's the ~200k-token failure the tool exists to replace |

Short version: **find.py for "where is the thing about X"; grep for "where is the exact
string X"; AST for "what uses X".**

## Which idiomatic skills benefit

These do broad, semantic, "orient me / find the relevant material" lookups — exactly
find.py's sweet spot:

- **`/recover`, `/handoff`** — reconstructing session state; locating the relevant spec /
  finding / handoff by concept rather than exact name.
- **`/spec-implement`** — "study the relevant specs read-only" then pick the next item:
  find the specs/code a task touches without reading the whole catalog.
- **Session-start orientation** — the project CLAUDE.md tells sessions to *grep*
  `specs/README.md` by keyword; `find.py "…"` is the higher-precision replacement (and
  avoids the 219k-token whole-file read entirely).
- **Any task that begins "where is …"** across docs+specs+code (`--mode auto`), especially
  the L3 cross-cutting case the experiment targeted (a topic spanning a finding, a spec,
  and a src module).

Skills that should **not** route through find.py: `/commit`, `/worktree-*`, `/test`,
`/update-*-lookup` (mechanical/structural, no semantic search); and any step that already
has the exact path/symbol in hand.

## Failure conditions (measured — do not wire find.py into these)

Each is asserted in `tests/test_find_characterization.py`:

1. **Slower than grep for exact lookup.** find.py rebuilds the BM25 index + authority
   graph on every invocation (strictly more work than a scan), so for a known symbol grep
   is clearly faster. Margin grows with corpus size.
2. **No persistent index → O(corpus) per call.** Cost scales ~linearly with corpus size;
   there is no cached index. For rapid repeated lookups in a tight loop this tax repeats
   each call — prefer one grep, or (future) a persisted index.
3. **Short / ambiguous queries collapse precision.** BM25 needs *discriminating* terms; a
   one-common-word query ranks poorly. Give it jargon (`neg_dt_xi`, `AC-XS`, multi-term).
4. **High Read cost is the caller's to bound.** Output is snippet-first (rows are tiny even
   when a large hub ranks top — BENEFIT test 2), but if the caller then Reads a 45k-token
   hub, that cost is on the caller. Read the top hit, not the whole top-k.

## How to wire it (mechanics)

- **Invocation:** `python3 <claude-infra>/tools/find.py "query" [-k 5] [--mode prose|code|auto] [--root PATH]`
  (root auto-detects the git toplevel of CWD).
- **Propagation to the project family:** find.py lives canonically in
  `claude-infra/tools/`. To make it available inside each `analytic_signal*` /
  `brainsmash*` project, sync it into that project's `.host-configs/.claude/tools/` the
  same way `update_specs_lookup.py` is synced (that sync path already exists). **Not yet
  done** — propagation is a deliberate, separate step.
- **Session guidance:** a memory (`find_py_retrieval_tool`) already points sessions at it;
  the strongest wiring is a one-line pointer in each project CLAUDE.md's "consult the
  catalogs" section: *"prefer `tools/find.py \"…\"` over reading specs/README.md whole."*
- **Optional future upgrade** (only if the O(corpus) tax bites): persist the manifest +
  BM25 index + PageRank vector to a cache keyed by a corpus content-hash, refreshed by the
  same generator that writes `specs/README.md`. This is the point where the operator's
  pre-approved `update_specs_lookup.py` change would pay off — but only if measured to help.
