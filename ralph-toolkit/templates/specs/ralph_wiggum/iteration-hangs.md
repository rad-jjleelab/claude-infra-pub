---
title: "Iteration Hang Mitigation — Claude CLI + BashTool Failure Modes"
description: >
  Catalogue and mitigation of three upstream Claude Code / Claude CLI
  failure classes that wedge Ralph Wiggum iterations while the
  supervisor waits: (1) internal BashTool polling loops that
  self-match via `pgrep -f`, (2) polling loops that wait on a missing
  `.output.exitcode` signal file, and (3) long or indefinite tool
  calls that consume wall-clock without exiting. Each class yields a
  live top-level `claude` process whose stream-json output has been
  silent for minutes to hours, invisible to a supervisor that polls
  only Claude's exit status. This spec enumerates the signatures,
  detection requirements, mitigation layers, and recovery procedures
  that a Ralph Wiggum supervisor MUST implement regardless of
  clone-topology or git-coordination choices — the failures originate
  inside the Claude process and affect every supervisor architecture.
status: draft
completion: complete
spec_type: reference
about:
  - infrastructure
  - specification quality
  - testing
keywords:
  - BashTool polling
  - Claude CLI timeout
  - exitcode file
  - iteration watchdog
  - junit-xml sentinel
  - pgrep self-match
  - pipe-buffered tail
  - process-group kill
  - silence budget
  - stream-json liveness
code_keywords:
  - kill -TERM -$iter_pid
  - pgrep -f
  - setsid
  - supervisor.sh
  - SILENCE_BUDGET
  - HARD_BUDGET
related_specs:
  - depends_on: ralph_wiggum/supervisor.md
  - depends_on: ralph_wiggum/sandbox.md
---

# Iteration Hang Mitigation — Claude CLI + BashTool Failure Modes

## 0. Conformance notation

The key words **MUST**, **MUST NOT**, **SHALL**, **SHALL NOT**, **SHOULD**,
**SHOULD NOT**, **MAY**, **REQUIRED**, **RECOMMENDED**, and **OPTIONAL** in
this document are to be interpreted as described in RFC 2119 and RFC 8174
when, and only when, they appear in all capitals.

---

## 1. Scope and motivation

A Ralph Wiggum supervisor drives an autonomous coding loop by invoking
`claude -p <prompt> --max-turns N --output-format stream-json ...` and
waiting for the CLI to exit. In the absence of the failure modes
documented here, the CLI exits in seconds-to-minutes with a terminal
`result` event, the supervisor loops to the next iteration, and work
progresses cleanly.

Three observed failure classes break that model. In each, the
top-level `claude` process stays alive but emits **no** stream-json
events for an extended period — often hours. The supervisor's
`wait "$claude_pid"` never returns. No log entry is written. No
cleanup fires. Without active mitigation, the loop stalls until an
operator notices and intervenes manually.

The three classes share a common root: the Claude CLI or its
BashTool subsystem internally spawns a polling loop (`while <cond>;
do sleep; done`) waiting on a predicate that will never become true.
Because the polling subshell is a descendant of the top-level
`claude` process, the supervisor cannot see it directly; the CLI
appears to be thinking.

The failures are **upstream** in Claude Code itself; supervisor-side
fixes are defensive. `supervisor.md` §5.2 blocks on `claude -p`
stdout and cannot distinguish "thinking" from "wedged". This spec
defines what must be added on top of that baseline so a wedged
iteration is detected, killed, and replaced by the next iteration
within a bounded time — without operator intervention.

Supervisors that already implement `supervisor.md`'s flock mutex,
sandbox-clone topology, and iteration-end push to the bare repo are
NOT protected from the failures below. The flock is about cross-
supervisor concurrency; the topology is about repo state; neither
addresses wall-clock liveness of an iteration.

---

## 2. Definitions

For the purposes of this specification:

- **Iteration.** A single invocation of `claude -p ...` inside
  the supervisor loop, from spawn to exit.

- **Stream-json event.** A newline-delimited JSON object emitted by
  `claude --output-format stream-json` on each turn boundary,
  assistant-text burst, tool-use call, tool-result, or terminal
  `result`.

- **Silence window.** Elapsed wall-clock since the iteration log
  (the file Claude's stdout is tee'd or piped to) was last written.
  An iteration's silence window is zero when it emits stream-json
  events; positive and growing when the top-level claude process is
  alive but producing no output.

