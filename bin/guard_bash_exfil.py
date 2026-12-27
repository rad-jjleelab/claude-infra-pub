#!/usr/bin/env python3
"""PreToolUse(Bash) guard: claude-infra leaves this MacBook by ONE allowlisted push, Bash never
reads a credential store, and Bash never copies, archives or sends a Claude transcript store.

Mandate (operator, 2026-11-03, verbatim): "Secrets such as Claude account information and
account-related keys must never leave this MacBook."

What this guard is: ACCIDENT PREVENTION, not a security boundary. Operator ruling 2026-11-04
(verbatim): "The "real boundary" question:  I accept the gaurd plus pre-push gate as sufficient
accident prevention." It stops the ordinary ways a Claude session could, by mistake, push
claude-infra somewhere else, read a credential, or ship a transcript off the machine. It does
NOT stop code written to get around it; the deliberate-evasion routes are listed under "Known
limits" at the end of this docstring, and the operator has accepted them.

Rule 1 — claude-infra's only way off the machine. Operator rulings, 2026-11-03 (verbatim):
  "Narrow the ban to a single allowlisted URL."
  "You add the remote yourself with !; Claude may only run git push origin main, after checking
  the configured URLs."
  "All gh repo create/edit and remote changes stay blocked."
The allowlist lives in ONE file, bin/claude_infra_remote.conf (ALLOWED_REMOTE_NAME,
ALLOWED_REMOTE_URL, DEFAULT_BRANCH, ALLOWED_BRANCH_PREFIXES, GITHUB_REPO), which the pre-push gate,
the hook installer and backup-claude-infra.sh also read. DRAFT 2026-12-18 (operator review
pending): the repository moved to rad-jjleelab and GitHub protects main, so changes land only by
pull request. Exactly one command shape is allowed: `git push origin <branch>` (or with
-u / --set-upstream), where <branch> starts with one of ALLOWED_BRANCH_PREFIXES, is plain path
segments (branch_allowed) and is never DEFAULT_BRANCH; it replaces `git push origin main`. Alone
in the Bash command (optionally after `cd <claude-infra>` or with
`git -C <claude-infra>`, optionally with `2>&1`), with no env prefix, wrapper, -c option or other
flag, from claude-infra's PRIMARY checkout — and only if
  - `git remote get-url --push --all origin` and `git ls-remote --get-url origin` both print
    exactly the allowlisted URL (this catches pushurl, insteadOf and pushInsteadOf rewrites);
  - remote.origin carries no key beyond url/fetch/gh-resolved, core.sshCommand is unset, no
    transport-affecting GIT_* variable is in the environment, core.hooksPath is unset or the
    global dispatcher;
  - the installed gate is PINNED: <common .git>/hooks/claude-infra-gate.sha256 (written by the
    operator's bin/install_claude_infra_hooks.sh) matches the installed pre-push, commit-msg,
    gitleaks toml, waiver file and allowlist conf (and, when core.hooksPath is the dispatcher, the
    dispatcher's _dispatch and pre-push), pre-push is executable, and the installed conf agrees
    with bin/claude_infra_remote.conf. The TRACKED gate is not consulted: editing or merging it
    changes nothing that runs until the operator re-installs.
Every check fails closed. "Is this claude-infra?" is answered by
realpath(git rev-parse --git-common-dir), not by a path prefix (a sibling worktree IS
claude-infra);
a repository holding any claude-infra commit or a sentinel blob (CLAUDE.md, this guard, the conf)
counts too (a clone, a shallow clone, a fetch, a content copy with fresh history).
Blocked — the git rules apply wherever claude-infra could be the repository (any candidate cwd,
-C, --git-dir, GIT_DIR): any other push or push shape; git send-pack/http-push/fast-export/
daemon/instaweb/send-email/imap-send/svn/p4/bundle create/subtree push/lfs push; every `git
remote` write; any `-c`/`--config-env`/GIT_CONFIG_* injection; any non-trivial GIT_* variable;
`git config` writes other than a short safe list (and exec-type or remote keys at --global/
--system scope from ANY repository); options that make git run a command (rebase -x, bisect run,
difftool -x, submodule foreach, filter-branch, --upload-pack, grep -O, …); an unknown or
unresolvable git subcommand; in the PRIMARY checkout, git operations that would change the
guard's own tracked files (hooks/, bin/guard_bash_exfil.py, bin/claude_infra_remote.conf,
bin/install_claude_infra_hooks.sh, .gitleaksignore) — merge, reset, checkout/restore from a rev,
cherry-pick, stash pop — and pull/am/apply; running bin/install_claude_infra_hooks.sh (an operator
step; --check is fine); cloning or recursively copying claude-infra; sending it over the network
(scp/rsync host:/curl uploads/ssh or nc fed from a claude-infra producer, /dev/tcp redirects).
Bash writes are blocked to claude-infra's .git/, the primary's hooks/ and the guard/conf/installer/
.gitleaksignore files, ~/.gitconfig, ~/.config/git/, ~/.ssh/config(.d) and
~/.claude/settings.json. From ANY cwd: every `gh repo create|edit|rename|delete|fork|sync|archive|
unarchive|transfer` (flags anywhere, as cobra parses them), `gh gist`,
`gh alias set|import|delete`,
any gh command that is not a built-in (an alias or extension), `gh config set`, and `gh api` with a
write method (-X/--method other than GET/HEAD, implicit POST via -f/-F/--input) or GraphQL whose
query is not visibly a read (a mutation, or a query read from @file, --input or a variable).

Rule 2 — credential and Claude-account stores (Bash only; Read/Edit/Write are governed by
settings.json, not by this hook). Two tiers since 2026-11-04 (operator ruling, verbatim: "limit
rule 2's coverage of projects/ and history.jsonl to copying, archiving and network commands (cp,
rsync, tar, zip, scp, curl/wget uploads, pipes into network tools), and leave local reads alone."):
  STRICT — any access is refused, reads included:
  - `security find-*|dump-keychain|export` (macOS Keychain), `gh auth token`,
    `gh auth status --show-token[=…]|-t`, `gh auth git-credential`, `git credential fill`,
    `git credential-<helper>`, also with redirections, wrappers, xargs or a variable program;
  - any reference — brace-, glob-, variable-, symlink-, cd-, $HOME- and tar -C-aware — to
    ~/.claude/.credentials*, ~/.claude.json*, ~/.claude/remote-settings.json*, shell-snapshots/,
    session-env/, backups/, todos/, statsig/, telemetry/, debug/; and a recursive reader or
    archiver pointed at ~/.claude or an ancestor (it would reach the credentials);
  - Python (python -c, a heredoc, a file written in the same command, or run through conda/
    mamba/uv/pixi/poetry/pipx/hatch/pdm/rye run) whose visible text opens a credential store,
    ~/.claude.json, remote-settings or a Keychain/.p12 file — textual and best-effort;
  - the earlier text rule: gh, globus, rclone, netrc, aws and docker credential paths.
  TRANSFER — history.jsonl, projects/ (except projects/<slug>/memory/, Claude Code's
  auto-memory), sessions/, file-history/, paste-cache/, handoffs/. Local reads (cat, head, tail,
  less, grep, rg, jq, wc, sed -n, ls, find, Python analysis) are allowed. Refused: cp/mv/ditto/
  install/dd/rsync/scp/rclone to a destination outside ~/.claude; archivers (tar, zip, 7z, pax,
  cpio, hdiutil, …); network tools and gh writes naming them (curl -T/-F/--data @file, wget
  --post-file, gh gist/api/issue --body-file …); xargs or find -exec feeding a copy, archive or
  network program; Python that reads them and also uses a network or copy primitive; and ANY
  read of them in a command that also reaches the network (a pipe into curl/ssh/nc, a /dev/tcp
  redirection, git push). A variable assigned from such a path (`T=$(ls -t …/*.jsonl | head -1)`)
  carries the tier; a copy into "$S/…" with `S=~/.claude/handoffs/session_$TS` stays inside
  ~/.claude (the /handoff emergency tranche).
Interpreter code is also checked for writes to claude-infra's git config, hooks and gate files.

Parsing: a POSIX-shell tokenizer (quotes, ANSI-C $'…', escapes, $(…)/`…`/<(…), ${…}, heredocs,
herestrings, redirections with fd prefixes) splits the command into simple commands; leading
keywords (if/then/do/{/!…), assignments, export/declare and wrappers (env -S/-C, sudo, xargs, arch,
script, flock, watch, timeout, nice, find -exec, …) are understood; `bash -c`, eval, $(…), shells
fed by a heredoc, herestring, pipe from echo/printf, or a file written earlier in the same command
are parsed recursively. Every place the shell could be — the starting cwd plus every cd target
that might not run, fail, or not persist (after && / ||, in a pipeline, subshell or block, cd -,
popd, CDPATH) — is a candidate cwd, and a git action is judged against every candidate.
Unparseable input falls back to stricter textual rules. Malformed hook input (not JSON, not an
object, a non-string command or cwd) and any internal error FAIL CLOSED with exit 2 (2026-11-04);
an empty command is allowed. Exit 2 blocks (reason on stderr). There is deliberately no bypass
flag — the operator runs anything genuinely needed with `!`. A script already on disk (`bash
x.sh`, `python3 x.py`) is not read; see "Known limits".

Fix round 2 (adversarial review, 2026-11-04) — the shell's own expansions and this Mac's volume:
  - tilde: ~user (password database), ~+ and ~- expand as in bash/zsh; any other ~word (unknown
    user, zsh named directory) is UNRESOLVED, failing closed wherever claude-infra is reachable.
    Every home the shell can name (~ and ~user, whatever $HOME says) is protected and sensitive.
  - case: APFS is case-insensitive, so every path comparison and program name is case-folded on
    macOS (~/.CLAUDE, ~/.GITCONFIG, `GIT push`, `COMMAND git`); shell builtins stay exact (`CD`
    is /usr/bin/cd, which changes nothing). zsh `=git` is git.
  - globs, braces, zsh qualifiers (dir(/)) in -C/--git-dir/cd/write targets are expanded; a glob
    that matches nothing or several directories is UNRESOLVED. Every word of the command that can
    name claude-infra (literally, by glob, as a find start/-name) makes it "reachable".
  - xargs -I/-J/-i and find -exec/-execdir `{}` are unknown values, not the directory "{}".
  - GIT_COMMON_DIR/GIT_OBJECT_DIRECTORY/GIT_ALTERNATE_OBJECT_DIRECTORIES/GIT_INDEX_FILE pointing at
    claude-infra (or unresolvable), writes to any objects/info/alternates, and a push from another
    repository naming a claude-infra commit are blocked.
  - PATH: the guard's own queries run /usr/bin/git (the proposed hook command is
    `/usr/bin/python3 -I -S …`); Bash writes into every PATH directory, every directory holding
    git/gh/gitleaks/python3/ssh/security/bash/zsh/sh, ~/.local/bin, /opt/homebrew/{bin,sbin},
    /usr/local/{bin,sbin}, all of ~/.ssh and the shell rc files are blocked (rule 1).
  - uploads: curl/wget/gh issue|pr|release|api|… are judged on every argument value (=, attached,
    @file, {a,b}) except output options, on $(…) substitutions that read claude-infra, and on
    producers piped in (tar -C base, git archive --remote=…).
  - a shell or eval fed text the guard cannot read is blocked from ANY cwd (`eval "$(conda
    shell.zsh hook)"`-style setup from a known tool is exempt); gh writes in interpreter code are
    blocked; 'gi'+'t' string concatenation is joined before matching.
  - rule 2: `exec 3< f`, recursive content readers at `/`, `mdfind -name history.jsonl | xargs
    cat` and `cat "$(mdfind …)"`, ~/.git-credentials and ~/.config/git/credentials.
  - git config --file (also -f<path>, --file=) is resolved against the -C chain, the cwd and the
    git dir (2026-11-04), so `git -C <claude-infra> config --file .git/config …` is refused.

Known limits (deliberate evasion, accepted 2026-11-04 — accident prevention only; the operator
ruled the guard plus the pre-push gate sufficient). Each of these passes the guard:
  1. Wrapper programs the guard does not model run git/gh/security unseen: xcrun, taskpolicy,
     conda run, uv/poetry/pixi run, npx/uvx, direnv exec, screen/tmux, lldb --, at, zsh's `-`.
  2. A repository created in the same command: `git -C <claude-infra> worktree add /tmp/w &&
     git -C /tmp/w push …`, a clone/init + fetch of claude-infra then push. Identity is checked
     before the command runs, when that repository does not exist yet.
  3. The APFS firmlink spelling /System/Volumes/Data/Users/… is not normalised for path rules
     (git commands classified through rev-parse are still judged correctly).
  4. zsh/POSIX run-time command construction: chdir, the cdpath array, cd -P / chase_dots,
     `set -- …; "$@"`, ${=var}, `function f { … }`, trap bodies, `repeat`, ${(e)…}.
  5. Globbed program names (/usr/bin/sec*) and zsh's recursive `**` in rule 2 paths; a
     credential path or command inside another program's script text (awk system(), sqlite3
     .shell, vim -c '!…', make -f).
Also not covered, by design: two-step staging through a scratch file (`git archive -o /tmp/x.tar`
or `jq … t.jsonl > /tmp/x` now, `scp /tmp/x host:` in a later command); copying a transcript
through a redirection or the clipboard (`cat t.jsonl > /tmp/x`, `| pbcopy`); a variable filled by
`read`; a script written to disk by an EARLIER Bash call and run later; code assembled at run time
beyond string concatenation (chr(), base64 inside Python); installs by package managers (pip/brew)
into PATH directories. No layer — guard, gate or GitHub settings — stops arbitrary code that is
written to push claude-infra to a URL other than the allowlisted one.
Tests: tests/test_guard_bash_exfil.py and tests/test_guard_regression_workflows.py (pytest; the
latter is the operator's real workflows, run as the hook runs: /usr/bin/python3 -I -S).
"""
from __future__ import annotations

import fnmatch
import glob as globmod
import hashlib
import itertools
import json
import os
import pwd
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
INFRA_REAL = str(HERE.parent)
CONF_FILE = HERE / "claude_infra_remote.conf"
HOME = os.path.normpath(os.path.expanduser("~"))
HOME_REAL = os.path.realpath(HOME)
try:  # bash expands ~user from the password database, whatever $HOME says (fix round 2, D1)
    PW_HOME = os.path.normpath(pwd.getpwuid(os.getuid()).pw_dir)
except (KeyError, OSError):
    PW_HOME = HOME
HOMES = tuple(dict.fromkeys((HOME, HOME_REAL, PW_HOME, os.path.realpath(PW_HOME))))
CLAUDE_HOME_LINK = os.path.join(HOME, ".claude")
CLAUDE_HOME = os.path.realpath(CLAUDE_HOME_LINK)
CLAUDE_ROOTS = tuple(dict.fromkeys(
    [os.path.join(h, ".claude") for h in HOMES] +
    [os.path.realpath(os.path.join(h, ".claude")) for h in HOMES]))
GIT_CFG_DIR = os.path.realpath(os.path.join(HOME, ".config", "git"))
# APFS (this Mac) is case-insensitive: ~/.CLAUDE IS ~/.claude, GIT finds /usr/bin/git (fix round 2,
# D2). Every path and program-name comparison folds case on macOS; over-matching only blocks more.
CASE_FOLD = sys.platform == "darwin"
RX_FLAGS = re.I if CASE_FOLD else 0
# The guard's own queries never go through PATH (fix round 2, D6): a shim earlier on PATH would
# answer them. /usr/bin/git is SIP-protected on macOS.
GIT_BIN = "/usr/bin/git" if os.access("/usr/bin/git", os.X_OK) else "git"
DISPATCHER = os.path.join(GIT_CFG_DIR, "hooks")
GIT_TIMEOUT = 3.0
MANIFEST_NAME = "claude-infra-gate.sha256"
PINNED_FILES = ("pre-push", "commit-msg", "claude-infra-gitleaks.toml", "claude-infra-gate.allow",
                "claude_infra_remote.conf")
PROTECTED_TRACKED = ("hooks", "bin/guard_bash_exfil.py", "bin/claude_infra_remote.conf",
                     "bin/install_claude_infra_hooks.sh", ".gitleaksignore")
SENTINELS = ("CLAUDE.md", "bin/guard_bash_exfil.py", "bin/claude_infra_remote.conf")
UNRESOLVED = "\0unresolved"

PUSHY = re.compile(  # unparseable fallback only
    r"\bgit\b[^;&|]*\b(push|send-pack|http-push|bundle|fast-export|config|"
    r"remote\s+(add|set-url|rename|remove|rm)|subtree\s+push)\b|\bgh\s+(repo|gist|api|alias)\b",
    re.I)
PUSHY_WORDS = re.compile(r"\b(push|send-pack|http-push|bundle|fast-export|remote|config|daemon|"
                         r"send-email|subtree|repo|gist|api|alias|upload-pack|receive-pack)\b",
                         re.I)
TOKENS = re.compile(  # non-Claude credential stores, matched on the whole command as before
    r"\.config/gh\b|\.globus\b|\.config/rclone\b|\.netrc\b|\.aws/|\.docker/config\.json"
    r"|\.git-credentials\b|\.config/git/credentials\b", re.I)
# Rule 2 has two tiers (operator ruling 2026-11-04, verbatim: "limit rule 2's coverage of
# projects/ and history.jsonl to copying, archiving and network commands (cp, rsync, tar, zip, scp,
# curl/wget uploads, pipes into network tools), and leave local reads alone."):
#   STRICT   — credential stores and their neighbours: refused for ANY access, reads included;
#   TRANSFER — transcripts, history, sessions, handoff tranches: refused only when copied or moved
#              out of ~/.claude, archived, or sent to the network.
SENS_CRED_RE = re.compile(
    r"\.claude/+(?:\.cred|remote-settings|shell-snapshots|session-env|backups\b|todos\b"
    r"|statsig\b|telemetry\b|debug\b)"
    r"|\.claude\.json|\.claude\.j[*?\[]", re.I)
SENS_XFER_RE = re.compile(
    r"\.claude/+(?:history\.jsonl|sessions\b|file-history|paste-cache|handoffs\b"
    r"|projects(?!/+[^/\s'\"]+/+memory(?:/|\b|$))\b)", re.I)
SENS_RE = re.compile(f"{SENS_CRED_RE.pattern}|{SENS_XFER_RE.pattern}", re.I)
SUBTEXT_CRED = re.compile(r"\.cred|remote-settings|shell-snapshots|session-env|\bbackups\b|"
                          r"\btodos\b|\bstatsig\b|\btelemetry\b", re.I)
SUBTEXT_XFER = re.compile(r"history\.jsonl|\bprojects\b|\bsessions\b|file-history|paste-cache|"
                          r"\bhandoffs\b", re.I)
# Interpreter code that opens a credential store (operator item 2b; textual, best-effort). A
# leading non-word character keeps `google.oauth2.credentials` (a module) out.
INTERP_CRED = re.compile(r"(?<![A-Za-z0-9_])\.credentials|(?<![A-Za-z0-9_])\.claude\.json"
                         r"|remote-settings|\.keychain(?:-db)?\b|Library/+Keychains|\.p12\b", re.I)
# ... and interpreter code that sends or copies what it reads (a transcript read alone is fine).
INTERP_XFER_OUT = re.compile(r"urlopen|urllib|\brequests\b|http\.client|httpx|aiohttp|\bsocket\b|"
                             r"smtplib|ftplib|paramiko|boto3|shutil\.(?:copy|copy2|copyfile|"
                             r"copytree|move|make_archive)|tarfile|zipfile|py7zr", re.I)
INTERP_SINK_PROG = re.compile(r"\b(?:cp|mv|rsync|scp|sftp|ditto|tar|zip|curl|wget|nc|ssh|gh|"
                              r"rclone)\b")
PY_RUNNERS = {"conda", "mamba", "micromamba", "uv", "uvx", "pixi", "poetry", "pipx", "hatch",
              "pdm", "rye"}
