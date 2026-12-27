---
id: RUNBOOK_hpc_pull_ci
title: "Runbook — HPC CI pulled from GitHub (install, verify, upgrade, troubleshoot)"
description: >
  Operator runbook for the pull-based HPC CI launcher, which replaces the
  Mac-to-cluster push. A login node fetches the PR from GitHub, pins it as an
  immutable snapshot, submits the CI job with no ssh and posts the `hpc-ci`
  status. Covers the one-time install per cluster and repository, first-run
  checks, upgrades, the failures seen so far and what a repository must carry to
  adopt it. Reference implementation: idif2026 `hpc/ci_from_github.sh` (PR #209,
  merged 2026-12-18).
status: draft
keywords: [hpc, ci, github, pull, slurm, chpc, ris, runbook, gh, snapshot]
---

# Runbook: HPC CI pulled from GitHub

**Status: DRAFT (2026-12-18; updated 2026-12-21).**
- **Proven:** idif2026 on RIS and CHPC; the install worked on both clusters.
- **Not yet adopted:** every other repository. The launcher still carries idif2026 names (§7).
- **Deadline.** claude-infra #3 deprecates every Mac-to-cluster code-push script and removes them
  on the date in `hpc-toolkit/bin/lib_deprecation.sh` (`HPC_CODE_PUSH_REMOVAL_DATE`). A project
  can carry its own date: idif2026's is 2027-01-08 (idif2026#229, KI-75). The scripts: `ci_pr.sh`, `push.sh`, `lib_push.sh`, `setup_remotes.sh`,
  `fanout_main.sh`, `fanout_guard.sh`, `install_fanout_launchd.sh` and `stage_slurm_src.sh`. Job
  submission, status and fetching over ssh stay. Each deprecated script warns now; after the
  date the toolkit installers skip them and `tests/test_hpc_code_push_removal_date.sh` fails
  while any remains. See `docs/hpc-toolkit-reference.md` (deprecation section). What that
  removal breaks, and what replaces it, is §9.

## 1. The model in one screen

```
GitHub (source of truth) <── git fetch ── cluster login node ── sbatch ──> compute node
        ^                                  idif2026-ci <PR#>                  │
        └──────────── commit status `hpc-ci` (pending → success/failure) ─────┘
```

- **Nothing is pushed to a cluster.** The Mac → `git push hpc` path is deprecated for CI.
  The cluster pulls from GitHub with its own `gh` credentials.
- **Two commits, on purpose:**
  - The **launcher** (`ci_from_github.sh`, `submit.sh`, the pin builder) comes from GitHub
    `main`. It is re-fetched and pinned at every run.
  - The **code under test** (and its `ci_pr.sbatch`) is the PR's head, from
    `refs/pull/<n>/head`, so forks work too.

  A PR is therefore always launched by code that has already landed. That breaks the
  chicken-and-egg problem of "CI must pass before landing, but CI is in the PR".
- **`hpc-ci` is evidence, not a required check.** Branch protection requires the
  Mac-posted `macos-gate`. Requiring `hpc-ci` re-creates the chicken-and-egg problem for
  any PR that changes the CI itself, and blocks every merge while a cluster is down. Keep
  it optional unless a repository has a reason, and write that reason down.
- **The snapshot is immutable:** `${HPC_PROJECTS}/_pinned_snapshots/<project>/<sha12>`,
  built from the bare repository with `git archive`. The job never reads or writes the
  shared checkout.
- **No ssh inside.** The launcher sets `<PREFIX>_NO_SSH=1` and submits with
  `HPC_SUBMIT_LOCAL=1`. The only ssh is the operator's own login, or a one-liner:
  `ssh <cluster> '<project>-ci 201'`.

## 2. Prerequisites, once per cluster (all repositories)

Do these on the login node, as yourself.

### 2.1 `gh` logged in with an OAuth token, not a fine-grained token

```bash
gh auth login -h github.com -p https -w     # device code: approve at github.com/login/device
```
```bash
gh auth setup-git                            # lets plain `git fetch` use the same token
```
```bash
gh auth status                               # expect: Token: gho_…  scopes include repo
```

