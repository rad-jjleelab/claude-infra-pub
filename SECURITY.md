# Security policy

## Reporting a vulnerability

Report security problems privately, through GitHub's **"Report a vulnerability"** button on this
repository's Security tab (private vulnerability reporting). Do not open a public issue.

**Never include protected health information (PHI), patient identifiers, credentials, tokens or
site values (hostnames, account names, storage paths) in a report.** Describe the problem with
placeholders; we will ask for details over a private channel if they are needed.

## Scope

In scope: the guards and gates (`bin/guard_bash_exfil.py`, `bin/guard_bash_seat.py`,
`hooks/claude-infra-pre-push`, `hooks/claude-infra-commit-msg`), the installers
(`bin/install_claude_infra_hooks.sh`, `hpc-toolkit/install.sh`, `hpc-toolkit-sync.sh`), the
hpc-toolkit and ralph-toolkit scripts, and the Claude Code configuration shipped here.

## What the controls are, and are not

The Bash guard and the pre-push gate are **accident prevention, not a security boundary**: they
stop a careful session from pushing secrets, PHI-shaped values or data files, and they document
their known limits (`docs/claude-infra-remote.md`). They cover the Bash tool and `git push`, not
every way data can leave a machine. The boundary for work on private or PHI-bearing projects is
the OS-level sandbox and the permission deny rules in `~/.claude/settings.json`, which this
repository does not install for you.

## Before installing

This repository's hooks and scripts run with your privileges. Review changes before you pull
them into the clone that `~/.claude` links to, and never check out an untrusted branch or pull
request in that clone: review outside contributions in a separate clone with hooks disabled
(`git -c core.hooksPath=/dev/null ...`).
