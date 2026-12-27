Semi-automated commit for work in progress inside a **secondary** git
worktree. Lists every candidate file with a Claude-authored one-line
summary of its changes, lets the user include or exclude files by name,
then stages and commits the selected files **without pushing**. The wip
branch stays local so the primary session can later merge it into main
and push once.

The heavy lifting of the candidate-file scan lives in
`~/.claude/bin/worktree-commit-scan.sh`; this file is the contract the
assistant follows to drive the conversation around it.

## Invocation

- `/worktree-commit` — interactive flow (the default).
- `/worktree-commit --all` — non-interactive: stage everything reported
  by the scan and proceed straight to the commit-message step.
- `/worktree-commit --dry-run` — run the scan and print the candidate
  list with summaries, then stop before staging. Useful for a
  conscience-check partway through a session.
- `/worktree-commit --fast -m "<subject>" [-m "<body>"]` — low-risk
  fast mode for doc/spec/config-only commits. Skips Step 2 (candidate
  selection) and Step 6 (commit-message yes/no). Requires an
  operator-written commit message. Refuses to run if the scanner
  reports any path under `src/`, `tests/`, `scripts/`, `hpc/`,
  `slurm/`, `.github/`, `.claude/`, or any root-level build/config
  file (`pyproject.toml`, `package.json`, `Cargo.toml`,
  `.gitignore`, `.gitleaks.toml`, `.pre-commit-config.yaml`,
  `.env*`). Designed for audit reports, spec-frontmatter fixes,
  doc-map edits, and the like, where the per-file visibility step is
  operator overhead with no corresponding safety benefit. See "Fast
  mode" below for the full contract.

## Why this exists

Worktrees solve parallel-session collision but add cognitive overhead
around the git boundary. Without an assisted commit flow inside the
secondary, users skip worktrees entirely and run multiple Claude
sessions on the same working tree — which is exactly the failure mode
worktrees are meant to prevent. The point of this command is to keep
the mid-session commit step *lighter* than an unassisted `git add`, not
heavier.

## What this command MUST do

### Step 1 — Run the scanner

A single Bash call. The script refuses with exit 2 if run from the
primary; relay that refusal verbatim and stop.

It also refuses with **exit 3** when a *different live Claude session*
owns this worktree's session lock (`worktree-session-lock.sh`) — committing
from a non-owning session is the cross-session `git add` race the worktree
workflow exists to prevent. Relay the refusal (it names the owning
`session=`/`pid=`) and stop; do not commit. The operator resolves it by
closing the other session, or — only if they are certain no other session is
live — re-running with `WORKTREE_COMMIT_FORCE=1`. The HEADER block carries a
`SESSION_LOCK=self|free|stale|conflict|unchecked` field for visibility.

```
bash ~/.claude/bin/worktree-commit-scan.sh
```

Parse the stdout:

- `HEADER_BEGIN` … `HEADER_END` block with `WT_PATH`, `PRIMARY_PATH`,
  `BRANCH`, `IS_SECONDARY`, `UPSTREAM`, `PREVIEW_LINES`.
- Zero or more `FILE_BEGIN` … `FILE_END` blocks, each with:
  `STATUS` (porcelain code), `PATH`, `OLD_PATH` (renames), `KIND`
  (`tracked_modified` / `tracked_deleted` / `tracked_added_staged` /
  `untracked` / `renamed`), `ADDED`, `REMOVED`, `HUNK_HEADER`,
  `RISK` (`high` / `low`; see "Fast mode" below), and a
  `PREVIEW_BEGIN` / `PREVIEW_END` block containing a few lines of diff
  context or raw content.

If there are zero `FILE_BEGIN` blocks, report "nothing to commit on
`<BRANCH>`" and stop.

### Step 1.5 — Fast-mode path gate (only when `--fast` is set)

After parsing the scan but before Step 2, count `RISK=high` entries.
If any are reported, abort fast mode and emit:

```
fast mode refused: high-risk paths detected
  <path 1>     (high-risk because matched <pattern>)
  <path 2>     (…)

drop --fast and re-run for the candidate-list flow, or split the
high-risk paths into a separate commit.
```

Then stop. Do NOT fall back to the interactive flow automatically —
the operator's invocation said `--fast` for a reason, and silent
fallback could surprise.

`--fast` is also incompatible with `--dry-run`. If both are passed,
abort with "drop --fast or drop --dry-run; the flags don't combine."

