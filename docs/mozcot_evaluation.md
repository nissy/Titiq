# Evaluating a change to conversion

`tools/mozcot_eval/compare.zsh` measures two revisions on the same items and
says whether the second one can be taken. Use it before taking a change that
moves conversion: an upstream Mozc change, a dictionary update, a cost tweak.

```sh
tools/mozcot_eval/compare.zsh main my-branch               # about 5 minutes once built
tools/mozcot_eval/compare.zsh main my-branch --live-editor # also the LiveEditor scenarios
```

Run it by hand when it is needed; nothing schedules it. Nothing installed is
used: each revision is built in its own worktree under
`~/Library/Caches/mozcot/eval/worktrees`, as `verify.zsh` builds its
checkers (`MOZCOT_VERIFY_INSTANCE`), and every run starts from an empty
temporary profile. Both sides use the dictionary files generated in this tree
(`src/data/dictionary_koyasi/generated`), copied in. The report is
`tools/mozcot_eval/out/<time>/report.txt`; `out/latest` points to the newest.

## What is measured

| Suite | How | Items |
| :-- | :-- | :-- |
| `table` | Mozc's own measure: the converter's first candidate for the reading (`quality_regression_main`). | the tables below |
| `typed` | The reading is typed as romaji with live conversion on, Return is pressed, and the committed text is compared (`session_handler_main`). Zenz off. | the tables' `Conversion Expected`, `Not Expected`, `Match` and `Not Match` items without a rank, and AJIMEE-Bench |
| `typed_zenz` | The same with Zenz on. Return is pressed once Zenz has answered, so the result does not depend on the machine's speed; an item on which Zenz timed out is left out and counted. Needs the Zenz runtime assets (`src/mac/installer/zenz_runtime`). | as `typed` |
| `scenarios` | The `verify.zsh` scenarios of the base revision: what Mozcot already promises. `editor.json` with `--live-editor` only. | `tools/mozcot_verify/scenarios` |

`typed` and `typed_zenz` run through `verify.zsh`'s session checker
(`tools/mozcot_verify/session_matrix.py`), each item as a scenario in its own
process with an empty profile, `--jobs` of them side by side (default 4).
Zenz's correction is made in the session; the input controller only reports
the text before the cursor and sends the delayed callbacks, and the checker
does the same (`insert`, `wait_zenz`). With Zenz on, each slot runs its own
scorer for the whole run. On an M2 Pro (8 performance cores), 4 slots had no
Zenz time-outs and 6 had 11 in 583 items, so keep `--jobs` at about half the
performance cores. The checker's commands (`session_handler_tool`) are taken
from this tree for both revisions, so that both are driven alike.

Measured against the LiveEditor (the real input controller), 561 of 565
Zenz-on commits were identical; three of the four others were Zenz time-outs
on the LiveEditor's side.

The main measure is the `typed` and `typed_zenz` pass rate on short phrases
(up to 8 kana), because Mozcot is mostly used by typing a short phrase and
committing it at once.

The items:

- `src/data/test/quality_regression_test/oss.tsv`, `regression.tsv`: upstream
  Mozc's tables. Both revisions are measured with every line either of them
  has, so a test a change adds counts, and one it drops still does.
- `mozcot.tsv`: misconversions met while using Mozcot.
- `mozcot_heldout.tsv`: the same, held out. The report shows only counts for
  them, so that no change is tuned on them.
- AJIMEE-Bench (azooKey's benchmark, 200 sentences from the Japanese Wikipedia
  typo dataset, half of them with left context, which is reported as the text
  before the cursor; reported as Acc@1 and MinCER). Its data is CC BY-SA
  3.0, so it is not kept in this repository: the pinned commit is fetched
  once, checked against its SHA-256 and kept in
  `~/Library/Caches/mozcot/eval`. `--no-ajimee` leaves it out.

An item that the default romaji table cannot type, or that composes another
reading when typed, is left out of `typed` and `typed_zenz` and counted as
left out.

## The verdict

- **HOLD**: the candidate breaks an item of `regression.tsv` or `mozcot.tsv`,
  or a scenario, or makes the held-out set worse. Fix the candidate so that
  both keep working, or leave the change out.
- **REVIEW**: it breaks other items. Read them one by one.
- **ADOPT**: it fixes items and breaks none. **NO CHANGE**: nothing moved.

The exit status is 0 for ADOPT and NO CHANGE, 1 for REVIEW and HOLD.

A break that is taken on purpose goes into `tools/mozcot_eval/accepted.tsv`,
narrowly: the reading, the expected conversion, the exact output accepted
and why. The comparison then lists it as accepted. A scenario is named as
`session|<name>` or `editor|<name>`, with `-` as the expected value.

## Recording a misconversion

```sh
tools/mozcot_eval/mozcot_eval.py add にほんばし 日本橋
```

It goes to `mozcot.tsv`, or, for one reading in five chosen by its hash, to
`mozcot_heldout.tsv`. Only the reading and the expected conversion are kept:
nothing typed is recorded automatically. A misconversion that depends on
what was committed before it or on the keys pressed belongs in a scenario
instead (`docs/mozcot_verification.md`).

## Tests

```sh
python3 tools/mozcot_eval/mozcot_eval_test.py
```