CRED_TEXT = re.compile(
    r"\bsecurity\s+(?:-\S+\s+)*(?:find-[a-z-]+|dump-keychain|export)\b"
    r"|\bgh\s+auth\s+(?:token|git-credential)\b"
    r"|\bgh\s+auth\s+status\b[^\n;|&]*(?:--show-token|\s-t\b)"
    r"|credential-osxkeychain|\bgit\s+credential\s+fill\b", re.I)
CRED_LOOSE = re.compile(r"find-(?:generic|internet)-password|find-certificate|find-identity|"
                        r"find-key|dump-keychain|\bauth\s+token\b|\bcredential\s+fill\b|"
                        r"credential-osxkeychain|--show-token", re.I)
INTERP_PUSH = re.compile(
    r"\bgit\s+(?:\S+\s+){0,4}?(push|send-pack|http-push|remote\s+(?:add|set-url|rename|remove|rm))\b",
    re.I)
INTERP_GH = re.compile(  # fix round 2, D10: gh writes from interpreter code
    r"\bgh\s+(?:\S+\s+){0,4}?(?:repo\s+(?:\S+\s+){0,3}?(?:create|new|edit|rename|delete|fork|"
    r"sync|archive|unarchive|transfer)\b|gist\b|alias\s+(?:set|import)\b|config\s+set\b|"
    r"api\b[^\n]*?(?:-X\s*|--method[\s=]+)(?:PATCH|POST|PUT|DELETE)\b|api\b[^\n]*\bgraphql\b)",
    re.I)
INTERP_EXEC = re.compile(r"subprocess|os\.(?:system|popen|exec|spawn)|\bsystem\s*\(|"
                         r"\bexec[lv]p?e?\b|Popen|child_process|\bspawn\b|`|%x|IO\.popen|Runtime",
                         re.I)
INTERP_PROTECTED = re.compile(r"\.git/(?:config|hooks)|hooks/claude-infra"
                              r"|claude_infra_remote\.conf"
                              r"|guard_bash_exfil|install_claude_infra_hooks|\.gitleaksignore"
                              r"|\.config/git|\.gitconfig|\.ssh/config", re.I)
INTERP_WRITE = re.compile(r"""open\([^)]*['"][^'"]*['"]\s*,\s*['"][^'"]*[wax+]"""
                          r"|\.write|write_text|"
                          r"write_bytes|shutil\.|os\.(?:replace|rename|remove|unlink|symlink|chmod)|"
                          r"subprocess|system\(|>>?\s*['\"]|truncate|File\.write|spit")
MENTION = re.compile(
    r"claude-infra|(~[A-Za-z0-9._-]*|\$HOME|\$\{HOME\}|/Users/[^/\s]+)/\.claude\b", re.I)
INFRA_URL_RE = re.compile(r"claude-infra(?:\.git)?/?$", re.I)
DISTINCT_CRED_RE = re.compile(r"\.credentials|remote-settings|\.claude\.json", re.I)
DISTINCT_RE = re.compile(r"history[^/\s]*\.jsonl|" + DISTINCT_CRED_RE.pattern, re.I)
SEARCH_PROGS = {"mdfind", "find", "gfind", "locate", "glocate", "plocate", "mlocate", "fd",
                "fdfind", "ls", "gls", "rg", "grep", "ggrep", "ag", "ack", "fzf"}
SAFE_EVAL_PRODUCERS = {"conda", "mamba", "micromamba", "brew", "pyenv", "rbenv", "nodenv",
                       "direnv", "ssh-agent", "starship", "zoxide", "fnm", "jenv", "goenv"}
STORE_GIT_ENV = ("GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                 "GIT_INDEX_FILE")
RC_FILES = (".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".bashrc", ".bash_profile",
            ".bash_login", ".bash_logout", ".profile", ".inputrc", ".kshrc", ".mkshrc")
PINNED_TOOLS = ("git", "gh", "gitleaks", "python3", "ssh", "security", "bash", "zsh", "sh")
SH_BUILTINS = {"cd", "pushd", "popd", "export", "declare", "typeset", "local", "readonly", "read",
               "unset", "eval", "source", ".", "alias"}
REMOTE_WRITE = {"add", "set-url", "remove", "rm", "rename", "set-head", "set-branches", "prune",
                "update"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish", "tcsh", "csh"}
INTERP_RE = re.compile(r"^(python[0-9.]*|perl|ruby|node|deno|bun|osascript|php|lua|Rscript|"
                       r"tclsh|wish|jshell|julia|swift|irb)$")
KEYWORDS_OPEN = {"if", "while", "until", "for", "select", "case", "{"}
KEYWORDS_CLOSE = {"fi", "done", "esac", "}"}
KEYWORDS_SKIP = {"then", "else", "elif", "do", "!", "time", "coproc"}
GIT_OPT_WITH_ARG = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path",
                    "--config-env", "--super-prefix", "--list-cmds", "--attr-source"}
GH_REPO_BLOCK = {"create", "new", "edit", "rename", "delete", "fork", "sync", "archive",
                 "unarchive", "transfer"}
GH_REPO_SAFE = {"view", "list", "ls", "clone", "set-default", "license", "gitignore", "garden"}
GH_BUILTIN = {"agent-task", "alias", "api", "attestation", "auth", "browse", "cache", "co",
              "codespace", "completion", "config", "copilot", "extension", "ext", "gist",
              "gpg-key", "help", "issue", "label", "org", "pr", "preview", "project", "release",
              "repo", "ruleset", "run", "search", "secret", "ssh-key", "status", "variable",
              "version", "workflow", "accessibility", "telemetry"}
GH_VALUE_FLAGS = {"-R", "--repo", "--hostname"}
KNOWN_GIT = {
    "add", "am", "annotate", "apply", "archive", "backfill", "bisect", "blame", "branch",
    "bugreport", "bundle", "cat-file", "check-attr", "check-ignore", "check-mailmap",
    "check-ref-format", "checkout", "checkout-index", "cherry", "cherry-pick", "citool", "clean",
    "clone", "column", "commit", "commit-graph", "commit-tree", "config", "count-objects",
    "credential", "credential-cache", "credential-store", "cvsexportcommit", "cvsimport",
    "cvsserver", "daemon", "describe", "diagnose", "diff", "diff-files", "diff-index", "diff-tree",
    "difftool", "fast-export", "fast-import", "fetch", "fetch-pack", "filter-branch",
    "filter-repo", "fmt-merge-msg", "for-each-ref", "for-each-repo", "format-patch", "fsck", "gc",
    "get-tar-commit-id", "grep", "gui", "hash-object", "help", "hook", "http-backend", "http-push",
    "imap-send", "index-pack", "init", "instaweb", "interpret-trailers", "lfs", "log", "ls-files",
    "ls-remote", "ls-tree", "mailinfo", "mailsplit", "maintenance", "merge", "merge-base",
    "merge-file", "merge-index", "merge-tree", "mergetool", "mktag", "mktree", "multi-pack-index",
    "mv", "name-rev", "notes", "p4", "pack-objects", "pack-refs", "patch-id", "prune",
    "prune-packed", "pull", "push", "range-diff", "read-tree", "rebase", "receive-pack", "reflog",
    "refs", "remote", "repack", "replace", "replay", "request-pull", "rerere", "reset", "restore",
    "rev-list", "rev-parse", "revert", "rm", "scalar", "send-email", "send-pack", "shell",
    "shortlog", "show", "show-branch", "show-index", "show-ref", "sparse-checkout", "stage",
    "stash", "status", "stripspace", "submodule", "subtree", "svn", "switch", "symbolic-ref",
    "tag", "unpack-file", "unpack-objects", "update-index", "update-ref", "update-server-info",
    "upload-archive", "upload-pack", "var", "verify-commit", "verify-pack", "verify-tag",
    "version", "whatchanged", "worktree", "write-tree",
}
TRANSPORT = {"send-pack", "http-push", "fast-export", "daemon", "instaweb", "send-email",
             "imap-send", "svn", "p4", "cvsexportcommit", "cvsserver", "upload-pack",
             "receive-pack", "upload-archive", "http-backend", "shell"}
PRIMARY_DIFF_OPS = {"merge", "rebase", "reset", "checkout", "switch", "restore", "cherry-pick",
                    "revert", "stash", "rm", "mv"}
PRIMARY_BLOCK_OPS = {"pull", "am", "apply", "read-tree", "checkout-index", "update-index"}
STRICT_NAMES = ("shell-snapshots", "session-env", "backups", "todos", "statsig", "telemetry",
                "debug")
XFER_NAMES = ("history.jsonl", "projects", "sessions", "file-history", "paste-cache", "handoffs")
SENS_NAMES = STRICT_NAMES + XFER_NAMES
SENS_PREFIXES = (".credentials", "remote-settings.json")
RECURSIVE_ALWAYS = {"tar", "gtar", "bsdtar", "rsync", "ditto", "rg", "ag", "ack", "find", "cpio",
                    "7z", "7za", "rclone", "pax", "fd"}
RECURSIVE_FLAG = {"cp": "rRa", "scp": "r", "grep": "rR", "egrep": "rR", "fgrep": "rR", "zip": "r"}
COPY_PROGS = {"cp", "rsync", "ditto", "tar", "gtar", "bsdtar", "mv", "cpio", "zip", "scp",
              "rclone", "pax", "7z", "7za"}
WRITE_PROGS = {"tee", "cp", "mv", "ln", "rm", "install", "chmod", "chown", "chflags", "truncate",
               "dd", "rsync", "ditto", "touch", "unlink", "rmdir", "mkdir", "patch", "xattr"}
NET_PROGS = {"scp", "sftp", "rsync", "rclone", "curl", "wget", "nc", "ncat", "netcat", "socat",
             "ssh", "telnet", "ftp", "lftp", "aws", "gsutil", "gcloud", "az", "croc", "mail",
             "mailx", "sendmail", "openssl", "globus", "rsh"}
PIPE_NEUTRAL = {"echo", "printf", "true", ":", "yes", "seq", "date"}
ARCHIVERS = {"tar", "gtar", "bsdtar", "zip", "7z", "7za", "pax", "cpio", "hdiutil", "xar",
             "mkisofs", "genisoimage"}
COPY_SRC_DEST = {"cp", "gcp", "mv", "gmv", "ditto", "install", "ginstall", "rsync", "scp",
                 "rclone", "dd"}
SINK_PROGS = ARCHIVERS | COPY_SRC_DEST | NET_PROGS | {"gh", "sftp"}
GH_SINK_WORDS = {"gist", "api", "create", "comment", "edit", "upload", "review", "new"}
COPY_OPT_ARG = {"rsync": {"-e", "--rsh", "--exclude", "--include", "--filter", "-f",
                          "--files-from", "--exclude-from", "--include-from", "--rsync-path",
                          "--log-file", "--partial-dir", "--temp-dir", "-T", "--link-dest",
                          "--compare-dest", "--copy-dest", "--backup-dir", "--suffix", "--chmod",
                          "--chown", "--timeout", "--port", "--bwlimit", "--password-file"},
                "scp": {"-i", "-o", "-P", "-F", "-c", "-J", "-l", "-S", "-D"},
                "install": {"-m", "-o", "-g", "-B", "-f"}, "ginstall": {"-m", "-o", "-g", "-S"},
                "rclone": {"--config", "--include", "--exclude", "--filter"}}
SAFE_GIT_ENV = {"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_AUTHOR_NAME",
                "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL",
                "GIT_COMMITTER_DATE", "GIT_TERMINAL_PROMPT", "GIT_MERGE_AUTOEDIT",
                "GIT_OPTIONAL_LOCKS", "GIT_FLUSH", "GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS",
                "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS", "GIT_REFLOG_ACTION",
                "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_ADVICE",
                "GIT_PROGRESS_DELAY", "GIT_NO_REPLACE_OBJECTS"}
EDITOR_GIT_ENV = {"GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_PAGER"}
SAFE_EDITORS = {"", "true", ":", "cat", "less", "more", "/usr/bin/true", "/bin/cat"}
HARMLESS_GIT_ENV = {"GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_PAGER", "GIT_TERMINAL_PROMPT",
                    "GIT_MERGE_AUTOEDIT", "GIT_OPTIONAL_LOCKS"}
REMOTE_KEYS_OK = {"url", "fetch", "gh-resolved"}
INFRA_CLASSES = {"infra", "infra-wt", "infra-path", "contains-infra"}
SAFE_LOCAL_KEY = re.compile(
    r"^(user\.(name|email|signingkey)|commit\.gpgsign|tag\.gpgsign|pull\.(rebase|ff)|"
    r"rebase\.(autosquash|autostash)|rerere\.enabled|fetch\.prune|advice\..*|color\..*|"
    r"status\..*|log\..*|branch\.[^.]+\.description|core\.(autocrlf|filemode|ignorecase|"
    r"quotepath|precomposeunicode))$", re.I)
EXEC_KEY = re.compile(
    r"^(alias|remote|url|credential|include|includeif|ssh|protocol|http|https|filter|pager|"
    r"uploadpack|receive|mergetool|difftool|man|browser|instaweb|sendemail|imap|lfs|submodule|"
    r"transfer|push|extensions|maintenance|gpg|safe)(\..*)?$"
    r"|^core\.(pager|editor|fsmonitor|sshcommand|gitproxy|askpass|hookspath|alternaterefscommand"
    r"|worktree|excludesfile|attributesfile|bare)$"
    r"|^diff\.(external|.*\.(command|textconv))$|^merge\..*\.driver$|^sequence\.editor$"
    r"|^interactive\.difffilter$|^init\.templatedir$|^web\.browser$|^\*edit\*$", re.I)


class Unresolvable(Exception):
    """A value the parser cannot know (a variable, $(…), a backtick)."""


class GitError(Exception):
    """A git query the guard needs could not be answered (timeout, missing git)."""


# ── tokenizer ────────────────────────────────────────────────────────────────────────────────

class Word(str):
    """One shell word. str() is its display form (quotes removed; expansions kept as $x/${…}/$(…));
    .subs holds the bodies of command substitutions; .dynamic is True when it holds an
    expansion."""

    subs: list[str]
    dynamic: bool

    def __new__(cls, text: str, subs: list[str] | None = None, dynamic: bool = False) -> "Word":
        o = super().__new__(cls, text)
        o.subs = list(subs or [])
        o.dynamic = dynamic
        return o


class Op(str):
    """A control operator: ; && || | |& & ( ) ;; and newline."""


@dataclass
class Redir:
    """A redirection; heredocs carry their body."""
    op: str
    target: Word
    body: str | None = None


REDIR_RE = re.compile(r"(\d*)(<<<|<<-|<<|&>>|>>|>&|<&|>\||<>|&>|>|<)")
OPS = ("&&", "||", "|&", ";;&", ";;", ";&", "|", "&", ";", "(", ")")
ANSI = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b",
        "f": "\f", "v": "\v", "\\": "\\", "'": "'", '"': '"', "?": "?"}


class Lexer:
    """Enough of the POSIX/bash grammar to find every command a string can run."""

    def __init__(self, text: str) -> None:
        self.s, self.i, self.n = text, 0, len(text)
        self.pending: list[Redir] = []

    def run(self, close: bool = False) -> list:
        out: list = []
        depth = 0
        while True:
            while self.i < self.n and self.s[self.i] in " \t\r":
                self.i += 1
            if self.s.startswith("\\\n", self.i):
                self.i += 2
                continue
            if self.i >= self.n:
                if close:
                    raise ValueError("unterminated substitution")
                self._bodies()
                return out
            c = self.s[self.i]
            if c == "\n":
                self.i += 1
                self._bodies()
                out.append(Op("\n"))
                continue
            if c == "#":
                while self.i < self.n and self.s[self.i] != "\n":
                    self.i += 1
                continue
            if c in "<>" and self.s.startswith("(", self.i + 1):
                out.append(self._word())
                continue
            m = REDIR_RE.match(self.s, self.i)
            if m:
                self.i = m.end()
                while self.i < self.n and self.s[self.i] in " \t":
                    self.i += 1
                tgt = Word("")
                if self.i < self.n and self.s[self.i] not in "\n;&|()<>":
                    tgt = self._word()
                r = Redir(m.group(2), tgt)
                if r.op in ("<<", "<<-"):
                    self.pending.append(r)
                out.append(r)
                continue
            for op in OPS:
                if self.s.startswith(op, self.i):
                    if close and op == "(":
                        depth += 1
                    elif close and op == ")":
                        if depth == 0:
                            self.i += 1
                            return out
                        depth -= 1
                    self.i += len(op)
                    out.append(Op(op))
                    break
            else:
                out.append(self._word())

    def _bodies(self) -> None:
        for r in self.pending:
            delim, lines = str(r.target), []
            while self.i < self.n:
                j = self.s.find("\n", self.i)
                j = self.n if j < 0 else j
                line = self.s[self.i:j]
                self.i = min(j + 1, self.n)
                if (line.lstrip("\t") if r.op == "<<-" else line) == delim:
                    break
                lines.append(line)
            r.body = "\n".join(lines)
        self.pending = []

    def _sub(self) -> str:
        start = self.i
        self.run(close=True)
        return self.s[start:self.i - 1]

    def _word(self) -> Word:
        disp: list[str] = []
        subs: list[str] = []
        dyn = False
        s = self.s
        while self.i < self.n:
            c = s[self.i]
            if c == "(" and disp and not "".join(disp).endswith("=") and \
                    not s.startswith(")", self.i + 1):
                # zsh glob qualifier/group or bash extglob INSIDE a word: dir(/), @(a|b)
                # (fix round 2, D3: `git -C claude-infra(/) push` split into two commands)
                depth, j = 0, self.i
                while j < self.n:
                    depth += s[j] == "("
                    depth -= s[j] == ")"
                    if depth == 0:
                        break
                    j += 1
                if j >= self.n:
                    raise ValueError("unbalanced ( in a word")
                disp.append(s[self.i:j + 1])
                self.i = j + 1
                continue
            if c in " \t\r\n;&|()":
                break
            if c in "<>":
                if s.startswith("(", self.i + 1):
                    self.i += 2
                    inner = self._sub()
                    subs.append(inner)
                    disp.append(f"$({inner})")
                    dyn = True
                    continue
                break
            if c == "\\":
                nx = s[self.i + 1:self.i + 2]
                self.i += 2
                if nx != "\n":
                    disp.append(nx)
                continue
            if c == "'":
                j = s.find("'", self.i + 1)
                if j < 0:
                    raise ValueError("unbalanced '")
                disp.append(s[self.i + 1:j])
                self.i = j + 1
                continue
            if c == '"':
                self.i += 1
                while True:
                    if self.i >= self.n:
                        raise ValueError('unbalanced "')
                    c = s[self.i]
                    if c == '"':
                        self.i += 1
                        break
                    if c == "\\" and s[self.i + 1:self.i + 2] in ("$", "`", '"', "\\", "\n"):
                        if s[self.i + 1] != "\n":
                            disp.append(s[self.i + 1])
                        self.i += 2
                        continue
                    if c in "$`":
                        d, sb, dy = self._dollar(quoted=True)
                        disp.append(d)
                        subs += sb
                        dyn = dyn or dy
                        continue
                    disp.append(c)
                    self.i += 1
                continue
            if c in "$`":
                d, sb, dy = self._dollar(quoted=False)
                disp.append(d)
                subs += sb
                dyn = dyn or dy
                continue
            disp.append(c)
            self.i += 1
        return Word("".join(disp), subs, dyn)

    def _dollar(self, quoted: bool) -> tuple[str, list[str], bool]:
        s, i, n = self.s, self.i, self.n
        if s[i] == "`":
            j, buf = i + 1, []
            while j < n and s[j] != "`":
                if s[j] == "\\" and j + 1 < n:
                    buf.append(s[j + 1])
                    j += 2
                    continue
                buf.append(s[j])
                j += 1
            if j >= n:
                raise ValueError("unbalanced `")
            self.i = j + 1
            inner = "".join(buf)
            return f"$({inner})", [inner], True
        nx = s[i + 1:i + 2]
        if s.startswith("$((", i):
            depth, j = 0, i + 1
            while j < n:
                if s[j] == "(":
                    depth += 1
                elif s[j] == ")":
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            self.i = j + 1
            return s[i:j + 1], [], True
        if nx == "(":
            self.i = i + 2
            inner = self._sub()
            return f"$({inner})", [inner], True
        if nx == "{":
            depth, j = 0, i + 1
            while j < n:
                if s[j] == "{":
                    depth += 1
                elif s[j] == "}":
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            if j >= n:
                raise ValueError("unbalanced ${")
            self.i = j + 1
            inner = s[i + 2:j]
            return s[i:j + 1], ([inner] if ("$(" in inner or "`" in inner) else []), True
        if nx == "'" and not quoted:
            j, buf = i + 2, []
            while j < n and s[j] != "'":
                if s[j] == "\\" and j + 1 < n:
                    e = s[j + 1]
                    if e in ANSI:
                        buf.append(ANSI[e])
                        j += 2
                    elif e == "x":
                        m = re.match(r"[0-9A-Fa-f]{1,2}", s[j + 2:])
                        buf.append(chr(int(m.group(0), 16)) if m else "x")
                        j += 2 + (len(m.group(0)) if m else 0)
                    elif e in "uU":
                        m = re.match(r"[0-9A-Fa-f]{1,8}", s[j + 2:])
                        buf.append(chr(int(m.group(0), 16)) if m else e)
                        j += 2 + (len(m.group(0)) if m else 0)
                    elif e in "01234567":
                        m = re.match(r"[0-7]{1,3}", s[j + 1:])
                        buf.append(chr(int(m.group(0), 8)))
                        j += 1 + len(m.group(0))
                    else:
                        buf.append("\\" + e)
                        j += 2
                    continue
                buf.append(s[j])
                j += 1
            if j >= n:
                raise ValueError("unbalanced $'")
            self.i = j + 1
            return "".join(buf), [], False
        if nx == '"' and not quoted:
            self.i = i + 1
            return "", [], False
        m = re.match(r"[A-Za-z_][A-Za-z0-9_]*|[0-9]", s[i + 1:])
        if m:
            self.i = i + 1 + len(m.group(0))
            return "$" + m.group(0), [], True
        if nx and nx in "@*#?$!-":
            self.i = i + 2
            return "$" + nx, [], True
        self.i = i + 1
        return "$", [], False


