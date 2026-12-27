Create a new git worktree for the current project under a sibling directory
so a second Claude Code session (or a parallel edit workflow) can work in
isolation from the current working tree. The heavy lifting lives in
`~/.claude/bin/worktree-push.sh`; this file is the contract the assistant
follows to invoke the script and format its output for the user.

## Project-local Pattern A behavior (2026-05-24+)

If the current repo has `.github/PULL_REQUEST_TEMPLATE.md` AND a
`specs/infrastructure/SPEC_development_workflow.md`, the following
additional behaviors apply (Pattern A — trunk-based with required CI):

1. **Branch tag prefix enforced.** The branch name passed as the first
   positional argument MUST match `^(feature|fix|experiment|chore)/`.
   Any other prefix is REJECTED at command time with a one-line
   diagnostic citing `SPEC_development_workflow.md` §2. The default
   branch (`wip/session-<ts>`) used when no argument is given is NOT
   subject to this rule — it stays inside the worktree and is not
   eligible for PR.

2. **Draft PR auto-creation.** After the helper script completes
   successfully, run:

   ```
   gh pr create --draft --base main --head <branch> \
     --title "<branch>: <provide a short human title>" \
     --body-file .github/PULL_REQUEST_TEMPLATE.md
   ```

   The PR URL is printed alongside the worktree path in the user-facing
   report. The operator marks the PR Ready-for-review via `gh pr ready
   <number>` or the GitHub UI once the work is reviewable.

   Skip the `gh pr create` step (with a one-line note) if `gh` is not
   installed locally, if the repo has no GitHub remote, or if a PR
   already exists for the head ref.

3. **HPC routing reminder.** Add a one-line note to the user-facing
   report that the new worktree's branch will NOT be pushed to chpc/ris
   by routine `hpc/push.sh main`. Under Pattern A′ the canonical
   PR-CI path is `bash hpc/ci_pr.sh <branch>` (it internally invokes
   `hpc/push.sh --integration-test <branch>` and submits the
   `ci_pr.sbatch` payload that posts the aggregated `hpc-ci` status
   to GitHub). Direct `hpc/push.sh --integration-test <branch>`
   remains valid for ad-hoc integration testing outside the PR gate.
   The pre-push hook also auto-fires `hpc/ci_pr.sh <branch>` for
   `feature/`/`fix/`/`experiment/`/`chore/` branches on push to
   origin (opt-out: `SKIP_HPC_CI=1 git push ...`).

Repos WITHOUT the SPEC and template (i.e., other projects) get the
original behavior unchanged.

## Invocation

- `/worktree-push` — defaults: timestamped directory, `wip/session-<ts>`
  branch, based on `origin/<default>` (fetched; offline, the local default branch — never
  `HEAD`). NOT subject to the branch-prefix rule
  (the default branch is for local work, not PR).
- `/worktree-push <branch>` — override the branch name. The worktree
  directory mirrors the branch (e.g. `feature/A` → `<reponame>-feature-A`).
  Under Pattern A / A′ (see above) the branch MUST start with
  `feature/`, `fix/`, `experiment/`, or `chore/`.
- `/worktree-push <branch> <base>` — also override the base ref. A base other than the default
  branch makes a **stacked** seat (`STACKED=1`); say so in the report.
- `/worktree-push --env <name> [<branch> [<base>]]` — explicitly set the
  conda env to seed the env-isolation block, regardless of whether
  `$CONDA_DEFAULT_ENV` is active. The `--env=<name>` form is also
  accepted. Useful when invoking from a shell that hasn't activated
  the project env, or when overriding the auto-detected name.

## Directory naming

- **Default (no branch arg):** `<parent>/<reponame>-session-YYYYMMDDTHHMMSSZ`
- **Branch arg supplied:** `<parent>/<reponame>-<branch-with-slashes-to-hyphens>`
  (e.g. `feature/A` → `idif2026-feature-A`). Any `/` in the branch becomes
  `-` since `/` is illegal in a filesystem basename.

## What this command MUST do

1. **Run the helper script in a single Bash call.** Pass the positional
   args and `--env` flag through verbatim:
   ```
   bash ~/.claude/bin/worktree-push.sh [--env <name>] [<branch>] [<base>]
   ```
   The script emits `KEY=VALUE` lines on stdout (success) or an `ERROR:`
   line on stderr with a non-zero exit code (failure). Do not issue any
   other git commands; the script already performs all preflight,
   creation, and post-checks.

   Two failure codes guard against the cross-session worktree race
   (2026-06-04): **exit 7** — invoked from inside a *secondary* worktree
   (run `/worktree-push` from the primary clone, not from another worktree);
   **exit 6** — the target path exists *and a live Claude session holds it*
   (per `worktree-session-lock.sh`), so starting a second session there would
   race its git index. For exit 6/7, relay the `ERROR:` lines verbatim and
   stop — do not retry or `--force` around them.

