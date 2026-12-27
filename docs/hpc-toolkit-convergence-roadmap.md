# HPC-Toolkit Convergence Roadmap

**Status:** assessment + roadmap · **Assessed:** 2026-06-11 · **Toolkit VERSION:** `2026.06.09`

Scope: how the per-project `hpc/` substrates (idif2026, analytic_signal_sst,
the brainsmash family) relate to the canonical `claude-infra/hpc-toolkit/`, and
the sequenced work to make the toolkit a real shared source instead of a
snapshot. Produced by a 3-way subagent assessment (one per project/cohort)
diffing each `hpc/` against `hpc-toolkit/bin/`.

## §0 Headline

**The hpc-toolkit is a canonicalization that no project actually consumes yet.**
No project carries the `.hpc_toolkit_version` stamp that `install.sh` /
`hpc-toolkit-sync.sh` write, and none uses the `project.conf` config seam the
toolkit renders. Every `hpc/` is **hand-maintained**, and the drift is
**bidirectional**: projects are ahead of the toolkit on production-hardening,
the toolkit is ahead on generalization. `analytic_signal_sst` (asst) is the
de-facto **upstream** — the toolkit was extracted from it, and `install.sh`
explicitly "refuses to overwrite asst's canonical tree."

Consequence: **running `hpc-toolkit-sync.sh` against any project today would be
lossy** — it would clobber the projects' hardening while the toolkit is not yet
a true superset.

## §1 The toolkit + its intended consumption model

`hpc-toolkit/` (VERSION `2026.06.09`) ships `bin/*` (28 components: push.sh,
lib_push.sh, config.sh, submit.sh, ci_pr.sh, post_pr_status.py, status.sh,
queue_depth.sh, fanout_main.sh, setup_remotes.sh, fetch.sh, wait_and_fetch.sh,
docs_only.sh, verify_drift.sh, verify_code_version.sh, check_marker_count_parity.py,
check_sensitive_paths.py, the `ci_*.sbatch.template`s + cadence triggers +
launchd installers), plus `install.sh`, `upgrade-existing.sh`,
`hpc-toolkit-sync.sh`.

Intended model (per `install.sh` / `hpc-toolkit-sync.sh`):
- `bin/*` is copied verbatim into `<project>/hpc/` (sbatch templates lose the
  `.template` suffix).
- **`project.conf`** is the only per-project file — it holds PROJECT_NAME,
  CONDA_ENV, SLURM account, partitions, data roots, etc., so the shipped
  scripts stay generic.
- **`.hpc_toolkit_version`** records the lineage so drift is auditable and a
  re-sync is non-destructive.

**None of this model is in force in any project today.**

## §2 Current state (summary)