### Step 2 — Present candidates with Claude-written summaries

Skipped under `--fast` (see "Fast mode" below). Otherwise:

For each file, emit a one-line summary that names **what changed**, not
just the filename. Use the `HUNK_HEADER`, `PREVIEW`, and `KIND` to
decide. Prefer:

- For `tracked_modified`: the enclosing function/class from the hunk
  header, plus a 3-6 word characterization ("tighten K2_UPPER bound",
  "extract `_build_plot_grid`", "swap to numpy.einsum").
- For `tracked_deleted`: "deleted (was N lines)".
- For `tracked_added_staged` / `untracked`: a summary of the file's
  apparent purpose from its preview, with a note if it looks generated
  or secret-bearing (see *Safety* below).
- For `renamed`: "`old_path` → `new_path`" plus any content delta.

Render the candidates as a numbered list, one file per row, with
columns approximately: **#**, **status**, **+**/**−**, **path**,
**summary**. Keep rows under ~100 cols if possible.

At the foot of the list, print the selection prompt verbatim:

> Reply with one of:
> - `all` — stage every candidate
> - `exclude: <names>` — stage all but the listed files/numbers
> - `include: <names>` — stage only the listed files/numbers
> - `abort` — do nothing
>
> Names can be file paths, numbers, or globs (`tests/*`).

### Step 3 — Resolve the user's selection

Skipped under `--fast` (the resolved list is all candidate paths).
Otherwise, translate the reply into a concrete path list. Rules:

- `all` → every `PATH` from the scan.
- `exclude: X, Y` → every `PATH` minus those matching X or Y. Numbers
  refer to the list row index. Globs match against `PATH`.
- `include: X, Y` → only matching paths.
- Any input that doesn't parse cleanly → re-prompt once, then abort.

Before staging, **echo the resolved list back** as a shorter confirmation
("Staging these 4 files: …") and wait for a yes/no.

### Step 4 — Stage

One `git add` call per resolved path list (paths passed as args), with
quoting so spaces and non-ASCII survive. For `tracked_deleted` entries,
`git add` records the deletion. For renames, use the new path — `git
add <new>` plus `git rm <old>` if needed; prefer `git add -A -- <paths>`
only when every path is on the list (`all` case, or `--fast`).

### Step 5 — Verify staged content

Run `git diff --cached --stat` and render the output. This is the
user's last chance to catch a bad stage before the commit message is
written.

Under `--fast`, still emit the stat — even though the operator has
opted out of the per-file confirmation step, a one-line summary of
how much code-volume is about to land is cheap visibility and helps
the operator catch a wildly-misclassified staged set.

### Step 6 — Propose a commit message

Under `--fast`, the commit message is **operator-written via `-m`
flags** and Step 6 is skipped entirely. Claude does NOT auto-generate
a message in fast mode — that's the whole point of the path gate
plus operator-message contract.

Otherwise, based on the staged diff (not the original scan — staging
may have excluded some files), propose a Conventional-Commits-style
message:

- Subject: `<type>(<scope>): <what>` where type is `feat` / `fix` /
  `refactor` / `test` / `docs` / `chore` / `perf` / `style`.
- Body: 1-3 short paragraphs on the *why*, not a diff recap.
- Do **not** include a `Co-Authored-By` line — the secondary session
  writes human-context commits, and the primary-session merge commit
  (if any) is where attribution lives.

Offer the proposal to the user and accept three responses: "yes"
(commit as-is), a replacement message, or "abort".

### Step 7 — Commit (no push)

```
git commit -m "<subject>" -m "<body>" -- <pathspec>
```

The explicit `-- <pathspec>` is load-bearing: it limits the commit to
the resolved paths regardless of what else is in the index, which is
the project's CLAUDE.md atomic-commit safety contract.

The project's pre-commit hook runs (secret scan, ruff, fast tests).
If it fails, report the failure and stop **without amending** — the
commit did not happen. The user fixes, then re-runs `/worktree-commit`.

**Do NOT run `git push` under any circumstance.** The whole point of
Pattern 1 is to keep wip commits local until the primary merges them.

### Step 8 — Report