2. **Format the user-facing report** by parsing the script's stdout.
   Exactly one `Bash()` call should appear in the TUI for the whole
   command. The parsed keys you will receive are:

   - `PRIMARY` — the primary worktree path
   - `WT_PATH` — the new secondary worktree path
   - `WT_BASENAME` — `basename(WT_PATH)`, useful as the pop argument
   - `BRANCH` — the new branch name (as-provided or `wip/session-<ts>`)
   - `BASE_SHA` — commit SHA the base resolved to
   - `BASE_REF` — the ref the base resolved from (`origin/<default>` by default)
   - `BASE_SOURCE` — `origin_default` | `local_default` | `explicit` | `head_no_default`
   - `STACKED` — `1` when an explicit base is not the default branch
   - `BASE_NOTE` — why the base is not `origin/<default>` (offline, no origin, stacked); render
     it as a one-line ⚠ under the launch block whenever it is non-empty
   - `ENV_MANAGER` — `conda` when an env name was detected, else empty
   - `ENV_NAME` — the detected conda env name (see detection chain below)
   - `ENV_DETECTION_SOURCE` — how `ENV_NAME` was found:
     - `flag` — explicit `--env <name>` (highest priority)
     - `conda_default_env` — `$CONDA_DEFAULT_ENV` was active (not `base`)
     - `environment_yml` — `<primary>/environment.yml` `name:` field
     - `spec_config_yaml` — `<primary>/specs/spec_config.yaml` `conda_env:` field
     - (empty) — no env detected
   - `CLONE_ENV` — suggested per-worktree conda clone env name. Built
     from `<ENV_NAME>` + the branch-derived suffix (NOT `WT_BASENAME`),
     so the repo name is not doubled when the conda env and the repo
     directory share a name. Empty when no env was detected. Use this
     value verbatim — do not re-assemble the clone name yourself.
   - `EDITABLE_INSTALL` — `1` if the repo has `pyproject.toml` or
     `setup.py`, else `0` (hints that the repo likely uses `pip install -e`)
   - `WT_ENV_SETUP_SCRIPT` — repo-relative path to a project-provided
     worktree env-setup hook (`scripts/setup_worktree_env.sh`) when it
     exists, else empty. When non-empty, the env-isolation block runs
     this script instead of a bare `pip install -e ".[dev]"` — the
     project owns its install ordering (e.g. refreshing private editable
     siblings whose setuptools-scm version is frozen stale by
     `conda create --clone`). See the env-block rule in step 3.
   - `PRIMARY_DIRTY` — `1` if the primary has any untracked or modified
     non-gitignored files at push time, else `0`. The new worktree
     checks out clean HEAD, so anything listed here is *invisible* to
     the secondary session.
   - `PRIMARY_DIRTY_TRUNCATED` — `1` if the listing was capped at 50
     entries, else `0`. When `1`, the operator should also run
     `git status` in the primary to see the full picture.
   - `HOOKS_STATE` — hook liveness **in the new worktree**, one of:
     - `ok` — configured dir exists, holds executable hooks, matches HEAD
     - `dirty` — content differs from HEAD; the hooks may be stale
     - `missing` — `core.hooksPath` is set but the directory is absent
     - `empty` — directory exists but holds no executable hook
     - `external` — resolves outside the worktree (e.g. a global
       `~/.config/git/hooks` dispatcher); not versioned with this branch,
       so no HEAD comparison is possible or claimed
     - `default` — `core.hooksPath` unset at every level; git's `.git/hooks`
   - `HOOKS_DETAIL` — one-line human explanation of `HOOKS_STATE`.

     Why this is checked at all: when `core.hooksPath` is **relative**
     (`hooks/`), git resolves it against the top of the working tree, so every
     worktree runs **its own** copy. A worktree whose `hooks/` checkout is
     stale or absent commits through outdated hooks — or none — while
     `git config` still reports a perfectly correct path. Nothing else in this
     report would reveal it, and the first symptom is a commit that silently
     skipped a gate.
   - When `PRIMARY_DIRTY=1`, an optional block follows:
     ```
     PRIMARY_DIRTY_FILES_BEGIN
     <git status --porcelain output, up to 50 lines>
     PRIMARY_DIRTY_FILES_END
     ```

