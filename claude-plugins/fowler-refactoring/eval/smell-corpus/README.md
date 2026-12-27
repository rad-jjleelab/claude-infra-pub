# Smell corpus

A seeded set of small synthetic Python files with complete smell labels. It is a regression
tripwire for edits to `reference/smell-catalog.md` and `skills/smell-detect/SKILL.md`:
run the detector over the fixtures, score the runs by script, compare with the last
baseline for the same model.

**What it is not.** Fixtures written by a model and detected by a model of the same family
measure self-consistency and regression, NOT recall on real research code. A high score
here says the skill finds what its authors meant it to find in code shaped the way they
imagined; it says nothing about code it has not seen.

## Layout

| path | holds | given to the detector |
|---|---|---|
| `fixtures/m*.py` | the code: each file 45 lines or fewer, runnable, ruff-clean | yes, copied alone |
| `labels/manifest.json` | every smell present (positives), near misses that must not be reported (negatives), defensible either-way readings (tolerated), and each fixture's subset | **never** |
| `README.md` | this file | never |

About a third of the fixtures are `held_out`. Skill tuning is judged on the `tuning` subset
only; a held-out miss is reported, never tuned against. A held-out fixture shows its smell in
a different surface form from every tuning fixture of that smell (feature envy through a held
reference instead of a parameter, a chain of method calls instead of attributes, duplication
inside one function, a misleading constant instead of a method name), never as a renamed twin.

Every fixture defines `main()` and runs it under `if __name__ == "__main__":`, so a
symbol reached from `main` has a production caller and one that is not has none.
Top-level names other than `main` are unique across the corpus, so a caller count by name
is not confounded by a namesake in another file.

## Rules for fixtures

- Neutral file names (`m<NN>.py`) and identifiers; no comment, docstring or identifier names
  or hints at a smell; no project identifiers, data paths, person names or dates.
- Labels are complete: an unlabelled report counts as a false positive. A reading the labeller
  finds defensible either way is `tolerated`, consistently across fixtures.
- Labels are severity-agnostic, except `allowed_severity` on a negative that
  `smell-detect` reporting rule 2 says to report LOW (an exported symbol with no in-repo
  callers). The two slugs of the Speculative Generality entry are `aliases` of one label.
- The procedure (copying, fresh subagents, scoring, A/B, growth) is
  `reference/smell-eval.md`; the scorer and the manifest schema are
  `scripts/corpus_score.py`; `tests/test_corpus_score.py` checks the manifest against the
  fixtures.