Print:
- The commit SHA (short) and subject.
- The current branch (for the user's muscle memory).
- A one-line reminder of the next step:

  > Close this session when done. Then, from the primary:
  > `git merge --no-ff <BRANCH> && git push origin main && git push hpc main`
  > `/worktree-pop <basename>`

## Fast mode

`--fast` exists for audit / doc-review / spec-frontmatter work where
the per-file selection step and the commit-message yes/no step are
operator overhead, not safety steps. The mode's safety contract:

1. **Path gate (load-bearing).** Refuses to run if any reported path
   is under a high-risk pattern. The high-risk set is the
   disallow-list emitted by the scanner as `RISK=high`. It covers
   `src/`, `tests/`, `scripts/`, `hpc/`, `slurm/`, `.github/`,
   `.claude/`, and root-level build/config files
   (`pyproject.toml`, `package.json`, `Cargo.toml`, `.gitignore`,
   `.gitleaks.toml`, `.pre-commit-config.yaml`, `.env*`). New
   directories that don't match any high-risk pattern are
   permissively classified as `low-risk` — add explicit patterns to
   the scanner if a new directory should be considered high-risk.

2. **Operator-written commit message (load-bearing).** `--fast`
   requires at least one `-m "<subject>"` flag. A second `-m
   "<body>"` is optional. Claude does NOT auto-generate the
   message; the operator wrote it, so there is nothing for Claude to
   propose and nothing to confirm.

3. **Same pre-commit hook flow.** `--fast` does NOT skip pre-commit
   hooks; entropy scan, gitleaks, ruff, and the differential test
   gate all run normally. Hook failure aborts the commit exactly
   as in interactive mode.

4. **Same secret/large-file heuristic (Safety section).** `--fast`
   does NOT skip the pre-stage heuristic check; if any path
   matches `.env*` / `*credentials*` / `*.key` / `*.pem` /
   `password|secret|token` / files > ~1 MB, abort with the same
   loud warning the interactive flow would have shown. The path
   gate already excludes most of these, but the heuristic is a
   second layer.

5. **No push.** Same as interactive mode.

6. **No automatic fallback to interactive.** If the path gate
   refuses or required flags are missing, abort with a clear
   message rather than dropping into the interactive flow. The
   operator can re-invoke without `--fast` if they want the
   candidate-list flow.

## Safety

If the scanner reports any `PATH` matching the project's secret
patterns (common ones: `.env`, `*credentials*`, `*.key`, `*.pem`, files
with `password`/`secret`/`token` in the name) or a file larger than
~1 MB, warn loudly before staging and require explicit confirmation.
Rely on the pre-commit secret scanner as the final gate, but do not
skip this heuristic check — a noisy false positive is cheaper than an
accidentally-committed key.

This heuristic runs in both interactive and `--fast` modes; `--fast`
does not bypass it.

## What this command MUST NOT do

- MUST NOT run from the primary worktree. The scanner refuses with
  exit 2; honor that.
- MUST NOT commit when the scanner exits 3 (a different live session owns
  this worktree). Relay the refusal and stop; only the operator may override
  with `WORKTREE_COMMIT_FORCE=1` after confirming no other session is live.
- MUST NOT `git push`, `git fetch`, or touch remotes.
- MUST NOT `git rebase`, `git merge`, `git reset --hard`, or otherwise
  rewrite history. If the user wants to amend or rewrite, they ask
  outside this command.
- MUST NOT skip `--no-verify` or any other hook-bypass flag.
- MUST NOT proceed past Step 3 if the selection is ambiguous — ask.
- MUST NOT invent paths. Every path passed to `git add` must appear in
  the scanner's output.
- MUST NOT proceed under `--fast` if any reported path is `RISK=high`.
  No silent fallback to interactive — the user said `--fast` for a
  reason, and falling back without confirmation would be surprising.
- MUST NOT auto-generate a commit message under `--fast`. The mode
  is defined by the operator providing the message; if `-m` is
  missing, abort with "drop --fast or pass -m '<subject>'".

## Relationship to `/commit`

`/commit` in this project stages, commits, **and pushes** to `origin`
and `hpc`. That is the right tool on `main`. This command is its
local-only cousin for secondaries: same care around staging and commit
messages, but the push is deferred to the primary-session merge step.

If you find yourself wanting `/commit` in a secondary because the wip
work needs to be backed up off-machine before you can close the
session, use plain `git push --set-upstream origin <BRANCH>` instead —
that preserves Pattern 1's one-merge-commit-on-main discipline without
publishing to `hpc`.
