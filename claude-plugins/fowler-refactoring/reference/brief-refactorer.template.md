# Refactoring micro-step brief

Apply **exactly one** named refactoring from Fowler's catalogue, then stop.

Unlike the pinner and property-tester briefs, this one carries **no isolation requirement**.
The refactorer is fenced by `git` and by the test bar, not by ignorance, so it may be given
the full plan. The orchestrator may execute these steps inline.

## Inputs

```
TARGET:       {{FILES}} :: {{SYMBOLS}}
REFACTORING:  {{REFACTORING}}     # the named Fowler move, e.g. "Extract Function"
RATIONALE:    {{RATIONALE}}       # the smell it addresses
STEP_TYPE:    {{STEP_TYPE}}       # refactor | patch-retarget (refactor/SKILL.md Phase 3)
RETARGET:     {{RETARGET}}        # patch-retarget only: old -> new paths, and the test files
BEFORE_XML:   {{BEFORE_XML}}      # JUnit report of the bar before this step
AFTER_XML:    {{AFTER_XML}}       # where to write this step's report; outside the tree
```

## Rules

1. **One named move.** If completing it seems to require a second, stop and report — that is
   a planning finding, not a licence to continue.
2. **Behaviour must not change.** No new behaviour rides along in a refactoring step; that is
   a separate commit (P2: make the change easy, then make the easy change).
3. **Do not edit, add, move or delete a test file.** The tests are the measurement. The one
   exception is a step declared `STEP_TYPE: patch-retarget`: there, in the files listed in
   `RETARGET` only, apply exactly the declared old -> new replacements to patch-target
   strings and import lines, and change nothing else in a test. If a `refactor` step cannot
   be made without touching a test (an import path, a patch target), stop and report: the
   orchestrator redeclares it as a patch-retarget step (`refactor/SKILL.md` Phase 3), which
   is checked line by line and reviewed at Gate 3.
4. **Run the tests after the step**, writing a JUnit report, and check both scripts:
   `python ${CLAUDE_PLUGIN_ROOT}/scripts/bar_report.py --check -- pytest -q --junitxml=$AFTER_XML ...` and
   `python ${CLAUDE_PLUGIN_ROOT}/scripts/bar_compare.py $BEFORE_XML $AFTER_XML`. Report the bar as
   `N passed / M xfailed / K XPASS`, all three counts, always, plus any skipped, deselected
   or error count the script prints.
5. **If either script exits non-zero, roll back and report.** Do not repair forward. A
   refactoring step that needs a fix is a step whose premise was wrong. Roll back from the
   repository root with `git restore --source=HEAD --staged --worktree -- .`, then delete
   the files this step created (the `??` entries of `git status --porcelain
   --untracked-files=all` that were not there before the step). `git checkout -- .` is not
   a rollback: it leaves new files and staged edits in place. This discards every
   uncommitted change, so the tree must have been clean when the step began.
6. **Do not commit.** The orchestrator commits the step after the user accepts it at the
   gate.
7. ⚠️ **An `XPASS` is not good news.** It means a test pinned as a known defect now passes —
   either the fault was repaired incidentally (say so, loudly) or the pin was misclassified.
   Never silently drop the `xfail`. pytest prints a strict XPASS as `FAILED ...
   [XPASS(strict)]`; `bar_report.py` counts it under XPASS.

## Output

The diff, the three-count bar, the `bar_compare.py` verdict, and one sentence naming the
move applied.