- **Session-group.** The process group resulting from launching the
  iteration pipeline under `setsid` (or equivalent). The session-
  group leader's PID equals its PGID, making `kill -SIGNAL -$pgid`
  safe and unambiguous.

- **Polling subshell.** A shell process spawned by the Claude CLI's
  BashTool to implement a `while <cond>; do sleep N; done` wait on
  a background task. Runs as a descendant of the top-level claude
  process.

- **Self-match.** When `pgrep -f <pattern>` invoked inside a polling
  subshell matches that very polling subshell's own command line,
  because the pattern literal appears in the shell's `argv`. `pgrep`
  excludes its own PID but not its parent's; the parent is the
  polling shell itself.

- **Task output / exitcode files.** When Claude's BashTool runs a
  command in the background, it writes stdout to
  `<task_dir>/<id>.output` and the child's exit status to
  `<task_dir>/<id>.output.exitcode`. The polling subshell's
  termination condition is "exitcode file exists and is non-empty".

---

## 3. Known stopping signatures

Each subsection documents one class with a minimally reproducible
signature. Supervisors MUST be able to detect any of these via the
log-silence mechanism in §4; they SHOULD additionally provide the
targeted diagnostics in §5.4 because operator debug time drops from
hours to minutes when the exact class is identified early.

### 3.1 `pgrep -f` self-match — git-commit variant

**First observed:** analytic_signal_sst iteration `1776765678`,
2026-04-21 05:36 CDT (duration until watchdog fire would have
triggered: ~19 hours; actual: manual kill).

**Signature (process tree, as `ps auxf`):**

```
bash /workspace/supervisor.sh --dangerously-skip-permissions
 └─ claude -p "Study specs/README.md ..."
     ├─ /bin/zsh -c '... eval '\''while pgrep -f '\''git commit'\''
     │      > /dev/null 2>&1; do sleep 10; done; tail -60 <output>'\''
     │   └─ sleep 10
     ├─ tee <iter_log>
     └─ jq -r '...'
```

**Mechanism.** The polling zsh's full command line contains the
string `git commit` literally (as part of the `eval` argument).
`pgrep -f 'git commit'` walks `/proc/*/cmdline` and matches the
polling shell itself. `pgrep` excludes only its own PID, not its
parent's. `ps -p <self-parent>` always succeeds; the loop runs
forever.

**Log-silence signature.** No stream-json events after Claude's last
tool-result for the long-completed `git commit` task. Typical
iteration log: last event timestamp at `T`, wedge starts at `T+few
seconds`, watchdog detects at `T+SILENCE_BUDGET`.

### 3.2 Missing `.output.exitcode`

**First observed:** analytic_signal_sst iteration `1776860784`,
2026-04-22 10:29 CDT (duration until user-noticed: ~9 hours; actual:
manual kill).

**Signature (process tree):**

```
bash supervisor.sh
 └─ claude -p ...
     ├─ /bin/zsh -c '... eval '\''until [ -s /tmp/.../<id>.output.exitcode ]
     │      2>/dev/null; do sleep 5; done; echo EXITED; tail ...'\''
     │   └─ sleep 5
     ├─ tee <iter_log>
     └─ jq -r ...
```

**Mechanism.** The BashTool wrote `<id>.output` (17 KB of stdout
observed in the reference incident) but never wrote
`<id>.output.exitcode`. The polling `until [ -s ... ]` waits for a
non-empty exitcode file. The producer had exited or been reaped; the
signal file was never produced.

**Root cause is unresolved** as of 2026-04-22. Plausible causes
include: BashTool wrapper crashed after stdout flush but before
exitcode write; OS reaped the child with a stale file descriptor;
container restart truncated the cleanup path.

**Recovery.** Write `echo 0 > <id>.output.exitcode` — the polling
loop's next sleep-5 cycle detects the file and exits. Claude resumes
as if the task succeeded.

### 3.3 `pgrep -f` self-match — pytest variant

**First observed:** analytic_signal_sst iteration `1776923169`,
2026-04-23 01:09 CDT (duration until user-noticed: ~23 minutes;
actual: manual kill at ~23 min; watchdog would have fired at +6
min).

**Signature (process tree):**

