Decide where to run a large conversion (local / CHPC / RIS) and
dispatch accordingly, aggregating the autochecker verdicts.

## Invocation

- `/pdf-bulk <folder-or-glob>` — convert every PDF at the path.
- `/pdf-bulk refs/pdf/` — typical: convert all organized PDFs.
- `/pdf-bulk refs/pdf/ --where chpc` — skip the interactive compute
  chooser and go straight to CHPC.
- `/pdf-bulk --status` — poll submitted jobs (per the `runner`
  recorded in `manifest.json`) and, on completion, rsync results back.

## What this command MUST do

1. **Enumerate inputs.** Resolve the glob; count PDFs; estimate total
   pages via `pdfinfo | awk '/^Pages:/{print $2}'` summed across the
   set. Skip PDFs whose manifest entry is already `verified` unless
   `--force`.

2. **Choose compute location.** If `--where` is passed, honor it.
   Otherwise prompt the user with an informed default:
   - count ≤ 10 **or** total pages ≤ 100 → suggest `local`.
   - count > 10 **or** total pages > 100 → suggest `chpc`.
   - User chooses: `local` / `chpc` / `ris`.

3. **For `local`:**
   ```bash
   bash ~/.claude/skills/marker/scripts/convert_bulk.sh \
       --input  "$INPUT" \
       --output "$PROJECT_ROOT/refs/md" \
       --config ~/.claude/skills/marker/config/bulk.json
   ```
   After the bulk run, for each produced `.md` call
   `check_conversion.py` and update the manifest. Record
   `runner = "local"`.

4. **For `chpc`:**
   - Require `$CHPC_SCRATCH` (else prompt).
   - `rsync -avh refs/pdf/ "$CHPC_USER@$CHPC_LOGIN:$CHPC_SCRATCH/$PROJECT_NAME/pdf/"`.
   - Upload `hifi.json` / `bulk.json` to
     `$CHPC_SCRATCH/$PROJECT_NAME/config/`.
   - Submit via `ssh "$CHPC_USER@$CHPC_LOGIN" sbatch --account="$CHPC_SLURM_ACCOUNT" ~/.claude/skills/marker/scripts/submit_chpc.sbatch`
     passing `--export=ALL,PROJECT_NAME=$PROJECT_NAME,CONFIG=bulk.json`. The account is the site
     value `CHPC_SLURM_ACCOUNT`; the template does not name one.
   - Record the returned `jobid` + `runner = "chpc"` against every
     involved manifest entry with status `submitted_chpc`.
   - On `--status` invocations, poll `squeue --job <id>`; when
     complete, `rsync -avh` the remote `md/`, `images/`, and `logs/`
     back into `refs/`, run the checker on each, and update the
     manifest to `converted` / `needs_review` / `rejected`.

5. **For `ris`:**
   - Same as CHPC but targeting a HEALTHY RIS login node, account
     `<ris slurm account>`, partition `general-gpu` (H100×4). Submit via
     `ssh "$RIS_USER@<ris login node>" sbatch ~/.claude/skills/marker/scripts/submit_ris.sbatch`
     — use a healthy RIS login node; do **NOT** target the node the project's RIS
     login resolver excludes by default. The `ssh …
     sbatch` form is fine — it only SUBMITS; never run the converter/python
     directly on the login node.
   - Persistent staging path: `<ris storage>/<user>/Active/<project>/`
     (do NOT use `/scratch2/` — 28-day auto-purge + prohibits
     pipeline outputs per the project's hpc_cluster_operations.md).

6. **Aggregate results.** After the run (local immediate; CHPC/RIS
   on polling completion), print a summary table:
   ```
   paper                       pages   runtime  f_risk  verdict
   ichise_2002                   11     00:42   0.063   needs_review
   herscovitch_1987              14     00:58   0.019   converted
   ...
   Totals: 47 papers, 1,902 pages, 21m14s wall, median f_risk 0.041.
   ```

7. **Auto-invoke `/pdf-verify`** on each `needs_review` entry if the
   operator accepts the chained prompt. If declined, list the stems and
   leave them for a later manual pass.

## What this command MUST NOT do

- MUST NOT launch a compute job without an explicit user selection
  (never default silently to CHPC — the compute decision is always
  the operator's).
- MUST NOT include PDFs already `verified` unless `--force` was passed.
- MUST NOT push Marker configs or `llm_services.env` into the project
  repo during rsync. Keep `llm_services.env` strictly on the submit
  host; the submit_*.sbatch templates source
  `$PROJECT_ROOT/config/llm_services.env` on the cluster node itself,
  so the key never transits via `--export` or the job's environment.
- MUST NOT delete remote scratch after the rsync-back. Leave it for
  log forensics; document a separate `--cleanup` flag for explicit
  teardown.

## Error recovery

- `ssh` auth failure to CHPC/RIS → surface the exact `ssh-add` /
  `~/.ssh/config Host` hint; don't retry blindly.
- `sbatch` queue rejection (either cluster) → report full error, suggest
  reducing `--workers`, switching the target cluster, or lowering
  `--gres=gpu:...` if the GPU partition is saturated.
- Partial completion (some PDFs converted, others failed) → per-file
  verdict in the summary table; the partial set is a valid state.
- `rsync` back failure → jobs remain in manifest as
  `submitted_<runner>`; re-run `/pdf-bulk --status` to retry fetching.
