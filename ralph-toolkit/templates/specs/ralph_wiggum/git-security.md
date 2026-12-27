---
title: "SPEC-SEC: Git Repository Security Best Practices (analytic_signal_sst)"
description: >
  Defense-in-depth security controls for preventing credential leaks,
  infrastructure exposure, and sensitive data in git-tracked files of
  the analytic_signal_sst repository.  Adapts SPEC-SEC from analytic_signal_sst
  for analytic_signal_sst's shell-based config topology and smaller surface area.
status: active
completion: complete
spec_type: convention
about:
  - security
  - infrastructure
  - testing
  - configuration
  - acceptance criteria
keywords:
  - security
  - git
  - SSH
  - credentials
  - secrets
  - .gitignore
  - rsync
  - hardcoded paths
  - OPSEC
  - defense in depth
  - RFC 2119
  - gitleaks
  - entropy scanner
  - Ralph Wiggum
  - devcontainer staging
code_keywords:
  - .gitignore
  - hpc/push.sh
  - hpc/config.sh
  - hooks/pre-commit
  - hooks/pre-push
  - scripts/install_hooks.sh
  - scripts/sanitize_env_yml.py
  - sync-sandbox.sh
  - tests/test_devcontainer_invariants.py
  - tests/test_sync_sandbox.py
related_specs:
  - depends_on: hpc_specs/hpc_cluster_agnostic.md
  - reviews: ralph_wiggum/sandbox.md
---

# SPEC-SEC: Git Repository Security Best Practices (analytic_signal_sst)

## 1. Purpose and Scope

This specification defines defense-in-depth security controls that prevent
accidental exposure of credentials, infrastructure topology, and personally
identifiable information (PII) in git-tracked files of the **analytic_signal_sst**
repository.  It applies to all files under the project root, including
source (`src/analytic_signal_sst/`, `scripts/`, `hpc/`, `hooks/`), configuration,
specifications (`specs/`), tests, notebooks (`demos/`), and devcontainer
artifacts (`.devcontainer/`, `sync-sandbox.sh`, `.host-configs/`).