```
bash supervisor.sh
 └─ claude -p ...
     ├─ /bin/zsh -c '... eval '\''while ps -p
     │      $(pgrep -f "pytest.*not unit and not integration" | head -1)
     │      > /dev/null 2>&1; do sleep 5; done; echo ---DONE---; tail ...'\''
     │   └─ sleep 5
     ├─ tee <iter_log>
     └─ jq -r ...
```

**Mechanism.** Variant of §3.1: the polling zsh's command line
contains `pytest.*not unit and not integration` as part of its
`eval` arg; `pgrep -f` matches it; `ps -p <self-parent>` always
succeeds.

**Note.** The pytest this loop was waiting on had already completed
successfully (at `<id>.output` mtime + 2 minutes, visible as
`3921 passed, 16 skipped` in the task output file). Only the wait
loop was wedged. This hints that the BashTool's polling-loop
generator does not consider pattern collision with its own `argv`.

### 3.4 Generic tool-call hang (catch-all)

**Observed** as a residual risk: any BashTool / WebSearch / other
tool-call that the CLI waits on can in principle hang the top-level
claude process without emitting a stream-json event. No specific
process-tree signature; detectable only via §4.

Supervisors MUST NOT assume the three enumerated variants above are
exhaustive (see §3.5 for an additional agent-side anti-pattern that
also manifests as silent CPU saturation). New Claude Code releases
can introduce new polling patterns. The silence-budget mitigation
in §5.1 is the general-case defense; §3.1–§3.3 are specific
diagnostics that accelerate operator debugging.

### 3.5 Pipe-buffered tail mistaken for completion

**Signature.** The agent invokes a long-running command piped to
`tail -N` to "see the result":

```
pytest <args> -q | tail -15
```

When the outer BashTool wall-clock expires before pytest finishes,
the bash invocation that owns the pipe is killed — but the upstream
pytest process is the head of the pipe, not its descendant, and
survives. `tail` had only buffered the pytest startup header (no
`passed|failed|error` line yet), so the truncated output never
matches the agent's completion heuristic
(`grep -qE "passed|failed|error"`). The agent retries, accumulating
another zombie pytest at ~99 % CPU. Across a debug-spiral the host
can end up with 4+ concurrent zombie pytests competing for cores,
slowing every subsequent retry and reinforcing the spiral.

**Process-tree shape.** Multiple `python -m pytest …` processes,
each parented by an init or by a defunct bash. The original BashTool
parent shells have already exited, so `pstree` shows the pytests as
orphans. Stream-json events from the agent continue (it's still
making forward progress *within* its session), but each new pytest
adds load that the agent cannot see.

**Reproduced** — 2026-05-18 iter 3 of `arousal_representation`
Ralph loop in container `wizardly_driscoll`. After a clean
targeted-test green bar, the agent ran `pytest tests/ --tb=no -q`
to verify the full suite, saw 92 failures concentrated in
visualization tests, then spent ~30 min bisecting fixture pollution
by running `pytest <suspected polluter> <viz file> -q | tail -15`
pairs. By drain time the container had 4 concurrent pytest
processes at ~99 % CPU; the iter-3 commit never landed despite a
clean WIP diff.

**Mitigation.** Forbid the `| tail -N` polling pattern in the
agent's prompt and sanction an alternative recipe that decouples
completion-detection from output truncation. See §5.5 for the
normative recipe. Supervisor-side defense in depth: a pre-iteration
zombie-pytest reaper that kills any pytest process older than 60 s
that isn't part of the supervisor's own session group (see
`supervisor.md` §5.1, `reap_stale_pytests()`).

The conflation here is between *"show me the last N lines of
output"* (what `tail` does) and *"tell me when the job finished"*
(a different operation that needs an explicit exit code or sentinel
file).

---

## 4. Detection requirements

### 4.1 Silence-budget watchdog (MUST)

The supervisor **MUST** implement a per-iteration watchdog that kills
the iteration's session-group when the iteration-log mtime has not
advanced for more than `SILENCE_BUDGET` seconds.

- **`SILENCE_BUDGET` default: 900 s (15 min).** Rationale:
  empirically, the longest legitimate tool-call observed in ~100
  analytic_signal_sst iterations was ~2 min (Tier 1 pytest). 15 min
  is 7.5× the 99th-percentile legitimate silence and well below the
  hours-scale wedge durations of §3.1–§3.3. Operators MAY tune via
  the `SILENCE_BUDGET` env var.

