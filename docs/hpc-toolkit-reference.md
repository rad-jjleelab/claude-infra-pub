# hpc-toolkit reference

Project-agnostic shell + sbatch substrate for the Pattern A′ HPC-driven CI
workflow first proven out in `analytic_signal_sst`. Reusable across sibling
projects (the four `brainsmash*` repos and any future cohort).

Specification anchor:
`~/PycharmProjects/analytic_signal_sst/specs/infrastructure/SPEC_development_workflow.md`
(Pattern A′ — trunk-based with required HPC-CI status, 2026-05-25).

## ⛔ DEPRECATED: Mac-to-cluster code push (2026-12-18; removal 2027-01-08)

**Operator rulings.** 2026-12-16: pushing code from the operator's Mac to the clusters'
bare git repos is insecure and deprecated; the clusters must pull code from GitHub
instead. 2026-12-18: every Mac-to-HPC code-push path is deprecated with a clear warning,
and **removed from every codebase on 2027-01-08**.

**Replacement:** `hpc/ci_from_github.sh` (idif2026 PR #209), run on a cluster login node
as `idif2026-ci <PR|branch>`. The cluster pulls the PR or branch from GitHub; the Mac
pushes nothing to CHPC or RIS.

| Deprecated (`hpc-toolkit/bin/` → `<project>/hpc/`) | What it did |
|---|---|
| `ci_pr.sh` | pushed the PR sha to the cluster bare repo, then submitted CI |
| `push.sh`, `lib_push.sh` | `git push` source to the `chpc`/`ris` bares, rsync config dotfolders |
| `setup_remotes.sh` | created the cluster bare repos + post-receive checkout, added the local `chpc`/`ris` remotes |
| `fanout_main.sh`, `fanout_guard.sh`, `install_fanout_launchd.sh` | post-merge mirror of `main` to the bares, its live-campaign guard, its launchd agent |
| `stage_slurm_src.sh` | rsync of a `git archive` source tree to `/scratch` |

**Not deprecated** (the ruling covers code pushes only): job submission, status checks and
result fetching over ssh — `submit.sh`, `status.sh`, `fetch.sh`, `wait_and_fetch.sh`, the
nightly/monthly triggers.

**What happens until the removal date.** Each deprecated script prints a warning to stderr
as its first action, then runs as before. `bin/worktree-pr.sh`, `bin/worktree-merge-pr.sh`,
`bin/worktree-land.sh` and `hooks/pre-push` print the same warning before running one (their
output often goes to a log file, where the script's own warning would be unseen). The wording
and the date live in one place: `hpc-toolkit/bin/lib_deprecation.sh`.

**Installers.** `install.sh` and `hpc-toolkit-sync.sh` warn whenever they install a
deprecated script; from 2027-01-08 they skip it (sync `--only <deprecated>` exits 1) and say
when a project still carries an old copy, which must then be deleted downstream.
`upgrade-existing.sh` no longer flags a missing `ci_pr.sh`/`push.sh`, and from 2027-01-08
flags a present one.

**Dated check.** `tests/test_hpc_code_push_removal_date.sh` reports the days left; from
2027-01-08 it fails while any deprecated script remains in `hpc-toolkit/bin/`. The removal PR
deletes the scripts, their call sites, `lib/intrinsic_couplings.conf`'s `ci_pr.sh`/`push.sh`
group, and the sections below that describe them.

## What this toolkit is

The `hpc/` and `hooks/` directories that landed in
`analytic_signal_sst` between commits `b0bc33e3` (Phase 0:
`hpc/project.conf` extraction, PR #60, 2026-05-29) and the Phase 1
extraction encode a particular CI topology:

```
MacBook → git push origin   → GitHub (Statuses API as CI signal)
MacBook → git push chpc/ris → bare repo + post-receive checkout on cluster
hooks/pre-push  →  nohup hpc/ci_pr.sh <branch> --sha=<sha> --await-origin --origin-was=<old> &
hpc/ci_pr.sh    →  bind sha to origin + push THAT sha to cluster + submit + post pending status
hpc/ci_pr.sbatch → build CI_SHA (shared checkout, or a per-job worktree if it is elsewhere)
                   + conda env + run TEST_CMD + recheck identity + post terminal status
```

The substrate is project-agnostic IF the per-project values (project
name, conda env, default branch, repo, test command, …) come from a
single config file (`hpc/project.conf`). Phase 0 of the rollout
extracted those values; Phase 1 extracts the substrate itself into
`~/.claude/hpc-toolkit/`.

## Layout

```
~/.claude/hpc-toolkit/
├── bin/                       — copied verbatim into <project>/hpc/
│   ├── push.sh                — DEPRECATED (code push; removal 2027-01-08)
│   ├── submit.sh
│   ├── config.sh              — sources hpc/project.conf
│   ├── queue_depth.sh
│   ├── fetch.sh
│   ├── fanout_main.sh         — DEPRECATED (code push; removal 2027-01-08)
│   ├── ci_pr.sh               — DEPRECATED (code push; removal 2027-01-08)
│   ├── ci_pr.sbatch.template  — installed as hpc/ci_pr.sbatch
│   ├── ci_pr_gpu.sbatch.template
│   ├── post_pr_status.py
│   ├── setup_remotes.sh       — DEPRECATED (code push; removal 2027-01-08)
│   ├── lib_deprecation.sh     — the code-push deprecation notice, date and install gate;
│   │                            in bin/ (not lib/) so installed scripts can source it
│   └── install_gh_pat.sh
├── lib/                       — toolkit-side only, NEVER copied into a project
│   ├── toolkit_marker.sh      — parses hpc/.hpc_toolkit_version (sync + doctor)
│   └── intrinsic_couplings.conf — bin/ files the sync's --only must move together
├── hooks/                     — copied into <project>/hooks/
│   ├── pre-commit             — minimal: black, ruff, gitleaks
│   └── pre-push               — minimal: differential pytest + Pattern A′ auto-fire
├── templates/
│   ├── project.conf.template  — rendered into <project>/hpc/project.conf
│   └── PULL_REQUEST_TEMPLATE.md
├── install.sh                 — initializer (see § Install)
└── hpc-toolkit-sync.sh        — refresh installed projects (see § Sync)
```

Per-project state is partitioned into:

| Path                            | Provenance              | Sync behavior                     |
|---------------------------------|-------------------------|-----------------------------------|
| `<project>/hpc/*.sh`, `*.sbatch`, `*.py` | Toolkit                  | Overwritten by sync               |
| `<project>/hpc/project.conf`    | Project (operator-edit) | Never touched by sync             |
| `<project>/hpc/ci_pr_extras.sh` | Project (optional hook) | Never touched by sync             |
| `<project>/hpc/sync_manifest.conf` | Project                  | Never touched by sync             |
| `<project>/hooks/*`             | Toolkit baseline        | Never touched by sync (tailorable) |
| `<project>/.github/PULL_REQUEST_TEMPLATE.md` | Toolkit baseline | Synced only if currently byte-identical to toolkit version |

## Distribution model — copy, not symlink

Each project carries **real files** at `<project>/hpc/`, not symlinks
to `~/.claude/hpc-toolkit/`. CHPC's bare-repo + post-receive checkout
puts `hpc/` onto CHPC during `git push`; `~/.claude/` doesn't exist on
CHPC. The installer copies; `hpc-toolkit-sync.sh` re-copies when the
toolkit updates.

## `project.conf` schema

The per-project source-of-truth file. Bash key=value format, every
value uses `${VAR:-default}` so env-var overrides win at the call site.

| Variable                    | Required | Purpose                                                                                        |
|-----------------------------|----------|------------------------------------------------------------------------------------------------|
| `PROJECT_NAME`              | yes      | Git repo dirname; also the suffix `push.sh --project` matches against.                         |
| `PROJECT_RELPATH`           | no       | Path under `PycharmProjects/` on the clusters for nested projects (e.g. `dynesty/vat2026`). Empty ⇒ `PROJECT_NAME`. Read by `submit.sh`, `fetch.sh`, `verify_code_version.sh`. Added 2026-10-24. |
| `CONDA_ENV`                 | yes      | Base conda env name. Hooks combine this with worktree-suffix for cloned-env names.              |
| `DEFAULT_BRANCH`            | yes      | Branch `push.sh`, `fanout_main.sh`, `pre-push` diff against. Usually `main`.                    |
| `DOTFOLDER`                 | yes      | Per-project state dir under `$HOME`. Used for `push.sh` and `fanout_main.sh` locks + logs.      |
| `PYTHON_PKG`                | yes      | Importable top-level Python package. Default: `PROJECT_NAME` with `-` → `_`.                    |
| `GH_REPO`                   | yes      | `<owner>/<repo>` form. Posted by `post_pr_status.py`. Must match `origin`.                      |
| `SINGLE_CLUSTER`            | no       | `chpc` or `ris` — disables `ci_pr.sh` queue-depth load balancing. Empty enables both.           |
| `BRANCH_PROTECTION_CONTEXT` | no       | Status context posted by `ci_pr.sbatch`. Default `hpc-ci`.                                      |
| `TEST_CMD`                  | yes      | Pytest invocation `ci_pr.sbatch` runs as the CPU shard. e.g. `pytest -m "unit" -q`.             |
| `TEST_CMD_GPU`              | no       | GPU-shard pytest. Empty disables the shard.                                                     |
| `FANOUT_REMOTES`            | no       | Space-separated remotes for `fanout_main.sh`. Default `chpc ris sandbox`.                       |

Override semantics: `FANOUT_REMOTES=chpc bash hpc/fanout_main.sh` wins
over the project.conf value because the env var is set before
`config.sh` sources `project.conf`.

## Site file (`site.conf`): the operator's values, outside the repo (2026-12-20)

Cluster account, login nodes, filesystem roots, SLURM accounts and partitions, Globus
collections and the sensitive-path patterns are **site values**. `hpc/config.sh` reads them
from a site file and has **no defaults**. A value a command needs, if unset, stops it with
`ERROR: <NAME> is not set. Define it in <file>`.

- **Location:** `$CLAUDE_INFRA_SITE_CONF`, else `~/.config/claude-infra/site.conf`.
- **Format:** a sourced bash fragment of `KEY="value"` lines. Write `KEY="${KEY:-value}"`
  where a per-shell env var should still override the value (`CHPC_LOGIN_CANDIDATES`,
  `GLOBUS_ENDPOINT_*`).
- **Template:** `hpc-toolkit/templates/site.conf.example`. It lists every key with example
  values; `tests/fixtures/site.conf` is the tests' copy.
- **Where it must exist:** every host that sources `hpc/config.sh`. That means the
  workstation **and each cluster**, because sbatch jobs source it too. Each cluster pulls the
  private overlay repository from GitHub and links the file into place. Nothing is pushed
  from the Mac.
- **Privacy:** the real file names the operator's account, hosts and storage layout. It
  lives in the private overlay and is never committed to a project or to this toolkit.

| Keys | Used by |
|---|---|
| `HPC_USER` | `REMOTE=<user>@<host>`, the login-node probe, `queue_depth.sh` |
| `CHPC_LOGIN_CANDIDATES`, `CHPC_FS_SIGNATURE`, `CHPC_FQDN_GLOBS`, `CHPC_SSH_HOST_GLOBS`, `CHPC_SCRATCH`, `CHPC_SLURM_ACCOUNT`, `CHPC_PARTITION_{CPU,GPU,SHORT}`, `CHPC_CONDA_PREFIX`; optional `CHPC_CEPH_DATA_ROOT`, `CHPC_PRECOMPUTE_STAGING_DIR` | the `chpc` target |
| `RIS_LOGIN_HOST`, `RIS_FS_SIGNATURE`, `RIS_FQDN_GLOBS`, `RIS_SSH_HOST_GLOBS`, `RIS_SCRATCH`, `RIS_SLURM_ACCOUNT`, `RIS_PARTITION_{CPU,GPU,SHORT}`, `RIS_CONDA_PREFIX`, `RIS_CONTAINER_{IMAGE,MOUNTS}`; optional `RIS_CEPH_DATA_ROOT`, `RIS_PRECOMPUTE_STAGING_DIR` | the `ris` target |
| `GLOBUS_ENDPOINT_{CHPC,RIS,MACBOOK}`, `GLOBUS_PATH_{CHPC,RIS,MACBOOK}` (optional) | `globus_sync.sh` |
| `SENSITIVE_PATTERNS` | `check_sensitive_paths.py` (plus this machine's home directory) |
| `SENSITIVE_PATTERNS`, `SENSITIVE_PATTERNS_*` (also in `projects/<project>/site.conf`) | `check_pub_repo.py` (literal substrings; reported as `site:<KEY>#i`, never printed) |

Moving the values out did not change behaviour. With the operator's values in a site file,
`config.sh` resolves the same 25 variables for both targets as the version with hard-coded
values, and `ssh_breaker.sh` classifies hosts the same way (verified 2026-12-20).
**Upgrading a project:** after `hpc-toolkit-sync.sh` installs this `config.sh`, the project's
HPC commands fail until the site file exists on that host and on each cluster.

## Public-repository scanner: `check_pub_repo.py` (2026-12-22)

Built once here and installed into every repository that is published (operator rulings
pmod-infra P-7 and pvc-infra P-5, 2026-12-22: "Once in hpc-toolkit"). Contract: idif2026
`SPEC_idif2026_pub` AC 4.1 (hooks) and AC 4.2 (snapshot report); pmod-infra P4.1/P4.2 and
pvc-infra 2.1 are the same check. Standard library only, Python 3.7+.

**What it flags, in paths and content:** `subject-code` (108 followed by three digits, bare or
with `sub-`), `session-date` (`ses-` and eight digits), `cohort[i]` (the project's regexes),
`user-home` (`/Users/<name>`, `/home/<name>`, `C:\Users\<name>`), `noreply-other` (a GitHub
noreply address not in the allowed list), and `site:<KEY>#i` (each literal of every
`SENSITIVE_PATTERNS*` key in the real site files). Push mode also scans commit messages and
flags author or committer addresses that are not allowed noreply addresses (`author-email`).

**Never prints what it matched.** A hit names the pattern, the path (the match masked as
`«pattern»`) and the line, so its output can enter a Claude session.

**Site patterns.** Read only from `~/.config/claude-infra/site.conf` and
`~/.config/claude-infra/projects/<PUB_SCAN_SITE_PROJECT or PROJECT_NAME>/site.conf`
(`PUB_SCAN_SITE_CONF` / `PUB_SCAN_PROJECT_SITE_CONF` name other real files). It ignores
`CLAUDE_INFRA_SITE_CONF` on purpose: test suites point that at fixtures, and a scanner fed
fixture patterns passes vacuously. The files are read in that order without being executed;
`${VAR}`, `${VAR:-default}` and `$VAR` expand as `config.sh` would, so a key composed of other
keys works, and any other shell in a `SENSITIVE_PATTERNS*` value is exit 2. Every run prints one separate line,
`site patterns: N applied (<files>)` or `site patterns: unmeasured (<reason>)`. Without the
overlay the built-in patterns still run, so seats with no overlay are gated too.

| Mode | Use | Scans |
|---|---|---|
| `--staged` | `hooks/pre-commit` | staged paths and blobs |
| `--push <remote>` (refs on stdin) | `hooks/pre-push` | every commit not on `<remote>`: changed paths and blobs, messages, identities |
| `--report [--rev REV \| --dir PATH] [--json OUT]` | AC 4.2 | a whole tree or directory: per-pattern hit counts over paths and content, binaries and other unscanned files, excluded paths |

Exit codes: **0** clean, **1** hits, **2** could not run. The hooks fail closed on 1 and 2.
Binaries (a NUL in the first 8000 bytes) are listed, not scanned; symlink targets are scanned
(a committed `CLAUDE.local.md` link to `/Users/<name>/…` is a `user-home` hit).

**Per-project keys** (`hpc/project.conf`; an exported variable wins). claude-infra is published,
so neither the toolkit nor its tests carry site values; a project's own keys are public values.

| Key | Meaning |
|---|---|
| `PUB_SCAN=1` | the toolkit hooks run the scanner |
| `PUB_SCAN_ALLOWED_AUTHORS` | accepted noreply addresses (unset: every noreply address is a hit) |
| `PUB_SCAN_COHORT_PATTERNS` | regexes for other cohorts' codes |
| `PUB_SCAN_EXCLUDE` | globs skipped entirely (`dir/` = subtree); always counted |
| `PUB_SCAN_ALLOWED_HOMES` | names allowed after `/Users/` or `/home/` (`Shared` always) |
| `PUB_SCAN_SITE_PROJECT` | overlay `projects/<name>/` (default `PROJECT_NAME`) |
| `PUB_SCAN_MAX_BYTES` | larger files are listed as not scanned (default 50000000) |

**Installing into a project.** The script arrives as `hpc/check_pub_repo.py` with any sync.
For a project whose `hpc/` is hand-ported, copy just this file:
`~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <project> --only check_pub_repo.py`. Then add the
`PUB_SCAN*` keys to `hpc/project.conf`. A project on the toolkit's stock hooks gets the hook
blocks with `--force-hooks`; a project with its own hooks ports the two `PUB_SCAN` blocks
from `hpc-toolkit/hooks/pre-commit` and `pre-push` (pre-push passes its buffered stdin ref
lines and `$1`). Tests: `tests/test_check_pub_repo.py`.

## Install (`install.sh`)

```bash
~/.claude/hpc-toolkit/install.sh <project-path> --gh-repo <owner/repo> \
    [--conda-env <name>] [--single-cluster chpc|ris] \
    [--default-branch <name>] [--python-pkg <name>] \
    [--dotfolder <path>] [--test-cmd <cmd>] [--dry-run]
```

Refuses if `<project-path>/hpc/` already exists (use `hpc-toolkit-sync.sh`
to update an existing install). With `--dry-run`, prints `WOULD: ...`
lines and exits 0 without mutating.

Defaults derived from the basename of `<project-path>`:
- `PROJECT_NAME` = basename
- `CONDA_ENV`    = basename (override with `--conda-env`)
- `PYTHON_PKG`   = basename with `-` → `_` (override with `--python-pkg`)
- `DOTFOLDER`    = literal `${HOME}/.${PROJECT_NAME}` — rendered verbatim
  into `project.conf` so the file stays portable across hosts
  (MacBook `~/...` vs CHPC `/home/<user>/...`). An explicit
  `--dotfolder /abs/path` is written verbatim as the operator's choice.
- `TEST_CMD`     = `pytest -q --timeout=300`
- `DEFAULT_BRANCH` = `main`
- `FANOUT_REMOTES` = `"chpc"` if `--single-cluster=chpc`, else `"chpc ris sandbox"`

`--gh-repo` is **required** — there is no sensible default.

Example brainsmash install:

```bash
~/.claude/hpc-toolkit/install.sh \
    ~/PycharmProjects/brainsmash-analysis \
    --gh-repo jjleewustledu/brainsmash-analysis \
    --conda-env brainsmash-analysis \
    --single-cluster chpc
```

After install, follow the printed next-steps:

1. Author `hpc/sync_manifest.conf` (no toolkit-shipped manifest; the
   canonical example is `analytic_signal_sst`'s).
2. `bash hpc/setup_remotes.sh` — wire bare repos and the per-target
   `chpc`/`ris` remotes.
3. Install hooks (`scripts/install_hooks.sh` if the project has one;
   otherwise `git config core.hooksPath "$PWD/hooks"`).
4. `pbpaste | bash hpc/install_gh_pat.sh` — push the GitHub PAT to
   each cluster's `gh` config.
5. After the first green `hpc-ci`, lock the branch (non-strict — `strict=false` is mandatory;
   see `SPEC_development_workflow.md` §6.2):
   ```bash
   gh api -X PUT repos/<GH_REPO>/branches/<DEFAULT_BRANCH>/protection \
     -F required_status_checks[contexts][]=hpc-ci \
     -F required_status_checks[strict]=false \
     -F required_linear_history=true \
     -F enforce_admins=false \
     -F required_pull_request_reviews[required_approving_review_count]=0
   ```

## Sync (`hpc-toolkit-sync.sh`)

```bash
~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <project-path> [--dry-run] [--only a.sh,b.sh] [--force-hooks] [--override-fork]
```

Re-copies updated toolkit `bin/*` into `<project>/hpc/*` (regular files only: a
directory such as an ignored `bin/__pycache__` is skipped and reported as
`skipped:`, where it used to make `cp` fail and the sync exit 1). Leaves
`project.conf`, `ci_pr_extras.sh`, `sync_manifest.conf`, hooks, and
operator-tailored PR templates alone. Prints a one-line diff stat
(`+adds/-dels`) per file so the operator can see the size of each
update before accepting.

With `--dry-run`: prints `WOULD: cp <src> <dst>` lines.
With `--force-hooks`: also overwrites `<project>/hooks/*` from the
toolkit baseline (opt-in — only safe when the project's hooks ARE the
toolkit baseline; otherwise diff manually first).

Hook updates are normally out of band — diff `~/.claude/hpc-toolkit/hooks/`
against `<project>/hooks/` by hand, since hooks are typically
project-tailored. `--force-hooks` is the escape hatch for projects on
the toolkit-stock hook set.

With `--only a.sh,b.sh`: copies **only** the named `bin/` files (no hooks,
no PR template). This is the safe way to roll a single fix into a project
whose other `hpc/` files have diverged from the toolkit; a full sync
overwrites them (see the warning at the top of `hpc-toolkit-sync.sh`).
`--only` cannot split a group the toolkit itself couples
(`hpc-toolkit/lib/intrinsic_couplings.conf`; see *Coupled files* below): that is
refused like half a marker `coupled=` group, whatever the project's marker says.

Exit codes: `0` synced · `1` usage error · `2` **refused** by the pre-flight
below (nothing copied; a `--dry-run` lists the refusals, still prints what it
would copy, and exits `2`).

### Provenance marker — `hpc/.hpc_toolkit_version` (2026-11-02)

The sync and the SessionStart doctor read this file through one parser,
`hpc-toolkit/lib/toolkit_marker.sh` (not under `bin/`, so never copied into a
project). It states which `hpc/` files the toolkit owns. Two formats:

* **legacy** — one bare version line, written by `install.sh` and by a full
  sync. Means `mode=toolkit`.
* **key=value** — required for any hand-ported or partly forked tree:

```
mode=hand-ported                       # or: toolkit
port_origin=analytic_signal_sst@5c50b58 2026-05-28
reconciled_against=2026.10.26.1        # last toolkit release compared file by file
reconciled_on=2026-11-02
file.verify_drift.sh=toolkit@2026.10.26.1:<sha256>   # byte-identical to that release
file.ci_pr.sh=forked upstream=asst+tk                # hand-maintained; never overwrite
file.ssh_breaker.sh=declined                         # deliberately absent
coupled=lib_push.sh,push.sh            # sync together or not at all
hooks=forked                           # or: toolkit
```

Keys are `hpc/` names (a `job.sbatch.template` is tracked as `job.sbatch`).
Unknown keys or modes make the marker **invalid**, and an invalid marker is
refused, never guessed at.

| Situation | Sync | Doctor |
|---|---|---|
| marker absent | full sync / `--force-hooks` refused; `--only` of an existing file refused | ⚠️ provenance unknown, do not full-sync |
| `mode=toolkit` | as before; full sync re-stamps | ⚠️ when behind the toolkit |
| `mode=hand-ported` | full sync refused; `--only` allowed for `toolkit@` and brand-new files, refused for `forked`/`declined`/untracked existing files and for half a `coupled=` group; `--force-hooks` refused unless `hooks=toolkit` | ℹ️ reconciled-against line, never a sync hint |
| a `toolkit@<ver>:<sha>` file edited locally | — | ⚠️ edited since synced: mark it forked or re-sync it |
| marker unparseable | everything refused | ⚠️ |
| uncommitted changes under `hpc/` or `hooks/` | refused (git could not restore them) | — |

`--override-fork` lifts the marker refusals (absent, hand-ported, forked,
declined, untracked, coupled, hooks) and the intrinsic-coupling refusal. It never
lifts the unparseable-marker, dirty-tree or missing-`intrinsic_couplings.conf`
refusals, and an override full sync does **not** re-stamp a
protected marker: update its `file.*` entries by hand. A hand-ported `--only`
copy records `file.<name>=toolkit@<ver>:<sha256>` itself.

## CHPC login-node selection — never the round-robin alias

`<chpc login alias>` round-robins login01 (`<chpc node 1>`) and login02
(`<chpc node 2>`), and CHPC often fails to mount `/scratch` on one of them while
ssh to it still works. A push or `sbatch` that lands there fails with
`does not appear to be a git repository` (vat2026 hpc-ci, 2026-10-26). So:

| Piece | Behavior |
|---|---|
| `bin/lib_chpc_login.sh` | `resolve_chpc_login_host`: first of `CHPC_LOGIN_CANDIDATES` (<chpc node 1>, then <chpc node 2>) that answers ssh **and** has `CHPC_SCRATCH_PROBE_PATH`; none → warn, fall back to <chpc node 1>. `CHPC_LOGIN_HOST` pins a node verbatim; `CHPC_LOGIN_EXCLUDE` censors one |
| `bin/config.sh` (chpc) | `REMOTE_HOST` from the resolver; `CHPC_SCRATCH_PROBE_PATH` defaults to `${HPC_PROJECTS}` (set it empty to skip the `/scratch` check) |
| `bin/lib_remote_url.sh` | `with_resolved_remote <remote> cmd…` runs a git command against the resolved node via a one-command `url.<new>.insteadOf`; `.git/config` is never edited. `push.sh` and `fanout_main.sh` wrap their CHPC legs with it |
| local `chpc` remote | `<user>@<chpc login node>:…` (what `setup_remotes.sh` derives from `REMOTE_HOST`), so tools outside the toolkit still avoid the alias |

Projects with diverged `hpc/` take this with
`hpc-toolkit-sync.sh <project> --only lib_chpc_login.sh,lib_remote_url.sh` plus a
hand edit of the `chpc)` branch of their `config.sh` (copy the toolkit's). Tests:
claude-infra `tests/test_chpc_login_resolver.sh` (fake `ssh`, no network).

## Day-to-day operator workflow

| Situation                                    | Command                                                          |
|----------------------------------------------|------------------------------------------------------------------|
| First-time install                           | `~/.claude/hpc-toolkit/install.sh <project> --gh-repo ... [...]` |
| Toolkit bugfix in `bin/` lands               | `bash ~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <project>`       |
| Toolkit hook update + project uses stock hooks | `bash ~/.claude/hpc-toolkit/hpc-toolkit-sync.sh <project> --force-hooks` |
| Preview without writes                       | append `--dry-run`                                               |
| First-time branch protection (after first green hpc-ci) | `gh api -X PUT repos/<GH_REPO>/branches/<DEFAULT_BRANCH>/protection ...` (see Install step 5) |
| Cluster-side PAT install (per-repo, per-cluster) | SSH to cluster: `pbpaste \| bash hpc/install_gh_pat.sh`         |

## Per-project profiles (as of Phase 4)

| Project                       | `DEFAULT_BRANCH` | `SINGLE_CLUSTER` | Notes                                  |
|-------------------------------|------------------|------------------|----------------------------------------|
| `analytic_signal_sst`         | `main`           | (both)           | Toolkit's birthplace; canonical reference. |
| `brainsmash-analysis`         | `main`           | `chpc`           | PR #1.                                 |
| `brainsmash-adapter`          | `main`           | `chpc`           | PR #1. (Renamed from `master` → `main` 2026-05-30, post-Phase-3.) |
| `brainsmash-inference`        | `main`           | `chpc`           | PR #1. (Renamed from `master` → `main` 2026-05-30, post-Phase-3.) |
| `brainsmash` (fork of murraylab) | `master`     | `chpc`           | PR #2. Retains `master` for consistency with the murraylab ancestor. Carries `upstream` → `murraylab/brainsmash`; hpc-ci scopes to the jjleewustledu fork. |

The brainsmash family is uniform except for the fork:
`brainsmash{-analysis,-adapter,-inference}` use `main`; the
`brainsmash` fork retains `master` to track its murraylab
ancestor. `install.sh` defaults `DEFAULT_BRANCH=main`, so only
the fork requires `--default-branch master`. The Phase 3 PRs for
adapter and inference were installed when those repos still used
`master`; their `hpc/project.conf` may still carry
`DEFAULT_BRANCH=master`. Update in-place via direct edit (then
commit the change to the open PR) before the next CI run.

## Project-specific extras: `hpc/ci_pr_extras.sh`

The toolkit's `ci_pr.sbatch` runs a single `bash -c "$TEST_CMD"` against
the project's pytest. Some projects need additional gates — entropy
scanners, manifest validation, math-docstring linters, etc. The hook
point:

```bash
# In ci_pr.sbatch, near the end of the test phase:
if [ -f "${PROJECT_ROOT}/hpc/ci_pr_extras.sh" ]; then
    . "${PROJECT_ROOT}/hpc/ci_pr_extras.sh"
fi
```

If the file exists, it is sourced. Its exit code factors into the
overall verdict and shows up in the posted status. The project owns
this file; the toolkit never overwrites it.

Example (sketch — what `analytic_signal_sst` would carve from its
existing `ci_pr.sbatch` lines 138 + 208 in Phase 2-style refactor):

```bash
# hpc/ci_pr_extras.sh
set -e
python tools/lint_math_docstrings.py src/
python -c "
from analytic_signal_sst.entropy_scanner import scan_file
# ...
"
python -c "
from analytic_signal_sst.provenance.manifest import validate_manifest
# ...
"
```

## Pattern A′ contract this toolkit implements

- CI runs on CHPC tier1_cpu (primary) + RIS general-cpu (secondary)
  via SLURM. No GitHub Actions runner minutes.
- `bash hpc/ci_pr.sh <branch>` binds the status sha to a commit `origin`
  holds (see *`ci_pr.sh` flags and origin binding* below), load-balances by
  queue depth, pushes the branch to the chosen cluster's bare repo, submits
  the sbatch, and posts pending status. It **never pushes `origin` itself**
  (since 2026.11.03; it used to, without `SKIP_HPC_CI`).
- The sbatch's epilog posts the terminal status to the same `hpc-ci`
  context.
- Branch protection on `main` requires the `hpc-ci` context (set up
  with the `gh api` command in step 5 above).
- The `hooks/pre-push` auto-fire (toolkit version) handles
  feature/fix/experiment/chore branches with `--sha=<local sha> --await-origin
  --origin-was=<remote sha>` and `CI_PR_AWAIT_PUSH_PID=$PPID`; opt-out via `SKIP_HPC_CI=1`.

### `ci_pr.sh` flags and origin binding (2026.11.03)

Operator ruling R1 (2026-11-02, *"Fork now, rejoin later"*) promoted idif2026's
guards into the toolkit. The `hpc-ci` status is posted against `TARGET_SHA`, so
the job must build exactly `TARGET_SHA`, and `TARGET_SHA` must be a commit `origin`
holds; otherwise CI builds one commit and greens another (a false green that branch
protection admits). Three layers enforce it:

1. **Binding** (`ci_pr.sh`): `TARGET_SHA` is resolved from `origin`, or awaited on
   `origin` (table below).
2. **Pinned delivery** (fix round 1, 2026-11-03): `ci_pr.sh` calls
   `push.sh --integration-test <branch> --integration-sha <TARGET_SHA>`, and push.sh
   pushes the refspec `<TARGET_SHA>:refs/heads/<branch>` (`lib_push.sh::build_push_refspec`).
   It does not push the branch ref, which is re-resolved at push time. A commit or
   amend made while the gate waits for `origin` therefore cannot be built under
   `TARGET_SHA`'s status. The first cut re-read the local tip *before* the wait and
   pushed the branch by name, so a mid-wait commit was built and `TARGET_SHA` was
   greened.
3. **Build identity** (`ci_pr.sbatch`, `ci_pr_gpu.sbatch`; one block, byte-identical in
   both, enforced by test). The cluster's deploy checkout is shared, and every branch
   push to the cluster resets it (post-receive `reset --hard`).
   - **At start** (fix round 2, 2026-11-03): if `HEAD` ≠ `CI_SHA`, the job builds
     `CI_SHA` in a per-job detached worktree, `<projects>/ci_runs/<project>_<kind>_<jobid>`
     (asst's `_ci_prolog.sh` model), removed on exit. It fetches the sha from the bare
     repo beside the checkout if the checkout lacks it. Only a sha it still cannot
     materialise is **could not run** (`state=error`, exit 2). In an isolated build
     the shared env's editable install is left alone: the tree under test goes first on
     `PYTHONPATH` (`src/` layout-aware), and `ci_pr_presetup.sh`, `docs_only.sh` and
     `ci_pr_extras.sh` are read from the tree under test.
   - **`project.conf` in an isolated build** (fix round 3, 2026-11-03): when `CI_SHA`
     carries `hpc/project.conf`, every value the job uses comes from it: `TEST_CMD`,
     `TEST_CMD_GPU`, `CONDA_ENV`, `PYTHON_PKG`, `DEFAULT_BRANCH` and the status
     context (`BRANCH_PROTECTION_CONTEXT`, `GPU_CONTEXT`). Round 2 merely re-sourced
     it, which did nothing: `config.sh` had already sourced the shared checkout's copy,
     and project.conf assigns `VAR="${VAR:-default}"`, so the other branch's
     `TEST_CMD` ran and its verdict was posted on `CI_SHA`. The job now unsets every key
     either copy assigns, then sources the tree's copy. The exception is a name
     **exported into the job** (recorded before `config.sh` runs, in the byte-identical
     `ci-build-identity: env` block), which still wins, as project.conf documents.
     Host infrastructure from `config.sh` (conda prefix, cluster) stays the
     checkout's. If `CI_SHA` has no `hpc/project.conf` (an untracked `hpc/`), the
     checkout's copy is the only one, and the job says so (`conf:` line). Round 1 errored here instead, which **wedged** the gate: a re-run
     for the same sha is a no-op cluster push, which fires no post-receive, so the
     checkout never came back.
   - **At end**: `HEAD` of the tree under test is re-read before the terminal post. If
     the shared checkout moved during the tests, the verdict is void: `state=error`
     "checkout moved mid-job", exit 2. A re-run recovers, because the checkout is no
     longer at `CI_SHA`, so the re-run isolates. Not detected: a move that returns to
     `CI_SHA` before the job ends (A→B→A). Only an always-isolated build (R2, as
     idif2026 and asst do) closes that.
   - `~/.local/bin` is put on `PATH` before **every** status post, including the ones
     that fire before conda. `post_pr_status.py` exits **3** when `gh` is not on `PATH`,
     and the sbatch says the post was not made.

**Coupled files: sync together, or not at all.** A `ci_pr.sh` that passes
`--integration-sha` needs a `push.sh` that accepts it. The toolkit declares its own
couplings in `hpc-toolkit/lib/intrinsic_couplings.conf` (same `coupled=` syntax as the
marker, read by the same parser; it lives in `lib/` and is never copied into a project).
`hpc-toolkit-sync.sh --only` refuses (exit 2) any list that names part of a group,
**independent of the project's marker**. Round 2 enforced only the marker's `coupled=`
lines, and a toolkit-mode marker has none, so `--only ci_pr.sh` exited 0 and left a
`ci_pr.sh` sourcing an absent `lib_origin_bind.sh`. `--override-fork` lifts the
refusal. If the file is missing, every `--only` is refused, because "could not check"
is not "nothing coupled". The group and why each member is in it:

| Edge | Evidence |
|---|---|
| `ci_pr.sh` → `lib_origin_bind.sh` | sourced unconditionally (new in 2026.11.03) |
| `ci_pr.sh` → `push.sh` | passes `--integration-sha`, which push.sh parses only since 2026.11.03 |
| `push.sh` → `lib_push.sh` | sourced; calls `build_push_refspec` (new in 2026.11.03) |

`tests/test_ci_pr_origin_binding.sh` §23 derives these edges from the sources: the group
must be closed under `lib_*.sh` sourcing, and push.sh must parse every flag ci_pr.sh
passes it. `config.sh` (sourced, but nothing new is used), `post_pr_status.py` (same
flags) and the sbatch templates (same `CI_*` exports) are not coupled.

The full set of files involved:

| File | Why it is coupled | Synced by |
|---|---|---|
| `hpc/ci_pr.sh`, `hpc/push.sh`, `hpc/lib_push.sh`, `hpc/lib_origin_bind.sh` | binding + pinned delivery | default sync |
| `hpc/ci_pr.sbatch`, `hpc/ci_pr_gpu.sbatch` (the `*.sbatch.template`s) | build identity (start isolation, end recheck) | default sync |
| `hooks/pre-push` | passes `--sha … --await-origin --origin-was …` and `CI_PR_AWAIT_PUSH_PID`; sources `hpc/lib_origin_bind.sh` for the docs-only path | **only `--force-hooks`**, or a manual port |

Because hooks are not synced by default, `hpc-toolkit-sync.sh` prints a **⚠️ COUPLING**
warning when it installs a `ci_pr.sh` that supports `--await-origin` while the
project's `hooks/pre-push` lacks any of `--await-origin`, `--origin-was` or
`CI_PR_AWAIT_PUSH_PID`. The warning names the missing ones. `--await-origin` alone (the
idif2026 form) is not enough (fix round 3): with no push pid and no baseline, the gate
polls while the pack is still uploading, so a push slower than the window (about 30 s)
ends **NOT OBSERVED** (exit 6) and no gate fires. The sync never edits the hook itself.

| Invocation | `TARGET_SHA` | Refuses (exit 2) when | Notes |
|---|---|---|---|
| `ci_pr.sh <branch>` | `origin/<branch>` after a best-effort `git fetch` | local `<branch>` ≠ `origin/<branch>` (ahead **or** behind) | `origin/<branch>` absent → warns and binds to the local tip; the status posts 422 until you `git push origin <branch>` |
| `ci_pr.sh <branch> --sha=<sha>` | `<sha>`, normalised to 40 hex | `<sha>` is not a commit in this clone or on `origin/<branch>` (it cannot be delivered) | deliberate override; the cluster builds `<sha>` itself, not the local tip |
| `ci_pr.sh <branch> --sha=<sha> --await-origin [--origin-was=<old>]` | `<sha>` | `<sha>` definitively did not land: `origin` moved to a **different** commit, or the push is known to have finished (`CI_PR_AWAIT_PUSH_PID` exited) and `origin` still holds `<old>`. Window ran out with `origin` still at `<old>` and the push possibly still uploading → **exit 6, NOT OBSERVED**, not a refusal | the **auto-fire form**. `<old>` is `origin`'s value before the push (pre-push stdin field 4; all zeros = new branch); without it the first value `origin` reports is the baseline. With `CI_PR_AWAIT_PUSH_PID` (the hook sets `$PPID`, the pushing `git`), polling starts only after the push exits (≤ `CI_PR_AWAIT_PUSH_MAX`, 900 s), so a slow upload is not mistaken for a rejection. Then it polls `git ls-remote origin` up to `CI_PR_AWAIT_ORIGIN_TRIES` (15) × `CI_PR_AWAIT_ORIGIN_SLEEP` (2 s), each query bounded by `CI_PR_ORIGIN_TIMEOUT` (20 s). A local tip that moved on after the push is not refused: delivery is pinned |
| `--await-origin` without `--sha`; `--origin-was` without `--await-origin` or not 40-hex | — | exit 1 (argument error) | |

Exit codes: `0` submitted · `1` argument error · `2` branch/cluster-push failure
or a binding **refusal** · `3` sbatch failure · `5` binding **could not be
verified** (`origin` unreachable or timed out under `--await-origin`, or not
fetchable for a `--sha` this clone lacks) · `6` **not observed** (the await window
ran out with `origin` unchanged and the push not known to have finished). `5` and `6`
are kept apart from `2` because "could not look" and "not seen yet" are not "looked,
and it did not land". Nothing is pushed, submitted or posted on `1`, `2` (binding),
`5` or `6`.

Why the push pid (fix round 2): `git` runs pre-push *before* it uploads the pack, so a
fixed window measured upload time. A push slower than ~30 s was reported as rejected,
and no gate was ever fired for a sha that landed moments later. Measured with git
2.54: a non-fast-forward that `git` can only detect server-side ("fetch first") does
reach the hook, and `origin` then stays at field 4. That is indistinguishable from
"still uploading" until the pushing process exits. A non-fast-forward or a stale lease
that `git` detects locally never reaches the hook at all.

Every `origin` query (`ls-remote`, `fetch`) runs through `lib_origin_bind.sh::ci_bounded`,
a bash-3.2 watchdog (macOS ships no `timeout`), with `GIT_TERMINAL_PROMPT=0`. Without the
bound, a stalled ssh/https transport or a credential prompt hung the `nohup`'d auto-fire
for as long as the transport hung. A timeout counts as a failed query, which leads to exit 5.

The **docs-only fast path** in `hooks/pre-push` uses the same binding. It used to post
`hpc-ci=success` synchronously, *before* the push landed and without `--repo`, so
`post_pr_status.py` exited 2 and the hook printed only a WARNING. It now posts in the
background, after `ci_await_origin_sha` confirms the sha on `origin`, with
`--repo "$GH_REPO"` from `project.conf`. A rejected push, or an unreachable origin, posts
nothing. Log: `logs/docs_only_status_*.log`, which ends `[docs-only] done rc=<n>`.

`--sha` and `--await-origin` are a pair in `hooks/pre-push`: the hook runs
before the push lands, so `--sha` (authoritative, from the hook's stdin) dodges
the race on `origin/<branch>`, and `--await-origin` stops a rejected push from
being greened. Tests: `tests/test_ci_pr_origin_binding.sh`.

### Seat discipline guards (2026-10-26)

Origin: vat2026 adopted Pattern A′ with its primary clone on `feature/ptac-rederivation`.
Seats then committed INTO the primary three times (`git -C <primary> cherry-pick`), one seat
changed the shared `chpc` remote URL, and the primary seat wrote files into a live seat's
worktree. One cherry-pick landed after the PR's last push and missed the squash-merge. The
advisory rule ("the primary stays on main", analytic_signal_sst
`docs/engineering/multi_session_discipline.md` item 6) is now enforced in four places:

| Guard | Where | Effect | Override |
|---|---|---|---|
| `hpc/primary_branch_guard.sh` | toolkit pre-commit hook (one line; tailored project hooks must add it) | refuses a commit made in the primary clone while it is off the default branch; secondaries never refused | `ALLOW_PRIMARY_OFF_DEFAULT=1 git commit …` |
| `worktree-push.sh` | `/worktree-push` | exit 8 while the primary is off default (a new seat would inherit the stray branch as its base) | `--allow-primary-off-default` |
| `worktree-land.sh` | `/worktree-land` | `REFUSE=primary_off_default`, exit 24 (landing runs `$PRIMARY/hpc` helpers) | none; fix the primary |
| `install.sh` | adoption | refuses to install into a clone that is off the default branch | `--allow-primary-off-default` |
| `~/.claude/bin/guard_bash_seat.py` | PreToolUse hook (Bash, Edit, Write, MultiEdit, NotebookEdit), **opt-in**: active only where the operator adds it to `~/.claude/settings.json` | blocks git writes, redirects and file edits aimed at a worktree whose session lock belongs to another live session; blocks shared-config writes (`git remote add/set-url/…`, `git config` without `--worktree`) from a secondary | launch the session with `CLAUDE_SEAT_GUARD=off`, or the operator runs it with `!` |

Moving an off-default primary back (no work lost): `git switch main && git pull --ff-only
origin main` in the primary, then `git worktree add ../<repo>-<branch> <branch>` for the stray
branch, or land its PR first if `main` lacks the toolkit (vat2026 did: its `main` had no
`hooks/` or `hpc/`, so switching first would have disabled every seat's gates). Tests:
`tests/test_primary_branch_guard.sh`, `tests/test_guard_bash_seat.py`.

## Troubleshooting

| Symptom                                                          | Cause                                       | Fix                                                              |
|------------------------------------------------------------------|---------------------------------------------|------------------------------------------------------------------|
| `ERROR: <path>/hpc already exists`                               | Re-running install.sh on an installed project | Use `hpc-toolkit-sync.sh` instead                                |
| `ERROR: conda not found at .../etc/profile.d/conda.sh`           | `CONDA_PREFIX_HPC` mismatches cluster install | Check `hpc/config.sh` per-cluster stanza; verify cluster path    |
| `ERROR: --gh-repo is required`                                   | install.sh invoked without `--gh-repo`        | Supply the flag; no default exists                               |
| `[ci_pr_gpu] TEST_CMD_GPU is empty`                              | Project has no GPU shard configured           | Either set `TEST_CMD_GPU` in `project.conf`, or omit `--gpu`     |
| Pre-push complains about an unbound `PYTHON_PKG`                 | `hpc/project.conf` missing or unsourced       | Verify `hpc/project.conf` exists and the repo's hooks point to it |
| `gh api` 401 when posting status                                 | PAT expired or wrong scope                    | Regenerate PAT; `pbpaste \| bash hpc/install_gh_pat.sh`           |
| `gh api` 401 from CHPC sbatch's terminal-status post             | PAT not installed **on cluster** (per-repo)   | On the cluster: `pbpaste \| bash hpc/install_gh_pat.sh` once per project (the PAT lives in `gh`'s per-repo store; cross-project copies aren't automatic). |
| `ci_pr.sh` runs against both clusters even though SINGLE_CLUSTER is set | `_detect_hpc_target` predates SINGLE_CLUSTER (Phase 2 bug) | Fixed 2026-05-29: `config.sh::_detect_hpc_target` honors `SINGLE_CLUSTER` in step 4.5 (between sticky-pref and SSH probe) — no more need to export `HPC_TARGET=chpc`. Re-sync via `hpc-toolkit-sync.sh`. |
| `pre-commit` rejects first commit due to pre-existing unformatted files | black/ruff ran on the whole tree (Phase 2 bug) | Fixed 2026-05-29: `hooks/pre-commit` now lints **staged files only** (`git diff --cached --name-only`). Re-sync via `hpc-toolkit-sync.sh --force-hooks`. |
| `ci_pr.sh` post-pending returns HTTP 422 "No commit found for SHA" | Pending status posted **before** the origin push (Phase 2 bug) | Fixed 2026-05-29 by an in-driver `git push origin`; **superseded 2026.11.03**: that push re-entered pre-push (no `SKIP_HPC_CI`) and published the local branch, not `TARGET_SHA`. The driver now binds to a sha `origin` already holds (see *origin binding*); a 422 now means the branch is not on `origin` yet — `git push origin <branch>`. |
| `REFUSED: <branch> would be BUILT at one commit and GREENED at another` | local `<branch>` ≠ `origin/<branch>` | `git push origin <branch>` (the hook re-fires the gate), or state the target deliberately with `--sha=<sha>` |
| `REFUSED: <sha> did not land on origin/<branch>` (in `logs/ci_pr_submit_*.log`) | the auto-fired push was rejected (server-side non-fast-forward, hook veto), or `origin` moved to a different commit | fix and re-push; the hook re-fires. Nothing was submitted or posted. |
| `NOT OBSERVED: <sha> did not appear on origin/<branch>` (exit 6) | the window ran out while `origin` still held its old value and the push was not known to be finished: a manual `--await-origin` run without `CI_PR_AWAIT_PUSH_PID`, or a push still uploading | once `git ls-remote origin refs/heads/<branch>` shows the sha, run the command the message prints (or raise `CI_PR_AWAIT_ORIGIN_TRIES`). Nothing was submitted. |
| `COULD NOT VERIFY: origin could not be queried` (exit 5) | `origin` unreachable or a query exceeded `CI_PR_ORIGIN_TIMEOUT` during `--await-origin` | check network / `git remote get-url origin`, then re-run the command the message prints |
| `REFUSED: cannot deliver <sha>` (exit 2) | `--sha` names a commit neither this clone nor `origin/<branch>` has | fetch or create the commit, or name one you have; the cluster must build exactly the sha the status posts against |
| `hpc-ci` = **error** "could not run: … not on the cluster" | the shared checkout was not at `CI_SHA` and the sha could not be materialised: not in the checkout's object store, not fetchable from the bare repo, or `worktree add` failed (`logs/ci_pr_<job>/worktree.log`) | re-run `bash hpc/ci_pr.sh <branch>` (it re-delivers the sha). A checkout that is merely *elsewhere* is no longer an error: the job builds `CI_SHA` in a per-job worktree |
| `hpc-ci` = **error** "could not run: checkout moved mid-job" | a branch push to the cluster reset the shared checkout while the tests ran | re-run `bash hpc/ci_pr.sh <branch>`; the checkout is no longer at `CI_SHA`, so the re-run isolates. An always-isolated build (`_ci_prolog.sh`, R2) removes the race |
| `hpc-ci` stays **pending** forever, job log shows `state=error NOT posted (post_pr_status.py rc=3)` | `gh` not on the compute node's `PATH` (it is expected at `~/.local/bin/gh`) | install `gh` there; the templates put `~/.local/bin` on `PATH` before every post |
| sync prints `⚠️ COUPLING: hpc/ci_pr.sh binds the gate to origin, but hooks/pre-push lacks: …` | default sync updated `hpc/` but not `hooks/`, or the hook passes `--await-origin` without `--origin-was` / `CI_PR_AWAIT_PUSH_PID` | port the toolkit hook's auto-fire block, or `--force-hooks` if the hooks are the toolkit baseline |
| sync `--only ci_pr.sh` → `REFUSED: … coupled to hpc/lib_origin_bind.sh by the toolkit itself` | `--only` named part of an intrinsic group | name the whole group: `--only ci_pr.sh,lib_origin_bind.sh,push.sh,lib_push.sh` |
| `push.sh: --integration-sha … is not a commit` | an older `ci_pr.sh`/`push.sh` pair out of sync, or a sha this clone lacks | sync the coupled set together (see *Coupled files*) |
| `post_pr_status.py` trips ruff F401 on `from pathlib import Path` | Dead import (Phase 3 finding)                 | Fixed 2026-05-30: import removed at the toolkit source. Re-sync via `hpc-toolkit-sync.sh`. |
| `ci_pr.sh` pending post returns HTTP 422 "No commit found for SHA" **after** the origin push | The MacBook-side pending post passed `--sha` but not `--repo`, and `GH_REPO` from `project.conf` is not exported, so `post_pr_status.py` fell back to a built-in default slug (another project) | Fixed 2026-10-26: `ci_pr.sh` passes `--repo "${GH_REPO}"`; `post_pr_status.py` has **no** default repository and exits 2 when neither `--repo` nor `$GH_REPO` is given (absent is not passing). Re-sync via `hpc-toolkit-sync.sh`. |
| `[ci_pr] CPU JOB_ID=unknown` although the job is queued                | RIS prints a login banner on ssh stdout ahead of `submit.sh`'s JSON envelope, so `json.load` on the whole output failed | Fixed 2026-10-26: `ci_pr.sh` parses the **last** stdout line that is a JSON object. Re-sync via `hpc-toolkit-sync.sh`. |
| `gh: Not Found (HTTP 404)` from a cluster epilog's terminal-status post, while `gh auth status` is fine | The clusters' **fine-grained** PAT enumerates repositories; a repo created after the token is simply not on its list | Edit the token on GitHub (Settings → Developer settings → Fine-grained tokens → Repository access → add the repo; Commit statuses: read/write). No cluster-side change: both clusters share the one token. Verify with `gh api repos/<GH_REPO>` on each cluster. |
| Two CI runs collide on the same cluster's working tree           | Shared-WT race (documented in `analytic_signal_sst/docs/known_issues.md` 2026-05-27) | Use `_ci_prolog.sh` per-job worktree pattern (not included in toolkit baseline; add when needed) |

## Phase rollout

- **Phase 0** — completed 2026-05-29 via `analytic_signal_sst` PR #60
  (commit `b0bc33e3`): extracted `hpc/project.conf` as the schema and
  converted all consumer scripts to read from it.
- **Phase 1** — completed 2026-05-29. This toolkit. The substrate
  lives at `~/.claude/hpc-toolkit/`; `analytic_signal_sst/hpc/`
  remains the canonical reference. No migration of
  `analytic_signal_sst` itself.
- **Phase 1.5** — completed 2026-05-29. Toolkit gaps surfaced by the
  first canary install: `install.sh` DOTFOLDER preserves literal
  `${HOME}/...`; `config.sh::_detect_hpc_target` honors
  `SINGLE_CLUSTER` before SSH probe; `pre-commit` checks staged files
  only; `ci_pr.sh` pushes to origin + posts pending **after** push
  (origin push removed 2026.11.03 — see *origin binding*);
  `hpc-toolkit-sync.sh` gained `--force-hooks` flag; `_diff_stat`
  `set -e` bug fixed.
- **Phase 2** — completed 2026-05-29. `brainsmash-analysis` canary
  install (PR #1, draft).
- **Phase 3** — completed 2026-05-29/30. Rolled to
  `brainsmash-adapter` (PR #1), `brainsmash-inference` (PR #1), and
  `brainsmash` fork (PR #2). All draft pending operator review.
- **Phase 4** — completed 2026-05-30. Retired `git_glob brainsmash*`
  and the redundant `rsync ~/.brainsmash` line from
  `analytic_signal_sst/hpc/sync_manifest.conf` (each brainsmash repo
  now pushes itself via its own toolkit copy and rsyncs its own
  `~/.brainsmash`). Documentation refresh: this doc, plus
  cross-reference from `~/.claude/CLAUDE.md` § HPC Sync Infrastructure.
  Toolkit gap fix: dead `from pathlib import Path` import dropped from
  `bin/post_pr_status.py`.

`analytic_signal_sst/hpc/sync_manifest.conf` no longer references
brainsmash projects in any form. Each brainsmash sibling owns its own
toolkit install + sync_manifest.conf as of Phase 3, including its own
`rsync ~/.brainsmash` entry where needed (currently only
`brainsmash-analysis`; the other three projects' manifests are
authored when their PRs merge).
