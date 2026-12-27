# HPC Sync Reference

On-demand reference for `~/.claude/CLAUDE.md` § HPC Sync Infrastructure.

---

## Topology

```
MacBook --[git push hpc]--> HPC bare repo (.git) --[post-receive hook]--> HPC working copy
MacBook --[rsync]---------> HPC dotfolders (~/.analytic_signal_sst/, ~/.brainsmash/)
MacBook --[git push origin]--> GitHub   (independent; backup and collaboration)
MacBook <--[SMB]----------> RIS <ris storage>/<user>  (mount: /Volumes/<user>/Active)
MacBook <--[Globus]-------> RIS /storage3, CHPC /ceph (large data transfers via app.globus.org)
```

## Multi-Cluster Support

The `HPC_TARGET` environment variable selects the active cluster:

```bash
HPC_TARGET=ris  bash hpc/push.sh        # push to RIS
HPC_TARGET=chpc bash hpc/push.sh        # push to CHPC
bash hpc/push.sh                         # auto-detect (prefers RIS)
```

Auto-detection checks SSH reachability: RIS first, then CHPC.

## Key Scripts

| Script | Purpose |
|---|---|
| `hpc/config.sh` | Shared remote/path/partition config; auto-detects cluster |
| `hpc/sync_manifest.conf` | Declarative list of what syncs where and how |
| `hpc/setup_remotes.sh` | One-time: create bare repos on HPC, add `hpc` git remote locally |
| `hpc/push.sh` | Push source (git) and/or config (rsync) to HPC |
| `hpc/submit.sh` | SSH + sbatch, returns JSON job handle |
| `hpc/status.sh` | Poll squeue/sacct, returns JSON state |
| `hpc/fetch.sh` | Rsync results back, prints summary.json |
| `hpc/wait_and_fetch.sh` | Poll until terminal state, then fetch |

## Push Commands

```bash
bash hpc/push.sh                          # everything
bash hpc/push.sh --source-only            # git repos only
bash hpc/push.sh --config-only            # rsync dotfolders only
bash hpc/push.sh --project brainsmash     # one project by name
bash hpc/push.sh --dry-run                # preview
```

## SLURM Partitions

### CHPC (`HPC_TARGET=chpc`)

| Use case | Partition | Account |
|---|---|---|
| CPU <= 3h | `free_cpu` | `<slurm account>` |
| CPU > 3h | `tier1_cpu` | `<slurm account>` |
| GPU (PyVista / rendering) | `free_gpu` | `<slurm account>` |

**Login node limits:** 64 GB max RAM, 15 min CPU time.

### RIS Compute 2 (`HPC_TARGET=ris`)

| Use case | Partition | Account | Notes |
|---|---|---|---|
| CPU (general) | `general-cpu` | `<ris slurm account>` | 78 nodes, 64 cores, ~1 TB RAM, 15d limit |
| GPU | `general-gpu` | `<ris slurm account>` | 14 nodes, H100×4, 15d limit |
| Interactive | `general-interactive` | `<ris slurm account>` | CPU+GPU, 5d limit |
| Short (< 30 min) | `general-short` | `<ris slurm account>` | 30 min max |
| Big-memory | `general-bigmem` | `<ris slurm account>` | 2 nodes, 4 TB RAM |
| Preemptible CPU | `general-preempt-cpu` | `<ris slurm account>` | May be preempted |
| Preemptible GPU | `general-preempt-gpu` | `<ris slurm account>` | May be preempted |

**Login nodes:** `<ris login nodes>` (SSH config aliases; no load balancer).

**Container support:** pyxis/enroot via `srun --container-image=<image>`.

### CRITICAL: `/scratch2` Volatility on RIS

`<ris scratch>/<user>/` has **automatic deletion policies**:
- Files older than **28 days** are permanently deleted
- When 10 TB capacity is reached, **oldest files are deleted** regardless of age

**Never store** conda environments, precomputed files, git repos, or persistent
data on `/scratch2`. Use `<ris storage>/<user>/Active/` for all durable data.
`/scratch2` is for disposable intermediates only, with mandatory copy-back.

## Storage Paths

| | CHPC | RIS | MacBook |
|--|------|-----|---------|
| Projects | `/scratch/<user>/PycharmProjects/` | `<ris storage>/<user>/Active/PycharmProjects/` | `~/PycharmProjects/` |
| Config (ass) | `/scratch/<user>/.analytic_signal_sst/` | `<ris storage>/<user>/Active/_analytic_signal_sst/` | `~/.analytic_signal_sst/` |
| Config (bs) | `/scratch/<user>/.brainsmash/` | `<ris storage>/<user>/Active/_brainsmash/` | `~/.brainsmash/` |
| Conda | `/scratch/<user>/miniconda3/` | `<ris storage>/<user>/Active/miniforge3/` | `~/miniforge3/` |
| Precomputed | `/scratch/<user>/Singularity/.../precomputed/` | `<ris storage>/<user>/Active/AnalyticSignalHCP/precomputed/` | rsync → `~/Tmp/` on demand (not CloudMounter) |
| HCP cache | `<chpc ceph>/.../cache` | `<ris storage>/<user>/Active/AnalyticSignalHCP_nofilt/cache` | rsync → `~/Tmp/` on demand (not CloudMounter) |

## Data Transfer

| Mechanism | From → To | Use case |
|-----------|-----------|----------|
| SSH/rsync | MacBook → RIS or CHPC | Code sync, config sync |
| SSH/rsync | CHPC `/scratch` or `/ceph` → MacBook `~/Tmp/` | **On-demand read staging** of precomputed / HCP / ceph files (replaces CloudMounter) |
| Globus (`app.globus.org`) | MacBook ↔ RIS ↔ CHPC /ceph | Large data (HCP cache, precomputed) |
| SMB (`/Volumes/<user>/Active`) | MacBook ↔ RIS `/storage3` | Direct file browsing |

**CloudMounter is retired for reads.** `/scratch/<user>/` and `/ceph/…` are reachable
over ssh/rsync from the MacBook even though they are not mountable locally; stage the
files you need into `~/Tmp/` with `rsync -avP <user>@<chpc login node>:<remote> ~/Tmp/<sub>/`
and read from there (<chpc node 1>, not the the round-robin alias, whose login02 often lacks `/scratch`;
hpc-toolkit-reference.md § CHPC login-node selection). The CloudMounter SMB mounts hang/time out and encode SSH topology
in the path — do not rely on them.

---

## Option A — Host-Keyed Config Detection

| Config file | Profile detection env var |
|---|---|
| `~/.analytic_signal_sst/config.yaml` | `ASS_HOST_PROFILE` |
| `~/.brainsmash/config/shared_config.yaml` | `BRAINSMASH_HOST_PROFILE` |

Detection logic (highest to lowest priority for both files):
1. Env var override (`macbook`, `chpc`, or `ris`)
2. `/scratch/<user>` present on filesystem → `chpc`
3. `<ris storage>/<user>` present on filesystem → `ris`
4. `HOME` starts with `/Users/` → `macbook`
5. FQDN ends with `.<chpc domain>` → `chpc`
6. FQDN starts with `<ris login prefix>` or ends with `.<ris domain>` → `ris`
7. First key in `hosts:` stanza