- **Polling cadence: 60 s.** The watchdog subshell **SHOULD** check
  log mtime every 60 s. Tighter cadence (e.g., 10 s) is permitted
  but yields diminishing returns; looser cadence (> 120 s) delays
  detection proportionally.

- **Mtime measurement.** The watchdog **MUST** read
  `stat -c %Y $ITER_LOG` (GNU) or the BSD equivalent from an
  independent process — not from within the wedged iteration itself.

### 4.2 Hard wall-clock budget (SHOULD)

In addition to silence detection, supervisors **SHOULD** enforce a
per-iteration wall-clock ceiling `HARD_BUDGET` so pathological wedge
classes that emit occasional output (hypothetical; not yet observed)
cannot indefinitely evade the silence watchdog.

- **`HARD_BUDGET` default: 7200 s (2 h).** Larger than any observed
  legitimate iteration wall-clock; small enough that a full day of
  operator inattention wastes at most 12 iterations.

### 4.3 Stream-json terminal-event check (SHOULD)

On every iteration log write, the supervisor **MAY** check whether
the most recent JSON event is of type `result`. A `result` event
indicates Claude has finished (cleanly or via `--max-turns` /
`error_max_turns`); the top-level claude process should exit within
seconds. If `result` is observed but the process is still alive 60 s
later, the supervisor **SHOULD** kill the session-group — the CLI
is almost certainly in a shutdown hang.

### 4.4 Stopping-signature pattern matcher (MAY)

Supervisors **MAY** periodically inspect their iteration's process
subtree for the known stopping-signature process-tree shapes in
§3.1–§3.3. A pattern matcher that recognizes
`pgrep -f <literal>` inside an `eval`'d polling loop, or
`until [ -s ...exitcode ]` patterns, can fire a targeted kill before
the silence budget expires.

The matcher **MUST NOT** replace the silence-budget watchdog; it is
an optional acceleration.

---

## 5. Mitigation requirements

### 5.1 Session-group kill (MUST)

The iteration pipeline **MUST** run under `setsid` (or equivalent
Linux `unshare --pid`, macOS/BSD `setsid(1)`) so the iteration's PID
equals its PGID. When the watchdog fires, it **MUST** signal the
session-group with `kill -TERM -$pgid`, wait ≥ 10 s, then
`kill -KILL -$pgid`.

**Rationale.** Without session-group isolation, the watchdog would
have to enumerate the iteration's process subtree — fragile under
the shell's subshell-spawning behavior and racy against process
creation. Session-group kill is one syscall that atomically reaches
every descendant.

### 5.2 Self-protection (MUST)

The supervisor **MUST NOT** run its iteration pipeline in the
supervisor's own process group. Fail to isolate, and the watchdog's
`kill -TERM -$pgid` takes down the supervisor along with the
iteration. See `supervisor.md` for the canonical setsid invocation.

The supervisor **MUST** capture `${PIPESTATUS[0]}` (or equivalent
per-stage exit status) independently of the pipeline's overall
status, so a watchdog-forced kill can be distinguished from a natural
non-zero exit (e.g., `--max-turns` exhaustion).

### 5.3 Post-kill state rollback (MUST)

After the watchdog fires, the supervisor **MUST**:

1. Remove any per-iteration state files (`$pipe_status_file`,
   scratch temp dirs).
2. Null any captured `iter_pid` / `watchdog_pid` references so a
   subsequent cleanup trap does not signal stale PIDs.
3. Log a `"Iteration killed by watchdog; restarting..."` line at
   `WARNING` severity or equivalent.
4. Proceed to the next iteration. The supervisor **MUST NOT** exit
   the outer loop on watchdog fire — the whole point of a
   supervisor is to restart through failures.

### 5.4 Targeted diagnostics (SHOULD)

On watchdog fire, the supervisor **SHOULD** capture:

- A snapshot of the iteration's process subtree via
  `ps -o pid,ppid,pgid,stat,cmd --forest -g $pgid`.
- The tail of the iteration log (last ~200 lines or ~50 KB).
- Any `<task_dir>/<id>.output` + `.output.exitcode` files associated
  with still-open BashTool polls.

These artifacts enable post-hoc identification of the stopping class
(§3.1 vs §3.2 vs §3.3 vs §3.4 vs §3.5) without requiring live
inspection. Supervisors **SHOULD** persist them to a per-kill
subdirectory (e.g., `logs/supervisor/killed/iteration_<ts>/`)
rather than interleave them into the main log.