def lex_words(text: str) -> list[Word]:
    """Just the words of `text` (for env -S, watch, wrapper command strings)."""
    return [t for t in Lexer(text).run() if isinstance(t, Word)]


# ── configuration and git queries ────────────────────────────────────────────────────────────

BRANCH_PREFIX_RE = re.compile(r"[a-z][a-z0-9-]*/")
BRANCH_REST_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*(?:/[A-Za-z0-9][A-Za-z0-9._-]*)*")


def branch_allowed(branch: str, prefixes: list[str]) -> bool:
    """A pushable branch: <prefix><name>, plain path segments only (no `..`, no `.lock` end, no
    `:` refspec, nothing git would read as a revision expression). Kept identical to the copy in
    hooks/claude-infra-pre-push, which re-checks the ref git actually sends."""
    for p in prefixes:
        if branch.startswith(p):
            rest = branch[len(p):]
            return (bool(BRANCH_REST_RE.fullmatch(rest)) and ".." not in rest
                    and not rest.endswith((".lock", ".")))
    return False


def load_conf(path: Path = CONF_FILE) -> dict[str, str]:
    """Parse the KEY=VALUE allowlist; a missing file yields {} (every push then refuses)."""
    out: dict[str, str] = {}
    try:
        text = path.read_text()
    except OSError:
        return out
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def _git(args: list[str], cwd: str | None = None, stdin: str | None = None) -> tuple[int, str]:
    # The guard's own queries must read repository config, not a GIT_* override in its env.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    try:
        r = subprocess.run([GIT_BIN, *args], cwd=cwd, capture_output=True, text=True,
                           timeout=GIT_TIMEOUT, env=env, input=stdin)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise GitError(str(e)) from e
    return r.returncode, r.stdout.strip()


_CACHE: dict[str, object] = {}


def infra_common() -> str:
    """realpath of claude-infra's common git dir, derived from this file's own location."""
    if "common" not in _CACHE:
        try:
            rc, out = _git(["-C", INFRA_REAL, "rev-parse", "--path-format=absolute",
                            "--git-common-dir"])
        except GitError:
            rc, out = 1, ""
        _CACHE["common"] = os.path.realpath(out if rc == 0 and out else
                                            os.path.join(INFRA_REAL, ".git"))
    return str(_CACHE["common"])


def infra_primary() -> str:
    """The primary checkout: the directory holding the common .git."""
    common = infra_common()
    return os.path.dirname(common) if os.path.basename(common) == ".git" else INFRA_REAL


def infra_markers() -> list[str]:
    """Every claude-infra commit plus every blob a sentinel file ever had."""
    if "markers" not in _CACHE:
        out: list[str] = []
        try:
            rc, commits = _git(["-C", INFRA_REAL, "rev-list", "--all"])
            if rc == 0:
                out += commits.split()
            rc, objs = _git(["-C", INFRA_REAL, "rev-list", "--all", "--objects", "--", *SENTINELS])
            if rc == 0:
                out += [ln.split()[0] for ln in objs.splitlines()
                        if len(ln.split(None, 1)) == 2 and ln.split(None, 1)[1] in SENTINELS]
        except GitError:
            pass
        _CACHE["markers"] = out
    return list(_CACHE["markers"])  # type: ignore[call-overload]


def infra_worktrees() -> list[str]:
    """Every checkout of claude-infra (primary and linked worktrees)."""
    if "wts" not in _CACHE:
        out = [INFRA_REAL, infra_primary()]
        try:
            rc, txt = _git(["-C", INFRA_REAL, "worktree", "list", "--porcelain"])
            if rc == 0:
                out += [ln[9:] for ln in txt.splitlines() if ln.startswith("worktree ")]
        except GitError:
            pass
        _CACHE["wts"] = list(dict.fromkeys(os.path.realpath(p) for p in out))
    return list(_CACHE["wts"])  # type: ignore[call-overload]


def _f(path: str) -> str:
    """Case-fold a path for comparison on a case-insensitive volume."""
    return path.lower() if CASE_FOLD else path


def _under(path: str, root: str) -> bool:
    path, root = _f(path), _f(root)
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def _in_infra_path(path: str) -> bool:
    real = os.path.realpath(path)
    roots = (INFRA_REAL, *CLAUDE_ROOTS, infra_common(), infra_primary(), *infra_worktrees())
    return any(_under(p, r) for r in roots for p in (path, real))


def classify(target: str | None) -> str:
    """unresolved|missing|notrepo|infra|infra-wt|infra-path|contains-infra|other|error"""
    if target is None or target == UNRESOLVED:
        return "unresolved"
    key = "cls:" + target
    if key in _CACHE:
        return str(_CACHE[key])
    if not os.path.isdir(target):
        cls = "infra-path" if _in_infra_path(target) else "missing"
    else:
        try:
            rc, out = _git(["-C", target, "rev-parse", "--path-format=absolute", "--git-dir",
                            "--git-common-dir"])
            if rc != 0 or len(out.splitlines()) != 2:
                cls = "infra-path" if _in_infra_path(target) else "notrepo"
            else:
                gdir, common = (os.path.realpath(p) for p in out.splitlines())
                if _f(common) == _f(infra_common()):
                    cls = "infra" if _f(gdir) == _f(common) else "infra-wt"
                else:
                    cls = "other"
                    markers = infra_markers()
                    if markers:
                        rc, out = _git(["-C", target, "cat-file", "--batch-check"],
                                       stdin="\n".join(markers) + "\n")
                        if rc != 0:
                            cls = "error"
                        elif any(not ln.endswith(" missing") for ln in out.splitlines() if ln):
                            cls = "contains-infra"
        except GitError:
            cls = "error"
    _CACHE[key] = cls
    return cls


def _infra_like(cls: str) -> bool:
    return cls in INFRA_CLASSES or cls == "error"


# ── values and paths ─────────────────────────────────────────────────────────────────────────

def _lookup(name: str, env: dict[str, str | None], cwd: str | None) -> str:
    if name in env:
        v = env[name]
        if v is None:
            raise Unresolvable(name)
        return v
    if name == "PWD" and cwd and cwd != UNRESOLVED:
        return cwd
    if name in os.environ and name not in ("PWD", "OLDPWD"):
        return os.environ[name]
    raise Unresolvable(name)


def expand(token: str, env: dict[str, str | None], cwd: str | None = None) -> str:
    """Expand $x, ${x} and a leading ~; anything else dynamic is Unresolvable."""
    if "$(" in token or "`" in token or "$((" in token:
        raise Unresolvable(token)

    def sub(m: re.Match[str]) -> str:
        return _lookup(m.group(1) or m.group(2), env, cwd)
    token = expand_tilde(token, env, cwd)
    out = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)", sub, token)
    if re.search(r"\$[{A-Za-z0-9_@*#?$!-]", out):
        raise Unresolvable(token)
    return out


def expand_tilde(token: str, env: dict[str, str | None], cwd: str | None = None) -> str:
    """Leading-tilde expansion as bash and zsh do it (fix round 2, D1): ~, ~/…, ~user/… (password
    database), ~+ (the cwd), ~- (OLDPWD). Anything else that starts with ~ — an unknown user, a zsh
    named directory, ~N directory-stack entries — is Unresolvable, never a relative path."""
    if not token.startswith("~"):
        return token
    head, sep, rest = token[1:].partition("/")
    tail = sep + rest
    if head == "":
        return HOME + tail
    if head == "+":
        if cwd and cwd != UNRESOLVED:
            return cwd + tail
        raise Unresolvable(token)
    if head == "-":
        old = env.get("OLDPWD")
        if old:
            return old + tail
        raise Unresolvable(token)
    if re.fullmatch(r"[A-Za-z0-9._][A-Za-z0-9._-]*", head):
        try:
            return os.path.normpath(pwd.getpwnam(head).pw_dir) + tail
        except (KeyError, OSError):
            pass
    raise Unresolvable(token)


def resolve(token: str, base: str, env: dict[str, str | None]) -> str:
    """An absolute, normalised path for `token` relative to `base`."""
    t = expand(token, env, base)
    if not os.path.isabs(t):
        if base == UNRESOLVED:
            raise Unresolvable(token)
        t = os.path.join(base, t)
    return os.path.normpath(t)


def brace_expand(s: str, limit: int = 64) -> list[str]:
    """Bash brace expansion (comma lists and simple ranges), bounded."""
    depth, start = 0, -1
    for i, c in enumerate(s):
        if c == "{":
            if depth == 0:
                start = i
            depth += 1
        elif c == "}" and depth:
            depth -= 1
            if depth == 0:
                body = s[start + 1:i]
                parts, d, cur = [], 0, ""
                for ch in body:
                    if ch == "," and d == 0:
                        parts.append(cur)
                        cur = ""
                        continue
                    d += ch == "{"
                    d -= ch == "}"
                    cur += ch
                parts.append(cur)
                if len(parts) < 2:
                    m = re.fullmatch(r"(-?\d+)\.\.(-?\d+)|([A-Za-z])\.\.([A-Za-z])", body)
                    if not m:
                        continue
                    if m.group(1) is not None:
                        a, b = int(m.group(1)), int(m.group(2))
                        step = 1 if b >= a else -1
                        parts = [str(x) for x in range(a, b + step, step)][:limit]
                    else:
                        a, b = ord(m.group(3)), ord(m.group(4))
                        step = 1 if b >= a else -1
                        parts = [chr(x) for x in range(a, b + step, step)][:limit]
                out: list[str] = []
                for p in parts:
                    for tail in brace_expand(s[i + 1:], limit):
                        out.append(s[:start] + p + tail)
                        if len(out) >= limit:
                            return out
                return [o for x in out for o in brace_expand(x, limit)][:limit] \
                    if any("{" in o for o in out) else out
    return [s]


def _has_glob(s: str) -> bool:
    return any(c in s for c in "*?[") or _zsh_qual(s)


def _zsh_qual(s: str) -> bool:
    # zsh: `word(…)` inside a word is a glob qualifier or group (BARE_GLOB_QUAL), e.g. dir(/)
    return bool(re.search(r"[^\s($<>=]\([^)]*\)", s))


def glob_paths(pattern: str, limit: int = 256) -> list[str]:
    """What the shell's pathname expansion yields for an absolute `pattern` ([] if nothing)."""
    pat = pattern
    m = re.search(r"\(([^()]*)\)$", pat)
    if m and not re.search(r"[|#~^]", m.group(1)):
        pat = pat[:m.start()]  # a trailing zsh qualifier only filters the matches
    if re.search(r"\(", pat):
        return []  # zsh extended glob groups: unknowable here (callers treat [] as unresolved)
    if not any(c in pat for c in "*?["):
        return [pat] if os.path.lexists(pat) else []
    try:
        hits = [os.path.normpath(p) for p in itertools.islice(globmod.iglob(pat), limit)]
        if hits:
            return hits
        # nothing matches the whole pattern: what its globbed head names, plus the literal tail
        # (a write target that does not exist yet, under a directory the glob does name)
        parts = pat.split(os.sep)
        k = max(i for i, c in enumerate(parts) if any(ch in c for ch in "*?["))
        if k == len(parts) - 1:
            return []
        tail = os.sep.join(parts[k + 1:])
        return [os.path.join(os.path.normpath(h), tail) for h in
                itertools.islice(globmod.iglob(os.sep.join(parts[:k + 1])), limit)]
    except (OSError, re.error, ValueError):
        return []


def _memory(parts: list[str]) -> bool:
    # ~/.claude/projects/<slug>/memory/ is Claude Code's auto-memory, not a transcript store.
    return len(parts) >= 3 and parts[2].lower() == "memory"


def _claude_parts(path: str) -> list[str] | None:
    for root in CLAUDE_ROOTS:
        if _f(path) == _f(root):
            return []
        if _f(path).startswith(_f(root) + os.sep):
            return path[len(root) + 1:].split(os.sep)
    return None


def sensitive_tier(path: str) -> str | None:
    """"cred" (any access refused), "xfer" (copy, archive or network refused) or None, for the
    concrete absolute `path` (any letter case)."""
    tier = None
    for p in {path, os.path.realpath(path)}:
        parts = _claude_parts(p)
        if parts:
            top = parts[0].lower()
            if top == "projects":
                if not _memory(parts):
                    tier = tier or "xfer"
                continue
            if top in STRICT_NAMES or top.startswith(SENS_PREFIXES):
                return "cred"
            if top in XFER_NAMES:
                tier = tier or "xfer"
            continue
        for root in HOMES:
            if _f(p).startswith(_f(root) + os.sep):
                rest = p[len(root) + 1:]
                if os.sep not in rest and rest.lower().startswith(".claude.json"):
                    return "cred"
    return tier


def sensitive_path(path: str) -> bool:
    """True if the concrete absolute `path` names a Claude-account store of either tier."""
    return sensitive_tier(path) is not None


def ancestor_of_claude(path: str) -> bool:
    """True if `path` is ~/.claude or a directory containing it (HOME, /Users, /)."""
    real = os.path.realpath(path)
    return any(_under(c, p) for c in CLAUDE_ROOTS for p in (path, real))


def _probe_paths() -> dict[str, list[str]]:
    """Concrete probe paths by tier: "cred"/"xfer" (all), "dcred"/"dxfer" (distinctive names,
    used when the literal part of a pattern is too thin to trust) and "anc" (ancestors)."""
    if "probes" not in _CACHE:
        pr: dict[str, list[str]] = {"cred": [], "xfer": [], "dcred": [], "dxfer": []}
        for root in CLAUDE_ROOTS:
            for n in (".credentials.json", ".credentials", "remote-settings.json",
                      "remote-settings.json.synced-at"):
                pr["cred"].append(os.path.join(root, n))
                pr["dcred"].append(os.path.join(root, n))
            pr["xfer"].append(os.path.join(root, "history.jsonl"))
            pr["dxfer"].append(os.path.join(root, "history.jsonl"))
            for n in SENS_NAMES:
                if n == "history.jsonl":
                    continue
                pr["cred" if n in STRICT_NAMES else "xfer"] += [
                    os.path.join(root, n), os.path.join(root, n, "x"),
                    os.path.join(root, n, "x", "y.jsonl")]
        for h in HOMES:
            for n in (".claude.json", ".claude.json.backup"):
                pr["cred"].append(os.path.join(h, n))
                pr["dcred"].append(os.path.join(h, n))
        pr["anc"] = sorted({*CLAUDE_ROOTS, *HOMES, *(os.path.dirname(h) for h in HOMES), "/"})
        _CACHE["probes"] = pr
    return _CACHE["probes"]  # type: ignore[return-value]


POSIX_CLASSES = {"alpha": "a-zA-Z", "digit": "0-9", "alnum": "a-zA-Z0-9", "upper": "A-Z",
                 "lower": "a-z", "space": r"\s", "blank": r" \t", "punct": r"!-/:-@\[-`{-~",
                 "xdigit": "0-9A-Fa-f", "word": r"\w", "cntrl": r"\x00-\x1f", "print": r" -~",
                 "graph": r"!-~"}


def _bracket(text: str, i: int) -> tuple[str | None, int]:
    """Translate the glob bracket expression starting at text[i] == '['; (regex, end index)."""
    j = i + 1
    neg = j < len(text) and text[j] in "!^"
    j += neg
    body: list[str] = []
    first = True
    while j < len(text):
        c = text[j]
        if c == "]" and not first:
            out = "[" + ("^" if neg else "") + "".join(body) + "]"
            try:
                re.compile(out)
            except re.error:
                return None, j  # e.g. [z-a]: the caller falls back to "anything"
            return out, j
        if text.startswith("[:", j):
            k = text.find(":]", j + 2)
            if k > 0:
                body.append(POSIX_CLASSES.get(text[j + 2:k], r"\w"))
                j = k + 2
                first = False
                continue
        body.append("\\" + c if c in "\\[]^" else c)
        j += 1
        first = False
    return None, -1


def _glob_regex(segments: list[tuple[str, str]], prefix: bool = False) -> re.Pattern[str]:
    """Regex for a path pattern: glob chars stay in one component; an unknown part spans any.
    A malformed bracket or a zsh group matches any run within its component (fix round 2, D14:
    `ls [z-a]*` used to raise and block a harmless command). With `prefix`, the pattern may also
    match a leading part of a path (a pattern naming something INSIDE a protected tree)."""
    rx = []
    for kind, text in segments:
        if kind == "dyn":
            rx.append(".*")
            continue
        i = 0
        while i < len(text):
            c = text[i]
            if c == "*":
                rx.append("[^/]*")
            elif c == "?":
                rx.append("[^/]")
            elif c == "[":
                cls, j = _bracket(text, i)
                if j < 0:
                    rx.append(re.escape(c))
                else:
                    rx.append(cls if cls is not None else "[^/]*")
                    i = j
            elif c == "(" and i > 0:
                j = text.find(")", i)
                if j < 0:
                    rx.append(re.escape(c))
                else:
                    rx.append("[^/]*")
                    i = j
            else:
                rx.append(re.escape(c))
            i += 1
    body = "".join(rx)
    try:
        return re.compile(body + ("(?:/.*)?" if prefix else "/?"), RX_FLAGS)
    except re.error:
        return re.compile(".*")


