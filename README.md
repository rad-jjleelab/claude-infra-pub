# claude-infra-pub

Cross-project Claude Code infrastructure for research software on a workstation plus HPC
clusters: the toolkits (`hpc-toolkit/`, `ralph-toolkit/`), standards docs (`docs/`), helper
scripts and guards (`bin/`, `hooks/`), and Claude Code config (`commands/`, `agents/`,
`skills/`, `CLAUDE.md`). A clone is linked into `~/.claude/` so `~/.claude/...` references
resolve, and `hpc-toolkit/install.sh` copies real files into projects.

**No secrets and no site values live here.** Credentials, transcripts, `settings.json` and
session state stay in `~/.claude/` (untracked). Site-specific values (cluster account, hosts,
storage layout, SLURM accounts, PHI locations) live in a private site file that the code reads:
`~/.config/claude-infra/site.conf` (template: `hpc-toolkit/templates/site.conf.example`) and,
for Claude instructions, `~/.config/claude-infra/CLAUDE.site.md`, imported ahead of this
repository's generic `CLAUDE.md`.

**Pushing is gated.** The one allowed path is `git push [-u] origin <chore|docs|feature|fix>/<name>`
(never `main`, which lands by pull request) to the repository named in
`bin/claude_infra_remote.conf`, through the Bash guard (`bin/guard_bash_exfil.py`) and the
fail-closed pre-push gate (`hooks/claude-infra-pre-push`). The gate scans every pushed commit
for secrets (gitleaks), Claude account data, personal email, PHI-shaped values, data files and
subject labels. The operator installs and pins it with `bin/install_claude_infra_hooks.sh`; see
`docs/claude-infra-remote.md`. The guard and gate are **accident prevention, not a security
boundary**; the OS-level sandbox is the boundary. Their known limits are listed in that
document, and `SECURITY.md` says how to report a problem.

**Status.** Contributions are not open yet: issues and outside pull requests are disabled at
launch. Mac-to-cluster code-push scripts in `hpc-toolkit/` are deprecated (removal date in
`hpc-toolkit/bin/lib_deprecation.sh`); clusters pull code from GitHub instead.

## Plugins

This repository is also a Claude Code plugin marketplace named `claude-infra`
(`.claude-plugin/marketplace.json`). Plugins live under `claude-plugins/`.

| Plugin | What it is |
|---|---|
| `fowler-refactoring` | Fowler-discipline refactoring as eight skills: `refactor` (the gated orchestrator), `smell-detect`, `refactor-triage`, `pin-classification`, `extract-class-safely`, `fault-repair`, `refactor-journal`, `refactor-adherence-audit`. Replaces the retired `/refactor` command and its four agents. |

Install once per machine, from the primary clone on `main`:

```
/plugin marketplace add ~/PycharmProjects/claude-infra-pub
/plugin install fowler-refactoring@claude-infra
```

The plugin works in any project. A project adds domain knowledge (invariants to cover,
constructs that are deliberate and not smells) as profiles in its own
`.claude/refactor-profiles/`; see
`claude-plugins/fowler-refactoring/reference/domain-profile.schema.md`. The plugin's tests
run with `python -m pytest claude-plugins/fowler-refactoring/tests`.

## CHPC ssh circuit breaker

`hpc-toolkit/bin/ssh_breaker.sh` provides `chpc_ssh <ssh args…>`, a drop-in ssh
wrapper that stops the toolkit's poll loops (`wait_and_fetch.sh` → `status.sh`)
from *repeatedly retrying ssh* to CHPC login nodes when those nodes have
networking trouble. It is sourced by `config.sh`, and `require_ssh` + the CHPC
`ssh "$REMOTE"` call sites route through it.

Behaviour: after **≥10 consecutive** failed CHPC ssh attempts **or** a failure
streak lasting **>180 s**, the breaker OPENs and further CHPC ssh attempts are
refused immediately (return `3`, no ssh spawned) until a cooldown elapses or a
manual reset. A successful ssh closes it. Non-CHPC hosts (RIS, GitHub, …) bypass
the breaker entirely. State persists to a small key=value file so the streak is
shared across the separate processes of a poll loop.

Operator helpers: `chpc_ssh_status` (print state), `chpc_ssh_reset` (clear).
Env knobs: `CHPC_SSH_MAX_FAILURES=10`, `CHPC_SSH_FAIL_WINDOW_SEC=180`,
`CHPC_SSH_COOLDOWN_SEC=600`, `CHPC_SSH_BREAKER_STATE` (state path),
`CHPC_SSH_DISABLE=1` (bypass the breaker), `CHPC_SSH_RESET=1` (reset on next
call).