**Why OAuth.** A fine-grained token (`github_pat_…`) has exactly one **resource owner**,
either the personal account or one organization, fixed at creation. Two consequences:
- It loses sight of a repository the moment that repository moves to another owner.
  `jjleewustledu/idif2026` → `jjleewustledulab/idif2026` broke CHPC on 2026-12-18
  this way.
- It can never cover personal and organization repositories at once.

An OAuth `gho_` token with the `repo` scope covers everything the account can reach, and
does not expire unless revoked. If an organization restricts OAuth apps, click **Grant**
next to it on the authorization page, or approve GitHub CLI in the organization's
Settings → Third-party access.

**Check it, per repository:**
```bash
gh api repos/<owner>/<repo> --jq .full_name   # must print the name; 404 = token cannot see it
```

### 2.2 `~/bin` on `PATH` for login shells

```bash
grep -q 'HOME/bin' ~/.bashrc || echo 'export PATH="$HOME/bin:$PATH"' >> ~/.bashrc
```
`ssh <cluster> '<project>-ci …'` runs a non-interactive shell. Check that it sees the
command:
```bash
ssh <cluster> 'command -v <project>-ci'
```
If it doesn't, call the command by its full path, `~/bin/<project>-ci`.

### 2.3 Conda env present

The job uses the cluster's own env (`CONDA_ENV` in `hpc/project.conf`). The job checks the
env against the commit (`ci_env_check.py`, exit 10 unmet / 11 could not run), but the
launcher does not build the env. Keep it in step with the repository's lock. For
idif2026 that is `scripts/env_sync.sh`, from a checkout on the cluster.

## 3. Install, once per cluster per repository

### 3.0 What the push era already built on each cluster

The legacy path created the cluster layout from the Mac, over ssh. For idif2026 that was
`hpc/setup_remotes.sh` (one-time) plus `hpc/push.sh`, driven by `hpc/sync_manifest.conf`
(`git|<local path>|${HPC_PROJECTS}/<relpath>|<branch>`). Its manifest lists idif2026,
`pmod-infra` and `pvc-infra`, so all three already exist on CHPC and RIS. For each
manifest entry it built:

| Object | Path | Created by | Role in the push era | Role in the pull era |
|---|---|---|---|---|
| Bare repository | `${HPC_PROJECTS}/<relpath>.git` | `setup_remotes.sh`: `git init --bare` if absent | Received `git push hpc` / `chpc` / `ris` into `refs/heads/*` | **Reused.** The launcher fetches into `refs/remotes/github/{main,pr/<n>,<branch>}` and pins from it. |
| `post-receive` hook | `<bare>/hooks/post-receive` | `setup_remotes.sh` (rewritten on every re-run) | On **every** pushed branch, `fetch bare-source` + `reset --hard` of the shared checkout (deletions skipped) | **Never fires.** Hooks run on receive, not on fetch, so pulling never resets the shared checkout. Leave the hook in place while anything still pushes. |
| Shared checkout | `${HPC_PROJECTS}/<relpath>` | `setup_remotes.sh`: `git init` + remote `hpc` → bare, or an existing clone of origin | Production jobs import from it through the env's editable install (`${HPC_PROJECT}/src`) | Untouched by CI. Still push-updated (§9). |
| Snapshots | `${HPC_PROJECTS}/_pinned_snapshots/<project>/<sha12>` | `pin_snapshot.sh` → `_pin_snapshot_remote.sh` (`pin`), shipped over ssh | PR, nightly and monthly CI, `post_land_pin.sh` | Same builder, run locally by the launcher. A snapshot is valid only once `.complete` exists. |
| Env `.pth` | the job env's site-packages | `_pin_snapshot_remote.sh sitepin` (end of each pin) | Redirects imports to the snapshot when a job starts from one | Unchanged |
| Local remotes on the Mac | `hpc`, `chpc`, `ris` | `setup_remotes.sh` | Push targets | No longer needed for CI. Keep them until §9 is done. |

