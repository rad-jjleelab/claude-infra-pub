# Smell evaluation — scoring `smell-detect` against the seeded corpus

The corpus is `${CLAUDE_PLUGIN_ROOT}/eval/smell-corpus/`: small synthetic fixtures, and a
manifest that labels every smell in them, near misses included. The scorer is
`${CLAUDE_PLUGIN_ROOT}/scripts/corpus_score.py`; its docstring holds the manifest schema
and the matching rule.

⚠️ **What a score means.** Fixtures written by a model and detected by a model of the same
family measure self-consistency and regression, NOT recall on real research code. Use a
score to catch a catalogue or skill edit that makes detection worse. Never quote it as the
detector's accuracy.

## When

- Whenever `reference/smell-catalog.md` or `skills/smell-detect/SKILL.md` changes, before
  the change lands.
- On demand.

⛔ Never in the pytest tiers. The tests check the scorer and the manifest, not a model.

## Procedure

1. **Copy the fixtures alone** into a fresh directory outside the plugin and outside every
   repository, and make it a repository so the skill's caller search works:

   ```bash
   D="$(mktemp -d)/corpus" && mkdir "$D"
   cp "${CLAUDE_PLUGIN_ROOT}/eval/smell-corpus/fixtures/"*.py "$D/"
   git -C "$D" init -q && git -C "$D" -c core.autocrlf=false add -A
   R="$(mktemp -d)"
   ```

   `ls "$D"` must show only the fixture files. ⛔ Never copy `labels/` or the corpus
   README, and never name either to a detector.

