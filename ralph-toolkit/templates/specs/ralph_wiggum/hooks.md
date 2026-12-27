---
title: "Ralph Wiggum Hooks — pre-commit / pre-push / post-commit / post-checkout"
description: >
  Normative contract for the four git hooks that gate and synchronize the
  Ralph Wiggum supervisor loop. pre-commit runs fast tests and the secret
  scanner; pre-push runs the mid-tier back-pressure band plus differential
  tests; post-commit auto-propagates main / ralph/* from the host primary
  clone to the sandbox bare; post-checkout audits HEAD movements in the
  container's clone while the supervisor holds its sentinel. Together these
  hooks are what makes the sandbox-clone topology operable without manual
  coordination.
status: draft
completion: complete
spec_type: convention
about:
  - infrastructure
  - testing
  - security
  - configuration
keywords:
  - pre-commit hook
  - pre-push hook
  - post-commit hook
  - post-checkout hook
  - mid-tier tests
  - back-pressure
  - secret scan
  - differential tests
  - SHA-based deduplication
  - login-node guard
  - no-verify exceptions
  - bootstrap push
  - hpc marker
  - sandbox-lock ref
  - checkout audit
code_keywords:
  - hooks/pre-commit
  - hooks/pre-push
  - hooks/post-commit
  - hooks/post-checkout
  - scripts/install_hooks.sh
  - entropy_scanner
  - gitleaks protect
  - pytest markers (fast, slow, hpc)
  - refs/sandbox-lock
related_specs:
  - depends_on: ralph_wiggum/supervisor.md
  - depends_on: ralph_wiggum/sandbox.md
  - depends_on: ralph_wiggum/git-security.md
  - depends_on: ralph_wiggum/git-conventions.md
  - depends_on: hpc_specs/hpc_cluster_agnostic.md
---

# Ralph Wiggum Hooks — pre-commit / pre-push / post-commit / post-checkout

This spec is the single source of truth for the four git hooks that the
Ralph Wiggum supervisor relies on. It was extracted from `hpc_cluster.md`
§6 on 2026-04-20 when the Path A′ sandbox-clone topology landed and the
hook surface grew beyond "pre-commit and pre-push for the HPC cluster";
the hooks are now an integral part of the supervisor's operational loop,
not just of HPC deployment. The `hpc_cluster.md` specs/hpc_cluster.md file
retains the loading-node-guard rule (§5.2) referenced below.

All four hooks are installed by `scripts/install_hooks.sh` via
`core.hooksPath = hooks/`. Both the host primary clone and the
devcontainer's `/workspace` clone install the same set; the hooks
themselves are responsible for detecting the environment and acting
accordingly (see §4 and §5 below).

## 1. pre-commit hook

`hooks/pre-commit` **MUST** implement, in order:

1. **Secret scan.** Scan staged file contents (via `git show :<file>`)
   for credential patterns: AWS access key IDs, OpenSSH/PEM private
   key headers, and hard-coded `api_key`/`secret_key`/`bearer_token`
   assignments. Abort on match.
2. **GIT_\* sanitization.** Strip `GIT_DIR`, `GIT_INDEX_FILE`,
   `GIT_WORK_TREE`, `GIT_PREFIX`, `GIT_COMMON_DIR`, `GIT_NAMESPACE`
   (and any other `GIT_*` via a generic loop) from the hook's
   subprocess environment before invoking pytest. Prevents the
   2026-04-15 incident class where hook-context env leaks caused
   `git init PATH` inside pytest to poison the outer repo's config.
   See [`git-security.md`](git-security.md) for the forensic writeup.
3. **Ruff lint.** Run `ruff check src/ tests/` inside the project
   conda environment. The invocation **MUST** resolve via
   `conda run -n <env>` — i.e., `ruff` **MUST** be installed inside
   the project env (declared in
   `pyproject.toml::[project.optional-dependencies].dev`). Resolving
   `ruff` from `$PATH` fallback is non-conformant because it makes
   hook behavior depend on the user's shell state. Abort on failure.
4. **Fast tests.** Run `pytest -m fast -x -q` if any fast-marked tests
   exist; fall back to `-m 'not slow and not hpc'` otherwise. Abort on
   failure. The `hpc` marker is excluded because those tests require
   real SSH connectivity, unavailable inside the Path A′ sandbox —
   they belong to `/hpc-integration` on the host.

Bypass **MUST** be possible only via the explicit user action
`git commit --no-verify`. The hook **MUST NOT** silently degrade.
See §6 for the narrow `--no-verify` exceptions.

### 1.1 Spot-testing the pre-commit hook

To verify the pre-commit hook's behavior without recording a commit,
fire the hook directly:

```bash
bash hooks/pre-commit          # runs the hook; creates no commit
```

**Do NOT** spot-test with `git commit --allow-empty -m "test"`. An empty
commit is still a commit — it consumes a SHA, advances `HEAD`, is
reachable via reflog/GC, and survives a merge into `main`, polluting the
branch's commit graph with a content-free test commit. `bash
hooks/pre-commit` has none of those side effects. When a staged-content
dry run is needed, `pre-commit run --files <paths>` exercises the
configured hooks against specific files without committing.

## 2. pre-push hook

`hooks/pre-push` **MUST** implement, in order:

1. **Login-node guard** (per [`../hpc_cluster.md`](../hpc_cluster.md)
   §5.2). Refuses to run pytest on an HPC login node where the
   15-min / 64 GB budget would be violated.
2. **GIT_\* sanitization** (same as pre-commit §1 step 2).
3. **SHA-based deduplication.** Skip re-running tests when
   `.git/pre-push-tested-sha` matches `HEAD`. This prevents repeated
   test runs when the same commit is pushed to both `origin` and `hpc`.
4. **Differential tests.** For each changed `src/<package>/**/*.py`
   file, probe both `tests/test{Mod}.py` and
   `tests/test_{mod_snake}.py` and run whichever exists first
   (fail-fast). The project **MUST** tolerate both test-file naming
   conventions until a migration is carried out.
5. **Full mid-tier.** Run `pytest -m 'not fast and not slow and not
   hpc' -n auto --dist loadscope`. If that marker expression collects
   zero tests, the hook **MUST** log a visible warning (`WARNING:
   mid-tier is empty; falling back to -m "not slow and not hpc"`)
   before falling back — a silent empty mid-tier indicates a
   regression in pytest markers that the user needs to see. Both
   primary and fallback exclude `hpc`-marked tests because they
   require real SSH connectivity, unavailable inside the Path A′
   sandbox. On success, write `HEAD` to the stamp file; on failure,
   delete the stamp file.