3. **Print the report with this structure:**
   - Line 1: the worktree path and branch, one concise sentence.
   - A ready-to-paste launch block:
     ```
     cd <WT_PATH> && claude
     ```
   - **If `EDITABLE_INSTALL=1` AND `ENV_MANAGER=conda`**, insert an
     env-isolation block directly below the launch command, clearly
     marked as the recommended first step inside the new session. The
     header line MUST cite the `ENV_DETECTION_SOURCE` so the operator
     can verify the auto-detected env is correct:
     ```
     # Recommended first step in the new session — isolate the editable
     # install so it does not silently overwrite the primary's `pip install -e`.
     # Env auto-detected via: <ENV_DETECTION_SOURCE> → <ENV_NAME>
     conda create -n <CLONE_ENV> --clone <ENV_NAME> \
       && conda activate <CLONE_ENV> \
       && pip install -e ".[dev]"
     ```
     **If `WT_ENV_SETUP_SCRIPT` is non-empty**, replace the final
     `pip install -e ".[dev]"` line with `bash <WT_ENV_SETUP_SCRIPT>`
     (the project hook does the editable install with the correct
     ordering — `conda create --clone` leaves private editable siblings
     pinned to a stale setuptools-scm version, which a bare
     `pip install -e` cannot repair). The result:
     ```
     conda create -n <CLONE_ENV> --clone <ENV_NAME> \
       && conda activate <CLONE_ENV> \
       && bash <WT_ENV_SETUP_SCRIPT>
     ```
     When `ENV_DETECTION_SOURCE` is `environment_yml` or
     `spec_config_yaml`, mention in one line that the operator can
     override with `/worktree-push --env <name> <branch>` if the
     auto-detected name is wrong.
   - **If `EDITABLE_INSTALL=1` AND `ENV_MANAGER` is empty**, emit a
     shorter, generic reminder including the override hint:
     ```
     # Recommended first step in the new session — isolate the editable
     # install per worktree to avoid last-install-wins in a shared env.
     # Pick your env manager (conda / mamba / venv / uv / poetry).
     # Tip: re-run as `/worktree-push --env <name> <branch>` to seed the
     # exact conda-clone command for your env.
     ```
   - **If `EDITABLE_INSTALL=0`**, omit the env block entirely.
   - **Hook-liveness line** (always rendered, immediately after the launch
     block). One line, not a block:
     - `HOOKS_STATE=ok` → `✅ hooks: <HOOKS_DETAIL>`
     - `HOOKS_STATE=default` or `external` → `ℹ️ hooks: <HOOKS_DETAIL>`
     - `HOOKS_STATE=dirty|missing|empty` → render as a **warning** and say
       plainly that commits from this worktree may bypass the gates the
       primary enforces, then give the project's repair command if one exists
       (this repo: `bash scripts/fix_worktree_setup.sh`), else
       `bash scripts/install_hooks.sh`.
   - **Commit-flow reminder** (always rendered, between the env block
     and the dirty-state advisory). The point of this block is to make
     the worktree-side commit discipline visible at the moment the
     operator pastes the launch command:
     ```
     # In the new session, use /worktree-commit for all commits.
     # The primary clone handles all remote pushes — do NOT `git push`
     # from the secondary worktree. Pushes from a secondary trigger a
     # duplicate Tier-2 pre-push run on the same SHA the primary will
     # also push, doubling CPU cost and adding a flaky-retry race
     # surface. See CLAUDE.md §multi-session-discipline.
     ```
   - **If `PRIMARY_DIRTY=1`**, render a dirty-state advisory block
     after the env block (or after the launch block if env was
     omitted). The advisory MUST clearly state that the listed files
     are **invisible to the secondary session**, and present three
     operator response patterns:
     ```
     ⚠ Primary has uncommitted state that the secondary will NOT see.
       The new worktree checks out clean HEAD — anything below lives
       only in the primary's working tree.

       <render PRIMARY_DIRTY_FILES contents here, one line per file>

       Decide per file before launching the secondary:
       1. Commit on primary (then secondary `git pull` to absorb).
       2. Add to .gitignore if scratch / generated.
       3. Knowingly proceed (secondary won't see it).
     ```
     If `PRIMARY_DIRTY_TRUNCATED=1`, append: "(listing truncated to
     first 50 entries; run `git status` in the primary for the full
     picture)".
   - A ready-to-paste cleanup block to run LATER from this primary session:
     ```
     /worktree-pop <WT_BASENAME>
     ```
   - A single paragraph explaining:
     - The secondary runs in isolation from the primary.
     - When done: CLOSE the secondary session first, then run the pop
       from this primary session.
     - `/worktree-pop` refuses to run from inside a secondary; the
       close-then-pop-from-primary order is mandatory.

## What this command MUST NOT do

- MUST NOT `cd` in this session.
- MUST NOT modify the primary worktree's working tree, index, or HEAD.
- MUST NOT issue git commands outside `~/.claude/bin/worktree-push.sh`
  (one Bash call total).
- MUST NOT push, and MUST NOT do network I/O beyond the script's own fetch of
  `origin/<default>` (the base resolution of SPEC_pattern_a_onboarding §4).

## Error handling

If the helper script exits non-zero, the stderr `ERROR:` message is the
authoritative user-facing diagnostic. Relay it verbatim plus a one-line
hint based on the exit code:

| Exit | Hint |
|---|---|
| 1 | Not inside a git work tree — `cd` into a repo first. |
| 2 | Worktree path already exists — pop the stale one or pick a different branch name. |
| 3 | Branch already exists — pass a different `<branch>` argument. |
| 4 | Base ref does not resolve — check the ref spelling. |
| 5 | `git worktree add` failed — run `git worktree prune` and retry. |