### 5.5 Long-running command pattern (MUST)

Agent prompts driven by a supervisor **MUST** instruct the agent
to use a sentinel-file polling pattern for any shell command that
may exceed the BashTool wall-clock budget, and **MUST** forbid the
`| tail -N` polling anti-pattern documented in §3.5. The
canonical recipe — to be embedded verbatim in `PROMPT.md` or its
equivalent — is:

```bash
pytest <args> --junit-xml=/tmp/result.xml > /tmp/result.log 2>&1 &
PYTEST_PID=$!
until [ -s /tmp/result.xml ] || ! kill -0 "$PYTEST_PID" 2>/dev/null; do
    sleep 10
done
wait "$PYTEST_PID"; RC=$?
tail -200 /tmp/result.log
echo "exit=$RC"
```

The recipe decouples *completion detection* (atomic write of
`/tmp/result.xml` at pytest end) from *output truncation* (the
trailing `tail` on the log file, which runs only once the wait
returns). Because the pytest is backgrounded and `$PYTEST_PID` is
captured, the agent can `wait` for it explicitly and `kill` it
on demand; neither operation is available to a `pytest | tail`
pipeline.

Supervisors **SHOULD** reject iterations whose process subtree
contains a `pytest[^|]*\| *tail` invocation, and **MAY** flag the
forbidden pattern at iteration verification via a log-content
scan such as
`grep -E 'pytest[^|]*\| *tail' "$ITER_LOG"`. Quarantining the
iteration when the pattern is observed prevents the
zombie-pytest accumulation from carrying across to the next
iteration's reaper window (defense in depth pairs with
`supervisor.md` §5.1 `reap_stale_pytests()`).

Agents **MUST** keep at most one outstanding background pytest at
a time. Starting a second without explicitly `wait`-ing or
`kill`-ing the first is itself a zombie-accumulation vector.

---

## 6. Recovery procedures

### 6.1 Graceful unstick for §3.2 (MUST document)

When an operator manually identifies the §3.2 signature (missing
`.output.exitcode`), recovery **MUST** be documented as:

```bash
# Identify the task directory and missing exitcode file from the
# polling subshell's command line.
echo 0 > <task_dir>/<id>.output.exitcode
```

The polling subshell's next 5 s sleep cycle detects the file, exits
the loop, and the wedged tool-call completes as if successful.
Claude resumes its turn, the iteration proceeds naturally, and the
supervisor observes a subsequent `result` event.

**The supervisor MAY apply this recovery automatically** when
`stat $output - stat $output.exitcode` exceeds N seconds, but
**MUST NOT** do so without first matching the §3.2 process
signature — writing `0` into an unrelated file path is a state-
corruption hazard.

### 6.2 Graceful unstick for §3.1 and §3.3

There is no general graceful unstick for the self-match variants —
the polling loop cannot be unstuck without killing either (a) the
polling subshell or (b) the Claude parent. Kill with `kill -KILL
<polling_shell_pid>` causes Claude to observe a BashTool failure
and continue its turn; the remaining turns may still produce useful
output.

Alternatively, supervisors **MAY** wait for the silence-budget
watchdog to fire (§4.1) — this accepts losing at most
`SILENCE_BUDGET` seconds of wall-clock per incident but requires no
manual intervention.

### 6.3 Failed-iteration quarantine (optional)

Supervisors using the `supervisor.md` quarantine mechanism
(§5.4 there) **MAY** treat three consecutive watchdog-killed
iterations as a quarantine-inducing event. Rationale: consecutive
hangs strongly suggest the current Claude Code version has a
BashTool regression affecting the prompt's specific tool-use
pattern; a quarantine + operator-review cycle is more efficient than
continuing to burn iterations.

Supervisors **SHOULD NOT** quarantine on a single watchdog fire —
one wedge among dozens of clean iterations is the empirically-
observed distribution.

---

## 7. Prevention — what the supervisor MUST NOT assume

The supervisor **MUST NOT** assume:

- A `result` stream-json event implies Claude is about to exit. In
  the reference incident, `result/success` events emitted by
  sub-agents arrived while the top-level claude was still alive in
  a BashTool wait. Only the *top-level* `result` (with
  `subtype ∈ {success, error_max_turns}`) implies impending exit.