### 2.1 Why "mid-tier" is exclusion-based

`pyproject.toml` declares exactly four markers: `fast`, `slow`,
`security`, `hpc`. A developer grows mid-tier by writing a test file
**without any `pytestmark`**. The absence of a marker **is** the
opt-in. This makes the safe failure mode correct: forgetting to mark
a test surfaces it in mid-tier, which gates the supervisor's push and
provides back-pressure on the Ralph loop. Fast-marked tests are the
declared exception (quick, no setup); `hpc`-marked tests are routed
to `/hpc-integration` on the host.

## 3. post-commit hook (host-side auto-sync)

`hooks/post-commit` auto-propagates every `main` or `ralph/*` commit
from the host primary clone to the sandbox bare repo. Under the
Path A′ topology the sandbox bare is the rendezvous point between the
host's primary clone and the devcontainer's own clone
([`supervisor.md`](supervisor.md) §4.1); keeping the bare current on
every commit means the next container rebuild clones a fresh, current
tree without operator intervention.

`hooks/post-commit` **MUST**:

1. Read current branch via `git rev-parse --abbrev-ref HEAD`.
2. Exit 0 silently when `ASS_HOST_PROFILE=devcontainer`
   (the hook belongs to the host; inside the sandbox it is a no-op).
3. Exit 0 when the branch is neither `main` nor matches `ralph/*`.
4. Exit 0 silently when the `sandbox` remote is not configured
   (fresh clone, before `setup_sandbox_bridge.sh` has been run).
