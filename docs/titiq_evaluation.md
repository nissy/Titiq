# Evaluating a change to conversion

`tools/titiq_eval/compare.zsh` compares results measured on both revisions.
Before accepting a conversion change, check [what the verdict covers](#the-verdict)
and whether both runs finished.

```sh
tools/titiq_eval/compare.zsh main my-branch               # about 5 minutes once built
tools/titiq_eval/compare.zsh main my-branch --live-editor # also the LiveEditor scenarios
```

The full local `tools/check.zsh` runs `compare.zsh --quality` automatically. Nothing installed is
used: each revision is built in its own worktree under
`~/Library/Caches/titiq/eval/worktrees`, as `verify.zsh` builds its
checkers (`TITIQ_VERIFY_INSTANCE`), and every run starts from an empty
temporary profile. Both sides use the dictionary files generated in this tree
(`src/data/dictionary_koyasi/generated`), copied in. The report is
`tools/titiq_eval/out/<time>/report.txt`; `out/latest` points to the newest.

The optional `compare.zsh --live-editor` comparison uses each revision's
own checker with its default controller (Objective-C++ on this revision).
Session exercises the shared conversion path. Run [Swift LiveEditor separately](titiq_verification.md#pull-request-checklist)
to cover Swift input handling.
Revisions from before [window isolation](https://github.com/nissy/Titiq/issues/64)
can still order real windows. Use a disposable Mac VM for those comparisons.
If LiveEditor exits 4 or leaves a `.safety-stop` marker, measurement stops.
The comparison reports an incomplete run (exit 2). Follow the
[window safety procedure](titiq_verification.md#run-it) before retrying.
Older revisions may only report an ordinary failure.

## Pull request checks

Follow the [pull request checklist](titiq_verification.md#pull-request-checklist)
before merging. The conversion stage compares the merge base with the committed HEAD.
It checks for source and harness edits before and after measurement. Commit
these changes before a full run. For just this stage, run
`zsh -f tools/titiq_eval/check.zsh origin/main`. The quick `--lint-only` and
`--tests-only` paths do not run this stage. No GitHub runner is needed.

Both builds use one generated
dictionary, the model checked against the runtime lock on each side, and the same test commands, including the
Session CLI entry point for this mode. This requires revisions compatible
with that harness. The working tree's learning table must retain every pair
in either revision. Added pairs are measured on both sides.

Read `report.txt` for general conversion and `quality.txt` for the combined
decision and per-choice changes. Each side keeps its raw `quality.json`
locally. Exit 1 requests review if either the general verdict does or any
previously correct learning probe fails, the target moves down, or it
disappears. A gain elsewhere cannot cancel these losses. Exit 2 means the
comparison failed, including an unavailable model, a missing AI response,
a difference in exclusions, or a failed training selection. Shared romaji
exclusions stay visible. No score is assigned to an unmeasured input.

- Compare the same typed checks with AI off and on for each revision.
  Count fixes and losses separately. After a manual choice, also compare
  the next conversion in that context, including the two cases in #427.
  These are paired outcomes, not a trace of which internal decision caused them.
- Look for the first exact spelling across the ordinary Space list, starting
  at rank 1. Exclude the separate character variants. Check before training,
  after choosing in the same context and after choosing in the other context.
  The report includes top 1, top 3 and absence counts.
- Train three times in an isolated profile. Probe immediately, after an
  unrelated choice, and after restarting the Session process with the same
  profile and no replay. Each probe has its own training run. Only the
  training process for the restart case retains history at exit, using
  `--test --retain_test_history` with an explicitly marked temporary folder.
  This does not measure months of learning or restarting the macOS app.

The local checks include Session ownership and the measurement tests.
Prepare the dictionary and stage the pinned model before comparison. Install
the C++ tools once on macOS (or provide these versions on PATH):

```sh
envdir="$HOME/.local/share/titiq/quality-tools/22.1.8"
python3.12 -m venv "$envdir"
"$envdir/bin/python" -m pip install --only-binary=:all: clang-format==22.1.8 clang-tidy==22.1.8
```

Formatting covers changed C++ lines in the four directories.
Static checks use Bazel compile actions for the selected six targets, with
diagnostics scoped to their implementation files. Use after move and
infinite loops block the check. Branch clones and cognitive complexity
are review prompts. No file length limit applies.

## Learning from a choice

Run `tools/titiq_verify/verify.zsh --learning-only` on each revision with
the same generated dictionary and Zenz model. This standalone Session
measurement builds the checkers and requires the model. It opens no editor.
See `tools/titiq_eval/out/learning/latest/summary.txt` and `learning.csv`
(the latest five runs are kept separately from ordinary checks). Exit 0
means measurement completed, not that accuracy passed a threshold. A missing
candidate, failed selection or commit, missing AI decision or incomplete
output stops the run. Each training step must also show the same initial
conversion as the probe with the same prior choices. Compare complete CSVs by settings, reading and both
contexts before drawing conclusions. This does not change the verdict of
`compare.zsh`.

[The synthetic pairs](../tools/titiq_eval/learning.tsv) run in both orders,
with live conversion and AI independently on and off. A and B are the same
reading after different application-supplied text, e.g. 甘い → 飴 and
空から降る → 雨. Only the reading is typed. Training explicitly selects
the named candidate, checks it and commits it, then resets the input context.
A probe takes the displayed conversion (Space first if live conversion is off)
and checks what Return commits without selecting a candidate. Each probe
starts a new process with an empty temporary profile and replays its own
training. No probe teaches the next one.

| Measure | Denominator and success |
| --- | --- |
| 履歴なし | All orders. A was correct before training. |
| 同じ文脈 / 別の文脈 | All orders. After selecting A once, A / B respectively was correct. |
| 選び直して改善 | A was initially wrong. After selecting A once, A was correct. |
| 別の文脈で正解を維持 | A was initially wrong and B correct. After selecting A once, B remained correct. |
| 両方選んで使い分け | All orders. After selecting A then B, both probes were correct. |

A dash means no eligible cases. The two conditional denominators can change
across revisions. The pairs deliberately stress homophones and both orders
share the same words. These scores do not estimate everyday accuracy,
prediction, retention after restarting, or learning over many days.

### Comparing response time and the number of corrections

Keep the [#428](https://github.com/nissy/Titiq/issues/428) engineering comparison
separate from the [stage 3 baseline](https://github.com/nissy/Titiq/issues/140).
For a Session response measurement, use the isolated checker builds and
model from the comparison. Hold the checker lock, use a fresh test profile per
run and alternate the order of the builds. Send one `SEND_KEY` and `SHOW`
at a time. Time the write through the first preedit and cursor line with
a monotonic clock. Defer AI callbacks and omit `WAIT_ZENZ` in this run.
Record the warm-up, sample count, missing replies, median and P95 for each
key group and setting. This includes pipe and output work. It cannot measure
candidate rendering, the final AI decision or [time to display](titiq_quality.md#変換品質と性能を比べる).

For a separate correction probe, start with no history. If the default is
wrong, replay the explicit choice and probe the same context again. Count
the fewest confirmed selections needed for a correct default. Record the
cap and report unavailable candidates and unresolved cases separately.
The fixed three repetitions in the retention test do not measure this count.

## What is measured

| Suite | How | Items |
| :-- | :-- | :-- |
| `table` | Mozc's own measure: the converter's first candidate for the reading (`quality_regression_main`). | the tables below |
| `typed` | The reading is typed as romaji with live conversion on, Return is pressed, and the committed text is compared (`session_handler_main`). Zenz off. | the tables' `Conversion Expected`, `Not Expected`, `Match` and `Not Match` items without a rank, and AJIMEE-Bench |
| `typed_zenz` | The same with Zenz on. Return is pressed once Zenz has answered, so the result does not depend on the machine's speed; an item on which Zenz timed out is left out and counted. Needs the Zenz runtime assets (`src/mac/installer/zenz_runtime`). | as `typed` |
| `scenarios` | The `verify.zsh` scenarios of the base revision: what Titiq already promises. `editor.json` with `--live-editor` only. | `tools/titiq_verify/scenarios` |

`typed` and `typed_zenz` run through `verify.zsh`'s session checker
(`tools/titiq_verify/session_matrix.py`), each item as a scenario in its own
process with an empty profile, `--jobs` of them side by side (default 4).
Session applies Zenz corrections. The checker supplies the text before
the cursor and drives delayed callbacks (`insert`, `wait_zenz`) directly.
With Zenz on, each slot runs its own
scorer for the whole run. On an M2 Pro (8 performance cores), 4 slots had no
Zenz time-outs and 6 had 11 in 583 items, so keep `--jobs` at about half the
performance cores. The checker's commands (`session_handler_tool`) are taken
from this tree for both revisions, so that both are driven alike.

In a comparison with the Objective-C++ LiveEditor, 561 of 565
Zenz-on commits were identical; three of the four others were Zenz time-outs
on the LiveEditor's side.

The main measure is the `typed` and `typed_zenz` pass rate on short phrases
(up to 8 kana), because Titiq is mostly used by typing a short phrase and
committing it at once. It is reported twice: the phrases alone, and the same
phrases typed after a sentence before them (`short_context.tsv`), with Zenz
on. A short reading alone often has more than one right conversion
(かにかまれる: 蚊に or かに); in use the text before it settles which, and
Zenz reads that text. Mozc takes the text before the cursor only as far as
its history does (`converter/history_reconstructor.cc`: not when it ends in
kana or punctuation), so with Zenz off the second set measures about what
the first does.

How to read them: the phrases after a sentence are closer to what a person
meets; the phrases alone are the guard where nothing comes before the
reading, and the tables they come from hold a break (HOLD) where the set
after a sentence only asks for review. A change that does better after a
sentence but breaks a phrase alone is held all the same. The sentences were
written knowing the answer and lean toward it, so the set measures a change
by the difference between two revisions, not by its rate, and it cannot show
a change that trusts the text before too much.

The items:

- `src/data/test/quality_regression_test/oss.tsv`, `regression.tsv`: upstream
  Mozc's tables. Both revisions are measured with every line either of them
  has, so a test a change adds counts, and one it drops still does.
- `titiq.tsv`: misconversions met while using Titiq.
- `titiq_heldout.tsv`: the same, held out. The report shows only counts for
  them, so that no change is tuned on them. As of 2026-12-25 this table and
  `titiq.tsv` hold no items: until some are added, neither guards anything.
- `tools/titiq_eval/short_context.tsv`: every short phrase of `oss.tsv`,
  `regression.tsv` and `titiq.tsv` that the romaji table can type, with a
  sentence before it (reported as the text before the cursor). The sentence
  is what a person might have typed just before; it holds no Kanji of the
  expected conversion, no set phrase that only the answer completes, and no
  definition of the answer. A short phrase added to those tables needs its
  line here too (the tests check it). A break here is reviewed, not held;
  the report gives the fixed and broken counts of the set. A line of
  `accepted.tsv` for a phrase here is named `short_context|<reading>`, apart
  from the same phrase alone.
- AJIMEE-Bench (azooKey's benchmark, 200 sentences from the Japanese Wikipedia
  typo dataset, half of them with left context, which is reported as the text
  before the cursor; reported as Acc@1 and MinCER). Its data is CC BY-SA
  3.0, so it is not kept in this repository: the pinned commit is fetched
  once, checked against its SHA-256 and kept in
  `~/Library/Caches/titiq/eval`. `--no-ajimee` leaves it out.

An item that the default romaji table cannot type, or that composes another
reading when typed, is left out of `typed` and `typed_zenz` and counted as
left out.

## The verdict

**Check coverage first.** With the [#160](https://github.com/nissy/Titiq/issues/160)
checker, a missing result cannot stand for an unchanged scenario. For each
revision, inspect `results/scenarios_session.json` and, with `--live-editor`,
`results/scenarios_editor.json`. They record the input digest, expected IDs
(including each settings variant), observed rows, exit status and errors.
The matching `.txt` files keep the checker output. Typed runs check their
generated IDs too and keep the corresponding evidence in `typed/stdout.json`
and, when enabled, `typed_zenz/stdout.json` under `results/`.

- Each selected checker must report each ID once. A scenario requiring Zenz
  must report SKIP when no runtime is provided. Other SKIPs, missing or
  unexpected IDs, duplicates, timeouts and inconsistent exits stop the run.
  LiveEditor is excluded unless requested. A window safety stop aborts
  immediately, even after the last result. Either exit 4 or the
  `scenarios_editor/.safety-stop` marker is sufficient.
- The checker exits with 1 for ordinary FAIL rows and 0 otherwise. LiveEditor
  KNOWN and FIXED are measured as failing and passing respectively. These
  are completed measurements. Exclusions from the typed accuracy measures
  (including a Zenz reply timing out) remain distinct from a checker that
  failed to complete.
- Re-running the report checks the table and typed result IDs against
  `items.json`, and the typed and scenario evidence against the common
  inputs. Both sides must use the same Zenz availability, typed Zenz
  configuration, LiveEditor selection and job count. The table checker's
  exit and raw row count are checked at measurement time. The report
  cannot recover those from a saved table or verify the model files.
  Re-measure older results that lack the required evidence. In v2.1.0 even an interrupted run could yield NO CHANGE.
  See [conversion quality](titiq_quality.md#変換品質).

- **HOLD** means an unaccepted regression in `regression.tsv`,
  `titiq.tsv`, a scenario or the held-out set.
- **REVIEW** flags other unaccepted regressions outside the held-out set
  when no HOLD condition applies. Read them one by one.
- **ADOPT** means the comparison found a fix and no HOLD or REVIEW condition.
- **NO CHANGE** means none of the other verdicts applied. Two accepted
  spellings can differ even when both pass. Check the differences in the report.

Every break counts by itself: fixes never make up for one, in any set.
Only counts are reported for the held-out set (`Held-out`), so its breaks
hold the change instead of asking for a review of each. Reports made before
[#433](https://github.com/nissy/Titiq/issues/433) judged that set by fixes
minus breaks and could say ADOPT with `nothing broken` despite a break:
check their `Held-out` counts.

### Reading exit statuses

| Command | 0 | 1 | 2 |
| --- | --- | --- | --- |
| `titiq_eval.py report` | ADOPT or NO CHANGE | REVIEW or HOLD | Incomplete or incompatible evidence |
| `compare.zsh` | General report passed | General report needs review or is on hold | Comparison failed, including an incomplete measurement |
| `compare.zsh --quality` | General and learning checks found no blocking regression | Either comparison requires review | Comparison failed, including missing model evidence or a missing AI response |

The standalone `tools/titiq_eval/check.zsh` first checks the source tree
and runs C++ analysis. A failure there can also return 1 before comparison.
If measurement stops before the report, inspect the failing side's checker
files. Never infer a verdict from an exit code without the corresponding
report. The [local PR runner](titiq_verification.md#pull-request-checklist)
uses different codes. In particular, its exit 2 means a completed run
needs review, while a failed comparison makes the local check fail.

A break that is taken on purpose goes into `tools/titiq_eval/accepted.tsv`,
narrowly: the reading, the expected conversion, the exact output accepted
and why. The comparison then lists it as accepted. A scenario is named as
`session|<name>` or `editor|<name>`, with `-` as the expected value.

Where a table expects one spelling and another is as usual (百均 and 100均,
尤度函数 and 尤度関数), the other goes into `tools/titiq_eval/alternatives.tsv`:
the reading, the expected conversion as the table has it, the other right
answer and why. Only `Conversion Expected` lines without a rank take one. It
counts as right in every suite, Mozc's own included, and for the same phrase
after a sentence; the tables themselves stay as upstream has them. An
alternative is for a spelling as usual as the expected one, not for a
misconversion that a change cannot fix: that one goes into `accepted.tsv`.

A held-out break is taken the same way, but the report does not say which
item broke. Whoever decides to take it, once the change is final:

1. Compares the suites of `base/results/results.json` and
   `candidate/results/results.json` in the run's folder for a
   `titiq_heldout|...` item whose `ok` went from true to false. The reading,
   the expected conversion and the candidate's `actual` are there.
2. Moves its line from `titiq_heldout.tsv` to `titiq.tsv`, with a line in
   `short_context.tsv` for a short phrase, and adds it to `accepted.tsv`, all
   in the same change. The tests refuse an accepted item left in the held-out
   table.

The item moves because `accepted.tsv` shows it in the repository: from then on
a change can be tuned on it, so it no longer measures what the held-out set is
for. In `titiq.tsv` it is still measured, and any other wrong output still
blocks. Until the move is merged, the comparison measures the item in both
tables, and `Held-out` counts it as accepted without showing it.

## Recording a misconversion

```sh
tools/titiq_eval/titiq_eval.py add にほんばし 日本橋
```

It goes to `titiq.tsv`, or, for one reading in five chosen by its hash, to
`titiq_heldout.tsv`. A short phrase that goes to `titiq.tsv` also needs its
line in `short_context.tsv`. Only the reading and the expected conversion are kept:
nothing typed is recorded automatically. A misconversion that depends on
what was committed before it or on the keys pressed belongs in a scenario
instead (`docs/titiq_verification.md`).

## Tests

```sh
python3 tools/titiq_eval/titiq_eval_test.py
```