def _segments(token: str, env: dict[str, str | None], base: str) -> list[tuple[str, str]]:
    """Split `token` into literal and unknown segments, absolutised against `base`."""
    segs: list[tuple[str, str]] = []
    pos = 0
    if token.startswith("~"):
        head = token.split("/", 1)[0]
        try:
            tilde = expand_tilde(head, env, base)
        except Unresolvable:
            tilde = None
        if tilde is None:
            segs.append(("dyn", ""))
        else:
            segs.append(("lit", tilde))
        pos = len(head)
    pat = re.compile(r"\$\([^)]*\)?|\$\{[^}]*\}?|\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9@*#?$!-]|`[^`]*`?")
    for m in pat.finditer(token, pos):
        if m.start() > pos:
            segs.append(("lit", token[pos:m.start()]))
        val = None
        g = m.group(0)
        mm = re.fullmatch(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", g)
        if mm:
            try:
                val = _lookup(mm.group(1), env, base)
            except Unresolvable:
                val = None
        segs.append(("lit", val) if val is not None else ("dyn", ""))
        pos = m.end()
    if pos < len(token):
        segs.append(("lit", token[pos:]))
    if not segs:
        return [("lit", base)]
    kind, first = segs[0]
    if kind == "lit" and not token.startswith("~") and not first.startswith("/"):
        segs.insert(0, ("lit", base + "/") if base != UNRESOLVED else ("dyn", ""))
    return segs


# ── the scanner ──────────────────────────────────────────────────────────────────────────────

@dataclass
class Cmd:
    """One simple command after keyword, assignment and wrapper stripping."""
    prog: str
    words: list[Word]
    cwds: frozenset
    env: dict
    prefix_env: dict = field(default_factory=dict)
    wrapped: bool = False
    redirs: list = field(default_factory=list)
    prog_dynamic: bool = False
    stdin_text: str | None = None
    stdin_piped: bool = False
    stdout_text: str | None = None
    pipe_prev: "Cmd | None" = None
    stdin_args: bool = False  # xargs/parallel append arguments read from stdin
    infra_producer: bool = False  # e.g. `git archive --remote=<claude-infra>`

    @property
    def toks(self) -> list[str]:
        return [str(w) for w in self.words]


@dataclass
class Event:
    """A git/gh/credential action the judges must rule on."""
    kind: str
    targets: list
    what: str
    info: dict = field(default_factory=dict)

    @property
    def target(self) -> str | None:
        return self.targets[0] if self.targets else None


class Scan:
    """Walk a command; record simple commands and push/remote/credential events."""

    def __init__(self, cwd: str) -> None:
        self.events: list[Event] = []
        self.cmds: list[Cmd] = []
        self.copied_infra = False
        self.heredocs = 0
        self.interp_code: list[tuple[str, frozenset]] = []
        self.env: dict[str, str | None] = {}
        self.visited: set[str] = {cwd}
        self.block_depth = 0
        self.files: dict[str, str] = {}      # files written in this command → their text
        self.aliases: dict[str, str] = {}    # ln -s DST → SRC made in this command
        self.sh_aliases: dict[str, str] = {}  # `alias g=git` (zsh expands it on later lines)
        # Rule 2 transfer tier (2026-11-04): unresolved variables holding a transcript path, and
        # the literal start of unresolved values (`S=~/.claude/handoffs/session_$TS` makes a
        # `cp` into "$S/…" stay inside ~/.claude).
        self.taint: set[str] = set()
        self.hints: dict[str, str] = {}
        self.depth = 0
        # Paths of claude-infra (or ~/.claude) that any word of the command can name — literally,
        # by glob or brace, or as a find start/-name (fix round 2, D3/D4). An unresolvable git
        # target then counts as claude-infra.
        self.reach: set[str] = set()

    def _note_reach(self, words: list[Word], cwds: frozenset) -> None:
        for w in words:
            t = str(w)
            if not t or len(t) > 1024 or re.search(r"\s", t):
                continue
            if t.startswith("-"):
                if "=" not in t:
                    continue
                t = t.split("=", 1)[1]
            for base in cwds:
                if base == UNRESOLVED:
                    continue
                for piece in _pieces(t)[:8]:
                    ps = self._paths(piece, base, self.env, raw=True)
                    for p in (ps or [])[:64]:
                        if _in_infra_path(p) or (
                                os.path.exists(os.path.join(p, ".git")) and
                                _infra_like(classify(p))):
                            self.reach.add(p)
                    if ps is None and _has_glob(piece):
                        try:
                            rx = _glob_regex(_segments(piece, self.env, base), prefix=True)
                        except Unresolvable:
                            continue
                        for ip in infra_worktrees() + [infra_common()]:
                            if rx.fullmatch(ip):
                                self.reach.add(ip)

    # -- walking --------------------------------------------------------------------------
    def walk(self, text: str, cwds: frozenset) -> frozenset:
        self.depth += 1
        if self.depth > 12:
            raise RecursionError("nesting too deep")
        try:
            return self._walk(text, cwds)
        finally:
            self.depth -= 1

    def _walk(self, text: str, cwds: frozenset) -> frozenset:
        toks = Lexer(text).run()
        seq: list[tuple[list, str | None]] = []
        cur: list = []
        for t in toks:
            if isinstance(t, Op):
                seq.append((cur, str(t)))
                cur = []
            else:
                cur.append(t)
        seq.append((cur, None))
        stack: list[tuple[frozenset, int]] = []
        prev_op: str | None = None
        prev_cd_ok = False
        prev_cmd: Cmd | None = None
        for items, op in seq:
            nxt = op if op not in ("(", ")") else None
            if items:
                chain_ok = prev_op in (None, ";", "\n", "(", "&", ";;", ";&", ";;&") or \
                    (prev_op == "&&" and prev_cd_ok)
                piped = prev_op in ("|", "|&")
                cwds, prev_cd_ok, rec = self._command(items, cwds, chain_ok, piped, nxt,
                                                      prev_cmd if piped else None)
                prev_cmd = rec
            elif op not in ("(", ")"):
                prev_cd_ok = False
            if op == "(":
                stack.append((cwds, self.block_depth))
                prev_op, prev_cd_ok, prev_cmd = "(", False, None
                continue
            if op == ")":
                if stack:
                    cwds, self.block_depth = stack.pop()
                prev_op, prev_cd_ok, prev_cmd = ")", False, None
                continue
            prev_op = op
        return cwds

    # -- one simple command ---------------------------------------------------------------
    def _command(self, items: list, cwds: frozenset, chain_ok: bool, piped: bool,
                 nxt: str | None, prev: Cmd | None) -> tuple[frozenset, bool, Cmd | None]:
        words = [t for t in items if isinstance(t, Word)]
        redirs = [t for t in items if isinstance(t, Redir)]
        self.heredocs += sum(r.op in ("<<", "<<-") for r in redirs)
        for w in words + [r.target for r in redirs]:  # substitutions run commands too
            for inner in w.subs:
                self.walk(inner, cwds)
        self._note_reach(words + [r.target for r in redirs], cwds)
        # keywords
        while words and str(words[0]) in KEYWORDS_OPEN | KEYWORDS_CLOSE | KEYWORDS_SKIP:
            k = str(words[0])
            if k in KEYWORDS_OPEN:
                self.block_depth += 1
            elif k in KEYWORDS_CLOSE:
                self.block_depth = max(0, self.block_depth - 1)
            words = words[1:]
            if k in ("for", "select"):
                if len(words) >= 2 and str(words[1]) == "in":
                    vals = words[2:]
                    # a glob names several values: unknown (2026-11-04)
                    self.env[str(words[0])] = (
                        self._value(vals[0], cwds) if len(vals) == 1 and not vals[0].dynamic
                        and not _has_glob(str(vals[0])) else None)
                    self._note_assign(str(words[0]), vals, cwds)
                return cwds, False, None
            if k == "case":
                return cwds, False, None
        if words and str(words[0]) == "function":
            return cwds, False, None
        # assignments
        prefix: dict[str, str | None] = {}
        while words and re.match(r"^[A-Za-z_][A-Za-z0-9_]*\+?=", words[0]):
            k, v = str(words[0]).split("=", 1)
            vw = Word(v, words[0].subs, words[0].dynamic)
            prefix[k.rstrip("+")] = self._value(vw, cwds)
            self._note_assign(k.rstrip("+"), [vw], cwds)
            words = words[1:]
        stdin_text, stdin_piped = self._stdin(redirs, cwds, prev)
        if not words:
            self.env.update(prefix)
            rec = Cmd("", [], cwds, dict(self.env), prefix, redirs=redirs)
            self.cmds.append(rec)
            self._redir_files(rec)
            return cwds, False, rec
        env = {**self.env, **prefix}
        return self._dispatch(words, cwds, env, prefix, False, redirs, chain_ok, piped, nxt,
                              stdin_text, stdin_piped, prev)

    def _note_assign(self, name: str, vals: list[Word], cwds: frozenset) -> None:
        """Track, for rule 2's transfer tier, whether `name` now holds a transcript path, and the
        literal start of its value when the rest is unknown."""
        tainted = False
        for w in vals:
            if any(n in self.taint for n in VAR_REF.findall(" ".join([str(w), *w.subs]))):
                tainted = True
            for base in cwds:
                if base != UNRESOLVED and _word_sensitive(w, base, self.env, False, self, 1):
                    tainted = True
        (self.taint.add if tainted else self.taint.discard)(name)
        self.hints.pop(name, None)
        if len(vals) == 1 and len(cwds) == 1 and self._value(vals[0], cwds) is None:
            base = next(iter(cwds))
            if base != UNRESOLVED:
                lits = []
                for k, t in _segments(str(vals[0]), self.env, base):
                    if k == "dyn":
                        break
                    lits.append(t)
                if lits and "".join(lits).startswith("/"):
                    self.hints[name] = "".join(lits)

    def _value(self, w: Word, cwds: frozenset) -> str | None:
        cwd = next(iter(cwds)) if len(cwds) == 1 else None
        try:
            if not w.dynamic:
                return expand_tilde(str(w), self.env, cwd)
            return expand(str(w), self.env, cwd)
        except Unresolvable:
            return None

    def _stdin(self, redirs: list, cwds: frozenset, prev: Cmd | None) -> tuple[str | None, bool]:
        for r in redirs:
            if r.op in ("<<", "<<-"):
                return r.body or "", False
            if r.op == "<<<":
                return (None if r.target.dynamic else str(r.target)), False
            if r.op == "<":
                for base in cwds:
                    try:
                        p = resolve(str(r.target), base, self.env)
                    except Unresolvable:
                        continue
                    if p in self.files:
                        return self.files[p], False
                return None, False
        if prev is not None:
            return prev.stdout_text, True
        return None, False

    def _redir_files(self, rec: Cmd) -> None:
        """Remember text written to a file in this command (cat > f <<EOF …; bash f)."""
        for r in rec.redirs:
            if r.op in (">", ">>", ">|") and rec.stdout_text is not None:
                for base in rec.cwds:
                    try:
                        self.files[resolve(str(r.target), base, rec.env)] = rec.stdout_text
                    except Unresolvable:
                        pass

    def _dispatch(self, words: list[Word], cwds: frozenset, env: dict, prefix: dict,
                  wrapped: bool, redirs: list, chain_ok: bool, piped: bool, nxt: str | None,
                  stdin_text: str | None, stdin_piped: bool, prev: Cmd | None,
                  ) -> tuple[frozenset, bool, Cmd | None]:
        stdin_args = False
        for _ in range(5):  # shell aliases defined earlier in this command
            if words and not words[0].dynamic and str(words[0]) in self.sh_aliases:
                try:
                    words = lex_words(self.sh_aliases[str(words[0])]) + words[1:]
                except ValueError:
                    break
        if words and str(words[0]) == "alias":
            for a in words[1:]:
                m = re.match(r"^([^=\s]+)=(.*)$", str(a), re.S)
                if m:
                    self.sh_aliases[m.group(1)] = m.group(2)
            return cwds, False, None
        # wrappers
        while words:
            w0 = self._prog_name(words[0], env, cwds)
            if w0 not in WRAPPERS:
                break
            wrapped = True
            res = WRAPPERS[w0](self, words[1:], env, cwds)
            if res is None:
                return cwds, False, None
            words, env, cwds, extra = res
            if extra == "stdin":
                stdin_args = True
        if not words:
            # `exec 3< f` / `exec 3>> f`: the redirections still open files (fix round 2, D12)
            rec = Cmd("exec" if wrapped else "", [], cwds, env, prefix, wrapped, redirs)
            self.cmds.append(rec)
            return cwds, False, rec
        prog_dynamic = False
        try:
            raw = expand(str(words[0]), env, next(iter(cwds)) if len(cwds) == 1 else None) \
                if words[0].dynamic else str(words[0])
            if words[0].dynamic:
                words = lex_words(raw) + words[1:] if raw.strip() else words[1:]
                if not words:
                    return cwds, False, None
            exact = os.path.basename(str(words[0]))
        except (Unresolvable, ValueError):
            exact, prog_dynamic = str(words[0]), True
        if exact.startswith("=") and len(exact) > 1:  # zsh `=git` expands to git's path
            exact = os.path.basename(exact[1:])
        # The filesystem finds GIT, Git and SECURITY on a case-insensitive volume, so programs
        # are judged by their folded name; shell builtins stay exact (`CD` is /usr/bin/cd, which
        # changes no directory) (fix round 2, D2).
        prog = exact.lower() if CASE_FOLD and not prog_dynamic else exact
        builtin = exact if exact in SH_BUILTINS else ""
        rec = Cmd(prog, words, cwds, env, prefix, wrapped, redirs, prog_dynamic, stdin_text,
                  stdin_piped, pipe_prev=prev)
        rec.stdin_args = stdin_args
        rec.stdout_text = self._stdout(rec)
        self.cmds.append(rec)
        self._redir_files(rec)
        args = words[1:]
        if prog_dynamic:
            self.events.append(Event("unresolved-prog", list(cwds),
                                     f"{prog} (unresolvable program)",
                                     {"text": " ".join(map(str, args))}))
            return cwds, False, rec
        if builtin in ("cd", "pushd", "popd"):
            return self._cd(rec, cwds, chain_ok, piped, nxt)
        if builtin in ("export", "declare", "typeset", "local", "readonly"):
            for a in args:
                m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", str(a), re.S)
                if m:
                    vw = Word(m.group(2), a.subs, a.dynamic)
                    self.env[m.group(1)] = self._value(vw, cwds)
                    self._note_assign(m.group(1), [vw], cwds)
            return cwds, False, rec
        if builtin == "read":
            for a in args:
                if re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", a):
                    self.env[str(a)] = None
            return cwds, False, rec
        if builtin == "unset":
            for a in args:
                self.env.pop(str(a), None)
            return cwds, False, rec
        if prog == "install_claude_infra_hooks.sh" or (
                (prog in SHELLS or builtin in ("source", ".")) and args and
                os.path.basename(str(args[0])).lower() == "install_claude_infra_hooks.sh"):
            self._installer(args)
        if prog in SHELLS or builtin in ("source", "."):
            self._shell(rec, args, cwds, stdin_text, stdin_piped)
            return cwds, False, rec
        if builtin == "eval":
            if any(a.dynamic and not _safe_eval_word(a) for a in args):
                self.events.append(Event("shell-unknown", list(cwds), "eval of an unknown string"))
            self.walk(" ".join(str(a) for a in args if not _safe_eval_word(a)), cwds)
            return cwds, False, rec
        if INTERP_RE.match(prog):
            self._interp(rec, args, cwds, stdin_text)
        if prog in ("find", "gfind"):
            self._find(args, cwds, env)
        if prog == "ln":
            self._ln(args, cwds, env)
        if prog == "git" or (prog.startswith("git-") and not prog.startswith("git-credential-")):
            gargs = args if prog == "git" else [Word(prog[4:])] + args
            self._git(gargs, cwds, env, rec, depth=0, stdin_args=stdin_args)
        elif prog.startswith("git-credential-"):
            self.events.append(Event("cred", [], prog))
        elif prog == "gh":
            self._gh(args, stdin_args)
        elif prog == "security":
            self._security(args, stdin_args)
        if prog in COPY_PROGS or prog == "zip":
            for a in args:
                if str(a).startswith("-"):
                    continue
                for base in cwds:
                    ds = self._paths(a, base, env) or []
                    d = next((x for x in ds if self._is_infra_repo_path(x)), None)
                    if d:
                        self.copied_infra = True
                        if _recursive(rec) or prog in ("mv",):
                            self.events.append(Event("copy-infra", [d], f"{prog} of claude-infra"))
        return cwds, False, rec

    def _prog_name(self, w: Word, env: dict, cwds: frozenset) -> str:
        try:
            name = os.path.basename(str(w) if not w.dynamic else expand(str(w), env, None))
        except Unresolvable:
            return ""
        name = name[1:] if name.startswith("=") else name
        return name.lower() if CASE_FOLD else name

    def _stdout(self, rec: Cmd) -> str | None:
        a = [str(w) for w in rec.words[1:]]
        if rec.prog == "echo":
            while a and re.fullmatch(r"-[neE]+", a[0]):
                a = a[1:]
            return None if any(w.dynamic for w in rec.words[1:]) else " ".join(a)
        if rec.prog == "printf" and a and not any(w.dynamic for w in rec.words[1:]):
            fmt, rest = a[0], a[1:]
            text = fmt.replace("\\n", "\n").replace("\\t", "\t")
            for r in rest:
                text = re.sub(r"%[-0-9.]*[sdb]", lambda _m, r=r: r, text, count=1)
            if rest and "%" not in fmt:
                text += " ".join(rest)
            return text
        if rec.prog == "cat" and len(rec.words) == 1:
            return rec.stdin_text
        if rec.prog == "cat" and len(rec.words) == 2:
            for base in rec.cwds:
                try:
                    p = resolve(str(rec.words[1]), base, rec.env)
                except Unresolvable:
                    continue
                if p in self.files:
                    return self.files[p]
        if rec.prog == "tee" and rec.stdin_text is not None:
            for a1 in rec.words[1:]:
                if not str(a1).startswith("-"):
                    for base in rec.cwds:
                        try:
                            self.files[resolve(str(a1), base, rec.env)] = rec.stdin_text
                        except Unresolvable:
                            pass
            return rec.stdin_text
        return None

    # -- cd -------------------------------------------------------------------------------
    def _cd(self, rec: Cmd, cwds: frozenset, chain_ok: bool, piped: bool,
            nxt: str | None) -> tuple[frozenset, bool, Cmd]:
        args = [a for a in rec.words[1:] if not re.fullmatch(r"-[LPe@]+", str(a))]
        reliable = chain_ok and not piped and nxt not in ("|", "|&", "&") \
            and self.block_depth == 0
        new: set[str] = set()
        if rec.prog == "popd" or (args and re.fullmatch(r"-|[-+]\d+", str(args[0]))) or \
                (rec.prog == "pushd" and not args) or len(args) > 1:
            # cd -, popd, the directory stack, zsh's two-argument `cd old new`
            new = set(self.visited) | {UNRESOLVED}
            reliable = False
        elif not args:
            new = {HOME}
        else:
            a = args[0]
            cdpath = rec.env.get("CDPATH", os.environ.get("CDPATH")) if "CDPATH" in rec.env \
                or "CDPATH" in os.environ else None
            rel = not str(a).startswith(("/", "~", "$"))
            for base in cwds:
                ps = self._paths(a, base, rec.env)  # globs and braces (fix round 2, D3)
                if ps is None or len(ps) != 1:
                    new.add(UNRESOLVED)
                    new.update(ps or [])
                else:
                    new.add(ps[0])
            if rel and ("CDPATH" in rec.env or "CDPATH" in os.environ):
                reliable = False
                if cdpath is None:
                    new.add(UNRESOLVED)
                else:
                    for d in cdpath.split(":"):
                        try:
                            new.add(resolve(str(a), resolve(d or ".", next(iter(cwds)), rec.env),
                                            rec.env))
                        except (Unresolvable, StopIteration):
                            new.add(UNRESOLVED)
            if any(n == UNRESOLVED or not os.path.isdir(n) for n in new):
                reliable = False
        self.visited |= new
        out = frozenset(new) if reliable else frozenset(set(cwds) | new)
        return out, reliable, rec

    # -- wrappers -------------------------------------------------------------------------
    def _w_generic(self, args: list[Word], argopts: set[str], skip_after: int = 0):
        i = 0
        while i < len(args) and str(args[i]).startswith("-") and str(args[i]) != "-":
            if str(args[i]) == "--":
                i += 1
                break
            i += 2 if str(args[i]) in argopts else 1
        return args[i + skip_after:]

    def _shell(self, rec: Cmd, args: list[Word], cwds: frozenset, stdin_text: str | None,
               stdin_piped: bool) -> None:
        text: str | None = None
        unknown = False
        script = None
        stdin_mode = rec.prog not in ("source", ".")
        i = 0
        if rec.prog in ("source", "."):
            script = args[0] if args else None
        else:
            while i < len(args):
                a = str(args[i])
                if a == "-c" or (re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", a) is not None):
                    if i + 1 < len(args):
                        if args[i + 1].dynamic:
                            unknown = True
                        text = str(args[i + 1])
                    stdin_mode = False
                    break
                if a == "-s":
                    i += 1
                    continue
                if a in ("-o", "+o", "-O", "+O", "--rcfile", "--init-file"):
                    i += 2
                    continue
                if a.startswith(("-", "+")):
                    i += 1
                    continue
                script = args[i]
                break
        if text is not None:
            self.walk(text, cwds)
        elif script is not None:
            stdin_mode = False
            body = None
            for base in cwds:
                try:
                    body = self.files.get(resolve(str(script), base, self.env), body)
                except Unresolvable:
                    unknown = True
            if body is not None:
                self.walk(body, cwds)
            elif script.dynamic:
                unknown = True
        if stdin_mode and text is None and script is None:
            if stdin_text is not None:
                self.walk(stdin_text, cwds)
            elif stdin_piped or any(r.op in ("<", "<<<") for r in rec.redirs):
                unknown = True
        if unknown:
            self.events.append(Event("shell-unknown", list(cwds), f"{rec.prog} fed a string the "
                                     "guard cannot read"))

    def _interp(self, rec: Cmd, args: list[Word], cwds: frozenset, stdin_text: str | None) -> None:
        found = False
        for i, a in enumerate(args):
            if str(a) in ("-c", "-e", "-E", "--eval", "-p", "--print", "-r") and i + 1 < len(args):
                self.interp_code.append((str(args[i + 1]), cwds))
                found = True
        if not found:
            script = next((a for a in args if not str(a).startswith("-")), None)
            if script is not None:
                for base in cwds:
                    try:
                        p = resolve(str(script), base, self.env)
                    except Unresolvable:
                        continue
                    if p in self.files:
                        self.interp_code.append((self.files[p], cwds))
                        found = True
            if (script is None or str(script) == "-") and stdin_text is not None:
                self.interp_code.append((stdin_text, cwds))

    def _find(self, args: list[Word], cwds: frozenset, env: dict) -> None:
        # Start paths, and the -name/-path patterns found under them, are what `{}` becomes
        # (fix round 2, D4): an infra path find would visit is reachable by the -exec command.
        starts, k = [], 0
        while k < len(args) and not str(args[k]).startswith("-") and \
                str(args[k]) not in ("(", "!", ")"):
            starts.append(args[k])
            k += 1
        starts = starts or [Word(".")]
        pats = [str(args[j + 1]) for j in range(len(args) - 1)
                if str(args[j]) in ("-name", "-iname", "-path", "-ipath", "-wholename",
                                    "-iwholename")]
        for base in cwds:
            for st in starts:
                for root in self._paths(st, base, env) or []:
                    for ip in infra_worktrees() + [infra_common(), *CLAUDE_ROOTS]:
                        if not _under(ip, root):
                            continue
                        if not pats or any(fnmatch.fnmatch(_f(os.path.basename(ip)), _f(pt)) or
                                           fnmatch.fnmatch(_f(ip), _f(pt)) for pt in pats):
                            self.reach.add(ip)
        i = 0
        while i < len(args):
            if str(args[i]) in ("-exec", "-execdir", "-ok", "-okdir"):
                j = i + 1
                while j < len(args) and str(args[j]) not in (";", "+"):
                    j += 1
                if j > i + 1:
                    sub = [_placeholder(w, "{}", "__find_path") for w in args[i + 1:j]]
                    where = cwds if str(args[i]) in ("-exec", "-ok") else \
                        frozenset(set(cwds) | {UNRESOLVED})
                    self._dispatch(sub, where, dict(env), {}, True, [], False, False,
                                   None, None, False, None)
                i = j
            i += 1

    def _ln(self, args: list[Word], cwds: frozenset, env: dict) -> None:
        pos = [a for a in args if not str(a).startswith("-")]
        if len(pos) == 2:
            for base in cwds:
                try:
                    src, dst = resolve(str(pos[0]), base, env), resolve(str(pos[1]), base, env)
                except Unresolvable:
                    continue
                if os.path.isdir(dst):
                    dst = os.path.join(dst, os.path.basename(src))
                self.aliases[dst] = src

    def _installer(self, args: list[Word]) -> None:
        flags = {str(a) for a in args}
        if not flags & {"--check", "--help", "-h"}:
            self.events.append(Event("installer", [], "bin/install_claude_infra_hooks.sh "
                                     "(installing the gate is an operator step)"))

    @staticmethod
    def _is_infra_repo_path(d: str) -> bool:
        real = os.path.realpath(d)
        if any(_f(real) == _f(w) for w in infra_worktrees()) or _under(real, infra_common()):
            return True
        if os.path.isdir(real) and os.path.isdir(os.path.join(real, ".git")) or \
                os.path.isfile(os.path.join(real, ".git")):
            return classify(real) in ("infra", "infra-wt")
        return False

    def _unalias(self, p: str) -> str:
        for dst, src in self.aliases.items():
            if _under(p, dst):
                p = src + p[len(dst):]
        return p

    def _paths(self, token: Word | str, base: str, env: dict, raw: bool = False,
               ) -> list[str] | None:
        """Every path the shell would make of `token` (brace, tilde, variable and pathname
        expansion — fix round 2, D3), or None when the guard cannot know them: an unresolvable
        expansion, or a glob that matches nothing (zsh refuses; bash passes it through)."""
        out: list[str] = []
        for t in brace_expand(str(token))[:32]:
            try:
                p = resolve(t, base, env)
            except Unresolvable:
                return None
            if _has_glob(p):
                hits = glob_paths(p)
                if not hits:
                    return None
                out += hits
            else:
                out.append(p)
        if not raw:
            out = [self._unalias(p) for p in out]
        return list(dict.fromkeys(out))

    def _dir(self, token: Word | str, base: str, env: dict) -> str | None:
        """The ONE path `token` names, or None (unresolvable, or a glob/brace naming several)."""
        ps = self._paths(token, base, env)
        return ps[0] if ps and len(ps) == 1 else None

    # -- gh / security --------------------------------------------------------------------
    def _gh(self, args: list[Word], stdin_args: bool) -> None:
        sargs = [str(a) for a in args]
        if stdin_args or any(a.dynamic for a in args[:3]):
            self.events.append(Event("gh", [], "gh with arguments the guard cannot read"))
            return
        cobra, naive, k = [], [], 0
        while k < len(sargs):  # cobra's stripFlags: `--x v` and `-x v` consume v
            a = sargs[k]
            if a == "--":
                break
            if a.startswith("--") and "=" not in a and a not in ("--help", "--version"):
                k += 2
                continue
            if a.startswith("-") and len(a) == 2 and a != "-h":
                k += 2
                continue
            if not a.startswith("-"):
                cobra.append(a)
            k += 1
        k = 0
        while k < len(sargs):
            a = sargs[k]
            if a in GH_VALUE_FLAGS:
                k += 2
                continue
            if not a.startswith("-"):
                naive.append(a)
            k += 1
        for path in (cobra, naive):
            what = self._gh_path(path, sargs)
            if what:
                kind = "cred" if what.startswith("gh auth") else "gh"
                self.events.append(Event(kind, [], what))
                return
        if (cobra[:1] or naive[:1]) == ["api"] or "api" in (cobra[:1] + naive[:1]):
            self._gh_api(args[sargs.index("api") + 1:] if "api" in sargs else [])

    @staticmethod
    def _gh_path(p: list[str], sargs: list[str]) -> str | None:
        if not p:
            return None
        if p[0] not in GH_BUILTIN:
            return f"gh {p[0]} (an alias or extension, not a gh built-in)"
        if p[0] == "repo":
            if len(p) > 1 and p[1] in GH_REPO_SAFE:
                return None
            if any(x in GH_REPO_BLOCK for x in p[1:3]):
                return f"gh repo {next(x for x in p[1:3] if x in GH_REPO_BLOCK)}"
            if len(p) > 2 and p[1] in ("deploy-key", "autolink") and p[2] in ("add", "create",
                                                                              "delete"):
                return f"gh repo {p[1]} {p[2]}"
            if len(p) > 1 and p[1] not in GH_REPO_SAFE | {"deploy-key", "autolink"}:
                return f"gh repo {p[1]} (unknown repo subcommand)"
        if p[0] == "gist":
            return "gh gist"
        if p[0] == "alias" and len(p) > 1 and p[1] in ("set", "import", "delete"):
            return f"gh alias {p[1]}"
        if p[0] == "config" and len(p) > 1 and p[1] in ("set", "clear-cache"):
            return f"gh config {p[1]}"
        if p[0] in ("extension", "ext") and len(p) > 1 and p[1] in ("exec", "install", "upgrade"):
            return f"gh extension {p[1]}"
        if p[0] == "auth":
            if any(x in ("token", "git-credential") for x in p[1:3]):
                return f"gh auth {next(x for x in p[1:3] if x in ('token', 'git-credential'))}"
            if "status" in p[1:3] and any(
                    (a.startswith("--show-token") and a not in ("--show-token=false",
                                                                "--show-token=0"))
                    or re.fullmatch(r"-[a-zA-Z]*t[a-zA-Z]*", a) for a in sargs):
                return "gh auth status --show-token"
        return None

    def _gh_api(self, args: list[Word]) -> None:
        method, fields, endpoint, i = None, [], None, 0
        sargs = [str(a) for a in args]
        input_given = False
        while i < len(sargs):
            a = sargs[i]
            if a in ("-X", "--method"):
                method = sargs[i + 1] if i + 1 < len(sargs) else ""
                i += 2
                continue
            if a.startswith("--method="):
                method = a.split("=", 1)[1]
            elif a.startswith("-X") and len(a) > 2:
                method = a[2:]
            elif a in ("-f", "-F", "--field", "--raw-field"):
                if i + 1 < len(sargs):
                    fields.append(args[i + 1])
                i += 2
                continue
            elif a == "--input" or a.startswith("--input="):
                input_given = True
                i += 1 if "=" in a else 2
                continue
            elif a.startswith(("--field=", "--raw-field=")):
                fields.append(Word(a.split("=", 1)[1], args[i].subs, args[i].dynamic))
            elif a[:2] in ("-f", "-F") and len(a) > 2:
                fields.append(Word(a[2:], args[i].subs, args[i].dynamic))
            elif a in ("-H", "--header", "-q", "--jq", "-t", "--template", "--hostname",
                       "--cache", "-p", "--preview"):
                i += 2
                continue
            elif not a.startswith("-") and endpoint is None:
                endpoint = a
            i += 1
        m = (method or ("POST" if (fields or input_given) else "GET")).upper()
        if endpoint == "graphql":
            queries = [f for f in fields if str(f).startswith("query=")]
            bad = input_given or not queries or any(
                f.dynamic or str(f).split("=", 1)[1].startswith("@") or
                re.search(r"\bmutation\b", str(f), re.I) or
                not str(f).split("=", 1)[1].lstrip().startswith(("query", "{"))
                for f in queries) or any(str(f).split("=", 1)[-1].startswith("@") for f in fields)
            if bad:
                self.events.append(Event("gh", [], "gh api graphql (not visibly a read query)"))
        elif m not in ("GET", "HEAD"):
            self.events.append(Event("gh", [], f"gh api {m}"))

    def _security(self, args: list[Word], stdin_args: bool) -> None:
        i = 0
        while i < len(args) and str(args[i]).startswith("-"):
            if str(args[i]) == "-i":
                self.events.append(Event("cred", [], "security -i (interactive)"))
                return
            i += 2 if str(args[i]) == "-p" else 1
        if i >= len(args):
            if stdin_args:
                self.events.append(Event("cred", [], "security via xargs"))
            return
        if args[i].dynamic:
            self.events.append(Event("cred", [], "security with an unresolvable subcommand"))
            return
        sub = str(args[i])
        if re.match(r"^(find-|dump-keychain$|export$|dump-trust-settings$)", sub):
            self.events.append(Event("cred", [], f"security {sub}"))

    # -- git ------------------------------------------------------------------------------
    def _git(self, args: list[Word], cwds: frozenset, env: dict, rec: Cmd, depth: int,
             stdin_args: bool = False) -> None:
        steps: list[tuple[str, Word]] = []
        for var in ("GIT_WORK_TREE", "GIT_DIR"):  # GIT_DIR wins, as in git
            if var in env:
                steps.append(("env", Word(env[var]) if env[var] is not None
                              else Word("$?", [], True)))
        opts: list[tuple[str, str]] = []
        aliases: dict[str, str] = {}
        injected = _env_config(env)
        for k, v in injected:
            opts.append(("-c", f"{k}={v}"))
            if k.lower().startswith("alias."):
                aliases[k[6:]] = v
        i = 0
        while i < len(args) and str(args[i]).startswith("-"):
            a = str(args[i])
            name, eq, val = a.partition("=")
            if name in GIT_OPT_WITH_ARG and not eq:
                val = str(args[i + 1]) if i + 1 < len(args) else ""
                tw = args[i + 1] if i + 1 < len(args) else Word("")
                i += 1
            else:
                tw = Word(val, args[i].subs, args[i].dynamic)
            opts.append((name, val))
            if name in ("-C", "--git-dir", "--work-tree"):
                steps.append((name, tw))
            elif name in ("-c", "--config-env"):
                key = val.split("=", 1)[0]
                if key.lower().startswith("alias."):
                    aliases[key[6:]] = val.split("=", 1)[1] if "=" in val else ""
            i += 1
        targets = sorted({self._target(base, steps, env) or UNRESOLVED for base in cwds})
        info = {"opts": opts, "rest": [str(r) for r in args[i + 1:]], "rec": rec,
                "words": args[i + 1:], "dyn": any(a.dynamic for a in args[i + 1:]) or stdin_args}
        # Another repository can borrow claude-infra's refs and objects through these (fix round
        # 2, D5): judge where they point, not only the target repository.
        for var in STORE_GIT_ENV:
            if var not in env:
                continue
            val = env[var]
            if val is None:
                self.events.append(Event("git-store", targets, f"git with {var} unresolvable",
                                         info))
                continue
            for piece in val.split(":") if var == "GIT_ALTERNATE_OBJECT_DIRECTORIES" else [val]:
                for base in cwds:
                    ps = self._paths(piece, base, env) if base != UNRESOLVED else None
                    if ps is None:
                        self.events.append(Event("git-store", targets,
                                                 f"git with {var} unresolvable", info))
                        continue
                    for pth in ps:
                        d = pth
                        while d != "/" and not os.path.isdir(d):
                            d = os.path.dirname(d)
                        if _in_infra_path(pth) or _infra_like(classify(d)):
                            self.events.append(Event("git-store", targets,
                                                     f"git with {var}={pth} (claude-infra)", info))
        risky_env = sorted(k for k, v in env.items() if k.startswith("GIT_") and not (
            k in SAFE_GIT_ENV or (k in EDITOR_GIT_ENV and (v or "") in SAFE_EDITORS)))
        if risky_env:
            self.events.append(Event("git-env", targets, f"git with {', '.join(risky_env)}", info))
        if any(o in ("-c", "--config-env", "--exec-path") for o, _ in opts):
            self.events.append(Event("git-c", targets, "git -c/--config-env/--exec-path", info))
            for o, v in opts:
                if o == "-c" and (INFRA_URL_RE.search(v.split("=", 1)[-1]) or
                                  "claude-infra" in v):
                    self.events.append(Event("git-c-infra-url", targets, f"git -c {v}", info))
        if i >= len(args):
            if stdin_args:
                self.events.append(Event("git-unresolved", targets, "git fed its subcommand "
                                         "by xargs", info))
            return
        subw = args[i]
        if subw.dynamic:
            try:
                sub = expand(str(subw), env, None)
            except Unresolvable:
                self.events.append(Event("git-unresolved", targets,
                                         f"git {subw} (unresolvable subcommand)", info))
                return
            if " " in sub:
                self.events.append(Event("git-unresolved", targets, f"git {subw}", info))
                return
        else:
            sub = str(subw)
        rest = info["rest"]
        if sub.startswith("credential-"):
            self.events.append(Event("cred", [], f"git {sub}"))
            return
        if sub not in KNOWN_GIT:
            if depth < 5 and self._alias(sub, args[i + 1:], aliases, opts, targets, cwds, env,
                                         rec, depth):
                return
            self.events.append(Event("git-unknown", targets, f"git {sub} (unknown subcommand)",
                                     info))
            return
        info["sub"] = sub
        if sub in ("archive", "bundle", "format-patch", "log", "show", "cat-file", "diff",
                   "fast-export", "rev-list", "ls-files", "grep", "blame", "ls-tree"):
            if any(_infra_like(classify(t)) for t in targets if t != UNRESOLVED):
                rec.infra_producer = True
            for k2, a in enumerate(rest):  # git archive --remote=<claude-infra> (fix round 2, D9)
                if a.startswith("--remote"):
                    v = a.split("=", 1)[1] if "=" in a else (rest[k2 + 1] if k2 + 1 < len(rest)
                                                             else "")
                    v = v[7:] if v.startswith("file://") else v
                    if MENTION.search(v):
                        rec.infra_producer = True
                    for base in cwds:
                        for d in self._paths(v, base, env) or []:
                            if _infra_content(d):
                                rec.infra_producer = True
        if sub == "push":
            self.events.append(Event("push", targets, "git push", info))
        elif sub in TRANSPORT:
            self.events.append(Event("transport", targets, f"git {sub}", info))
        elif sub == "bundle" and rest[:1] == ["create"]:
            self.events.append(Event("transport", targets, "git bundle create", info))
        elif sub == "subtree" and "push" in rest:
            self.events.append(Event("transport", targets, "git subtree push", info))
        elif sub == "lfs" and rest[:1] == ["push"]:
            self.events.append(Event("transport", targets, "git lfs push", info))
        elif sub == "remote" and rest and rest[0] in REMOTE_WRITE:
            self.events.append(Event("remote-write", targets, f"git remote {rest[0]}", info))
        elif sub == "config":
            write, scope, key, file = _parse_config(rest)
            if write:
                # A relative --file is relative to the directory git runs in, i.e. after every
                # -C (operator ruling 2026-11-04, item 2a). It is resolved against that chain,
                # and also against the plain cwd and the git dir, so `git -C <claude-infra>
                # config --file .git/config …` is judged however it is spelled.
                fpaths: set[str] = set()
                if file:
                    bases = set(cwds) | set(targets)
                    for base in cwds:
                        t: str | None = base
                        for kind, w in steps:
                            if kind == "-C" and t not in (None, UNRESOLVED):
                                t = self._dir(w, t, env)
                        bases.add(t or UNRESOLVED)
                    for base in bases - {UNRESOLVED}:
                        d = self._dir(file, base, env)
                        if d:
                            fpaths.add(d)
                self.events.append(Event("config-write", targets, f"git config {key}",
                                         {"scope": scope, "key": key,
                                          "files": sorted(fpaths)}))
        elif sub == "credential" and rest[:1] in (["fill"], ["approve"]):
            self.events.append(Event("cred", [], f"git credential {rest[0]}"))
        elif sub.startswith("credential-"):
            self.events.append(Event("cred", [], f"git {sub}"))
        if sub in ("clone", "fetch", "pull") or (sub == "submodule" and rest[:1] == ["add"]):
            for a in args[i + 1:]:
                if str(a).startswith("-"):
                    continue
                s = str(a)
                s = s[7:] if s.startswith("file://") else s
                hit = bool(MENTION.search(s))
                for base in cwds:
                    d = self._dir(s, base, env)
                    if d and (_in_infra_path(d) or (os.path.isdir(d) and
                                                     self._is_infra_repo_path(d))):
                        hit = True
                if hit:
                    self.copied_infra = True
                    if sub == "clone":
                        self.events.append(Event("copy-infra", targets,
                                                 "git clone of claude-infra"))
        execs = _git_exec(sub, rest)
        if execs is not None:
            self.events.append(Event("git-exec", targets, f"git {sub} running a command", info))
            for text in execs:
                self.walk(text, frozenset(t for t in targets) or cwds)
        if sub == "filter-repo":
            for k2, a in enumerate(rest):
                if a.endswith("-callback") and k2 + 1 < len(rest):
                    self.interp_code.append((rest[k2 + 1], frozenset(targets)))
        if sub in PRIMARY_DIFF_OPS | PRIMARY_BLOCK_OPS:
            self.events.append(Event("primary-update", targets, f"git {sub}", info))

    def _target(self, base: str, steps: list[tuple[str, Word]], env: dict) -> str | None:
        t: str | None = base
        for kind, w in steps:
            if t is None or t == UNRESOLVED:
                return None
            d = self._dir(w, t if kind in ("-C",) else (t if kind == "env" else base), env)
            if d is None:
                return None
            t = d
        return t

    def _alias(self, sub: str, rest: list[Word], aliases: dict[str, str],
               opts: list[tuple[str, str]], targets: list, cwds: frozenset, env: dict,
               rec: Cmd, depth: int) -> bool:
        """Expand a git alias (-c, GIT_CONFIG_* or the repo's config); True if `sub` was one."""
        expansion = aliases.get(sub)
        if expansion is None:
            for t in targets:
                if t == UNRESOLVED or not os.path.isdir(t):
                    continue
                try:
                    rc, out = _git(["-C", t, "config", "--get", f"alias.{sub}"])
                except GitError:
                    self.events.append(Event("transport", [t], f"git {sub} (alias lookup failed)"))
                    return True
                if rc == 0:
                    expansion = out
                    break
        if expansion is None:
            return False
        self.events.append(Event("alias", targets, f"git alias {sub}"))
        if expansion.startswith("!"):
            self.walk(expansion[1:] + " " + " ".join(_q(r) for r in rest),
                      frozenset(targets) or cwds)
        else:
            try:
                exp = lex_words(expansion)
            except ValueError:
                exp = [Word(x) for x in expansion.split()]
            pre = [Word(x) for o, v in opts if o == "-C" for x in (o, v)]
            self._git(pre + exp + list(rest), cwds, env, rec, depth + 1)
        return True


def _placeholder(w: Word, ph: str, name: str) -> Word:
    """An xargs -I / find -exec placeholder is a value the guard cannot know (fix round 2, D4)."""
    if not ph or ph not in str(w):
        return w
    return Word(str(w).replace(ph, "${" + name + "}"), w.subs, True)


def _safe_eval_word(w: Word) -> bool:
    """`eval "$(conda shell.zsh hook)"`: a whole-word substitution from a shell-setup tool."""
    t = str(w)
    if not (w.dynamic and t.startswith("$(") and t.endswith(")") and len(w.subs) == 1):
        return False
    try:
        inner = lex_words(w.subs[0])
    except ValueError:
        return False
    return bool(inner) and not inner[0].dynamic and \
        os.path.basename(str(inner[0])).lower() in SAFE_EVAL_PRODUCERS


def _q(s: str) -> str:
    return "'" + str(s).replace("'", "'\\''") + "'"


def _env_config(env: dict) -> list[tuple[str, str]]:
    """Config injected through GIT_CONFIG_COUNT/KEY_n/VALUE_n and GIT_CONFIG_PARAMETERS."""
    out: list[tuple[str, str]] = []
    try:
        n = int(env.get("GIT_CONFIG_COUNT") or 0)
    except ValueError:
        n = 0
    for k in range(min(n, 64)):
        key = env.get(f"GIT_CONFIG_KEY_{k}")
        if key:
            out.append((key, env.get(f"GIT_CONFIG_VALUE_{k}") or ""))
    params = env.get("GIT_CONFIG_PARAMETERS")
    if params:
        for m in re.finditer(r"'([^'=]+)(?:'?=)?'?([^']*)'", params):
            out.append((m.group(1), m.group(2)))
    return out


def _git_exec(sub: str, rest: list[str]) -> list[str] | None:
    """Command strings a git subcommand would run (None: it runs none we know of)."""
    texts: list[str] = []
    found = False

    def opt(names: tuple[str, ...]) -> None:
        nonlocal found
        for k, a in enumerate(rest):
            for nm in names:
                if a == nm and k + 1 < len(rest):
                    texts.append(rest[k + 1])
                    found = True
                elif nm.startswith("--") and a.startswith(nm + "="):
                    texts.append(a.split("=", 1)[1])
                    found = True
                elif not nm.startswith("--") and a.startswith(nm) and len(a) > len(nm):
                    texts.append(a[len(nm):])
                    found = True
    if sub == "rebase":
        opt(("-x", "--exec"))
    elif sub == "bisect" and rest[:1] == ["run"]:
        texts.append(" ".join(_q(r) for r in rest[1:]))
        found = True
    elif sub == "difftool":
        opt(("-x", "--extcmd"))
    elif sub == "submodule" and "foreach" in rest:
        k = rest.index("foreach")
        texts.append(" ".join(r for r in rest[k + 1:] if not r.startswith("--")))
        found = True
    elif sub == "filter-branch":
        found = True
        for k, a in enumerate(rest):
            if a.endswith("-filter") and k + 1 < len(rest):
                texts.append(rest[k + 1])
    elif sub in ("fetch", "pull", "ls-remote", "clone", "fetch-pack"):
        opt(("--upload-pack",) + (("-u",) if sub == "clone" else ()))
    elif sub == "archive":
        opt(("--exec",))
    elif sub == "grep":
        for a in rest:
            if a.startswith(("-O", "--open-files-in-pager")):
                found = True
                v = a.split("=", 1)[1] if "=" in a else a[2:] if a.startswith("-O") else ""
                if v:
                    texts.append(v)
    elif sub in ("send-email",):
        opt(("--sendmail-cmd", "--to-cmd", "--cc-cmd", "--header-cmd"))
    return texts if found else None


def _parse_config(args: list[str]) -> tuple[bool, str, str, str | None]:
    """(is_write, scope, key, --file path) for `git config …` (legacy and subcommand syntax)."""
    write_flags = {"--unset", "--unset-all", "--add", "--replace-all", "--rename-section",
                   "--remove-section"}
    read_flags = {"--get", "--get-all", "--get-regexp", "--get-urlmatch", "-l", "--list",
                  "--get-color", "--get-colorbool"}
    with_val = {"--blob", "--type", "--default", "--comment", "--value"}
    scope, file, pos, flags, i = "local", None, [], set(), 0
    while i < len(args):
        a = args[i]
        name = a.split("=", 1)[0]
        if name in ("--global", "--system", "--local", "--worktree"):
            scope = name[2:]
        elif a.startswith("-f") and len(a) > 2 and not a.startswith("--"):  # -f.git/config
            scope, file = "file", a[2:]
        elif name in ("-f", "--file"):
            scope = "file"
            if "=" in a:
                file = a.split("=", 1)[1]
            else:
                file = args[i + 1] if i + 1 < len(args) else ""
                i += 1
        elif name in with_val and "=" not in a:
            i += 1
        elif a.startswith("-"):
            flags.add(name)
        else:
            pos.append(a)
        i += 1
    if pos and pos[0] in ("set", "unset", "rename-section", "remove-section", "edit"):
        key = "*edit*" if pos[0] == "edit" else (pos[1] if len(pos) > 1 else "")
        return True, scope, key, file
    if pos and pos[0] in ("get", "list", "get-color", "get-colorbool"):
        return False, scope, "", file
    if flags & {"-e", "--edit"}:
        return True, scope, "*edit*", file
    if flags & write_flags:
        return True, scope, pos[0] if pos else "", file
    if flags & read_flags:
        return False, scope, "", file
    if len(pos) >= 2:
        return True, scope, pos[0], file
    return False, scope, "", file


# ── wrappers ─────────────────────────────────────────────────────────────────────────────────

def _wrap(argopts: set[str], skip: int = 0, flag_re: str | None = None):
    def f(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
        i = 0
        while i < len(args) and (str(args[i]).startswith("-") or
                                 (flag_re and re.fullmatch(flag_re, str(args[i])))):
            a = str(args[i])
            if a == "--":
                i += 1
                break
            i += 2 if a in argopts else 1
        return args[i + skip:], env, cwds, None
    return f


def _w_env(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    env = dict(env)
    i = 0
    while i < len(args):
        a = str(args[i])
        if a in ("-u", "--unset", "-P"):
            i += 2
            continue
        if a in ("-C", "--chdir") and i + 1 < len(args):
            new = set()
            for base in cwds:
                try:
                    new.add(resolve(str(args[i + 1]), base, env))
                except Unresolvable:
                    new.add(UNRESOLVED)
            cwds = frozenset(new)
            scan.visited |= new
            i += 2
            continue
        if a in ("-S", "--split-string") and i + 1 < len(args):
            return lex_words(str(args[i + 1])) + list(args[i + 2:]), env, cwds, None
        if a.startswith("-"):
            i += 1
            continue
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", a, re.S)
        if m:
            env[m.group(1)] = None if args[i].dynamic else m.group(2)
            i += 1
            continue
        break
    return args[i:], env, cwds, None


def _w_timeout(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    rest, env, cwds, x = _wrap({"-s", "-k", "--signal", "--kill-after"})(scan, args, env, cwds)
    return rest[1:], env, cwds, x


def _w_xargs(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    argopts = {"-n", "-P", "-L", "-s", "-d", "-E", "-a", "-R", "-S", "--max-args",
               "--max-procs", "--delimiter", "--arg-file", "--eof", "--max-chars"}
    ph, i = None, 0
    while i < len(args) and str(args[i]).startswith("-"):
        a = str(args[i])
        if a == "--":
            i += 1
            break
        if a in ("-I", "-J", "--replace") and i + 1 < len(args):
            ph = str(args[i + 1])
            i += 2
            continue
        if a[:2] in ("-I", "-J") and len(a) > 2:
            ph = a[2:]
        elif a.startswith("--replace="):
            ph = a.split("=", 1)[1] or "{}"
        elif a == "-i" or a.startswith("-i"):
            ph = a[2:] or "{}"
        elif a in argopts:
            i += 1
        i += 1
    rest = [_placeholder(w, ph or "", "__xargs_arg") for w in args[i:]]
    return rest, env, cwds, "stdin"


def _w_script(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    rest, env, cwds, x = _wrap({"-t", "-T"})(scan, args, env, cwds)
    return rest[1:], env, cwds, x  # the typescript file, then the command


def _w_flock(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    for k, a in enumerate(args):
        if str(a) in ("-c", "--command") and k + 1 < len(args):
            scan.walk(str(args[k + 1]), cwds)
            return None
    rest, env, cwds, x = _wrap({"-w", "-E", "--timeout", "--conflict-exit-code"})(scan, args,
                                                                                env, cwds)
    return rest[1:], env, cwds, x


def _w_arch(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    env = dict(env)
    i = 0
    while i < len(args) and str(args[i]).startswith("-"):
        a = str(args[i])
        if a in ("-arch", "-d"):
            i += 2
            continue
        if a == "-e" and i + 1 < len(args):
            k, _, v = str(args[i + 1]).partition("=")
            env[k] = v
            i += 2
            continue
        i += 1
    return args[i:], env, cwds, None


def _w_watch(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    rest, env, cwds, _ = _wrap({"-n", "--interval"})(scan, args, env, cwds)
    scan.walk(" ".join(str(r) for r in rest), cwds)
    return None


def _w_parallel(scan: Scan, args: list[Word], env: dict, cwds: frozenset):
    rest, env, cwds, _ = _wrap({"-j", "--jobs", "-S", "--sshlogin", "-a"})(scan, args, env, cwds)
    cmd = []
    for r in rest:
        if str(r) in (":::", "::::", ":::+"):
            break
        cmd.append(r)
    return cmd, env, cwds, "stdin"


WRAPPERS = {
    "env": _w_env, "command": _wrap(set()), "builtin": _wrap(set()), "exec": _wrap({"-a"}),
    "nohup": _wrap(set()), "nice": _wrap({"-n"}), "time": _wrap(set()),
    "timeout": _w_timeout, "gtimeout": _w_timeout, "stdbuf": _wrap({"-i", "-o", "-e"}),
    "gstdbuf": _wrap({"-i", "-o", "-e"}), "caffeinate": _wrap({"-t", "-w"}),
    "sudo": _wrap({"-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-U", "-T"}),
    "doas": _wrap({"-u", "-C"}), "xargs": _w_xargs, "gxargs": _w_xargs, "arch": _w_arch,
    "script": _w_script, "flock": _w_flock, "setsid": _wrap(set()), "unbuffer": _wrap(set()),
    "chronic": _wrap(set()), "ionice": _wrap({"-c", "-n", "-p", "-t"}),
    "taskset": _wrap(set(), skip=1), "watch": _w_watch, "parallel": _w_parallel,
    "sandbox-exec": _wrap({"-f", "-n", "-p", "-D"}), "proxychains4": _wrap(set()),
    "torsocks": _wrap(set()), "noglob": _wrap(set()), "nocorrect": _wrap(set()),
}


# ── judgement ────────────────────────────────────────────────────────────────────────────────

def _push_positionals(rest: list[str]) -> list[str]:
    pos, i = [], 0
    while i < len(rest):
        a = rest[i]
        if a.startswith("-"):
            if a in ("-o", "--push-option", "--repo", "--receive-pack", "--exec"):
                i += 1
        else:
            pos.append(a)
        i += 1
    return pos


def _sha(path: str) -> str | None:
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()
    except OSError:
        return None


def pinned_install_reason(target: str, conf: dict[str, str]) -> str | None:
    """None when the installed gate and its policy match the operator's manifest."""
    hooks = os.path.join(infra_common(), "hooks")
    try:
        with open(os.path.join(hooks, MANIFEST_NAME)) as f:
            lines = f.read().splitlines()
    except OSError:
        return ("the pre-push gate is not installed or its manifest is missing (operator: run "
                "bin/install_claude_infra_hooks.sh)")
    pins = dict(reversed(ln.split("  ", 1)) for ln in lines if "  " in ln)
    for name in PINNED_FILES:
        p = os.path.join(hooks, name)
        if os.path.islink(p) or not os.path.isfile(p):
            return f"installed {name} is missing or a symlink"
        if not pins.get(name) or _sha(p) != pins[name]:
            return f"installed {name} does not match the manifest (changed after install)"
    if not os.access(os.path.join(hooks, "pre-push"), os.X_OK):
        return "installed pre-push is not executable (the dispatcher would skip it)"
    inst = load_conf(Path(hooks) / "claude_infra_remote.conf")
    for k in ("ALLOWED_REMOTE_NAME", "ALLOWED_REMOTE_URL", "DEFAULT_BRANCH",
              "ALLOWED_BRANCH_PREFIXES", "GITHUB_REPO"):
        if inst.get(k) != conf.get(k):
            return f"bin/claude_infra_remote.conf {k} differs from the installed copy"
    rc, hp = _git(["-C", target, "config", "--get", "core.hooksPath"])
    if rc == 0 and hp:
        if os.path.realpath(os.path.expanduser(hp)) != DISPATCHER:
            return f"core.hooksPath is not the global dispatcher ({hp})"
        for name, path in (("dispatcher:_dispatch", os.path.join(DISPATCHER, "_dispatch")),
                           ("dispatcher:pre-push",
                            os.path.realpath(os.path.join(DISPATCHER, "pre-push")))):
            if not pins.get(name) or _sha(path) != pins[name]:
                return (f"the global hooks dispatcher ({name.split(':')[1]}) does not match the "
                        "manifest: re-install the gate after reviewing ~/.config/git/hooks")
    return None


def allowed_push_reason(ev: Event, scan: Scan, raw: str) -> str | None:
    """None when `ev` is the one allowed push; otherwise why it is not."""
    conf = load_conf()
    name, url = conf.get("ALLOWED_REMOTE_NAME"), conf.get("ALLOWED_REMOTE_URL")
    default, prefixes = conf.get("DEFAULT_BRANCH"), conf.get("ALLOWED_BRANCH_PREFIXES", "").split()
    if not (name and url and default and prefixes) or not all(
            BRANCH_PREFIX_RE.fullmatch(p) for p in prefixes):
        return f"the allowlist {CONF_FILE.name} is missing or incomplete"
    rec: Cmd = ev.info["rec"]
    rest: list[str] = ev.info["rest"]
    shape = rest[1:] if rest[:1] in (["-u"], ["--set-upstream"]) else rest
    if ev.info.get("dyn") or len(shape) != 2 or shape[0] != name:
        return (f"`git push {' '.join(rest)}` is not exactly `git push {name} <branch>` (or -u)")
    if shape[1] == default:
        return (f"{default} is protected on GitHub and lands only by pull request: push a branch "
                "and open a PR")
    if not branch_allowed(shape[1], prefixes):
        return (f"`{shape[1]}` is not a branch under {' '.join(prefixes)} (plain path segments, "
                "no refspec)")
    if any(o != "-C" for o, _ in ev.info["opts"]):
        return "git options other than -C on the push"
    if rec.prefix_env or rec.wrapped:
        return "an environment prefix or command wrapper on the push"
    if any(not (r.op == ">&" and str(r.target) == "1") for r in rec.redirs):
        return "a redirection on the push (only 2>&1 is allowed)"
    if "$(" in raw or "`" in raw or scan.heredocs or scan.interp_code:
        return "the push is combined with a substitution, heredoc or interpreter"
    others = [c for c in scan.cmds if c is not rec and c.prog not in ("cd", "pushd")]
    if others or len([e for e in scan.events if e.kind != "alias"]) != 1:
        return "the push must be the only command (optionally after cd)"
    if len(set(ev.targets)) != 1 or classify(ev.target) != "infra":
        return "the push must run from claude-infra's primary checkout, not a linked worktree"
    bad_env = sorted(k for k in os.environ if k.startswith("GIT_") and k not in HARMLESS_GIT_ENV)
    if bad_env:
        return f"transport-affecting variables in the environment: {', '.join(bad_env)}"
    t = ev.target or ""
    try:
        rc, push_urls = _git(["-C", t, "remote", "get-url", "--push", "--all", name])
        if rc != 0 or push_urls.splitlines() != [url]:
            return f"`git remote get-url --push --all {name}` is not exactly {url}"
        rc, ls_url = _git(["-C", t, "ls-remote", "--get-url", name])
        if rc != 0 or ls_url != url:
            return f"`git ls-remote --get-url {name}` is not {url}"
        rc, keys = _git(["-C", t, "config", "--get-regexp", rf"^remote\.{re.escape(name)}\."])
        extra = sorted({ln.split()[0].split(".", 2)[-1].lower() for ln in keys.splitlines() if ln}
                       - REMOTE_KEYS_OK)
        if rc != 0 or extra:
            return f"remote.{name} carries unexpected keys: {', '.join(extra) or '(unreadable)'}"
        if _git(["-C", t, "config", "--get", "core.sshCommand"])[0] == 0:
            return "core.sshCommand is set"
        why = pinned_install_reason(t, conf)
        if why:
            return why
    except GitError as e:
        return f"a URL/config check failed ({e}); failing closed"
    return None


def _push_targets_infra_url(ev: Event, target: str) -> bool:
    """Does a push from an UNRELATED repository send anything to claude-infra's remote?"""
    pos = _push_positionals(ev.info.get("rest", []))
    url = load_conf().get("ALLOWED_REMOTE_URL", "")
    try:
        if pos:
            dest = pos[0]
            if INFRA_URL_RE.search(dest) or dest == url or os.path.realpath(dest) == INFRA_REAL:
                return True
            if ":" in dest or "/" in dest:
                return False
            urls = _git(["-C", target, "remote", "get-url", "--push", "--all",
                         dest])[1].splitlines()
            urls.append(_git(["-C", target, "ls-remote", "--get-url", dest])[1])
        else:
            out = _git(["-C", target, "config", "--get-regexp", r"^remote\..*\.(url|pushurl)$"])[1]
            urls = [ln.split(None, 1)[-1] for ln in out.splitlines()]
    except GitError:
        return True
    return any(INFRA_URL_RE.search(u) or u == url for u in urls)


def _protected_targets() -> tuple[set[str], tuple[str, ...]]:
    """Files and directory trees Bash may not write (rule 1). Fix round 2 (D6): every PATH
    directory and every directory holding a tool the guard or gate trusts (a shim there neuters
    them), the shell rc files Claude Code's Bash sources, and all of ~/.ssh — in each home the
    shell can name (~ and ~user)."""
    if "prot" not in _CACHE:
        primary = infra_primary()
        files = {os.path.join(primary, "bin", n) for n in ("claude_infra_remote.conf",
                                                           "guard_bash_exfil.py",
                                                           "install_claude_infra_hooks.sh")}
        files.add(os.path.join(primary, ".gitleaksignore"))
        dirs = [infra_common(), os.path.join(primary, "hooks"), GIT_CFG_DIR,
                "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/local/sbin"]
        zdot = os.environ.get("ZDOTDIR")
        for h in HOMES + ((zdot,) if zdot else ()):
            for n in (".gitconfig", ".git-credentials", *RC_FILES,
                      os.path.join(".claude", "settings.json")):
                files |= {os.path.join(h, n), os.path.realpath(os.path.join(h, n))}
            for d in (os.path.join(".config", "git"), os.path.join(".config", "ralph"), ".ssh",
                      os.path.join(".local", "bin")):
                dirs += [os.path.join(h, d), os.path.realpath(os.path.join(h, d))]
        for d in os.environ.get("PATH", "").split(os.pathsep):
            if os.path.isabs(d) and os.path.normpath(d) != "/":
                dirs += [os.path.normpath(d), os.path.realpath(d)]
        for t in PINNED_TOOLS:
            w = shutil.which(t)
            if w:
                dirs += [os.path.dirname(w), os.path.dirname(os.path.realpath(w))]
        dirs = [d for d in dict.fromkeys(dirs) if d and d != "/"]
        _CACHE["prot"] = ({_f(x) for x in files}, tuple(dirs))
    return _CACHE["prot"]  # type: ignore[return-value]


ALTERNATES_RE = re.compile(r"/objects/info/(?:http-)?alternates$", re.I)


def _is_protected(path: str) -> bool:
    files, dirs = _protected_targets()
    real = os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))
    for p in {path, real, os.path.realpath(path)}:
        if _f(p) in files or any(_under(p, d) for d in dirs):
            return True
        if ALTERNATES_RE.search(p):  # any repository borrowing objects (fix round 2, D5)
            return True
    return False


def _write_words(c: Cmd) -> list[Word]:
    out: list[Word] = [r.target for r in c.redirs if r.op in (">", ">>", ">|", "&>", "&>>", "<>")]
    writer = c.prog in WRITE_PROGS or (
        c.prog in ("sed", "gsed", "perl", "ruby") and
        any(re.match(r"^-[A-Za-z]*i", t) for t in c.toks[1:]))
    if writer:
        pos = [w for w in c.words[1:] if not str(w).startswith("-")]
        for k, t in enumerate(c.toks):
            if t in ("-t", "--target-directory") and k + 1 < len(c.words):
                out.append(c.words[k + 1])
        if c.prog in ("cp", "ln", "install", "rsync", "ditto"):
            out += pos[-1:]  # only the destination is written
        elif c.prog == "mv":
            out += pos  # the source disappears, the destination changes
        else:
            out += pos
    if c.prog in ("curl", "wget"):
        for k, t in enumerate(c.toks):
            if t in ("-o", "--output", "-O", "--output-document") and k + 1 < len(c.words):
                out.append(c.words[k + 1])
    if c.prog == "dd":
        out += [Word(t[3:]) for t in c.toks if t.startswith("of=")]
    return out


def _protected_write(c: Cmd, scan: Scan) -> str | None:
    files, dirs = _protected_targets()
    for w in _write_words(c):
        for piece in _pieces(str(w)):
            for base in c.cwds:
                b = base if base != UNRESOLVED else "/"
                found = False
                for raw in (False, True):  # `ln -sf x ~/.gitconfig` must not resolve via itself
                    ps = scan._paths(piece, b, c.env, raw=raw)
                    if ps is None:
                        continue
                    found = True
                    for p in ps:
                        if _is_protected(p):
                            return p
                if found:
                    continue
                if INTERP_PROTECTED.search(piece) and MENTION.search(piece + str(c.cwds)):
                    return piece
                if _has_glob(piece):  # a glob naming a protected file that does not exist yet
                    try:
                        rx = _glob_regex(_segments(piece, c.env, b))
                    except Unresolvable:
                        continue
                    if any(rx.fullmatch(f) for f in files):
                        return piece
    return None


NET_GH_SUBS = {"release", "issue", "pr", "api", "secret", "variable", "label", "discussion",
               "gist", "ruleset", "project", "codespace", "attestation"}
OUT_OPTS = {"curl": {"-o", "--output", "-D", "--dump-header", "-c", "--cookie-jar", "--trace",
                     "--trace-ascii", "--stderr", "--output-dir", "--etag-save", "--hsts",
                     "--alt-svc"},
            "wget": {"-O", "--output-document", "-o", "--output-file", "-a", "--append-output",
                     "-P", "--directory-prefix", "--save-cookies"}}


def _infra_content(d: str) -> bool:
    """Is the existing path `d` claude-infra content (any checkout, its .git, or a clone)?"""
    if not os.path.exists(d):
        return False
    rp = os.path.realpath(d)
    if any(_under(p, r) for r in infra_worktrees() + [infra_common()] for p in (d, rp)):
        return True
    return _infra_like(classify(rp if os.path.isdir(rp) else os.path.dirname(rp)))


def _arg_values(c: Cmd) -> list[str]:
    """Every value an upload program could read a file from: positionals, option values (`--x=v`,
    `-Xv`, `-X v`), `@file`/`<file` forms and curl's `{a,b}` lists — except output options."""
    outs = OUT_OPTS.get(c.prog, set())
    vals: list[str] = []
    toks = c.toks[1:]
    k = 0
    while k < len(toks):
        t = toks[k]
        if t in outs:
            k += 2
            continue
        if t.startswith("--") and "=" in t:
            name, v = t.split("=", 1)
            if name not in outs:
                vals.append(v)
        elif t.startswith("-") and not t.startswith("--") and len(t) > 2:
            if t[:2] not in outs:
                vals.append(t[2:])
        elif not t.startswith("-") or t == "-":
            vals.append(t)
        k += 1
    out: list[str] = []
    for v in vals:
        m = re.fullmatch(r"\{(.*)\}", v, re.S)
        for part in (m.group(1).split(",") if m else [v]):
            out += _pieces(part)
    return out


def _subs_read_infra(c: Cmd, scan: Scan) -> str | None:
    """`--body "$(cat <infra file>)"`: a substitution that reads claude-infra (fix round 2, D9)."""
    for w in c.words[1:]:
        for sub in w.subs:
            if MENTION.search(sub):
                return sub
            try:
                inner = lex_words(sub)
            except ValueError:
                return sub
            for iw in inner[1:]:
                for base in c.cwds:
                    if base == UNRESOLVED:
                        continue
                    for piece in _pieces(str(iw)):
                        for d in scan._paths(piece, base, c.env) or []:
                            if _infra_content(d):
                                return sub
    return None


def _net_carries_infra(c: Cmd, scan: Scan) -> str | None:
    """A network program whose arguments, substitutions or stdin carry claude-infra content."""
    gh_net = c.prog == "gh" and any(t in NET_GH_SUBS for t in
                                    [x for x in c.toks[1:4] if not x.startswith("-")][:2])
    if c.prog not in NET_PROGS and not gh_net:
        return None
    toks = c.toks
    if c.prog == "rsync" and not any(re.match(r"^[^/]*[^/\\]:|.*::|rsync://", t) for t in toks[1:]
                                     if not t.startswith("-")):
        return None
    if c.prog in ("curl", "wget") or gh_net:
        cands = _arg_values(c)
    else:
        cands = [t for t in toks[1:] if not t.startswith("-")]  # host:path drops out below
    cands += [str(r.target) for r in c.redirs if r.op == "<"]
    for t in cands:
        if t == "-" or not t:
            continue
        for base in c.cwds:
            for d in scan._paths(t, base, c.env) or []:
                if _infra_content(d):
                    return f"{c.prog} sends {t} (claude-infra content) over the network"
    sub = _subs_read_infra(c, scan)
    if sub is not None:
        return f"{c.prog} with $({sub[:60]}) — claude-infra content sent over the network"
    p = c.pipe_prev
    while p is not None:
        if p.prog not in PIPE_NEUTRAL and _producer_reads_infra(p, scan):
            return f"{p.prog} … | {c.prog}: claude-infra content piped to the network"
        p = p.pipe_prev
    return None


TAR_PROGS = {"tar", "gtar", "bsdtar"}


def _producer_reads_infra(p: Cmd, scan: Scan) -> bool:
    if getattr(p, "infra_producer", False):
        return True
    if any(_infra_like(classify(b)) for b in p.cwds if b != UNRESOLVED):
        return True
    bases = list(p.cwds)
    toks = p.toks
    k = 1
    while k < len(toks):
        t = toks[k]
        if p.prog in TAR_PROGS and (t in ("-C", "--directory") or t.startswith("--directory=")):
            v = t.split("=", 1)[1] if "=" in t else (toks[k + 1] if k + 1 < len(toks) else "")
            nb = []
            for b in bases:
                d = scan._dir(v, b, p.env) if b != UNRESOLVED else None
                nb.append(d or UNRESOLVED)
            bases = nb
            k += 1 if "=" in t else 2
            continue
        vals = [t.split("=", 1)[1]] if t.startswith("-") and "=" in t else (
            [] if t.startswith("-") else [t])
        for v in vals:
            for piece in _pieces(v):
                for b in bases:
                    if b == UNRESOLVED:
                        continue
                    for d in scan._paths(piece, b, p.env) or []:
                        if _infra_content(d):
                            return True
        k += 1
    return _subs_read_infra(p, scan) is not None


def _primary_update_reason(ev: Event) -> str | None:
    """In the PRIMARY checkout: would this git operation change the guard's own files?"""
    sub, rest = ev.info.get("sub", ""), ev.info.get("rest", [])
    t = ev.target or ""
    if ev.info.get("dyn"):
        return f"git {sub} with arguments the guard cannot read, in the primary checkout"
    if sub in PRIMARY_BLOCK_OPS:
        return f"git {sub} in claude-infra's primary checkout is operator-only"
    if sub == "stash" and (not rest or rest[0] not in ("pop", "apply", "branch")):
        return None
    prot = list(PROTECTED_TRACKED)

    def changes(a: str, b: str) -> bool:
        rc, out = _git(["-C", t, "diff", "--name-only", a, b, "--", *prot])
        return rc != 0 or bool(out.strip())
    revs, paths = [], []
    args = rest[1:] if sub == "stash" else rest
    after_dd = False
    for a in args:
        if a == "--":
            after_dd = True
            continue
        if a.startswith("-"):
            if "=" in a and a.split("=", 1)[0] in ("--source", "--onto"):
                revs.append(a.split("=", 1)[1])
            continue
        if not after_dd and _git(["-C", t, "rev-parse", "--verify", "-q",
                                  a.split("..")[-1] + "^{commit}"])[0] == 0:
            revs.append(a)
        else:
            paths.append(a)
    if sub == "stash" and not revs:
        revs = ["stash@{0}"]
    for r in revs:
        if sub in ("cherry-pick", "revert", "stash"):
            if ".." in r:
                a, b = r.split("..", 1)
                hit = changes(a, b)
            else:
                hit = changes(f"{r}^", r)
        elif sub in ("merge", "rebase"):
            rc, out = _git(["-C", t, "diff", "--name-only", f"HEAD...{r}", "--", *prot])
            hit = rc != 0 or bool(out.strip())
        else:
            hit = changes("HEAD", r)
        if hit:
            return (f"git {sub} {r} would change the guard's own files in claude-infra's primary "
                    "checkout (operator-only via `!`)")
    if sub in ("rm", "mv") or (sub in ("checkout", "restore") and revs):
        for pth in paths:
            if any(pth.rstrip("/") == pr or pth.startswith(pr + "/") or pr.startswith(
                    pth.rstrip("/") + "/") for pr in prot) or pth in (".", "*"):
                return f"git {sub} {pth} touches the guard's own files in the primary checkout"
    return None


def _interp_names_infra(code: str, cwds: frozenset, scan: Scan) -> bool:
    for lit in re.findall(r"['\"]([^'\"\s]{1,400})['\"]", code):
        if "/" not in lit and lit not in (".", ".."):
            continue
        for base in cwds:
            for d in scan._paths(lit, base if base != UNRESOLVED else "/", {}) or []:
                if _infra_content(d) or _in_infra_path(d) and not any(
                        _under(d, r) for r in CLAUDE_ROOTS):
                    return True
    return False


def _push_names_infra_rev(ev: Event, target: str) -> bool:
    """Does a push from another repository name a claude-infra commit as a source (a raw sha, or
    a rev resolving to one through borrowed objects)? (fix round 2, D5)"""
    markers = infra_markers()
    if not markers:
        return False
    mset = set(markers)
    for spec in _push_positionals(ev.info.get("rest", []))[1:]:
        src = spec.lstrip("+").split(":", 1)[0]
        if not src:
            continue
        if re.fullmatch(r"[0-9a-fA-F]{7,40}", src) and any(m.startswith(src.lower())
                                                           for m in markers):
            return True
        if os.path.isdir(target):
            try:
                rc, out = _git(["-C", target, "rev-parse", "--verify", "-q", src + "^{commit}"])
            except GitError:
                return True
            if rc == 0 and out in mset:
                return True
    return False


def rule1_violation(scan: Scan, raw: str) -> str | None:
    mentions = bool(MENTION.search(raw))
    ctx = None

    def context() -> bool:
        nonlocal ctx
        if ctx is None:
            ctx = mentions or bool(scan.reach) or any(
                _infra_like(classify(v)) for v in scan.visited if v != UNRESOLVED)
        return ctx

    for ev in scan.events:
        if ev.kind in ("cred", "alias"):
            continue
        if ev.kind == "gh":
            return f"{ev.what} (gh repo/gist/alias/api writes are operator-only)"
        if ev.kind == "installer":
            return ev.what
        if ev.kind == "copy-infra":
            return f"{ev.what} (only the operator copies claude-infra)"
        if ev.kind == "git-store":
            return f"{ev.what}: another repository would borrow claude-infra's refs or objects"
        clss = [classify(t) for t in ev.targets] or ["unresolved"]
        infra_like = any(_infra_like(c) for c in clss) or (
            "unresolved" in clss and context())
        if ev.kind == "push":
            if clss and all(c == "infra" for c in clss):
                why = allowed_push_reason(ev, scan, raw)
                if why:
                    return f"git push in claude-infra refused: {why}"
                continue
            if infra_like:
                return f"git push targeting claude-infra ({', '.join(clss)}: {ev.targets})"
            if scan.copied_infra:
                return "git push after cloning, fetching or copying claude-infra"
            if any(e.kind == "git-c-infra-url" for e in scan.events):
                return "git push with -c/GIT_CONFIG_* naming claude-infra's URL"
            for t, c in zip(ev.targets, clss):
                if c == "other" and _push_targets_infra_url(ev, t):
                    return "git push into claude-infra's remote from another repository"
                if c in ("other", "missing", "notrepo") and _push_names_infra_rev(ev, t):
                    return "git push of a claude-infra commit from another repository"
        elif ev.kind in ("transport", "remote-write"):
            if infra_like:
                return f"{ev.what} on claude-infra ({', '.join(clss)})"
            if ev.kind == "transport" and scan.copied_infra:
                return f"{ev.what} after cloning, fetching or copying claude-infra"
        elif ev.kind in ("git-c", "git-env", "git-exec", "git-unknown", "git-unresolved"):
            if infra_like:
                return f"{ev.what} in claude-infra"
        elif ev.kind == "primary-update":
            if any(c == "infra" for c in clss):
                for t, c in zip(ev.targets, clss):
                    if c == "infra":
                        why = _primary_update_reason(Event(ev.kind, [t], ev.what, ev.info))
                        if why:
                            return why
        elif ev.kind == "shell-unknown":
            # A shell fed text the guard cannot read can cd or -C into claude-infra from ANY cwd
            # (fix round 2, D10); only `eval "$(conda shell.zsh hook)"`-style setup is exempt.
            return f"{ev.what} (run it with `!` if it is genuinely needed)"
        elif ev.kind == "unresolved-prog":
            if not PUSHY_WORDS.search(ev.info.get("text", "")):
                continue
            if context():
                return f"{ev.what}, where claude-infra could be reached"
        elif ev.kind == "config-write":
            scope, key, files = ev.info["scope"], ev.info["key"], ev.info["files"]
            if scope == "file":
                if not files:
                    return "git config --file with a path the guard cannot read"
                glob_cfg = (os.path.realpath(os.path.join(HOME, ".gitconfig")),
                            os.path.realpath(os.path.join(HOME, ".config", "git", "config")))
                as_global = False
                for file in files:
                    real = os.path.join(os.path.realpath(os.path.dirname(file)),
                                        os.path.basename(file))
                    if os.path.realpath(file) in glob_cfg:
                        as_global = True
                    elif any(_under(p, infra_common()) or _is_protected(p)
                             for p in (file, real, os.path.realpath(file))):
                        return f"git config --file {file} (claude-infra's own config)"
                if not as_global:
                    continue
                scope = "global"
            if scope in ("global", "system"):
                if EXEC_KEY.search(key) or not key:
                    return (f"git config --{scope} {key} (reaches claude-infra from every "
                            "repository)")
                continue
            if infra_like and not SAFE_LOCAL_KEY.match(key):
                return f"git config {key} in claude-infra (only user.*, color.* and similar)"
    for c in scan.cmds:
        path = _protected_write(c, scan)
        if path:
            return f"{c.prog or 'redirection'} writes {path} (guard, gate, git or ssh config)"
        for r in c.redirs:
            if str(r.target).startswith(("/dev/tcp/", "/dev/udp/")):
                return f"raw network redirection to {r.target}"
        why = _net_carries_infra(c, scan)
        if why:
            return why
    for code, cwds in scan.interp_code:
        joined = re.sub(r"(['\"])\s*\+\s*\1", "", code)  # 'gi'+'t' → 'git'
        flat = re.sub(r"[\"'\[\],()]", " ", joined)
        cls_hit = any(_infra_like(classify(b)) for b in cwds if b != UNRESOLVED) or \
            _interp_names_infra(joined, cwds, scan)
        if INTERP_GH.search(flat):
            return "interpreter code that runs a gh repo/gist/api write (operator-only)"
        if INTERP_PUSH.search(flat) and (cls_hit or MENTION.search(raw)):
            return "interpreter code that runs git push/remote on claude-infra"
        if cls_hit and INTERP_EXEC.search(joined) and PUSHY_WORDS.search(flat):
            return "interpreter code that runs a command on claude-infra with push-like words"
        if INTERP_WRITE.search(code):
            if INTERP_PROTECTED.search(code) and (cls_hit or MENTION.search(code) or
                                                  re.search(r"\.config/git|\.gitconfig|\.ssh/config",
                                                            code)):
                return "interpreter code that writes claude-infra's git config, hooks or gate"
            for lit in re.findall(r"['\"]([^'\"\s]{1,400})['\"]", code):
                for base in cwds:
                    p = scan._dir(lit, base if base != UNRESOLVED else "/", {})
                    if p and _is_protected(p):
                        return f"interpreter code that writes {p}"
    return None


def _recursive(c: Cmd) -> bool | str:
    """False, True, or "content" for a recursive reader of file CONTENTS (grep -r, tar, rsync …):
    those are refused even at `/` (fix round 2, D12); a name lister (find, fd) is refused at
    ~/.claude and its ancestors below `/`."""
    if c.prog in ("find", "gfind", "fd", "fdfind"):
        return True
    if c.prog in RECURSIVE_ALWAYS:
        return "content"
    flags = RECURSIVE_FLAG.get(c.prog)
    if not flags:
        return False
    for t in c.toks[1:]:
        if t in ("--recursive", "--archive"):
            return "content"
        if t.startswith("-") and not t.startswith("--") and any(f in t[1:] for f in flags):
            return "content"
    return False


def _search_names_tier(text: str) -> str | None:
    """`$(mdfind -name history.jsonl)`: the tier of the store a search's output names, or None."""
    try:
        ws = [str(w) for w in lex_words(text)]
    except ValueError:
        return "cred" if DISTINCT_CRED_RE.search(text) else (
            "xfer" if DISTINCT_RE.search(text) else None)
    if not ws or os.path.basename(ws[0]).lower() not in SEARCH_PROGS:
        return None
    if any(DISTINCT_CRED_RE.search(w) for w in ws[1:]):
        return "cred"
    return "xfer" if any(DISTINCT_RE.search(w) for w in ws[1:]) else None


def _pieces(tok: str) -> list[str]:
    """A token plus its parts around redirections, `=`, `@` and commas (curl -F f=@path …)."""
    out = [tok] + [p for p in re.split(r"[<>=@,]+|&>", tok) if p and p != tok]
    return [p.strip() for p in out if p.strip()]


def _sub_tier(s: str) -> str | None:
    """The tier a substitution's TEXT names (`$(ls -t ~/.claude/projects/…)`), or None."""
    if re.search(r"\.claude\.json", s, re.I) or (
            re.search(r"\.claude\b", s, re.I) and SUBTEXT_CRED.search(s)):
        return "cred"
    found = _search_names_tier(s)
    if found:
        return found
    if re.search(r"\.claude\b", s, re.I) and SUBTEXT_XFER.search(s):
        return "xfer"
    return None


def _word_hits(w: Word, base: str, env: dict, recursive: bool | str, scan: Scan,
               idx: int):
    """Yield (why, tier) for every way `w` (an argument) reaches a Claude-account store."""
    pr = _probe_paths()
    for expanded in brace_expand(str(w)):
        for p in _pieces(expanded):
            if not re.search(r"\s", p):
                if SENS_CRED_RE.search(p):
                    yield p, "cred"
                elif SENS_XFER_RE.search(p):
                    yield p, "xfer"
            p = p.rstrip("/") or p
            segs = _segments(p, env, base)
            dyn = any(k == "dyn" for k, _ in segs)
            lit = "".join(t for k, t in segs if k == "lit")
            globby = _has_glob(lit)
            if not dyn and not globby:
                path = os.path.normpath(lit)
                for dst, src in scan.aliases.items():
                    if _under(path, dst):
                        path = src + path[len(dst):]
                tier = sensitive_tier(path)
                if tier:
                    yield p, tier
                if recursive and idx > 0 and ancestor_of_claude(path) and (
                        len(path) > 1 or recursive == "content"):
                    yield f"{p} (includes ~/.claude account stores)", "cred"
                continue
            if dyn and not lit.replace(base + "/", "").strip("/"):
                # nothing literal: judge by what the substitution text mentions
                for s in w.subs:
                    tier = _sub_tier(s)
                    if tier:
                        yield p, tier
                continue
            rx = _glob_regex(segs)
            wide = not dyn or bool(re.search(r"\.cl", lit, re.I))
            if any(rx.fullmatch(x) for x in pr["cred" if wide else "dcred"]):
                yield p, "cred"
            elif any(rx.fullmatch(x) for x in pr["xfer" if wide else "dxfer"]):
                yield p, "xfer"
            if globby and not dyn:
                try:
                    hits = globmod.glob(lit)[:200]
                except (OSError, re.error):
                    hits = []
                tiers = {sensitive_tier(h) for h in hits}
                if "cred" in tiers:
                    yield p, "cred"
                elif "xfer" in tiers:
                    yield p, "xfer"
            if recursive and idx > 0 and wide and \
                    any(rx.fullmatch(a) for a in pr["anc"] if len(a) > 1 or
                        recursive == "content"):
                yield f"{p} (includes ~/.claude account stores)", "cred"


def _word_sensitive(w: Word, base: str, env: dict, recursive: bool | str, scan: Scan,
                    idx: int) -> tuple[str, str] | None:
    """(why, tier) for `w`, a credential-tier reach first; None if it reaches no store."""
    first = None
    for why, tier in _word_hits(w, base, env, recursive, scan, idx):
        if tier == "cred":
            return why, tier
        first = first or (why, tier)
    return first


VAR_REF = re.compile(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)")


def _tainted_ref(w: Word, env: dict, scan: Scan) -> str | None:
    """The name of an UNRESOLVED variable `w` uses that holds a transfer-tier path
    (`T=$(ls -t ~/.claude/projects/…/*.jsonl | head -1); cp "$T" /tmp`), or None."""
    for n in VAR_REF.findall(" ".join([str(w), *w.subs])):
        if n in scan.taint and env.get(n) is None:
            return n
    return None


def _cmd_hits(c: Cmd, scan: Scan) -> list[tuple[int, str, str]]:
    """[(word index or -1, why, tier)] for every store `c` reaches; stops at the first "cred"."""
    recursive = _recursive(c)
    items: list[tuple[int, Word]] = list(enumerate(c.words))
    items += [(-1, Word(v)) for v in c.prefix_env.values() if v is not None]
    items += [(-1, r.target) for r in c.redirs if r.op not in ("<<", "<<-", ">&", "<&")]
    hits: list[tuple[int, str, str]] = []
    skip = set()
    bases = list(c.cwds)
    for i, w in items:
        if i in skip:
            continue
        if c.prog in ("tar", "gtar", "bsdtar") and str(w) in ("-C", "--directory") \
                and 0 <= i < len(c.words) - 1:
            nb = []
            for base in bases:
                try:
                    nb.append(resolve(str(c.words[i + 1]), base, c.env))
                except Unresolvable:
                    nb.append(UNRESOLVED)
            bases = nb
            for b in bases:
                if b != UNRESOLVED and (sensitive_path(b) or ancestor_of_claude(b)):
                    return [(i + 1, f"tar -C {c.words[i + 1]}", "cred")]
            skip.add(i + 1)
            continue
        for base in bases:
            found = _word_sensitive(w, base, c.env, recursive, scan, i)
            if found:
                hits.append((i, f"{c.prog or 'assignment'} {found[0]}", found[1]))
                if found[1] == "cred":
                    return [hits[-1]]
                break
        else:
            n = _tainted_ref(w, c.env, scan)
            if n:
                hits.append((i, f"{c.prog or 'assignment'} {w} (${n} holds a transcript path)",
                             "xfer"))
    if c.prog == "ln":
        pos = [w for w in c.words[1:] if not str(w).startswith("-")]
        for base in bases:
            d = scan._dir(pos[0], base, c.env) if pos else None
            if d and ancestor_of_claude(d) and len(d) > 1:
                return [(-1, f"ln of {pos[0]} (an alias of ~/.claude)", "cred")]
    return hits


def _copy_dest(c: Cmd) -> tuple[int | None, Word | None]:
    """(word index, word) of a copy program's destination; (None, None) when there is none."""
    toks, words = c.toks, c.words
    if c.prog == "dd":
        for i, t in enumerate(toks):
            if t.startswith("of="):
                return i, Word(t[3:], words[i].subs, words[i].dynamic)
        return None, None
    argopts = COPY_OPT_ARG.get(c.prog, set())
    pos: list[int] = []
    i = 1
    while i < len(toks):
        t = toks[i]
        if t == "--":
            pos += range(i + 1, len(toks))
            break
        if t in ("-t", "--target-directory") and i + 1 < len(toks):
            return i + 1, words[i + 1]
        if t.startswith("--target-directory="):
            return i, Word(t.split("=", 1)[1], words[i].subs, words[i].dynamic)
        if t.startswith("-") and len(t) > 1:
            i += 2 if t in argopts else 1
            continue
        pos.append(i)
        i += 1
    if c.prog == "rclone":
        pos = pos[1:]
    if len(pos) < 2:
        return None, None
    return pos[-1], words[pos[-1]]


def _claude_dir_prefix(prefix: str) -> bool:
    """True if a path whose LITERAL start is `prefix` stays inside ~/.claude."""
    if not prefix.startswith("/"):
        return False
    d = os.path.normpath(prefix.rstrip("/") if prefix.endswith("/") else os.path.dirname(prefix))
    return any(_under(p, r) for r in CLAUDE_ROOTS for p in (d, os.path.realpath(d)))


def _inside_claude(w: Word, base: str, env: dict, scan: Scan) -> bool:
    """True if destination `w` lies inside ~/.claude (an emergency tranche's `$S/…`)."""
    text = str(w)
    m = re.match(r"^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?(.*)$", text, re.S)
    if m and env.get(m.group(1)) is None and m.group(1) in scan.hints:
        return ".." not in m.group(2) and _claude_dir_prefix(scan.hints[m.group(1)])
    if base == UNRESOLVED:
        return False
    segs = _segments(text, env, base)
    lits: list[str] = []
    for k, t in segs:
        if k == "dyn":
            break
        lits.append(t)
    if any(".." in t for k, t in segs[len(lits):] if k == "lit"):
        return False
    prefix = "".join(lits)
    if len(lits) == len(segs) and not _has_glob(prefix):
        path = os.path.normpath(prefix)
        return any(_under(p, r) for r in CLAUDE_ROOTS for p in (path, os.path.realpath(path)))
    return _claude_dir_prefix(prefix)


def _net_sink(c: Cmd) -> bool:
    """True if `c` can send data off the machine (network tool, gh write, git push, /dev/tcp)."""
    if c.prog in NET_PROGS or c.prog == "sftp":
        return True
    if c.prog == "gh":
        subs = [x for x in c.toks[1:] if not x.startswith("-")][:3]
        return any(t in GH_SINK_WORDS for t in subs)
    if c.prog == "git" and any(t in ("push", "send-email", "send-pack", "http-push")
                               for t in c.toks[1:]):
        return True
    return any(str(r.target).startswith(("/dev/tcp/", "/dev/udp/")) for r in c.redirs)


def _xfer_sink(c: Cmd, hits: list[tuple[int, str, str]], scan: Scan) -> str | None:
    """Why `c`, which reads a transfer-tier store, copies, archives or sends it; None if it only
    reads it locally (operator ruling 2026-11-04)."""
    why = hits[0][1]
    if c.prog in ARCHIVERS:
        return f"{why}: archiving a transcript store"
    if c.prog in COPY_SRC_DEST:
        di, dest = _copy_dest(c)
        src = [h for h in hits if h[0] != di]
        if not src:
            return None
        if c.prog == "dd" and dest is None:
            return None
        if dest is not None and all(_inside_claude(dest, b, c.env, scan) for b in c.cwds):
            return None
        return f"{src[0][1]}: copying a transcript store out of ~/.claude"
    if _net_sink(c):
        return f"{why}: sending a transcript store over the network"
    if c.prog in ("find", "gfind", "fd", "fdfind"):
        toks = c.toks
        for k, t in enumerate(toks):
            if t in ("-exec", "-execdir", "-ok", "-okdir", "-x", "-X", "--exec",
                     "--exec-batch") and k + 1 < len(toks) and \
                    os.path.basename(toks[k + 1]).lower() in SINK_PROGS:
                return f"{why}: find feeding {toks[k + 1]}"
    return None


def _runner_code(c: Cmd, scan: Scan) -> str | None:
    """Python run through conda/uv/pixi/poetry …: the command text the guard can see."""
    if c.prog not in PY_RUNNERS:
        return None
    toks = c.toks
    j = next((k for k, t in enumerate(toks) if k > 0 and
              re.match(r"^python[0-9.]*$", os.path.basename(t), re.I)), None)
    if j is None:
        return None
    parts = [" ".join(toks[j + 1:]), c.stdin_text or ""]
    for t in toks[j + 1:]:
        for base in c.cwds:
            try:
                p = resolve(t, base, c.env)
            except Unresolvable:
                continue
            if p in scan.files:
                parts.append(scan.files[p])
    return "\n".join(parts)


def _interp_verdict(code: str) -> str | None:
    """Rule 2 on interpreter code (textual, best-effort)."""
    joined = re.sub(r"(['\"])\s*\+\s*\1", "", code)  # '.claude' + '.json' → '.claude.json'
    if CRED_TEXT.search(re.sub(r"[\"'\[\],()]", " ", joined)) or SENS_CRED_RE.search(joined) \
            or INTERP_CRED.search(joined):
        return "interpreter code that opens a credential store"
    reads = SENS_XFER_RE.search(joined) or (
        re.search(r"\.claude\b", joined, re.I) and SUBTEXT_XFER.search(joined))
    if reads and (INTERP_XFER_OUT.search(joined) or
                  (INTERP_EXEC.search(joined) and INTERP_SINK_PROG.search(joined))):
        return "interpreter code that copies or sends a transcript store"
    return None


def rule2_violation(scan: Scan) -> str | None:
    for ev in scan.events:
        if ev.kind == "cred":
            return ev.what
        if ev.kind == "unresolved-prog" and CRED_LOOSE.search(ev.info.get("text", "")):
            return ev.what
    for code, _ in scan.interp_code:
        why = _interp_verdict(code)
        if why:
            return why
    hits: dict[int, list[tuple[int, str, str]]] = {}
    for c in scan.cmds:
        h = _cmd_hits(c, scan)
        if h and h[0][2] == "cred":
            return h[0][1]
        hits[id(c)] = h
        if h:
            why = _xfer_sink(c, h, scan)
            if why:
                return why
        code = _runner_code(c, scan)
        if code is not None:
            why = _interp_verdict(code)
            if why:
                return f"{c.prog} … python: {why}"
        p = c.pipe_prev
        if c.stdin_args and p is not None:
            if p.prog in SEARCH_PROGS and any(DISTINCT_CRED_RE.search(t) for t in p.toks[1:]):
                # `mdfind -name <credential store> | xargs cat` (fix round 2, D12)
                return f"{p.prog} … | xargs {c.prog}: reads a credential store found by name"
            if c.prog in SINK_PROGS and (hits.get(id(p)) or (
                    p.prog in SEARCH_PROGS and any(DISTINCT_RE.search(t) for t in p.toks[1:]))):
                return f"{p.prog} … | xargs {c.prog}: copies or sends a transcript store"
        if c.prog in ("security", "gh", "git") and c.stdin_piped and c.pipe_prev is not None \
                and c.pipe_prev.stdout_text and CRED_LOOSE.search(c.pipe_prev.stdout_text):
            return f"{c.prog} fed a credential subcommand on stdin"
    # A transcript read anywhere in a command that also reaches the network: `jq … t.jsonl |
    # curl -T -`, `cat history.jsonl | ssh h 'cat > x'`, `… > /dev/tcp/h/9`.
    reads = [x for hs in hits.values() for x in hs]
    if reads:
        sink = next((c for c in scan.cmds if _net_sink(c)), None)
        if sink is not None:
            what = sink.prog or "a /dev/tcp redirection"
            return f"{reads[0][1]} in a command that also runs {what}"
    return None


SINK_TEXT = re.compile(r"\b(?:cp|mv|rsync|scp|sftp|ditto|tar|zip|curl|wget|nc|ssh|gh|rclone)\b")


def fallback(cmd: str, cwd: str) -> tuple[int, str] | None:
    """Textual rules for input the parser cannot read (unbalanced quotes, parser bug)."""
    if (MENTION.search(cmd) or _in_infra_path(cwd)) and PUSHY.search(cmd):
        return 1, "push-like text in an unparseable command"
    if CRED_TEXT.search(re.sub(r"[\"'\[\],()]", " ", cmd)) or SENS_CRED_RE.search(cmd):
        return 2, "credential-store text in an unparseable command"
    if SENS_XFER_RE.search(cmd) and SINK_TEXT.search(cmd):
        return 2, "transcript-store text with a copy or network tool in an unparseable command"
    return None


def violation(cmd: str, cwd: str) -> tuple[int, str] | None:
    """(rule, description) of the first blocked action, or None."""
    scan = Scan(cwd)
    try:
        scan.walk(cmd, frozenset({cwd}))
    except Exception:  # noqa: BLE001 — unparseable OR a parser bug: textual rules instead
        return fallback(cmd, cwd)
    try:
        what = rule2_violation(scan)
        if what:
            return 2, what
        what = rule1_violation(scan, cmd)
        if what:
            return 1, what
    except Exception as e:  # noqa: BLE001 — a judgement bug must not open the gate
        return 1, f"guard internal error ({type(e).__name__}: {e}); failing closed"
    return None


class BadInput(Exception):
    """The hook input is not the PreToolUse JSON this guard judges."""


def _read_payload(text: str) -> tuple[str, str]:
    """(command, cwd) from Claude Code's PreToolUse JSON; BadInput on any other shape."""
    try:
        payload = json.loads(text)
    except ValueError as e:
        raise BadInput(f"not JSON ({type(e).__name__})") from e
    if not isinstance(payload, dict):
        raise BadInput(f"a JSON {type(payload).__name__}, not an object")
    ti = payload.get("tool_input")
    if not isinstance(ti, dict):
        raise BadInput("tool_input is missing or not an object")
    cmd = ti.get("command")
    if not isinstance(cmd, str):
        raise BadInput("tool_input.command is missing or not a string")
    cwd = payload.get("cwd")
    if cwd is None:
        cwd = os.getcwd()
    if not isinstance(cwd, str) or not cwd:
        raise BadInput("cwd is not a non-empty string")
    return cmd, os.path.realpath(cwd)


def main() -> int:
    """Exit 0 (allow) or 2 (block, one-line reason on stderr). Malformed input and any internal
    error FAIL CLOSED (operator ruling 2026-11-04, item 3): Claude Code treats exit 1 as
    non-blocking, so an uncaught exception would have let the command run."""
    try:
        return _judge(*_read_payload(sys.stdin.read()))
    except BadInput as e:
        print(f"BLOCKED by guard_bash_exfil: malformed hook input ({e}); failing closed.",
              file=sys.stderr)
    except Exception as e:  # noqa: BLE001 — any guard bug must block, never allow
        print(f"BLOCKED by guard_bash_exfil: guard error ({type(e).__name__}); failing closed.",
              file=sys.stderr)
    return 2


def _judge(cmd: str, cwd: str) -> int:
    if not cmd.strip():
        return 0
    found = violation(cmd, cwd)
    if found and found[0] == 1:
        conf = load_conf()
        name, url = conf.get("ALLOWED_REMOTE_NAME", "origin"), conf.get("ALLOWED_REMOTE_URL", "?")
        prefixes = "|".join(conf.get("ALLOWED_BRANCH_PREFIXES", "").split()) or "?"
        print(f"BLOCKED by guard_bash_exfil: claude-infra may leave this MacBook only by "
              f"`git push [-u] {name} <{prefixes}><name>` to {url} (never "
              f"{conf.get('DEFAULT_BRANCH', 'main')}, which lands by pull request), alone, "
              f"from its primary checkout, with the pinned pre-push gate installed. Remote "
              f"changes, gh repo create/edit, gh api writes, gate installs and changes to the "
              f"guard's own files are operator-only via `!` (operator rulings 2026-11-03). "
              f"Detected: {found[1]}.", file=sys.stderr)
        return 2
    if found or TOKENS.search(cmd):
        detail = found[1] if found else "a credential-store path"
        print("BLOCKED by guard_bash_exfil: the command reads a credential store (Keychain, gh "
              "token, ~/.claude credentials, ~/.claude.json, globus, rclone, netrc, aws or "
              "docker), or copies, archives or sends a Claude transcript store (projects/, "
              "history.jsonl, sessions/, handoffs/ …) out of ~/.claude; local reads of "
              "transcripts are fine. Mandate 2026-11-03: secrets and Claude account information "
              "never leave this MacBook. Ask the operator to run it with `!` if it is genuinely "
              f"needed. Detected: {detail}.", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