5. Attempt `git push sandbox <branch>`.
6. On push failure, emit a single-line warning on stderr and still
   exit 0 — the commit has already succeeded; the push is a
   convenience, not a precondition. (The operator can retry
   manually when the bridge returns.)

**MUST NOT**: push to `origin` or `hpc` (those are operator-explicit
via `supervisor-finalize.sh --push` or `--merge`); block the commit;
or invoke pre-push (the sandbox bare is an internal coordination
point, not a publishable destination — see §5).

## 4. post-checkout hook (container-side audit)

`hooks/post-checkout` logs every HEAD movement in the container's
clone while the supervisor holds its sentinel. Per
[`supervisor.md`](supervisor.md) §5.1 step 11 and §6.7, the supervisor
touches `.supervisor/<slug>/post-checkout-enabled` at startup and
removes it at exit; this hook checks for the sentinel before logging.

`hooks/post-checkout` **MUST**:

1. Exit 0 silently when `ASS_HOST_PROFILE` ≠ `devcontainer`
   (the hook only audits inside the sandbox).
2. Identify the current branch's slug
   (`ralph/<slug>` → `<slug>`; fall back to `HEAD` if detached).
3. Exit 0 silently when the sentinel
   `.supervisor/<slug>/post-checkout-enabled` is not present
   (no active supervisor for this slug).
4. Append one line to `.supervisor/<slug>/checkout-audit.log` of the
   form
   `<ISO-timestamp> prev=<SHA> new=<SHA> flag=<F> pid=<PID> ppid=<PPID> reflog="..." cmd="..."`,
   **except** when `prev == new`. No-op checkouts (file-mode
   operations like `git checkout HEAD -- <file>` and
   `git checkout <current-branch>`, and `git restore --staged <file>` —
   which is implemented atop git's checkout builtin and fires
   `post-checkout` despite being index-only) do not represent state
   changes and **MUST NOT** be logged. Real forensic events (branch
   switches, detached-HEAD checkouts) always have `prev != new` and
   continue to be logged.
5. Never exit non-zero; auditing **MUST NOT** block a checkout.

The supervisor's `iteration_verify` (B1, see
[`supervisor.md`](supervisor.md) §6.6) reads the log line count to
detect out-of-band checkouts during an iteration; mid-iteration
growth of the log triggers quarantine.

## 5. Marker arithmetic reference

For quick cross-reference by contributors grepping tests by band:

| Band | Marker expression | Where it runs |
|---|---|---|
| Fast | `fast` | `hooks/pre-commit`, on every commit |
| Mid-tier (strict) | `not fast and not slow and not hpc` | `hooks/pre-push`, on every push |
| Mid-tier (fallback) | `not slow and not hpc` | `hooks/pre-push` when strict collects 0 tests |
| HPC | `hpc` | `/hpc-integration` on the host (never in-sandbox) |
| Slow | `slow` | Manual (data-dependent / production) |

The `hpc` marker was introduced on 2026-04-20 in response to a
supervisor drain caused by sandbox-internal pushes triggering
pre-push's mid-tier gate, which pulled SSH-dependent tests that
could never pass in a firewalled, credential-less container. Moving
those tests into their own band preserves back-pressure on the Ralph
loop via the other 27 un-marked mid-tier tests while allowing the
supervisor to push its work products to the sandbox bare.

## 6. `--no-verify` exceptions

The default policy is **never** to bypass hooks. Three narrow
exceptions are permitted:

1. **Bootstrap push** — the first `git push hpc` after
   `hpc/setup_remotes.sh` creates a new bare repo. The pre-push hook
   may legitimately fail on a pre-existing immature test suite, and
   the bootstrap push is itself the verification of the deployment
   infrastructure, not of the code.