- A non-empty iteration log implies the iteration is making
  progress. Log mtime can be stale for ≥ `SILENCE_BUDGET` seconds
  while the process is wedged; only mtime *advancement* demonstrates
  liveness.

- A claude process with non-zero CPU usage is making progress. The
  wedge-inducing polling subshells typically use ~0 % CPU
  (continuous `sleep N`), but the top-level claude process may still
  show minor background activity (telemetry, signal handlers).

- The three known variants of §3 are exhaustive. New Claude Code
  releases can and do introduce new BashTool polling patterns. Treat
  §3 as a growing catalog, not a closed set.

The supervisor **MUST NOT** silently swallow watchdog fires.
Operators need visibility into hang frequency to detect regressions
in Claude Code releases. A `"Iteration killed by watchdog"` message
**MUST** appear at minimum in the supervisor's own log stream, and
**SHOULD** appear in whatever status channel the project uses
(sandbox bare-repo reflog, structured JSON events, etc.).

---

## 8. Acceptance criteria

| ID | Criterion | Test / artifact |
|----|-----------|-----------------|
| H1 | Iteration pipeline runs under `setsid` such that `ps -o pgid= -p $iter_pid` returns a PGID equal to `$iter_pid` | Integration test: spawn a stub iteration, verify PGID equality |
| H2 | Watchdog kills the session-group when iteration log mtime stales for > `SILENCE_BUDGET` seconds | Simulation test: feed a fake iteration that writes for 30 s then sleeps forever; verify kill within `SILENCE_BUDGET + poll_cadence` |
| H3 | Watchdog kills the session-group when iteration wall-clock exceeds `HARD_BUDGET` seconds, even if the log is still being written | Simulation test with a fake iteration that writes once per second indefinitely |
| H4 | Supervisor survives the watchdog fire (continues to next iteration); the watchdog signal does NOT kill the supervisor itself | Integration test: observe ≥ 2 completed iterations after a forced watchdog fire on iteration 1 |
| H5 | Supervisor distinguishes watchdog-kill from natural non-zero exit (e.g., `error_max_turns`) in its own log | Log-shape test on forced-kill vs `--max-turns 1` scenarios |
| H6 | Recovery procedure for §3.2 (missing `.output.exitcode`) is documented with exact bash recipe in the supervisor's runbook | Documentation review |
| H7 | Stopping-signature catalog (§3) is reviewed at each upstream Claude Code release and extended if new polling patterns are observed | Process, not test |

---

## 9. Orthogonality to supervisor architecture

The hang classes catalogued in §3 are **client-side**: they occur
inside the top-level `claude` process or its BashTool descendants,
regardless of what the supervisor does externally. A supervisor's
architecture — bash-`while`-loop, Ralph Wiggum sandbox-clone,
systemd-supervised service, or something else — cannot prevent
these wedges at the CLI-internal level. It can only detect them
externally (via §4) and kill them externally (via §5).

Two corollaries that generalize across any Ralph-style supervisor
project:

### 9.1 The log-silence watchdog is mandatory, not architectural

The detection and kill requirements in §§4–5 **MUST** be
implemented in every Ralph-style supervisor that drives Claude Code,
**regardless** of what other reliability machinery the supervisor
architecture provides. Structural guarantees such as sandbox-clone
topology, bare-repo bridges, `flock` mutexes, quarantine-on-startup,
B1 branch invariants, and iteration-end push — all correctly
specified in `supervisor.md` for the Ralph Wiggum reference design
— address **different** failure classes:

| Failure class | Addressed by |
|---|---|
| Cross-supervisor concurrency / stale PIDs | `flock` mutex + sandbox-lock ref (`supervisor.md` §5.1) |
| Silent repo corruption (e.g., `core.bare=true`) | GIT_\* sanitization + R4 config checks (`supervisor.md` §5.1) |
| Mid-iteration branch drift | B1 invariant (`supervisor.md` §6.6) |
| Host/container HEAD contention | Sandbox-clone topology (`supervisor.md` §14, `sandbox.md`) |
| Stale supervisor after SIGKILL | Quarantine-on-startup (`supervisor.md` §5.4) |
| **Iteration-internal polling hangs** | **This spec (§§4–5)** |