analytic_signal_sst is a production fork of
[idif2025](https://github.com/jjleewustledu/idif2025), paired with a
[biorxiv preprint](https://www.biorxiv.org/content/10.1101/2025.02.16.638562v1).
The threat model assumes the repository may be:

- Made public (intentionally, for peer review and reproducibility).
- Accessed by collaborators who should not see institutional infrastructure details.
- Exfiltrated via a compromised development machine or devcontainer.
- Indexed by automated secret scanners once published.

**This is the primary SPEC-SEC for analytic_signal_sst.**  It defines the
security baseline for the project.  Sections marked ✅ COMPLETE are
enforced by pre-commit hooks and CI tests; sections marked ❌ OPEN are
deferred to the pre-release checklist (§12).

## 2. Terminology (RFC 2119)

The key words "MUST", "MUST NOT", "REQUIRED", "SHALL", "SHALL NOT",
"SHOULD", "SHOULD NOT", "RECOMMENDED", "MAY", and "OPTIONAL" in this
document are to be interpreted as described in
[RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

Status markers used throughout this spec:

- **✅ COMPLETE** — the control is enforced in the current codebase and
  has test coverage.
- **⚠ PARTIAL** — the control is partly present (e.g., pattern exists in
  `.gitignore` but not in rsync, or vice versa).
- **❌ OPEN** — the control is not yet implemented; tracked in §9.3.

## 3. Classification of Sensitive Data

### 3.1 Severity 1 — Credentials (MUST NOT appear in repo)

Material whose exposure directly enables unauthorized access:

| Category | Examples |
|---|---|
| SSH private keys | PEM headers (`BEGIN RSA PRIVATE KEY`), OpenSSH keys |
| API keys / tokens | Bearer tokens, OAuth secrets, service account JSON |
| Passwords | Database passwords, LDAP bind passwords |
| `.env` files | Environment variable files containing secrets |
| Certificate private keys | `*.pem`, `*.key` files |
| Claude Code OAuth tokens | `.credentials.json` (Keychain-managed on macOS — see §6.15) |

**Enforcement:** `.gitignore` (§4), rsync excludes (§5), pre-commit
regex scan (§7.1, §11), entropy scanner (planned, §7.3).

### 3.2 Severity 2 — Infrastructure Topology (SHOULD NOT appear in repo)

Material whose exposure reveals attack surface or organizational
structure:

| Category | Examples |
|---|---|
| Internal hostnames | `<CHPC_LOGIN_FQDN>` (login node), `<RIS_LOGIN_HOST>` |
| Internal IP addresses | RFC 1918 private addresses, cluster node IPs |
| SLURM account names | `<CHPC_SLURM_ACCOUNT>`, `<RIS_SLURM_ACCOUNT>` |
| Storage mount paths | SMB URLs, `<chpc ceph>/...`, `<ris storage>/...` |
| Shared group names | `<CHPC_GROUP>` (data-root group), `<RIS_GROUP>` |

**Guidance:** Source code and shell scripts MUST use variables
(`${SLURM_ACCOUNT}`, `${REMOTE_HOST}`, `${HPC_SCRATCH}`, etc.) resolved
at runtime from `hpc/config.sh` (see SPEC-HPC §3).  Spec documents MAY
contain these values when necessary for operational reference, but
SHOULD use placeholders where the specific value is not essential.

### 3.3 Severity 3 — User-Identifiable Paths (SHOULD be minimized)

Material that reveals usernames or personal directory structures:

| Category | Examples |
|---|---|
| Hardcoded user home paths | `~/`, `/scratch/<user>/`, `/home/<user>/`, `<ris storage>/<user>/` |
| User-specific conda prefixes | `/home/<user>/miniconda3`, `${HPC_SCRATCH}/miniforge3` |
| Bare username | `<cluster-user>` (when appearing outside `hpc/config.sh` stanzas) |

**Guidance:** Python source under `src/analytic_signal_sst/` MUST NOT contain
hardcoded user paths.  Shell scripts MUST resolve user paths via
`hpc/config.sh`.  Spec documents that serve as operational reference
MAY contain these paths when annotated as cluster-specific examples.

## 4. File-Level Controls

### 4.1 `.gitignore` Requirements

`.gitignore` MUST exclude the following credential file patterns.  Each
pattern MUST also appear in `hpc/push.sh` `RSYNC_BASE_OPTS` (§5.1) —
this bidirectional parity is the defense-in-depth invariant.

| Pattern | Status in `.gitignore` | Status in `hpc/push.sh` |
|---|---|---|
| `.env` | ✅ | ✅ |
| `.env.*` | ✅ | ✅ |
| `*.pem` | ✅ | ✅ |
| `*.key` | ✅ | ✅ |
| `credentials.json` | ✅ | ✅ |
| `secrets.yaml` | ✅ | ✅ |
| `id_rsa` | ✅ | ✅ |
| `id_ed25519` | ✅ | ✅ |
| `id_ecdsa` | ✅ | ✅ |
| `id_dsa` | ✅ | ✅ |
| `known_hosts` | ✅ | ✅ |
| `authorized_keys` | ✅ | ✅ |
| `.ssh/` | ✅ | ✅ (as `.ssh`) |
| `*.p12` | ✅ | ✅ |
| `*.pfx` | ✅ | ✅ |
| `.host-configs/` | ✅ | ✅ |
| `.git/pre-push-tested-sha` | ✅ | n/a |

**Parity gap:** ✅ CLOSED — all 16 canonical patterns now appear in
both `.gitignore` and `hpc/push.sh`.  Enforced by
`tests/test_gitignore_rsync_parity.py`.

### 4.2 `.gitattributes` ✅ COMPLETE

`.gitattributes` marks credential-like binary extensions to suppress diff
display and prevent accidental secret exposure:

```
*.pem    binary
*.key    binary
*.p12    binary
*.pfx    binary
```

Enforced by `tests/test_gitattributes.py::TestGitattributesBinaryMarkers`.
Closes §9.3 item #3.

## 5. Rsync Transfer Controls (`hpc/push.sh`)

### 5.1 Required Exclusions ✅ COMPLETE

`hpc/push.sh` `RSYNC_BASE_OPTS` (lines 67–80) excludes 16
credential file patterns (including `.host-configs`) plus `.DS_Store`,
`__pycache__`, `*.pyc`, `*.pyo`.  This matches the §4.1 credential set.

### 5.2 Regression Testing ✅ COMPLETE

`tests/test_gitignore_rsync_parity.py` enforces bidirectional parity:

- Parses both `.gitignore` and `hpc/push.sh` `RSYNC_BASE_OPTS`.
- Asserts the §4.1 canonical pattern set is a subset of both.
- Asserts bidirectional set equality between the two files'
  credential patterns.
- Fails loudly when a pattern is added to one file but not the other.
- Marked `@pytest.mark.fast` and `@pytest.mark.security`.

## 6. Source Code Controls

### 6.1 No Hardcoded Credentials ✅ COMPLETE

Source files (`src/analytic_signal_sst/**/*.py`, `scripts/*.sh`, `hpc/*.sh`,
`hooks/*`, `*.sbatch`) MUST NOT contain:

- Passwords, tokens, or API keys.
- SSH private key material (PEM headers or OpenSSH key content).
- SSH `known_hosts` entries.

**Enforcement:** `hooks/pre-commit` gate 1 scans staged files for AWS
access key IDs (`AKIA[0-9A-Z]{16}`), OpenSSH/PEM private key headers
(`BEGIN (RSA|OPENSSH|EC|DSA|PGP) PRIVATE KEY`), and `api_key=` /
`secret_key=` / `bearer_token=` assignments.  See §11 for the full
pattern list.

**Working-tree backstop:** `tests/test_source_credentials.py` scans all
git-tracked `.py`/`.sh`/`.sbatch` source files for 29 credential
patterns, 7 private key headers, and SSH known_hosts entries.  Marked
`@pytest.mark.fast` and `@pytest.mark.security`.  Closes §9.3 #8.

### 6.2 No Hardcoded User Paths in Python Source ✅ COMPLETE

analytic_signal_sst resolves runtime paths via the `Config` singleton
(`Config().get("paths.<key>")`), which reads
`~/.analytic_signal_sst/config.yaml` on first access and dispatches by
`ASS_HOST_PROFILE` (e.g. `devcontainer`, `chpc`, `macbook`).  Shell
scripts resolve paths via `hpc/config.sh`, which is the single source
of truth for cluster-specific values.

The rule for analytic_signal_sst is therefore:

> All Python paths in `src/analytic_signal_sst/` MUST come from CLI arguments,
> `pyproject.toml`, or `$PWD`-relative resolution.  Runtime
> cluster-specific values (`REMOTE_HOST`, `SLURM_ACCOUNT`,
> `HPC_SCRATCH`, `CEPH_DATA_ROOT`) belong exclusively to shell scripts
> that source `hpc/config.sh`.

**Enforcement:** `tests/test_source_hardcoded_paths.py` scans all
git-tracked `.py` files under `src/analytic_signal_sst/` for 6 hardcoded path
patterns (macOS home, HPC scratch/home, RIS storage, conda prefixes),
skipping comments and blank lines.  Includes coverage meta-test
(>5 files scanned) and synthetic positive/negative pattern tests.
Marked `@pytest.mark.fast` and `@pytest.mark.security`.  Closes §9.3
#9.

Re-evaluate when a concrete Python consumer appears (nnU-Net
subpackage needing cross-cluster model-weights resolution, or AG
reporting needing CEPH data-root lookup) — at that point, extend the
`Config` singleton rather than inventing a variant.

### 6.3 No SLURM Account Names in Source ✅ COMPLETE

SLURM account names (`<CHPC_SLURM_ACCOUNT>`, `<RIS_SLURM_ACCOUNT>`)
MUST NOT appear in source code outside `hpc/config.sh`.  All shell
scripts MUST reference `${SLURM_ACCOUNT}` after sourcing
`hpc/config.sh` (directly or transitively via `scripts/_common.sh`).

**Current state:** `hpc/config.sh` is the documented single source of
truth (SPEC-HPC §3.3).  The pre-existing `scripts/loop-submit-*.sh`
scripts are undergoing migration per SPEC-HPC §12 P1-5 (P1-5 migrated
the `loop-submit-inputf-adhoc.sh` script to `hpc/submit.sh`); remaining
scripts are still SHOULD-level non-compliant.

**Enforcement:** `tests/test_source_slurm_accounts.py` scans all
git-tracked `*.sh` / `*.sbatch` / `hooks/*` files for literal account
names (`<slurm account>`, `<ris slurm account>`) and verifies any script that
references `${SLURM_ACCOUNT}` sources `hpc/config.sh` (directly or
transitively via `scripts/_common.sh`).  Marked `@pytest.mark.fast`
and `@pytest.mark.security`.  Closes §9.3 #10.

### 6.4 No Internal Hostnames in Source ✅ COMPLETE

Internal hostnames (`*.<chpc domain>`, `*.<ris domain>`, `<ris login glob>`)
MUST NOT appear in Python source or shell scripts outside the
following exemptions:

- `hpc/config.sh` — defines `REMOTE_HOST` as the single source of
  truth (this is the SPEC-SEC §6.4 exemption for cluster config).
- `hooks/pre-commit`, `hooks/pre-push` — login-node detection (grep
  pattern `<chpc domain regex>|^<ris login prefix>`);
  `.devcontainer/init-firewall.sh` is the corresponding exemption for
  firewall allowlist targets.
- `.devcontainer/init-firewall.sh` — firewall allowlist target
  verification.

**Enforcement:** `tests/test_source_hostnames.py` scans all
git-tracked shell and Python files for internal hostname patterns,
verifies exempt files exist, and checks `${REMOTE_HOST}` sourcing
chains.  Marked `@pytest.mark.fast` and `@pytest.mark.security`.
Closes §9.3 #11.

### 6.5 No CloudMounter Paths in Source

CloudMounter mount names (e.g., `CloudMounter-scratch<user><chpc login glob>`)
encode SSH connection topology and MUST NOT appear in analytic_signal_sst source
or shell scripts.  analytic_signal_sst does not use CloudMounter in any script or
notebook path; this is enforced by absence rather than active scan.

**Guidance:** if a future script references CloudMounter, it MUST be
added to a sanitization table in a release sanitizer module (§12.3).

### 6.6 No Internal IP Addresses in Source ✅ COMPLETE

RFC 1918 private IP addresses (`10.0.0.0/8`, `172.16.0.0/12`,
`192.168.0.0/16`) MUST NOT appear in source or shell scripts.
`hpc/config.sh` is exempted as the single source of truth for
infrastructure.

**Enforcement:** `tests/test_source_ip_addresses.py` scans all
git-tracked `.py` files under `src/analytic_signal_sst/` and all `.sh`/`.sbatch`/
`hooks/*` files for RFC 1918 address patterns with DOI false-positive
suppression.  Includes coverage meta-tests (≥20 Python files, ≥5
shell files) and synthetic positive/negative pattern tests.  Marked
`@pytest.mark.fast` and `@pytest.mark.security`.  Closes §9.3 #12.

### 6.7 No SMB URLs in Source ✅ COMPLETE

SMB URLs (`smb://<ris storage host>/...`) MUST NOT appear in
source or shell scripts.  Currently no violations.

**Enforcement:** `tests/test_source_smb_urls.py` scans all
git-tracked `.py` files under `src/analytic_signal_sst/` and all `.sh`/`.sbatch`/
`hooks/*` files for the `smb://` pattern with comment-line skipping.
Includes coverage meta-tests (≥20 Python files, ≥5 shell files) and
synthetic positive/negative pattern tests.  Marked `@pytest.mark.fast`
and `@pytest.mark.security`.  Closes §9.3 #13.

### 6.8 No Sensitive Data in Jupyter Notebooks ✅ COMPLETE

`examples/*.ipynb` are 29 legacy exploratory notebooks tracked in git.
They MUST NOT contain Severity 1 credential material.  Severity 2/3
infrastructure paths present in seven known legacy notebooks are
allowlisted as accepted risks (§9.2); new notebooks MUST NOT introduce
any Severity 2/3 patterns.

**Release sanitization:** if notebooks are included in the public
release, a release sanitizer (§12.3) MUST walk `examples/*.ipynb` cell
output and source content, applying the same placeholder substitutions
as shell and spec documents.  The `.gitignore` excludes `.ipynb_checkpoints/`
and `*_executed.ipynb`; the `examples/` directory is tracked because
those notebooks pre-date the rule.

**Enforcement:** `tests/test_notebook_sensitive_data.py` — 8 tests
covering Severity 1 scan, Severity 2/3 scan for non-allowlisted
notebooks, meta-checks for coverage (≥20 files), allowlist validity,
stale-entry detection, and size bound.  Marked `@pytest.mark.unit` and
`@pytest.mark.security`.  Closes §9.3 #14.

### 6.9 No Sensitive Data in Infrastructure Files ✅ COMPLETE

Infrastructure configuration files (Dockerfiles, CI workflows,
devcontainer configuration) MUST NOT contain Severity 1–3 sensitive
data.  Files in scope:

- `.devcontainer/Dockerfile`
- `.devcontainer/devcontainer.json`
- `.devcontainer/init-firewall.sh`
- `.github/workflows/*.yml`

**Enforcement:** `tests/test_infrastructure_file_security.py` scans all
infrastructure files for Severity 1 credential patterns (8 regex
patterns including AWS keys, PEM headers, GCP/GitHub/Slack/Azure/
Anthropic tokens, generic credential assignments), Severity 2 internal
hostnames and SLURM account names, and Severity 3 user-identifiable
paths.  `init-firewall.sh` is exempted from Severity 2/3 checks per
§6.4 (SSH-block self-test intentionally references internal hosts).
Marked `@pytest.mark.fast` and `@pytest.mark.security`.  Closes §9.3
#15.

### 6.10 No Group/Share Names in Source

Shared filesystem group names (e.g., `<CHPC_GROUP>`) MUST NOT appear
in source or shell scripts outside `hpc/config.sh`.  `CEPH_DATA_ROOT`
in `hpc/config.sh` embeds the group name in the literal path — that
file is the documented single source of truth and is covered by the
§12.3 release sanitizer.

### 6.11 No Sensitive Data in Hook Scripts ✅ COMPLETE

Git hook scripts (`hooks/pre-commit`, `hooks/pre-push`) are
extensionless executable shell scripts that run automatically on
every commit/push.  They MUST NOT contain Severity 1 credential
material.  They MAY contain internal hostname patterns for login-node
detection (see §6.4 exemptions).

**Current state:** both hooks are covered by the §6.4 hostname
exemption for login-node grep patterns.  No Severity 1 material is
present.

**Enforcement:** `tests/test_hook_file_security.py` scans both hook
files for Severity 1 credentials (12 pattern families including AWS
keys, PEM headers, API keys, JWTs, passwords, DB connection strings,
SSH known_hosts entries), Severity 2 infrastructure topology
(CloudMounter paths, RFC 1918 IPs, SMB URLs, group names, SLURM
account names, internal hostnames with §6.4 exemptions), and
Severity 3 user-identifiable paths.  Also verifies git tracking and
executable permissions.  Lines that are part of the pre-commit grep
pattern invocation are excluded from Severity 1 scanning to prevent
false positives.  Marked `@pytest.mark.fast` and
`@pytest.mark.security`.  Closes §9.3 #16.

### 6.12 Marimo Notebooks

analytic_signal_sst uses marimo (`.py`) notebooks exclusively.  Legacy `.ipynb`
files are deprecated; no new notebooks use `.ipynb`.  Security rules:

- Marimo notebook **source files** MUST NOT contain Severity 1–2 material
  (hardcoded credentials, infrastructure topology).
- `marimo export html` output MUST NOT be committed if it embeds credentials
  in cell output.
- `.ipynb` files remain in `.gitignore` (belt-and-suspenders; no `.ipynb`
  expected in the working tree).

### 6.13 No Sensitive Data in Environment/Dependency YAML Files ✅ COMPLETE

`environment.yml` MUST NOT contain:

- `prefix:` lines with machine-local conda paths (§3.3 Severity 3).
- macOS-only packages (`appnope`, `libcxx`, `python_abi`) that would
  break Linux container rebuilds.
- In-repo editable package entries (re-installed via `-e` in
  `postCreateCommand`).

**Current state:** `scripts/sanitize_env_yml.py` implements this
sanitization; `sync-sandbox.sh` step 4 invokes it on every devcontainer
rebuild.  `tests/test_sanitize_env_yml.py` covers 20+ cases.

**Resolved:** the tracked `environment.yml` at the repo root has been
reconciled: `name: analytic_signal_sst`, `python>=3.12`, `conda-forge` channel,
no `prefix:` line, no legacy `jupyter` dep.  Consistent with
`pyproject.toml` (requires Python ≥ 3.12) and devcontainer
(`CONDA_ENV_NAME=analytic_signal_sst`).  Closes §9.3 #17.

### 6.14 No Sensitive Data in Claude Code Configuration Files ✅ COMPLETE

`.claude/settings.local.json` (if created by Claude Code locally) is
machine-specific and MUST NOT be tracked.  `.gitignore` explicitly lists
`.claude/settings.local.json` (line 183).  Tested by
`tests/test_claude_config_security.py::TestClaudeSettingsLocalExclusion`.
Closes §9.3 item #18.

### 6.15 Devcontainer Staging Area (Ralph Wiggum)

The devcontainer staging area `.host-configs/` (created by
`sync-sandbox.sh` as `initializeCommand`) is gitignored but holds
sanitized copies of host dotfolders and exported conda environments
that are subsequently copied into the container by `postCreateCommand`.
This creates three security surfaces:

1. **Host leak** — plaintext host state lives in a project
   subdirectory.  A malicious agent turn inside the container can
   read it.
2. **Rsync leak** — if `.host-configs/` is ever pushed via
   `hpc/push.sh` (not today; see §5.1), institutional HPC storage ingests
   host-private state.
3. **Container leak** — the `cp -a .host-configs/.claude/. ...` step
   in `postCreateCommand` places host-private state inside the
   container's named volume, where it persists across rebuilds unless
   "Rebuild Container Without Cache" is used.

**Controls:**

- `sync-sandbox.sh` step 3 MUST stage `~/.claude` from an **allowlist**,
  not copy the directory minus an exclude list (operator rulings,
  2026-11-03: "Secrets such as Claude account information and
  account-related keys must never leave this MacBook." / "3. Fix
  sync-sandbox.sh, the cause of exposure 2."). The toolkit's stager had
  shipped `rsync -a --delete ~/.claude/ …` with no excludes at all — the
  state this section once marked COMPLETE was never in the toolkit copy —
  and a staged copy reached RIS world-readable. Required behaviour:
  - copy only `CLAUDE_STAGE_ITEMS` (default `CLAUDE.md agents commands
    skills docs hpc-toolkit prompts workflows statusline-command.sh`),
    dereferencing symlinks, excluding `skills/synced/`, `skills/.trash/`
    and `*.env`;
  - refuse (exit 3) when an override names account state: `.credentials*`,
    `.claude.json*`, `history*.jsonl`, `projects/`, `sessions/`,
    `file-history/`, `paste-cache/`, `shell-snapshots/`, `todos/`,
    `telemetry/`, `statsig/`, `debug/`, `backups/`, `downloads/`,
    `remote-settings*`, `daemon*`, `stats-cache.json`, `ide/`, `plugins/`,
    `cache/`, `memory/`, …;
  - reduce `settings.json` to `model`, `theme` and
    `permissions.{allow,deny,ask,defaultMode}` (hooks and statusLine point
    at host paths; `env` may hold tokens);
  - make `.host-configs/` mode 700 (files 600), rebuild `.claude/` on every
    run, and refuse unless git confirms `.host-configs/` is ignored, the
    host is macOS, and the project is on a local filesystem.

- `hpc/push.sh` `RSYNC_BASE_OPTS` MUST add `--exclude='.host-configs'`
  as belt-and-suspenders against future manifest rows that cover the
  project tree via rsync.

- `sandbox.md §2c` already documents that `.credentials.json` is
  not staged on macOS (Keychain-managed).  This spec reinforces:
  even on Linux hosts where `.credentials.json` exists as a plain
  file, the allowlist above guarantees it is not staged.

- **No token-bearing file** (`~/.claude.json`, `.credentials.json`,
  any OAuth artifact) MAY be copied between host and container in
  either direction (`sandbox.md §13`).  Manual login inside the
  container on each rebuild is the accepted workaround.

**Current state:** ✅ COMPLETE (re-done 2026-11-03) — the toolkit's
`ralph-toolkit/bin/sync-sandbox.sh` stages the allowlist above. Verified
by claude-infra `tests/test_sync_sandbox.sh` (fake HOME). Projects carry a
copy of the stager: re-run `ralph-toolkit-sync.sh` in each, and delete any
`.host-configs/.claude/` written by the old version. Closes §9.3 #1.

**Enforcement:** `tests/test_sync_sandbox.py` MUST assert the exclude
list is present and covers at least the 15 exclusion patterns above.

## 7. Pre-Commit and Pre-Push Scanning

### 7.1 Pre-Commit Hook ✅ COMPLETE (with gaps in §7.3)

`hooks/pre-commit` implements four gates:

1. **Gate 0 — Login-node guard.**  Refuses to run on CHPC or RIS
   login nodes (hostname grep `<chpc domain regex>|^<ris login prefix>`).  Rationale:
   ruff + pytest would exhaust the 15 min / 64 GB login-node budget.
2. **Gate 1 — Secret scan on staged files.**  Lightweight grep over
   staged content for AWS access keys, PEM/OpenSSH private key
   headers, and `api_key=`/`secret_key=`/`bearer_token=` assignments
   of ≥16 base64 characters.  See §11 for the full pattern list.
3. **Gate 1b — Spec frontmatter check.**  Every `specs/*.md`
   (except README.md) MUST begin with `---` per the convention in
   `~/.claude/commands/update-specs-lookup.md`.
4. **Gate 2 — Ruff lint** (`conda run -n analytic_signal_sst ruff check src/ tests/`).
5. **Gate 3 — Fast pytest tier** (`-m fast`, fallback `-m 'not slow'`).

All gates exit non-zero on failure.  Bypass: `git commit --no-verify`.

### 7.2 Pre-Push Hook ✅ COMPLETE

`hooks/pre-push` implements:

- **Login-node guard** (same detection as pre-commit).
- **SHA-based deduplication** — if tests have already passed for the
  current HEAD, skip re-running (stamp file
  `.git/pre-push-tested-sha`, which is also in `.gitignore`).
- **Phase 1 — Differential testing.**  Maps changed `src/` files to
  test counterparts (both `testModule.py` camelCase and
  `test_module.py` snake_case), runs first, fail-fast.
- **Phase 2 — Full mid-tier in parallel.**  `pytest -n auto --dist loadscope`
  with `-m 'not fast and not slow'` (fallback `-m 'not slow'`).

Bypass: `git push --no-verify`.

### 7.3 Recommended Additional Scanning ✅ COMPLETE

1. **High-entropy string detection.** ✅ COMPLETE — Ported
   `src/analytic_signal_sst/entropy_scanner.py` to
   `src/analytic_signal_sst/entropy_scanner.py` (Shannon entropy > 4.5 bits/char,
   min length 20, 5 cloud credential patterns per §11.2).  Integrated
   as Gate 0.5 in `hooks/pre-commit` before the regex grep.
   `tests/test_entropy_scanner.py` provides 35 tests across 6 classes
   (marked `@pytest.mark.fast` and `@pytest.mark.security`).  Closes
   §9.3 item #4.
2. **Gitleaks pre-commit integration.** ✅ COMPLETE — `.gitleaks.toml`
   at project root configures allowlist (8 security test files, hooks,
   spec docs, bytecode) and 3 custom rules (SLURM accounts, internal
   hostnames, CloudMounter paths).  Integrated as Gate 0.7 in
   `hooks/pre-commit` between entropy scanner and regex grep.
   Gracefully skips when gitleaks is not installed (macOS without
   brew install); enforces when present (devcontainer).
   `tests/test_gitleaks_config.py` validates config structure (8
   tests); `tests/test_gitleaks_integration.py` validates scanner
   behavior (3 tests, skip when absent).  All marked
   `@pytest.mark.fast` and `@pytest.mark.security`.  Closes §9.3
   item #5.
3. **Detect-secrets baseline.**  Optional; only required if the
   gitleaks + entropy scanner combo proves insufficient.

### 7.4 GitHub Actions CI Security Workflow ✅ COMPLETE

`.github/workflows/security.yml` defines two independent jobs:

1. **`security-tests`** — checks out code, sets up Python 3.12,
   installs `.[dev]`, runs `pytest -m security -v --tb=short`.
2. **`gitleaks`** — checks out with full history (`fetch-depth: 0`),
   runs `gitleaks/gitleaks-action@v2`.

Both trigger on push to `main` and PRs targeting `main`.  The
`security` marker was already registered in `pyproject.toml` (§10.1).

**Enforcement:** `tests/test_ci_security_workflow.py` parses the
workflow YAML and verifies triggers, pytest security marker step,
gitleaks step, and action versions.  9 tests across 4 test classes.
Marked `@pytest.mark.fast` and `@pytest.mark.security`.  Closes §9.3
item #6.

## 8. Specification Document Guidelines

### 8.1 Permitted Content in Specs

Specification documents (`specs/*.md`) serve as operational reference
and MAY contain infrastructure-specific values when necessary for
comprehension.  However:

- Specs MUST NOT contain credential material (Severity 1).
- Specs SHOULD minimize infrastructure topology exposure (Severity 2)
  by using placeholders (`<CHPC_LOGIN_FQDN>`, `<CHPC_SLURM_ACCOUNT>`,
  `<RIS_LOGIN_HOST>`, etc.) where the specific value is not essential.
- Specs that document cluster resources as operational reference MUST
  annotate values as such (e.g., "resolved at runtime from
  `hpc/config.sh`" or in a table labeled "Cluster Resources").

### 8.2 analytic_signal_sst Spec Inventory

| Spec | Severity 2/3 content | Status |
|---|---|---|
| `hpc_cluster.md` | CHPC/RIS hostnames, accounts, paths as cluster reference | Accepted (§9.2) |
| `nnunet_segmentation.md` | None currently; draft/spec-only | Clean |
| `sandbox.md` | Reference-implementation paths to `analytic_signal_sst`; `<chpc login alias>` / `<ris login prefix>` not literal | Accepted with minor cleanup (§9.3 #19) |
| `git-security.md` (this) | Placeholders only | Clean |

## 9. Audit Findings

### 9.1 Existing Controls (Working as Intended)

| Control | Test Coverage |
|---|---|
| `.gitignore` excludes 13 credential patterns | `tests/test_sync_sandbox.py` (partial) |
| `hpc/push.sh` excludes 15 credential patterns | None yet — §9.3 #7 |
| No SSH private keys in tracked files | Implicit via `.gitignore` + §9.1 audit |
| `hooks/pre-commit` 4-gate enforcement | Manual audit; §9.3 #16 adds test |
| `hooks/pre-push` SHA-dedup + differential | Manual audit; §9.3 #16 adds test |
| Devcontainer invariants (Dockerfile, firewall) | `tests/test_devcontainer_invariants.py` |
| environment.yml sanitization for cross-platform safety | `tests/test_sanitize_env_yml.py` |
| Submit-script SPEC-HPC §3.3 compliance | `tests/test_submit_scripts_spec_hpc_3_3.py` |
| Single entry point dispatch (SPEC-HPC §12.5) | `tests/test_submit_single_entrypoint_spec_hpc_12_5.py` |
| HPC config required-variables guard | `tests/test_config_require_vars.py` |
| Volatile storage path hygiene | `tests/test_volatile_storage.py` |

### 9.2 Accepted Risks

| Item | Content | Justification |
|---|---|---|
| `hpc_cluster.md` | CHPC/RIS hostnames, accounts, paths | Cluster resource reference; SPEC-HPC requires operational visibility |
| `hpc/config.sh` | Literal hostnames, accounts, data-root paths | Documented single source of truth; §6.2–6.4 exemption |
| `.devcontainer/init-firewall.sh` | Firewall allowlist domains | Security control itself; needs to name destinations |
| `hooks/pre-commit`, `hooks/pre-push` | Login-node hostname patterns (`<chpc domain regex>`, `^<ris login prefix>`) | Detection target by design |
| `examples/*.ipynb` (29 files, 7 allowlisted) | Legacy user paths in notebook cell output | Pre-date security spec; Severity 2/3 allowlisted per §9.2; Severity 1 clean per §6.8 |
| ~~`environment.yml` Python 3.8 / env `dynesty`~~ | ~~Correctness concern, not security~~ | ✅ Fixed — §9.3 #17 |

### 9.3 Open Improvements

Ordered by blast radius, most urgent first:

| # | Item | Spec section | Urgency |
|---|---|---|---|
| 1 | ✅ `sync-sandbox.sh` step-3 rsync exclude list (Ralph Wiggum staging leak) | §6.15 | **DONE** |
| 2 | ✅ `hpc/push.sh` `--exclude='.host-configs'` | §5.1 | **DONE** |
| 3 | ✅ Create `.gitattributes` with `*.pem`/`*.key`/`*.p12`/`*.pfx` binary markers | §4.2 | **DONE** |
| 4 | ✅ Port `entropy_scanner.py` from ass; wire into `hooks/pre-commit` | §7.3 | **DONE** |
| 5 | ✅ Wire `gitleaks` binary into `hooks/pre-commit` | §7.1, §7.3 | **DONE** |
| 6 | ✅ Create `.github/workflows/security.yml` | §7.4 | **DONE** |
| 7 | ✅ `tests/test_gitignore_rsync_parity.py` | §5.2 | **DONE** |
| 8 | ✅ `tests/test_source_credentials.py` (working-tree scan) | §6.1 | **DONE** |
| 9 | ✅ `tests/test_source_hardcoded_paths.py` (Python) | §6.2 | **DONE** |
| 10 | ✅ `tests/test_source_slurm_accounts.py` | §6.3 | **DONE** |
| 11 | ✅ `tests/test_source_hostnames.py` | §6.4 | **DONE** |
| 12 | ✅ `tests/test_source_ip_addresses.py` | §6.6 | **DONE** |
| 13 | ✅ `tests/test_source_smb_urls.py` | §6.7 | **DONE** |
| 14 | ✅ `tests/test_notebook_sensitive_data.py` (examples/; 8 tests: Sev 1 scan, Sev 2/3 scan, allowlist meta) | §6.8 | **DONE** |
| 15 | ✅ `tests/test_infrastructure_file_security.py` (Sev 1–3 scan of devcontainer + CI files) | §6.9 | **DONE** |
| 16 | ✅ `tests/test_hook_file_security.py` + hook-spec compliance | §6.11, §7.1, §7.2 | **DONE** |
| 17 | ✅ Reconcile `environment.yml` Python version + env name (`dynesty` → `analytic_signal_sst`, 3.8 → 3.12) | §6.13 | **DONE** |
| 18 | ✅ Add `.claude/settings.local.json` to `.gitignore` | §6.14 | **DONE** |
| 19 | Annotate/replace `~/PycharmProjects/analytic_signal_sst/` references in `sandbox.md` with `<REFERENCE_PROJECT>` placeholder | §8.1 | Low (deferred to release sanitizer pass) |
| 20 | Release sanitizer module (§12.3) | §12.3 | Deferred to release time |
| 21 | Release branch automation (§12.8) | §12.8 | Deferred to release time |

~~Add `*.p12` and `*.pfx` to `.gitignore` as part of item #3.~~ ✅ Done — added to `.gitignore` secrets section.

## 10. Testing Requirements Summary

| Test file | What it verifies | Spec section | Status |
|---|---|---|---|
| `tests/test_devcontainer.py` | Byte-equality of devcontainer files with ass reference | §6.9 | ✅ |
| `tests/test_devcontainer_invariants.py` | Structural invariants of Dockerfile + init-firewall.sh | §6.9 | ✅ |
| `tests/test_sync_sandbox.py` | sync-sandbox.sh §8 invariants, self-ignore idempotency, `.credentials.json` not staged | §6.15 | ⚠ (needs exclude-list assertions) |
| `tests/test_sanitize_env_yml.py` | environment.yml sanitization (prefix, macOS-only, local editable) | §6.13 | ✅ |
| `tests/test_environment_yml_consistency.py` | environment.yml name, Python version, channels, core deps, no prefix/jupyter | §6.13 | ✅ #17 |
| `tests/test_config_require_vars.py` | `hpc/config.sh` required variables | §3, §6.3, §6.4 | ✅ |
| `tests/test_submit_scripts_spec_hpc_3_3.py` | Submit scripts comply with SPEC-HPC §3.3 | §6.3 | ✅ |
| `tests/test_submit_single_entrypoint_spec_hpc_12_5.py` | Single entry-point dispatch | SPEC-HPC | ✅ |
| `tests/test_hpc_submit_dry_run.py` | Dry-run validation | SPEC-HPC | ✅ |
| `tests/test_volatile_storage.py` | No `/scratch2`, `/tmp` hard-codes | §6.2 | ✅ |
| `tests/test_gitignore_rsync_parity.py` | Bidirectional §4.1/.gitignore/push.sh parity | §4, §5 | ✅ |
| `tests/test_source_credentials.py` | Working-tree credential scan (29 patterns + 7 key headers + known_hosts) | §6.1 | ✅ #8 |
| `tests/test_gitattributes.py` | `.gitattributes` binary markers for credential-like files | §4.2 | ✅ #3 |
| `tests/test_source_hostnames.py` | No internal hostnames in source | §6.4 | ✅ #11 |
| `tests/test_source_slurm_accounts.py` | No SLURM account names in source | §6.3 | ✅ #10 |
| `tests/test_source_hardcoded_paths.py` | No hardcoded user paths in Python source (6 patterns, conda prefixes) | §6.2 | ✅ #9 |
| `tests/test_infrastructure_file_security.py` | Dockerfile/CI/devcontainer Severity 1–3 | §6.9 | ✅ #15 |
| `tests/test_hook_file_security.py` | Hook file Severity 1–3 scan, git tracking, executable perms | §6.11 | ✅ #16 |
| `tests/test_source_ip_addresses.py` | No RFC 1918 private IPs in Python/shell source (DOI false-positive suppression) | §6.6 | ✅ #12 |
| `tests/test_source_smb_urls.py` | No hardcoded SMB URLs in Python/shell source (comment-line skipping) | §6.7 | ✅ #13 |
| `tests/test_gitleaks_config.py` | .gitleaks.toml structure (allowlists, custom rules, TOML validity) | §7.3 | ✅ #5 |
| `tests/test_gitleaks_integration.py` | gitleaks scanner behavior (config acceptance, working tree, synthetic detection; skip when absent) | §7.3 | ✅ #5 |
| `tests/test_notebook_sensitive_data.py` | examples/*.ipynb Severity 1 + Sev 2/3 scan (8 tests) | §6.8 | ✅ #14 |
| `tests/test_entropy_scanner.py` | entropy_scanner module (35 tests: Shannon entropy, credential patterns, file/staged scanning) | §7.3 | ✅ #4 |
| `tests/test_ci_security_workflow.py` | `.github/workflows/security.yml` structure (triggers, pytest -m security, gitleaks) | §7.4 | ✅ #6 |
| `tests/test_release_readiness.py` (planned) | Package installability, docs | §12.6 | ❌ |
| `tests/test_release_branch.py` (planned) | Release branch automation | §12.8 | ❌ #21 |

### 10.1 Security Marker

When test files for items §9.3 #7–#16 land, each MUST carry both
`@pytest.mark.fast` (so pre-commit catches it) and
`@pytest.mark.security` (so `.github/workflows/security.yml`
can collect them via `-m security`).  `pyproject.toml` registers the
`security` marker (alongside `fast` and `slow`).  ✅ COMPLETE.

## 11. Lightweight Secret Scanning

### 11.1 Current Pre-Commit Pattern Set

`hooks/pre-commit` gate 1 (§7.1) scans staged file content for:

| Pattern | Regex | Rationale |
|---|---|---|
| AWS access key | `AKIA[0-9A-Z]{16}` | IAM access key ID |
| SSH / PGP private key | `-----BEGIN (RSA\|OPENSSH\|EC\|DSA\|PGP) PRIVATE KEY-----` | Any PEM-wrapped private key |
| Generic credential assignment | `(aws_secret_access_key\|api[_-]?key\|secret[_-]?key\|bearer[_-]?token)\s*[:=]\s*["'][A-Za-z0-9+/=_-]{16,}` | Config-style assignment of ≥16-char base64 token |

### 11.2 Parity Target (ass §11.2)

The ass spec enumerates five named patterns plus a high-entropy catch-all.
For analytic_signal_sst parity, add:

| Pattern | Regex |
|---|---|
| GCP API key | `AIza[0-9A-Za-z_-]{35}` |
| GitHub PAT | `gh[pousr]_[A-Za-z0-9_]{36,}` |
| Slack token | `xox[baprs]-[A-Za-z0-9-]+` |
| Azure storage | `AccountKey=[A-Za-z0-9+/=]{88}` |
| High-entropy catch-all | Shannon entropy > 4.5 bits/char, length ≥ 20 (entropy_scanner §7.3) |

These additions land with §9.3 open item #4 (entropy scanner port) and
can be backported to the regex in `hooks/pre-commit` at the same time.

### 11.3 Limitations

The current scanner is intentionally lightweight.  It does NOT detect:

- Secrets split across multiple lines.
- Secrets in environment variable assignments with shell indirection
  (`export API_KEY="$(cat ...)"` style).
- Encoded or encrypted secrets.
- Secrets in binary files (skipped by design via `git diff --numstat`
  binary detection).

Comprehensive scanning with `gitleaks` (§7.3, §9.3 #5) and `trufflehog`
(§12.5) is REQUIRED before public release.

## 12. Public Release Readiness Checklist

**Status: explicitly deferred to release time.**  These are pre-release
gates, not day-to-day development requirements.  They are tracked in
§9.3 (#20, #21) and will be addressed when the repository is prepared
for public peer review.  All development-phase security controls (§1–11)
are implemented and tested.

This section defines the security gates that MUST be satisfied before
the repository is made publicly accessible for peer review.

### 12.1 Pre-Release Principle

The repository MUST be publishable in a state where:

1. No credential material exists in any commit in the published history.
2. Infrastructure topology exposure is minimized to what is necessary
   for reproducibility.
3. Scientific content (source, tests, demos) is functional without
   institutional infrastructure access.

### 12.2 Git History Sanitization ❌ OPEN

Before public release, scan the full history (`git log -p --all`) for
credential material.  If any Severity 1 content is found (even if
later removed), the history MUST be rewritten via `git filter-repo`
and affected credentials rotated.

Acceptance criterion: `gitleaks detect --source=. --log-opts="--all"`
returns zero findings.

### 12.3 Configuration File Sanitization ❌ OPEN

Files exempt from §6.2–6.4 during development MUST be sanitized before
release:

- `hpc/config.sh` — replace literal hostnames, accounts, user paths,
  and group names with placeholder values (`<CHPC_LOGIN_FQDN>`,
  `<CHPC_SLURM_ACCOUNT>`, `<RIS_LOGIN_HOST>`, `<RIS_SLURM_ACCOUNT>`,
  `<HPC_USERNAME>`, `<CHPC_GROUP>`, `<CEPH_PATH>`).

analytic_signal_sst's configuration surface is YAML at `config/config.yaml`
plus dotfolder symlinks under `~/.analytic_signal_sst/`.  The `Config`
singleton reads on first access.  The release sanitizer therefore covers two
surfaces: `hpc/config.sh` (shell, containing cluster-specific values) and
`config/config.yaml` (YAML, containing path profiles including the
`devcontainer:` stanza).

Tracked §9.3 open item #20 (release sanitizer module).

### 12.4 Specification Document Sanitization ❌ OPEN

Specs that serve as operational reference MAY contain cluster-specific
values (§8.1).  At release time, the sanitizer MUST apply
`SPEC_REPLACEMENTS` (ported from ass) to:

- `specs/hpc_cluster.md` — hostnames, accounts, group names, user
  paths.
- `specs/ralph_wiggum/sandbox.md` — reference-project paths to
  `analytic_signal_sst` (or replace wholesale with
  `<REFERENCE_PROJECT>`).

Alternatively, specs MAY be excluded from the public release entirely.

### 12.5 Comprehensive Secret Scanning ❌ OPEN

Before public release, the FULL repository (including history) MUST
be scanned with at least one of:

- `gitleaks detect --source=. --log-opts="--all"` (preferred; already
  installed in devcontainer).
- `trufflehog git file://.` (independent verification).
- `detect-secrets scan --all-files` with a reviewed baseline.

Any findings MUST be resolved (removed, rotated, or allowlisted with
justification) before the repository is made public.

### 12.6 Functional Verification ❌ OPEN

The public repository MUST be usable by a reviewer without institutional
infrastructure access:

- [ ] `pip install -e ".[dev]"` succeeds on a clean clone.
- [ ] `pytest tests/ -m fast` passes (Tier 1 — mocked tests only).
- [ ] `README.md` documents the scientific methodology adequately.
- [ ] No script fails hard when `hpc/config.sh` falls through to a
  non-institutional environment (currently `_detect_hpc_target` exits with
  an error — this MUST either degrade gracefully or be clearly
  documented as HPC-only).

### 12.7 Sensitive Path Inventory ❌ OPEN

Before release, generate and review:

```bash
# The patterns are the site's own (SENSITIVE_PATTERNS in ~/.config/claude-infra/site.conf).
PATS="$(sed -n 's/^SENSITIVE_PATTERNS=//p' ~/.config/claude-infra/site.conf | tr -d '"' | tr ' ' '|')"
git log --all -p | grep -nE "$PATS" > /tmp/sensitive_path_inventory.txt
```

Review every finding and confirm it is (a) removed by history rewrite,
(b) in a file excluded from the public repo, or (c) acceptable for
public visibility (generic example, annotated cluster reference).

### 12.8 Release Branch Strategy ❌ OPEN

RECOMMENDED approach:

1. Create `public-release` branch from `main`.
2. Run release sanitizer (§12.3, §12.4) on that branch.
3. Verify §12.5, §12.6, §12.7.
4. Push sanitized branch to a new public GitHub repository.
5. Maintain `main` as the private working branch with full
   infrastructure details.
6. Cherry-pick scientific changes from `main` → `public-release` as
   needed.

Tracked §9.3 open item #21.  Reference implementation:
`analytic_signal_sst/src/analytic_signal_sst/release_branch.py`.

## 13. References

- RFC 2119: https://www.rfc-editor.org/rfc/rfc2119
- OWASP Top 10: https://owasp.org/www-project-top-ten/
- CWE-798 (Use of Hard-coded Credentials): https://cwe.mitre.org/data/definitions/798.html
- CWE-200 (Exposure of Sensitive Information): https://cwe.mitre.org/data/definitions/200.html
- `specs/hpc_cluster.md` — analytic_signal_sst HPC infrastructure spec (cluster
  resources, commit/push gates, submission topology).
- `specs/ralph_wiggum/sandbox.md` — analytic_signal_sst devcontainer sandbox spec
  (§2c credentials policy, §8 sync-sandbox.sh, §10 security model).
- `analytic_signal_sst/specs/governance/SPEC_git_repo_security.md` — parent spec
  (1436 lines); source material for the ported patterns and rationales.