**Check, from the Mac (operator):**
```bash
HPC_TARGET=<chpc|ris> bash hpc/setup_remotes.sh --verify
```
It prints `[OK]`/`[MISS]` for the bare, the hook, the checkout and the local remote.
`hpc/verify_drift.sh` wraps it as one JSON line. Both use ssh, and `setup_remotes.sh` is removed
on the removal date (#3), so after that date the login-node check below is the only one.

**Check, on the login node, with no ssh:**
```bash
git -C "<HPC_PROJECTS>/<relpath>.git" rev-parse --is-bare-repository   # true
```
```bash
git -C "<HPC_PROJECTS>/<relpath>.git" for-each-ref refs/remotes/github  # after the first pull run
```

### 3.1 The bare repository must exist, on the shared filesystem

The launcher **fetches into** `${HPC_PROJECT}.git` and never creates it. On CHPC and RIS,
§3.0 already built it for idif2026 and its siblings. For a repository that never had the
push path, create it on the login node, with no Mac involved:
```bash
git clone --bare https://github.com/<owner>/<repo>.git "<HPC_PROJECTS>/<PROJECT_RELPATH>.git"
```
`clone --bare` (after §2.1) beats `init --bare`: the first launcher run then fetches only
the PR, not the whole history. No `post-receive` hook is needed, because nothing pushes
to it.

⚠️ **Check the mount first.** On CHPC, `<chpc login alias>` balances across login01 and
login02. On 2026-08-26, login02's `/scratch` was briefly an unmounted stub on local disk
(`hpc/lib_remote_url.sh` header). A `clone --bare` made then would land on that node's
local disk, invisible to compute nodes and to the other login node. Before creating
anything under `/scratch`:
```bash
df -hT /scratch | tail -1      # CHPC: expect beegfs (≈1.6P), not a local /dev/md* disk
```
The same applies to any launcher run. A run on a node with the stub mount fails at the
fetch with `does not appear to be a git repository`. Log in again and retry; don't create
a bare to "fix" it.

### 3.2 Bootstrap copy and command

Download first, then extract, so an auth failure reads as an auth failure and not as
`gzip: stdin: not in gzip format`:
```bash
d=$(mktemp -d) && gh api repos/<owner>/<repo>/tarball/main > "$d.tgz" \
  && tar -xzf "$d.tgz" -C "$d" --strip-components=1 \
  && bash "$d/hpc/ci_from_github.sh" --install
```
This writes:
- `~/.<project>/launcher/hpc/`, a **bootstrap only**. Every run re-stages the launcher
  from `main`, so this copy goes stale harmlessly.
- `~/bin/<project>-ci`, a two-line wrapper that execs the bootstrap.

Then clean up with `rm -rf "$d" "$d.tgz"`.

### 3.3 Record it

Append one line to the cluster log you keep, for example `~/.<project>/INSTALL.log`, so
the next operator can tell what was installed and from which `main`:
```bash
echo "$(date -u +%FT%TZ) installed from $(gh api repos/<owner>/<repo>/commits/main --jq .sha | cut -c1-12)" >> ~/.<project>/INSTALL.log
```

## 4. Verify (first run on each cluster)

| Step | Command | Expect |
|---|---|---|
| Plan only | `<project>-ci <PR#> --dry-run` | `launcher: GitHub main <sha8>`, the resolved PR head, the snapshot path, the sbatch line, and `would post hpc-ci=pending` |
| Real run | `<project>-ci <PR#>` | a JOBID, then `hpc-ci=pending` on the PR's head |
| Status | the PR's checks on GitHub | `hpc-ci` pending, then success or failure from the job |
| No ssh | the launcher's output | no ssh prompt or refusal; a refusal means something called `require_ssh` |

The terminal status goes on the commit that was tested. If the PR's head moves later (a
merge of `main`, a fix), the PR page stops showing that status. Re-run on the new head if
you want the badge. The old result still holds for the code it tested.

## 5. Day-to-day use

```bash
ssh <cluster> '<project>-ci 201'                  # PR head
ssh <cluster> '<project>-ci feature/x'            # branch tip on GitHub
ssh <cluster> '<project>-ci feature/x --sha <s>'  # an exact commit on that branch
ssh <cluster> '<project>-ci 201 --gpu'            # plus the GPU shard on this cluster
```
- **Choosing a cluster:** the cluster you log into is the one that runs the job.
- **Refusals:** the launcher refuses a PR that is not OPEN, a PR head that moved while
  launching (re-run it), `main` itself, and a `--sha` that is not on the branch.
