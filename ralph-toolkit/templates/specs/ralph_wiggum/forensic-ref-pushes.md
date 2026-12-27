---
title: "Forensic Ref Pushes — Bypass pre-push for refs/quarantine/* and refs/supervisor-logs/*"
description: >
  Supervisor pushes of `refs/quarantine/<slug>/<UTC-timestamp>-iter<N>-tip`
  and `refs/supervisor-logs/<slug>/<UTC-timestamp>` are write-only forensic
  record. They never enter publishable history (no merge into `main`, no
  travel to `origin` or `hpc` — only to the local bind-mounted sandbox
  bare). The current `git push --quiet origin <ref>:<ref>` invocations in
  `quarantine_iteration` and `archive_logs_to_sandbox` fire the pre-push
  hook, which runs the mid-tier band against the iteration's working tree.
  When the pushing iteration is the one that just got quarantined (because
  its own newly-authored tests fail mid-tier), pre-push rejects the push
  and the `|| true` fallback swallows the error, so the forensic record
  never reaches the bare. This spec proposes adding `--no-verify` to those
  two specific push sites, leaving every branch push subject to the gate
  unchanged. Acceptance criteria pin the behavior with a regression test.
status: active
completion: complete
spec_type: implementation
about:
  - infrastructure
  - verification
keywords:
  - forensic refs
  - quarantine ref
  - supervisor-logs ref
  - pre-push bypass
  - sandbox bare
  - postmortem preservation
  - "--no-verify"
code_keywords:
  - quarantine_iteration
  - archive_logs_to_sandbox
  - "refs/quarantine/<slug>"
  - "refs/supervisor-logs/<slug>"
  - hooks/pre-push
  - supervisor.sh
related_specs:
  - depends_on: ralph_wiggum/supervisor.md
---

# Forensic Ref Pushes — Bypass pre-push for refs/quarantine/* and refs/supervisor-logs/*

## 1. Purpose

The supervisor publishes two classes of forensic refs to the sandbox bare:

- **`refs/quarantine/<slug>/<UTC-timestamp>-iter<N>-tip`** — written by
  `quarantine_iteration` (`supervisor.sh` ~line 547) when an iteration
  trips an R2/R3/B1 guard. Points at the agent's tip *before* the reset.
- **`refs/supervisor-logs/<slug>/<UTC-timestamp>`** — written by
  `archive_logs_to_sandbox` (`supervisor.sh` ~line 398) at drain. Points
  at a tar-of-logs blob committed to the supervisor's object store.

Both are write-only postmortem record. They are NOT branches; they are
NOT ever merged into `main`; they are NOT shipped to `origin` (GitHub) or
`hpc`. The host inspects them via `git fetch sandbox refs/quarantine/...`
and `supervisor-finalize.sh --fetch-logs` after the supervisor exits.

This spec proposes that supervisor pushes of these two ref classes
**MUST bypass the pre-push hook** via `git push --no-verify ...`. Every
other push (branch refs, sandbox-lock refs, the post-quarantine reset
push) MUST continue to invoke pre-push.

## 2. Motivation — the 2026-04-28 incident

The most recent loss-of-work incident on `ralph/hierarchical_bayes`:

1. iter 1's agent committed `ab1f5f4 feat(hb): land SPEC-HB-L3 §13 A11
   spatial-prior kernel`. Pre-commit gate passed (3604 fast tests).
2. Agent ran Phase 3.5 mid-tier with `--cov`, leaving a `.coverage`
   binary in the working tree.
3. Supervisor's `iteration_end` saw `dirty > 0`, entered the WIP path,
   and tripped R3 (entropy scan flagged the `.coverage` blob as
   high-entropy).
4. `quarantine_iteration` ran:
   - `git update-ref refs/quarantine/hierarchical_bayes/<ts>-iter1-tip
     ab1f5f4` ✓
   - `git push --quiet origin refs/quarantine/...` — fired pre-push;
     mid-tier ran on `ab1f5f4`'s tree (which had xdist-pollution-
     failing tests); push **rejected**; `|| true` swallowed the error.
   - `git reset --hard $ITER_START_SHA` (= `50626b6`) ✓
   - Force-push the (reset) branch to bare ✓ (mid-tier passes on the
     previously-validated state).
5. Supervisor exited with `DRAIN=1`.

**Outcome:** the agent's commit `ab1f5f4` was preserved only in the
container's local reflog; the bare's `refs/quarantine/hierarchical_bayes/`
was empty. Recovery required manual reflog inspection in the container.
A container rebuild before recovery would have lost 1244 lines of work
permanently.

The forensic ref's whole purpose is to preserve evidence when the
iteration was rejected. The current behavior loses the evidence
*precisely when it's needed most*.

## 3. Acceptance Criteria

- **A1** Pushes of `refs/quarantine/<slug>/...` from `quarantine_iteration`
  MUST NOT invoke `hooks/pre-push`. Implementation: `--no-verify` flag
  on the existing `git push` invocation.
- **A2** Pushes of `refs/supervisor-logs/<slug>/...` from
  `archive_logs_to_sandbox` MUST NOT invoke `hooks/pre-push`. Same
  implementation.
- **A3** Branch-ref pushes MUST continue to invoke pre-push. The
  invariants protected:
  - The iteration-end push at `iteration_end:638` (publishes
    `refs/heads/ralph/<slug>` to the bare; this is the path by which
    work eventually reaches `main` via `--merge`).
  - The post-quarantine force-push at `quarantine_iteration:553`
    (`refs/heads/ralph/<slug>` reset to `ITER_START_SHA`; the test gate
    is correct here because the post-reset state is the previously-
    validated `ITER_START_SHA`).
  - The cleanup-and-exit final push at `cleanup_and_exit:489`.
  - The bare-repo lock ref at `set_sandbox_lock` (this is a single-SHA
    ref, not forensic; pre-push runs and that's fine — the lock points
    at validated state).
- **A4** A regression test in `tests/test_supervisor_sandbox.py` MUST
  exercise the failure mode: a `MOCK_CLAUDE_CMD` that produces a tip
  with mid-tier-failing tests, force a quarantine, then
  `git ls-remote sandbox refs/quarantine/<slug>/*` to confirm the
  forensic ref reached the bare despite the broken tip.
- **A5** `specs/ralph_wiggum/supervisor.md` §5.3 (WIP commit and
  quarantine semantics) and §14.1 (`supervisor.sh` artifact contract)
  MUST be updated to document the bypass and cite this enhancement.
- **A6** `specs/ralph_wiggum/supervisor.md` §3.2 forbidden-operations
  guidance for the agent ("`/commit --yes`", etc.) is unchanged — this
  spec narrows ONLY the supervisor's own `git push` invocations, not
  any agent-facing rule.

## 4. Implementation

### 4.1 Recommended: surgical `--no-verify` on two push sites

Two `git push` invocations in `supervisor.sh` need `--no-verify`:

```bash
# quarantine_iteration (~line 547):
# Forensic ref — bypasses pre-push per ralph_wiggum/forensic-ref-pushes.md.
# The pushed tip may have mid-tier-failing code (that's why it's
# quarantined); pre-push's gate would silently drop the forensic record.
git push --quiet --no-verify origin "${qref}:${qref}" 2>/dev/null || true
```

```bash
# archive_logs_to_sandbox (~line 398):
# Forensic ref — bypasses pre-push per ralph_wiggum/forensic-ref-pushes.md.
# The archived blob is a tar of JSONL logs; pre-push has no test
# coverage of log-tarball integrity, only of code state.
if git push --quiet --no-verify origin "$ref" 2>/dev/null; then
    echo "[supervisor] archive-logs: pushed $ref" >&2
else
    echo "[supervisor] archive-logs: push of $ref failed (ref retained locally)" >&2
fi
```

These are the **only two** push sites that need the change. All other
`git push` invocations in `supervisor.sh` push branch refs (or the
sandbox-lock ref) and MUST continue to gate on pre-push.

### 4.2 Alternative considered: hook-side detection

A pure-hook approach: extend `hooks/pre-push` to read its stdin (which
contains `<local_ref> <local_sha> <remote_ref> <remote_sha>` per push)
and self-skip when `remote_ref` matches `refs/quarantine/*` or
`refs/supervisor-logs/*`:

```bash
while read local_ref local_sha remote_ref remote_sha; do
    case "$remote_ref" in
        refs/quarantine/*|refs/supervisor-logs/*)
            echo "[pre-push] skipping mid-tier: forensic ref $remote_ref" >&2
            exit 0
            ;;
    esac
done
```

**Pros:** keeps the `--no-verify` policy strict (no new bypass call
sites in `supervisor.sh`). The forensic-ref carve-out is centralized.

**Cons:** special-cases ref names in a hot path; the hook has to read
ALL refs in the push (it normally exits on the first fail); adds a
maintenance surface that future hook authors must respect; the hook
would need to be installed in the container's clone too (the sandbox
deploys hooks via `scripts/install_hooks.sh` to the container clone at
container-create — already handled, but still a coupling point).

### 4.3 Decision

**§4.1 is recommended.** The bypass is clearly localized to the two
supervisor functions whose semantics genuinely don't need the gate.
The `--no-verify` flag carries an explicit code-comment block citing
this spec, so the bypass is auditable. §4.2 may be revisited if other
forensic ref classes appear (e.g., a future `refs/audit/<slug>/*` for
post-checkout-hook log archives).

## 5. Risks Considered

| Risk | Mitigation |
|------|------------|
| `--no-verify` weakens the test gate, against project policy | The policy in `.claude/commands/commit.md` constrains *commit-time* hook bypass. This spec's bypass is *push-time* on refs that never enter publishable history. The "tested before publish" invariant is preserved: `refs/heads/*` pushes still gate. |
| An attacker pushes malicious content to a forensic ref | The container's `origin` remote is the bind-mounted bare on the host. Adversarial pushes from inside the container have already won at L1 (sandbox topology) — pre-push is not the layer protecting against that. Forensic refs are write-only operator-facing record; they don't execute. |
| Future ref types appear and silently regress to gated behavior | Acceptable. New ref types should explicitly opt into bypass (or not) by spec amendment. The bypass is named and localized; it doesn't auto-extend. |
| The push fails for non-pre-push reasons (auth, network, disk) | Same `\|\| true` fallback applies. Forensic preservation is best-effort. |

## 6. Out of Scope

- Adding similar bypass to `git update-ref` — `update-ref` doesn't
  invoke pre-push hooks; only `git push` does.
- Refactoring `quarantine_iteration` or `archive_logs_to_sandbox` to
  a non-push channel (e.g., a side bare repo, an HTTP endpoint) —
  out of proportion to the problem.
- Filtering which iterations qualify for forensic preservation — all
  quarantines and all drains qualify; the bypass applies uniformly.
- Adding pre-push bypass for `refs/sandbox-lock/<slug>` — the
  sandbox-lock ref points at the supervisor's start SHA (a previously-
  validated state), so pre-push naturally passes. No bypass needed.
- The orthogonal question of whether `iteration_end`'s WIP path should
  treat `.coverage` as inert — that is the *root cause* of the iter 1
  incident, but it's a separate spec (probably a `.gitignore` extension
  or a `_BINARY_EXTENSIONS` extension to the entropy scanner). This
  spec only addresses the *symptom amplifier* (forensic record loss).

## 7. Verification

The regression test in **A4** is the load-bearing pin. Sketch:

```python
# tests/test_supervisor_sandbox.py::TestForensicRefPreservation
def test_quarantine_ref_reaches_bare_when_tip_breaks_mid_tier(
    sandbox_env, sandbox_base_env, monkeypatch
):
    """Even if the agent's tip has mid-tier-failing tests, the
    quarantine ref MUST reach the bare so the operator can recover.
    Regression for the 2026-04-28 ab1f5f4 loss-of-work near-miss."""
    # MOCK_CLAUDE_CMD: produce a commit + a dirty .coverage to trip R3
    mock = (
        "echo broken > tests/test_broken_under_xdist.py && "
        "echo binary | dd of=.coverage bs=1024 count=1 2>/dev/null && "
        "git add tests/test_broken_under_xdist.py && "
        "git commit -q -m 'agent: tip with broken test'"
    )
    result = _run_loop(
        sandbox_env, sandbox_base_env, mock_cmd=mock, iterations=1,
    )
    # Quarantine ref MUST be on the bare regardless of mid-tier state.
    bare = sandbox_env["bare"]
    refs = _git("for-each-ref", "refs/quarantine/", cwd=bare).stdout
    assert "refs/quarantine/" in refs, (
        f"quarantine ref missing from bare:\n{refs}\n"
        f"supervisor stderr:\n{result.stderr}"
    )
```

Plus a similar test for `refs/supervisor-logs/<slug>/...` exercising
the drain path.

## 8. Cross-references

- `specs/ralph_wiggum/supervisor.md` §5.3 (WIP commit and quarantine
  semantics) — describes the quarantine flow whose ref-publish step
  this spec narrows.
- `specs/ralph_wiggum/supervisor.md` §6.6 (B1 branch-invariant
  verification) — one of the guard layers that triggers
  `quarantine_iteration` and thus the forensic push.
- `specs/ralph_wiggum/supervisor.md` §14.1 (`supervisor.sh` artifact
  contract) — must be updated per **A5** to document the bypass.
- `hooks/pre-push` — the gate being bypassed.
- `.claude/commands/commit.md` Cross-Phase Rule 2 — the operator-
  facing `--no-verify` policy that this spec narrows in scope (push-
  time, forensic-only refs only).