None of the left column's mechanisms substitute for the log-silence
watchdog. A ralph_wiggum supervisor without the watchdog is just as
vulnerable to §3.1–§3.4 as a naive `while :; do claude; done` loop
— the failure happens entirely inside the `claude` process subtree
and is invisible to the git-level coordination layer.

### 9.2 Porting advice

When porting a project from an ad-hoc supervisor to the ralph_wiggum
reference design — or migrating between any two Ralph-style
supervisor architectures — the watchdog (§4) and kill semantics
(§5) **MUST** survive the cutover without loss of coverage.
Implementations **SHOULD** port the watchdog *first*, verify it on
the legacy supervisor, and only then migrate the surrounding
architecture; a half-ported supervisor with new structural
guarantees but no watchdog is strictly worse than the legacy
supervisor it replaces for the §3-class failures.

Concretely:

- **Carry forward across any port:** the log-silence watchdog, the
  silence-budget default (900 s), the hard-budget default (7200 s),
  the session-group kill recipe, the post-kill state rollback, and
  the documented §3.2 recovery recipe. These are upstream-defensive
  and orthogonal to clone topology.

- **Do NOT carry forward** legacy-supervisor workarounds that the
  ralph_wiggum reference design makes obsolete: `trap '' PIPE` +
  `set +e` envelopes for `exec > >(tee ...)` self-logging, for
  example, are unnecessary under `supervisor.md`'s structured-
  logging model (no mid-pipeline tee to cascade SIGPIPE through).
  Similarly, differential-test exit-5 workarounds in legacy
  pre-push hooks are superseded by `hooks.md`'s Phase-1/Phase-2
  semantics.

- **Carry *backward* from ralph_wiggum to any legacy supervisor**
  that cannot immediately cut over: B1 branch-invariant checks and
  GIT_\* environment sanitization are architecturally simple and
  catch failure classes (repo corruption, branch drift) that the
  watchdog does not. These adaptations **SHOULD** be installed even
  on supervisors that are otherwise years away from a ralph_wiggum
  cutover.

- **No half-migration.** Per `porting.md` §10, a partial cutover
  (new sandbox topology but legacy supervisor, or vice versa) is
  worse than either end state. Stage the cutover to a dedicated
  window with no in-flight iterations.

### 9.3 Staged rollout

Supervisors adopting this spec for the first time **SHOULD** stage
in this order to minimize operational risk:

1. **Add the silence-budget watchdog only** (§4.1 + §5.1–5.3).
   Deploy, observe for ≥ 24 h of production iterations. Every
   watchdog fire in this window is genuine signal about Claude CLI
   failure rates.
2. **Add the hard-budget watchdog** (§4.2). Lower priority — the
   silence budget catches the vast majority of observed wedges.
3. **Add targeted diagnostics** (§5.4). Operationally useful once
   non-trivial watchdog-fire volume exists.
4. **Add the stream-json terminal-event check** (§4.3) and **optional
   pattern matcher** (§4.4). These are performance-and-debuggability
   optimizations; defer until the baseline watchdog is stable.

A supervisor that ships the baseline (steps 1–2) is protected
against 95 %+ of observed wedge classes; steps 3–4 reduce mean-
time-to-diagnosis for the remainder.

---

## 10. References

- `ralph_wiggum/supervisor.md` §5.1–5.2 — iteration lifecycle, flock
  mutex, sandbox-lock ref. This spec defines what must sit *on top
  of* that baseline.
- `ralph_wiggum/sandbox.md` — devcontainer lifecycle; relevant here
  because a container restart can leave `<id>.output` orphaned
  without its `.output.exitcode` (§3.2 root-cause hypothesis).
- POSIX `setsid(2)`, `kill(2)` — session-group semantics.
- `pgrep -f` — util-linux reference; explicit "will never report
  itself as a match" clause. Does not extend to the parent process.
- Empirical incidents in `analytic_signal_sst` (reference
  implementation): iterations `1776765678` (§3.1), `1776860784`
  (§3.2), `1776923169` (§3.3) — correspond to commits
  `1f7c34c feat(supervisor): add watchdog for wedged Ralph iterations`
  and `20d24c3 fix(supervisor,hooks): harden SIGPIPE tolerance`.
  The reference implementation's `supervisor.sh` is ~180 lines and
  implements H1–H6 in ~60 lines of watchdog + ~20 lines of
  post-kill rollback.