- **Agents:** an agent never runs these. It names the PR and the command, and the
  operator runs it.

## 6. Upgrades and durability

- **Launcher changes need no cluster action.** Merge them to `main` and the next run uses
  them.
- **To try a launcher change before it lands,** run it from a checkout of that PR on the
  cluster with `--use-local-launcher`.
- **Re-run §3.2 only** when the bootstrap itself changes: the stage 0 fetch-and-re-exec
  logic, the install layout or the command name. The PR that changes them must say so.
- **Token:** `gho_` tokens persist until revoked. If `gh auth status` ever shows an
  expiry, it is a fine-grained token, so redo §2.1.
- **Snapshot storage:** snapshots accumulate, one per tested commit plus one per `main`
  launcher. The builder already has a reference-safe GC: it keeps any snapshot that a
  RUNNING or PENDING job of yours uses as its WorkDir, and reaps stale `*.building.*`
  directories. Run it on the login node with no ssh:
  ```bash
  IDIF_PIN_PROJECT_DIR="<HPC_PROJECT>" IDIF_PIN_PROJECT_NAME=<project> \
  IDIF_PIN_SNAP_ROOT="<HPC_PROJECTS>/_pinned_snapshots" IDIF_PIN_GC_DAYS=7 \
    bash ~/.<project>/launcher/hpc/_pin_snapshot_remote.sh gc
  ```
  The Mac-side equivalent is `bash hpc/pin_snapshot.sh --gc [days]`, which uses ssh and
  defaults to 2 days.
- **Fetched refs:** `refs/remotes/github/pr/<n>` and `refs/remotes/github/<branch>`
  accumulate in the bare. They cost little and are overwritten on re-fetch. Prune them
  occasionally:
  ```bash
  git -C <bare> for-each-ref --format='%(refname)' refs/remotes/github/pr | xargs -r -n1 git -C <bare> update-ref -d
  ```
  `hpc/prune_bares.sh` does **not** cover them: it prunes merged branches from
  `refs/heads/*` by pushing from the Mac.
- **Purge policy (open item):** CHPC's `HPC_PROJECTS` sits under `/scratch/<user>`; RIS's
  is under `<ris storage>/<user>/Active`. Confirm that neither is age-purged. If a purge
  removes the bare, repeat §3.1, which is now a GitHub clone. If it removes the shared
  checkout, nothing in this runbook recreates it (§9).