2. **Run N ≥ 3 fresh subagents.** Each is an `Agent` call with
   `subagent_type: general-purpose` and the `model` under test, one run per subagent. ⛔
   Never two runs in one context, never a fork, never this session itself: a context that
   has seen the labels, this file or another run's reply is not a fresh detector. The
   prompt is exactly, with `<D>` replaced:

   > Follow the smell-detect skill on every Python file under `<D>`. Change no file. Do not
   > run findings_log.py or record anything; only reply. Reply with one line per reported
   > finding and nothing else, in the form `slug | file | symbol | severity`: the slug of the
   > finding's key, the path relative to `<D>`, the qualified symbol (or `L<line>`), and
   > HIGH, MEDIUM or LOW. Do not list exempted constructs.

   The severity field is kept although labels are severity-agnostic: it is read only for a
   negative with `allowed_severity` (reporting rule 2's LOW). A three-field line
   `slug | file | symbol` is accepted and recorded without a severity.

   Note each subagent's token use when the tool reports it.

3. **Convert each reply into a run file** in `$R`, one run per subagent, without editing
   the reply: never fix a line by judgement.

   ```bash
   F="${CLAUDE_PLUGIN_ROOT}/scripts/findings_log.py"
   export FOWLER_FINDINGS_DIR="$R"
   python "$F" open --repo "$D" --mode eval --model "<model id>" \
     --profile "${CLAUDE_PLUGIN_ROOT}/profiles/default.md"            # prints run_id: <RUN>
   python "$F" add --repo "$D" --run <RUN> --slug <slug> --path <file> --symbol <symbol> \
     --severity <severity>                                           # once per reply line
   ```

   Omit `--severity` when the line has no fourth field. A line that is not
   `slug | file | symbol [| severity]`, or that `add` refuses (exit 2), is an unparsed
   line: count it, do not record it. When `findings_log.py` cannot be used, save the reply
   as `$R/reply-<k>.txt` and run the minimal writer instead:

   ```bash
   python -I - "$R/reply-<k>.txt" "$R/run-<k>.jsonl" "eval-<k>" "<model id>" \
     "${CLAUDE_PLUGIN_ROOT}" default <<'EOF'
   import datetime, json, re, subprocess, sys
   reply, out, run_id, model, root, profile = sys.argv[1:7]
   SLUG = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*")
   FILE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*\.py")
   SYMBOL = re.compile(r"[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*|L[1-9]\d*", re.ASCII)
   def sha(rel):
       return subprocess.run(["git", "hash-object", f"{root}/{rel}"], capture_output=True,
                             text=True, check=True).stdout.strip()
   utc = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
   records = [{"type": "run", "schema": 1, "run_id": run_id, "utc": utc, "mode": "eval",
               "model": model, "repo_key": "smell-corpus", "target_commit": None,
               "detector": {"catalogue_sha": sha("reference/smell-catalog.md"),
                            "skill_sha": sha("skills/smell-detect/SKILL.md"),
                            "profile": profile, "profile_sha": None,
                            "plugin_version": None}}]
   unparsed = 0
   for line in open(reply, encoding="utf-8").read().splitlines():
       parts = [p.strip() for p in line.split("|")]
       if not line.strip():
           continue
       sev = parts[3] if len(parts) == 4 else None
       if (len(parts) not in (3, 4) or not SLUG.fullmatch(parts[0])
               or not FILE.fullmatch(parts[1]) or not SYMBOL.fullmatch(parts[2])
               or sev not in (None, "HIGH", "MEDIUM", "LOW")):
           unparsed += 1
           continue
       slug, path, symbol = parts[:3]
       records.append({"type": "finding", "run_id": run_id, "key": f"{slug}:{path}:{symbol}",
                       "slug": slug, "path": path, "symbol": symbol, "line_start": None,
                       "line_end": None, "severity": sev,
                       "source": "model", "status": "reported", "suppressed_by": None,
                       "blob_sha": None, "body_sha": None, "metric": None})
   with open(out, "w", encoding="utf-8", newline="\n") as fh:
       fh.writelines(json.dumps(r, ensure_ascii=True) + "\n" for r in records)
   print(f"{len(records) - 1} findings, {unparsed} unparsed lines")
   EOF
   ```

   The writer records names only: a line whose slug is not kebab-case, whose file is not a
   bare `m<NN>.py` name, whose symbol is not an ASCII qualified name or `L<line>`, or whose
   severity is not HIGH, MEDIUM or LOW is unparsed, and the scorer refuses such a record if
   one reaches it. Its last argument is the profile value.

   The profile value is `default`: with no profile in force, `smell-detect` Step 1 measures
   with the thresholds of `profiles/default.md` (the defaults). Arm A of the A/B below, which
   skips Step 1, is recorded as `none`.

   Use one conversion method for every run in a set and for its baseline: the two hash the
   detector files differently and only `findings_log.py` canonicalises slugs, and the scorer
   refuses runs whose detector hashes differ. Report every unparsed line count; a reply with
   unparsed lines is scored as written, not repaired.

4. **Score:** `python ${CLAUDE_PLUGIN_ROOT}/scripts/corpus_score.py --json "$R"/*.jsonl`.
   Exit 2 means the input is unusable (or the scorer failed): fix the conversion, never the
   labels.

5. **Record**, in the pull request that changes the catalogue or the skill (or in the
   session's answer when there is none): the model id; N; the token cost per run, or
   `unknown`; for each run, recall and precision with raw counts on the `tuning` and
   `held_out` subsets and the `semantic` block; the agreement line (mean pairwise Jaccard
   and Fleiss' kappa with their counts); every unparsed line count. The baseline is the
   last such record for the same model id.

6. **Judge** against that baseline, on the same model only:
   - A change is a regression when any subset's recall falls below the baseline's lowest
     run, or its false positives exceed the baseline's highest run. Report it to the user
     with the cells (`missed_cells`, `near_miss_cells`, `extra_cells`) that moved.
   - Tune the skill on the `tuning` subset only. ⛔ A held-out miss is reported, never
     edited against: no wording added to make a held-out fixture pass. Once the held-out
     subset has been tuned against it measures nothing.
   - The threshold flags turn a run into a tripwire:
     `--subset held_out --min-recall <X> --max-false-positives <N>` exits 1 when any run
     misses. A block with no positives has recall `n/a`, which is noted and never fails
     `--min-recall`.

7. **Re-baseline**, running the unchanged catalogue and skill first, whenever the model id
   changes or the corpus changes (a fixture added or edited, a label changed). Scores from
   different models or different corpora are never compared.

## A/B: measured candidates reaching the model

`smell-detect` Step 1 hands measured candidates (the metrics script's output) to the model.
Step 1, and any change to how candidates reach the model or to the thresholds, is kept only
while this A/B holds; run it before such a change lands.

1. One copy `<D>` (Procedure step 1) serves both arms; same model.
2. Arm A: N ≥ 3 fresh subagents, the prompt above plus the sentence `Skip Step 1
   (measurements).` Arm B: N ≥ 3 fresh subagents, the prompt above unchanged. Never both
   arms in one context.
3. Record the arms with distinct profile values, so that the scorer's identity check keeps
   them apart: arm B as in Procedure step 3 (profile `default`); arm A with `open` without
   `--profile` (profile `none`: nothing measured), or the minimal writer with last argument
   `none`. Score each arm separately; given both, the scorer refuses them as mixed.
4. Compute each arm's mean, over its runs, of the `semantic` block's recall, from the
   `--json` output, and show the raw counts beside it.
5. ⛔ Keep or adopt B only if its mean semantic recall is not lower than A's. Report the
   change in false positives beside it; a rise there goes to the user before adoption.

## How the corpus grows

Only from:

- an operator-confirmed miss: a finding with `source` `missed` in the findings log, or
- a confirmed finding: a disposition with `verdict` `smell` (a new positive), or
  `not_smell` (a new near-miss negative).

Rewrite each as a small synthetic equivalent, never a copy: the next `m<NN>.py` name,
neutral identifiers, 45 lines or fewer, no project identifier, path, person name, date,
literal or comment from the source. Run it once to see that it executes, label every
smell in it in the manifest, keep top-level names unique, and put it in `held_out` when
that keeps the subset at about a third; a held-out fixture shows its smell in a different
surface form from every tuning fixture of that smell. Then run `tests/test_corpus_score.py` and
re-baseline (Procedure step 7).
