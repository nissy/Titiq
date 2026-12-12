# Titiq input states and keys

Use the state **before** the key. A suggestion shown automatically still
counts as typing. The prediction rows start when the user chooses a prediction.
The letters match the [observations in #60](https://github.com/nissy/Titiq/issues/60#issuecomment-7654780937)
for Japanese romaji input with the macOS and Kotoeri keymaps.

**Keep** marks an agreed expectation. **Current** describes observed behaviour.
**Open** marks a decision still pending. Search [session_test.cc](../src/session/session_test.cc)
for the named tests. The two tests marked Mac are in
[mozc_imk_input_controller_test.mm](../src/mac/mozc_imk_input_controller_test.mm).

| State | Key or sequence | Behaviour | Representative tests |
| --- | --- | --- | --- |
| A · Empty or just committed | Space / Shift+Space | Current · Insert the configured width / alternate width. | `InsertSpace`, `InsertSpaceToggled` |
| A | Kana twice | Current · Reconvert a selection or request undo when possible. | Mac `DoubleTapKanaReconvert`, `DoubleTapKanaUndo` |
| B · Live off / C · Live on, reading shown | Type, ←/→, Backspace, Delete | Current · Edit the reading. Live conversion can start at the end when the reading qualifies. | `CrossingLiveMinimumWhileEditing`, `LiveMinimumIgnoresTrailingSymbols` |
| B / C | Space, also after switching kana | Current · Select the first conversion. B respects the initial list setting. C opens the list. | `KindSwitchedWhileTypingWithoutLive`, `InitialConversionOptionCanBeDisabled`, `SpaceOnTheReadingWithLive` |
| B / C | ↓, ↑, Shift+Space, Tab | Open · ↓ enters visible suggestions. ↑ and Shift+Space select nothing. Tab can miss predictions after switching kana (#57). | `SpaceDownTabByState`, `TabStillPredicts`, [LiveEditor](../tools/titiq_verify/scenarios/editor.json) `kana_twice_then_candidate_keys_live_off` |
| D · Live text shown | Space, ↓, Shift+Space, ↑ | Keep · The first key opens the list on the displayed text. The next key moves. | `FirstConvertKeyTest.Typing`, `LiveConversionSpaceConvertsTheTextNotThePredictions` |
| D | Tab | Current · Request predictions. Keep the text if none are available. | `TabDuringLiveConversionFocusesPredictionCandidates`, `TabWithoutPredictionKeepsTheLiveConversionText` |
| B–E | Kana twice, Ctrl+K, F7 | Current · Change the whole reading in B/C, the last segment in D, the focused segment in E. | `SameAsCtrlKThenCtrlJ`, `KindOfCharactersChanged` |
| B–E | Esc | Current · Clear the reading in B/C. Return to the reading in D/E. | `EscapeUnchanged`, `SpaceAfterEscapeWithLive` |
| E · Conversion selected | ←/→ then Space/↓, Shift+Space/↑ or Enter | Keep · Returning preserves order and selection. Move next, previous or commit the choices shown. | `ReturningToSegmentKeepsCandidateOrder`, `EnterAfterReturningCommitsBothChoices` |
| E | Tab or a candidate number | Open · Tab advances in the conversion list (#57). Current · A number shortcut selects its row. | `TabAndNumberInConversionList` |
| E | Type after Space, then Enter | Keep · Live on keeps the choice editable and commits the whole text once. Live off commits the conversion as typing resumes. | `TypingAfterConversionByState`, `EarlierChoiceRemainsEditableAfterTyping` |
| E | Shift+←/→, type, Backspace, retype | Keep · In live mode preserve untouched choices and boundaries. Editing into a segment releases its boundary. | `KeepResizedSegmentWhenTyping`, `LiveMinimumDoesNotDelayResumingEditedSegments`, `EditingInsideResizedSegmentReleasesBoundary` |
| D / E | Backspace | Current · Delete from the end of the reading. Live on preserves unaffected text. Live off shows the reading. | `LiveDisplayHeldForDeletionByOperationTable`, `BackspaceInConversion` |
| D · After Backspace or while checking | Type a direct-commit punctuation mark | Keep · Commit all visible text, including the trailing kana, then the punctuation. | `LiveDisplayHeldForDeletionByOperationTable`, LiveEditor `punctuation_after_live_deletion` |
| D · Pending roman input | Type a direct-commit punctuation mark | Keep · Let the input table finish the pending syllable. Preserve the last letter of an already converted word. | `DirectPeriodWhileLiveCheckIsPending`, `DirectPeriodKeepsFinalNInsideConvertedWord`, `MiddleDotReplacesPendingZAfterChoice` |
| B–F · Candidate list | Click a row | Keep · Select the displayed row or commit a passive suggestion. Ignore a missing or replaced row without changing the selection, learning or undo. | `UnknownCandidateIdDoesNotCommitFocusedRow`, `SubmitCandidateChecksCategoryAndText`, [Mac interaction tests](../src/renderer/mac/mac_candidate_interaction_test.cc) |
| F · Prediction selected | Space, ↓, Tab, Esc or Enter | Current · Advance within predictions, cancel to the typed input or commit the prediction. | `ChosenPredictionThenSpace`, `SpaceOnChosenPrediction`, `SpaceDownTabByState` |
| F | ←/→ or Kana twice | Current · Arrows return to conversion of the typed reading with live on and hide the list with live off. Kana twice adopts the entire prediction's reading. | `ArrowsOnChosenPrediction`, `KanaTwiceOnChosenPrediction` |
| G · Conversion restored by undo | Type, revise, Enter | Keep · Resume editing the restored choice in live mode. Learn the revised text once. | `KeepChoiceWhenTypingAfterUndo` |
| Correction pending or shown | Type, Space or Enter | Keep · A late reply cannot replace a manual choice or cause a second commit. | `ZenzCheckStateByOperationTable`, `ZenzLiveSpaceOnTheFixOpensItsCandidates` |
| Correction still visible after disabling it | Enter or direct punctuation | Keep · Commit the visible spelling until the app receives a new display. | `ZenzCheckDroppedWhenTheSettingIsTurnedOff` |
| Partial or direct commit | Commit a segment or type configured punctuation | Keep · Undo restores a segment. Direct commits can roll back learning separately. | `UndoForMultipleSegments`, `LiveChoiceLearningAtDirectCommit`, `ExplicitLearningCancelRollsBackPendingDirectCommit` |

[`TabStillPredicts`](../src/session/session_test.cc) covers a working configuration.
See [#57](https://github.com/nissy/Titiq/issues/57) for the failing settings in
B and C. Physical right Command remapping ([#58](https://github.com/nissy/Titiq/issues/58))
and prediction ranking ([#59](https://github.com/nissy/Titiq/issues/59)) need
separate checks.

## Where to change behaviour

Start in [session.cc](../src/session/session.cc).

- **Live start.** `CheckLiveConversionStart` checks eligibility for edits and
  display. Its callers handle pending corrections and the display after deletion.
- **Key dispatch.** Check the [keymaps](../src/data/keymap/) first.
  `SendKeyCompositionState` handles B/C. In D–F, `ResolveConversionBinding`
  resolves the binding before waiting for a live correction. `SendKeyConversionState` calls
  `ConversionBinding::LiveAction` on the live text after the wait.
- **Editing.** `InsertCharacter` tries a candidate shortcut before
  `CanContinueConversion`. The composer owns the reading and cursor.
  [EngineConverter](../src/engine/engine_converter.cc) records choices and
  boundaries in `RememberLiveEdit` and reapplies them in `RestoreLiveEdits`.
- **Clicks.** `ResolveCandidateOwner` checks the list, ID and displayed text
  before either selection or submission. The converter resolves IDs within
  its own list. Only a successful click can replace the live conversion.
- **Commit.** Callers choose the text, learning target and undo record.
  `ShownLiveConversionText` captures the displayed spelling and reading.
  `CommitDisplayedCorrection` and `MaybeCommitLivePunctuation` use
  `PrepareLiveChoiceForLearning` to distinguish a manual choice from a fix.
  `FinishCommit` updates the session and output for full, prefix and direct
  commits. Check `RequestUndo` and `Undo` for client acknowledgement.
