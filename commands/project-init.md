Create a new project, or bring an existing clone into Pattern A′, so it follows the
cross-project workflow from its first commit. The work is done by
`~/.claude/bin/project-init.sh`; this file is the contract the assistant follows.
Spec: `~/PycharmProjects/claude-infra/specs/SPEC_pattern_a_onboarding.md` §1.

## Invocation

- `/project-init <path> --gh-repo <owner/name>` — new project at `<path>` (missing or empty dir).
- `/project-init <path> --adopt --gh-repo <owner/name>` — existing clone, which must be on `main`.
- Add `--github` to also create the **private** GitHub repository and push `main`;
  add `--hpc` to also create the CHPC and RIS bare remotes. Add `--dry-run` to preview.
- With no `<path>`, use the current repository and `--adopt`.

## What the assistant MUST do

1. **Resolve the arguments.** If `--gh-repo` is missing, propose `jjleewustledu/<basename>`
   and ask the operator to confirm or correct it. Never invent another owner.
2. **Preview first.** Run the script once with `--dry-run` (plus any `--github`/`--hpc` the
   operator asked for) and show the planned actions in a few lines.
3. **Confirm network steps.** `--github` and `--hpc` write to GitHub and the clusters. Run them
   only when the operator asked for them in this conversation, and only after confirming the
   exact `owner/name` (AskUserQuestion when not already explicit). Local steps need no extra
   confirmation.
4. **Run** `bash ~/.claude/bin/project-init.sh <args>` in one Bash call, without `--dry-run`.
   Redirect output to a scratch log and print `rc` separately; never pipe it through `tail`.
5. **Report** in this order:
   - The outcome: created / adopted, the commit on `main`, and the doctor's summary line.
   - Files skipped because they already existed.
   - The printed next steps, especially the GitHub PAT on the clusters (an operator action)
     and the **non-strict** branch-protection call after the first green `hpc-ci`.
   - The first piece of work goes in a seat: `/worktree-push feature/<slug>`. The primary stays
     on `main`.

## Refusals (exit 1) — relay verbatim, do not work around

- `--adopt` on a clone that is not on `main`: the message gives the two commands that move the
  branch into its own worktree. That is the vat2026 failure this command exists to prevent.
- A non-empty or already-git `<path>` without `--adopt`.

## MUST NOT

- Create a public repository, or pass `--github`/`--hpc` the operator did not ask for.
- Set branch protection (needs a first green `hpc-ci`).
- Overwrite an existing file in an adopted project.