2. **Secret-scan false positive** — a test fixture or documentation
   file legitimately contains a pattern matching the pre-commit
   secret-scan regex (e.g., an example PEM header in a docstring).
3. **Supervisor rescue** — one-time bypass from inside the container
   to ship accumulated Ralph iterations to the sandbox bare. Two
   sub-patterns qualify, and both share the framing: *"the gate
   itself is what failed; the code being pushed is fine."*

   3a. **Rescue-after-gate-defect**: the supervisor drained on a
       pre-push gate defect that has since been fixed on `main` but
       has not yet propagated to ralph (e.g., the clone predates the
       fix). The rescue push is a one-time unblock so the accumulated
       iteration work reaches the bare.

   3b. **Rescue-before-operator-merge**: prepares for the operator's
       periodic `ralph ← main` sync ([`supervisor.md`](supervisor.md)
       §5.7). The operator merges `main` into `ralph/<slug>` on the
       host; that merge can only integrate what's already on the
       bare, so any un-pushed iteration work in the container has to
       be rescue-pushed first.

   Both sub-patterns are **one-time** per supervisor session. A
   recurring need for 3a means the gate semantics are wrong, not the
   code; a recurring need for 3b means the operator is deferring the
   sync too long and new iteration work keeps being stranded. Neither
   pattern justifies a standing policy.

In all three cases (bootstrap, secret false-positive, rescue), the
commit message **MUST** state the exception verbatim on its own line,
in the form:
`no-verify-exception: bootstrap push to new hpc remote`,
`no-verify-exception: secret-scan false positive (<file>)`,
`no-verify-exception: supervisor rescue push — gate-defect (<fix-sha>)`,
or
`no-verify-exception: supervisor rescue push — pre-merge sync (<merge-target>)`.
This creates a searchable audit trail in `git log`.

All other uses of `--no-verify` are non-conformant.

## 7. Installation

`scripts/install_hooks.sh` **MUST**:

1. Verify each hook source exists in `hooks/` and is executable:
   `pre-commit`, `pre-push`, `post-commit`, `post-checkout`.
2. Remove any legacy symlinks under `.git/hooks/<hook>` (from the
   pre-`core.hooksPath` convention).
3. Set `core.hooksPath = hooks/` in the current repo.

The devcontainer's `postCreate.sh` runs `install_hooks.sh` on every
container create, so the container clone picks up the hooks
automatically. The host operator runs it once per fresh primary
clone (or when new hook files are added).

## 8. Conformance

- `tests/test_pre_push_conformance_spec_hpc_6_2.py` pins the pre-push
  gate's exact marker strings, parallel flags (`-n auto --dist
  loadscope`), and stamp-file semantics. The filename still references
  the historical "§6.2" of `hpc_cluster.md` for git-blame
  traceability; semantics live here after the extraction.
- `tests/test_supervisor_sandbox.py::TestPostCommitSync` covers the
  post-commit auto-sync for `main` and `ralph/*`.
- `tests/test_supervisor_sandbox.py::TestInstallHooks` covers the
  installer.
- `tests/test_supervisor_sandbox.py::TestCheckoutAudit` covers
  post-checkout audit behavior.

## 9. Cross-references

- [`supervisor.md`](supervisor.md) — how the supervisor interacts
  with each hook (§5.1 sentinel install, §5.5 sentinel removal,
  §5.2 iteration-end push, §6.6 B1 audit-log read).
- [`sandbox.md`](sandbox.md) — devcontainer environment that
  determines whether `ASS_HOST_PROFILE=devcontainer` fires.
- [`git-security.md`](git-security.md) — secret-scan regex
  catalogue, gitleaks configuration, and the 2026-04 forensic
  incidents that motivated the GIT_\* sanitization.
- [`git-conventions.md`](git-conventions.md) — commit-message
  conventions, branch model, and R1–R6 automation that the
  `/commit` slash command enforces alongside these hooks.
- [`../hpc_cluster.md`](../hpc_cluster.md) §5.2 login-node guard,
  still owned by the HPC-cluster spec.