| Project | Role | Stamped? | `project.conf`? | Worktree-safe refspec? | Net |
|---|---|---|---|---|---|
| **asst** | **upstream** (toolkit extracted from it) | no (it's the source) | no | yes | closest; bidirectional drift |
| **idif2026** | hand-maintained fork | no | no (hardcoded in config.sh) | yes (PR #15) | partially converged; STALE-FORK on every load-bearing script |
| **brainsmash-{adapter,inference,interop}** | one cohort, near-identical | no | no | yes | forked; missing lib_push/status/cadence |
| **brainsmash-analysis** | thinnest/oldest | no | no | yes | weakest; no RIS-health libs, no cluster-disable routing |

## §3 Per-project assessment

### §3.1 asst — the upstream/reference
Closest of any project, but **not** a clean superset/subset of the toolkit —
the two drifted bidirectionally since extraction.
- **asst ahead of toolkit** (cluster-resilience): live login-host resolvers
  (`lib_chpc_login.sh`, `lib_ris_login.sh`, `lib_login_guard.sh`),
  `HPC_CI_DISABLED_CLUSTERS` whole-cluster-disable routing in `ci_pr.sh`,
  `compute_push_target` push self-heal, `post_pr_status.py` GitHub
  replication-lag read-gate + write-retry/backoff (351 vs 202 lines).
- **toolkit ahead of asst** (generalization): parameterized `ci_pr.sbatch.template`
  + `ci_pr_extras.sh` seam (asst is still the hardcoded 7-stage payload),
  `SINGLE_CLUSTER` config detection, `status.sh` DRY_RUN/robust-array parsing,
  `submit.sh` banner-robust jobid parse, `setup_remotes.sh` bare-HEAD pin +
  branch-delete guard, and the new `verify_code_version.sh` / `verify_drift.sh`
  (not back-propagated to asst).
- Confirmed: asst's `lib_push.sh`/`push.sh` carry the worktree-safe by-name
  refspec **and** the never-force-default-branch lease policy — the toolkit has
  absorbed both.
- Project-bespoke (correctly NOT toolkit candidates): `globus_*`, `hcp_*`,
  HCP-transfer orchestration, `sync_manifest.conf`.

### §3.2 idif2026 — partially converged hand-maintained fork
Structurally aligned (same Context–Data, same two-plane CI/push model; `status.sh`
and `verify_drift.sh` byte-identical; the sbatch + `post_pr_status.py` are clean
config-instantiations) but **never adopted the `project.conf` + version-stamp
model**, so every load-bearing script reads as a STALE-FORK rather than a clean
re-sync, and `config.sh` hardcodes PROJECT_NAME/CONDA_ENV/account/partitions/ceph
paths (which blocks a non-destructive sync).
- **lib_push.sh** — was the 3-arg form; PR #15 added the worktree-safe refspec
  and **PR #17 added the never-force-default-branch lease guard** (see §5). Still
  the 3-arg signature, not the toolkit's 6-arg.
- **submit.sh** — missing the toolkit's `resolve_project_name()` (worktree-safe
  submission) + post-submit partition-audit JSON.
- **MISSING toolkit scripts:** `docs_only.sh` (change-class routing),
  `check_marker_count_parity.py`, `check_sensitive_paths.py`, `install_gh_pat.sh`.
- **idif2026-bespoke extensions** (not in toolkit): `prune_bares.sh`,
  `_ci_prolog.sh`, `ris_up.sh`, `setup_env.sbatch`.

### §3.3 brainsmash family — forked ecosystem
adapter/inference/interop have identical `hpc/` file lists and are byte-identical
to each other on most files → treat as one **brainsmash-12** cohort;
brainsmash-analysis is a thinner, older variant.
- **All four MISSING:** `lib_push.sh`, `status.sh`, and the **entire
  nightly/monthly cadence** (`ci_nightly*`, `ci_monthly*`, `install_*launchd.sh`)
  — the toolkit's 2026-06-09 cadence promotion never propagated.
- **brainsmash-analysis additionally lacks** `lib_ris_login.sh` /
  `lib_login_guard.sh` (no RIS-health awareness, no cluster-disable routing).
- **Cohort ahead of toolkit:** RIS login-node health resolver
  (`resolve_ris_login_host`), `HPC_CI_DISABLED_CLUSTERS` routing,
  `post_pr_status.py` replication-lag retry, interop editable-install gate.
- All four DO carry the worktree-safe by-name refspec (good).

## §4 The two-way debt ledger

**Back-ports owed PROJECTS → TOOLKIT (must land FIRST, or sync is lossy):**
- RIS/CHPC login-node health resolvers + `lib_login_guard.sh` (asst, brainsmash-12)
- `HPC_CI_DISABLED_CLUSTERS` whole-cluster-disable routing (asst, brainsmash-12)
- `post_pr_status.py` replication-lag read-gate + write-retry/backoff (asst, brainsmash)
- `compute_push_target` push self-heal (asst)

**One-way pulls owed TOOLKIT → PROJECTS:**
- `lib_push.sh` + `status.sh` + the nightly/monthly cadence → **all brainsmash**
- `verify_drift.sh` + `verify_code_version.sh` + status/submit/setup_remotes
  hardening + the 4 missing scripts → **idif2026**, **asst**

## §5 Risk register (drift that is genuinely dangerous, not just cosmetic)

| Risk | Where | Status |
|---|---|---|
| `push_ref_with_lease` could `--force-with-lease` the **default branch** (rewrite shared history on the HPC bare) | idif2026 (3-arg form) | **FIXED — idif2026 PR #17** (never-force-default-branch guard); toolkit/asst/brainsmash already safe |
| `HEAD:<branch>` push deploys the primary's HEAD for a worktree-held branch (wrong tree gated) | idif2026 | FIXED — idif2026 PR #15 (worktree-safe by-name refspec) |
| brainsmash has no `status.sh`/cadence → no nightly cold-revalidation | brainsmash family | open (toolkit→project pull) |

## §6 The blocker to real convergence

The `project.conf` + `.hpc_toolkit_version` consumption model has **never been
adopted anywhere**. Until each project's hardcoded values move into a rendered
`project.conf`, no project can be re-synced from the toolkit non-destructively —
every sync would overwrite project-specific config. idif2026 is the canonical
example: its `config.sh` hardcodes everything in a `case "$HPC_TARGET"` stanza.

## §7 Sequenced roadmap

1. **Make the toolkit a true superset** — back-port the projects' production
   hardening (§4 first list: login-host resolvers, `HPC_CI_DISABLED_CLUSTERS`,
   replication-retry, push self-heal). Until this, do not sync.
2. **Adopt the `project.conf` + version-stamp seam per project** — start with
   idif2026 (extract its `config.sh` hardcoded values into `hpc/project.conf`;
   write `hpc/.hpc_toolkit_version`). This makes future syncs non-destructive
   and drift auditable.
3. **One-way pulls** (§4 second list): cadence/`lib_push.sh`/`status.sh` →
   brainsmash; `verify_*` + the 4 missing scripts → idif2026/asst.
4. **Targeted safety fixes** independent of the above — e.g. the idif2026
   default-branch lease guard (**done, PR #17**). Apply analogues wherever a
   project still runs an unguarded `push_ref_with_lease`.

**Discipline:** every cross-project sync should be preceded by a `verify_drift.sh`
run and recorded against `VERSION`; the goal state is that `git diff` between a
project's `hpc/` and the toolkit's rendered output is empty except for
`project.conf`.