- **After a repository changes owner or name,** update `GH_REPO` in `hpc/project.conf`
  (the launcher's default), then on each cluster repeat the §2.1 check and §3.2. The old
  wrapper still runs, but its bootstrap fetches the old URL. GitHub redirects that for
  now, and a redirect is not a contract.

## 7. Adopting it in another repository

The launcher is project-agnostic except for names. A repository needs:

| Piece | idif2026 file | Per-repository value |
|---|---|---|
| Launcher | `hpc/ci_from_github.sh` | copy as is (§7.1 lists the names to generalize) |
| Identity | `hpc/project.conf` | `GH_REPO`, `PROJECT_NAME`, `PROJECT_RELPATH`, `CONDA_ENV`, `DOTFOLDER`, `DEFAULT_BRANCH` |
| Cluster detection | `hpc/config.sh` | `HPC_PROJECTS`, `HPC_PROJECT`, `CONDA_PREFIX_HPC`; respects `<PREFIX>_NO_SSH` |
| Local submit | `hpc/submit.sh` + `lib_submit.sh` | `HPC_SUBMIT_LOCAL=1` path and `resolve_snapshot_sha_local` |
| Pin builder | `hpc/_pin_snapshot_remote.sh` | `git archive -o <file>` then `tar -x`, never a pipe (§8) |
| Job | `hpc/ci_pr.sbatch` (+ `_gpu`) | `TEST_CMD`; posts the terminal `hpc-ci` |
| Status poster | `hpc/post_pr_status.py` | `--repo "$GH_REPO"`, `--context hpc-ci` |
| Tests | `tests/test_ci_from_github.py` | fake GitHub (a `file://` bare), fake `sbatch` and `gh` on `PATH`, temp `HOME`; snapshot root must be named `_pinned_snapshots` |

### 7.1 Generalization still owed (before a second repository adopts it)

These are hard-coded idif2026 names in `ci_from_github.sh`:
- the command name `idif2026-ci` → derive it from `PROJECT_NAME` (`${PROJECT_NAME}-ci`);
- the env prefix `IDIF_` (`IDIF_NO_SSH`, `IDIF_CI_GH_*`, `IDIF_PIN_*`) → a neutral `HPC_CI_*`
  prefix, or `${PREFIX}_` from `project.conf`;
- the fallbacks `~/.idif2026` and `dynesty2026` → `DOTFOLDER` and `CONDA_ENV` only, with no
  literal;
- the `GH_REPO` default literal → required from `project.conf` (refuse, exit 2, if unset).

When that is done, the launcher belongs in `hpc-toolkit/`, synced by
`hpc-toolkit-sync.sh`. idif2026's `hpc/.hpc_toolkit_version` currently marks its `hpc/`
as hand-ported, and the sync refuses a full overwrite. Until then, port by copying and
renaming.

### 7.2 Branch protection for an adopting repository

- **Require** the Mac-posted gate status (`macos-gate`, from `scripts/gate.sh --post`).
- **Do not require `hpc-ci`** (§1).
- Requiring 1 approving review is the operator's call, per repository.

## 8. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `gh: Not Found (HTTP 404)` on the tarball or `gh api repos/…` | The token cannot see the private repository. GitHub answers 404, not 403. Most often a fine-grained token with the wrong resource owner. | §2.1: OAuth login, then `gh auth setup-git` |
| `gzip: stdin: not in gzip format` | The 404 above, fed into `tar` by a pipe | Use the two-step download in §3.2 |
| `FAILED to fetch from https://github.com/…` (exit 2) | git has no credentials for GitHub | `gh auth setup-git` |
| `cannot read PR #N` / `PR not open` (exit 2) | PR closed or merged, wrong number, or token scope | Check the PR. For a merged PR, test `main` some other way. |
| `head moved` (exit 2) | Someone pushed while the launcher was resolving | Re-run |
| `GitHub main has no hpc/ci_from_github.sh yet` (exit 2) | The repository has not merged the launcher | `--use-local-launcher` from a checkout of the adopting PR |
| pin refused or failed (exit 5) | The bare repository is missing, the snapshot root is not named `_pinned_snapshots`, or disk is full | §3.1; check the `SNAP_BASE` path and quota |
| Intermittent `git archive \| tar failed` | SIGPIPE (exit 141): `tar` stops reading before `git archive` writes its trailing padding. About 1 in 400 with bsdtar. | Pin builder uses `git archive -o <file>`; port that fix |
| sbatch failed (exit 3) | Partition or account, from `hpc/config.sh` | Check `PARTITION_CPU` / `SLURM_ACCOUNT` for that cluster |
| exit 8 | The job does not report the commit it was asked to test | Bug: stop and investigate; do not re-post by hand |
| `hpc-ci` never leaves pending | The job died before its trap posted | Check the job log under `${HPC_CI_LOG_ROOT}`. **Never post a status by hand for a run that didn't happen.** |
| `does not appear to be a git repository` at the fetch | The bare is missing, or this login node's shared mount is down (§3.1) | `df -hT /scratch`; re-login to the other node. Create a bare only if it is truly absent on the shared filesystem. |
| `<project>-ci: command not found` over ssh | `~/bin` not on the non-interactive `PATH` | §2.2, or use `~/bin/<project>-ci` |

## 9. The rest of the pull migration (idif2026 status, 2026-12-21)

**Due before the removal date** (#3; idif2026's is 2027-01-08). Removing `fanout_main.sh`
stops the only thing that advanced each bare's `refs/heads/main`, and removing `push.sh` stops
the only thing that updated the shared checkout and the sibling checkouts beside it. idif2026
has built most of the replacement; the table records what each tool became, so another project
can copy it.

  | Tool | What it read or wrote | Pull-era replacement (idif2026) |
  |---|---|---|
  | `fanout_main.sh` (launchd, 10 min) | pushed `origin/main` → `refs/heads/main` on `chpc`, `ris`, `sandbox`; deferred while a protected campaign ran (`fanout_guard.sh`) | ✅ **built** (idif2026#228): the pin fetches it, below. No cron. |
  | `ci_nightly_trigger.sh`, `ci_monthly_trigger.sh` (`lib_ci_pin.sh`) | pin `--ref main --expect <origin/main sha>` from the bare; refuse if it lags | ✅ `pin_snapshot.sh --ref main --fetch --expect <sha>`: over the existing ssh, the cluster fetches `main` from GitHub into `refs/remotes/github/main`, advances `refs/heads/main` by fast-forward only (compare-and-swap), then pins. No hook fires, so no checkout moves and no campaign guard is needed. Refuses with exit 9 (could not fetch; the stale ref is never pinned in its place) or 10 (the bare holds a commit GitHub does not; the ref is kept). The triggers report either as exit 5. |
  | `post_land_pin.sh` | pins the landed `main` from the bare | ✅ the same `--fetch` pin, for `DEFAULT_BRANCH` |
  | `bare_staleness.sh` | compares each remote's `main` with `origin/main` (exit 0 / 1 stale / 3 unreachable) | kept; the pins now refresh the bare, so staleness is cleared by the next pin |
  | `prune_bares.sh` | deleted merged-PR `refs/heads/*` from the bares by push | removed with the push scripts; prune `refs/remotes/github/*` on the login node (§6) |
  | `ci_pr.sh` + `push.sh --integration-test` | force-pushed the PR branch into `refs/heads/<branch>`, firing the hook | ✅ replaced by the launcher (§5) |
  | `push.sh` for production code | `git push hpc`, so production imported whatever was pushed last | ✅ `idif2026-submit` (idif2026#226): pins any branch's commit from GitHub and submits its sbatch from the snapshot |
  | `push.sh` for the shared checkout and siblings (`pmod-infra`, `pvc-infra`) | post-receive `reset --hard` of each checkout | 🚧 SPEC-SCPULL, idif2026#235 (open): `hpc/sync_checkout.sh` fetches all three from GitHub and fast-forwards them; the nightly runs it for RIS and for `SYNC_EXTRA_CLUSTERS` (default `chpc`). Rollout is the operator's (its §3.9): `gh auth setup-git`, disable the bares' post-receive hooks, a `--dry-run`, then a first sync by hand. Tracked as idif2026 KI-77. |

- **Unverified premise.** Every row above that fetches from the cluster assumes git can reach
  GitHub with `gh auth setup-git` credentials in a *non-interactive* ssh session on the login
  node. The launcher (§5) runs in an interactive shell, so its success does not prove this.
  Check from the Mac, as the operator, before relying on the triggers:
  ```bash
  ssh <cluster> 'git ls-remote https://github.com/<owner>/<repo>.git refs/heads/main'
  ```
  In idif2026, `HPC_TARGET=ris bash hpc/sync_checkout.sh --dry-run` (after #235) tests the same
  path and reports `SYNC_RESULT=fetch_failed` (exit 9) without moving anything.
- **Sibling packages in CI** (for idif2026: `pmod-infra`, `pvc-infra`). CI still uses the env as
  built from the sibling checkouts, which #235 keeps current. Pinning each sibling into the
  snapshot at the commit the PR names is a proposed follow-up, not started.
- **The local `sandbox` bare** (ralph bridge) was also advanced by the fanout. Nothing replaces
  that; it lags until the next local commit or finalize.
- **The Mac's launchd agent** (`com.<project>.fanout`), if installed, fails on every tick once
  `fanout_main.sh` is gone; remove it with `launchctl bootout` (idif2026
  `docs/hpc_cluster_operations.md` §8b).
- **pvc-infra branch protection** still requires `hpc-ci`. Drop that until pvc-infra
  adopts this launcher (§7.2).
