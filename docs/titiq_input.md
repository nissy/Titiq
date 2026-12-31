# Titiq input states and keys

The app and LiveEditor always use the Swift input, with the C++ Session for
conversion and learning ([#226](https://github.com/nissy/Titiq/issues/226)).
The Objective-C++ controller before it has been removed.
Check the [key matrix](titiq_swift_input.md) and [test mapping](titiq_swift_port.md)
for each operation under [#223](https://github.com/nissy/Titiq/issues/223).
Trace [which choice was learned](titiq_architecture.md#同じ表記の学習方針だけを変える) separately from the text that the app displayed.

For [#427](https://github.com/nissy/Titiq/issues/427), choosing a different
candidate in a single conversion segment and committing it can protect that
spelling on the next conversion. Both live and Space checks require the same
immediately preceding committed spelling and reading of the new word.
Only the latest explicit replacement for that pair is protected. Undoing the
commit restores the previous choice unless it was deleted. If the app supplies
preceding text, it must end with the entire preceding spelling.
The spelling must be first both at history lookup and before AI correction. This
protection excludes missing context, consecutive identical readings, predictions
and older learning records without an explicit choice.

For [#140](https://github.com/nissy/Titiq/issues/140), an explicit replacement
breaks ties for the highest history score before recency. Accepting the first
candidate records a separate preference for that context. With no explicit
replacement on record, this preference can retain the original first candidate
when another context would displace it. It cannot promote a different spelling
or grant AI protection. Both preferences follow history deletion and undo.
Accepting the first candidate alone does not enable the history deletion menu.
See `ClassifyCommittedConversionChoice` and
`ContextualChoiceRequiresExactMatch`.

Use the state **before** the key. A suggestion shown automatically still
counts as typing. The prediction rows start when the user chooses a prediction.
The letters match the [observations in #60](https://github.com/nissy/Titiq/issues/60#issuecomment-7654780937)
for Japanese romaji input with the macOS and Kotoeri keymaps.

**Keep** marks an agreed expectation. **Current** describes observed behaviour.
For a mismatch, follow the [documentation review process](titiq_quality.md#ドキュメントの運用)
before changing the behaviour or test expectation.
Search [session_test.cc](../src/session/session_test.cc)
for the named Session tests. Tests marked Mac, and those of the
[Mac controller](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm) named below, were removed with the old
controller: read them at `1750b5873`, and find what checks the same in Swift
in [the list of those tests](titiq_old_input_tests.md).

| State | Key or sequence | Behaviour | Representative tests |
| --- | --- | --- | --- |
| A · Empty or just committed | Space / Shift+Space | Current · Insert the configured width / alternate width. | `InsertSpace`, `InsertSpaceToggled` |
| A | Kana twice | Current · Reconvert a selection or request undo when possible. | Mac `DoubleTapKanaReconvert`, `DoubleTapKanaUndo` |
| B · Live off / C · Live on, reading shown | Type, ←/→, Backspace, Delete | Current · Edit the reading. Live conversion can start at the end when the reading qualifies. | `CrossingLiveMinimumWhileEditing`, `LiveMinimumIgnoresTrailingSymbols` |
| B · Reading ending in temporary Shift ASCII at the cursor, with Japanese before it | Space / Shift+Space | Keep · Convert the entire reading / insert a half-width space and continue typing. Internal spaces stay even when the last word is a number. After “これはWindows 11”, Space converts the whole reading and Shift+Space lets you continue with “Pro”. Space immediately after the inserted space removes that final space and converts. Custom bindings take precedence. | `MixedAsciiSpaceConvertsTheWholeReading`, `MixedAsciiSpaceKeepsWordsTogetherWithShift`, `MixedAsciiSpacePreservesCustomBindings` |
| B · ASCII alone, including after a commit | Space | Keep · Insert a half-width space. A second Space at the end removes it and converts. | `SpaceOnAlphanumeric`, `MixedAsciiSpaceLeavesAsciiOnlyWordsEditable` |
| Other B / C | Space, also after switching kana | Current · Select the first conversion. B respects the initial list setting (`show_candidate_window_on_initial_conversion`, decided in `Session::Convert`; the wait for a correction gets the same value, read in the code but not covered by a test). C opens the list. | `KindSwitchedWhileTypingWithoutLive`, `InitialConversionOptionCanBeDisabled`, `SpaceOnTheReadingWithLive` |
| Other B / C | ↓, ↑, Shift+Space | Current · ↓ enters available suggestions. ↑ and Shift+Space select nothing. | `ReadingKeysAfterKindSwitch`, [LiveEditor](../tools/titiq_verify/scenarios/editor.json) `kana_twice_then_candidate_keys_live_off` |
| B / C | Tab | Keep · Select a prediction for the reading, even after changing character kind and with automatic suggestions off. | `ReadingKeysAfterKindSwitch`, LiveEditor `tab_after_kind_switch` |
| D · Live text shown, no correction shown | Space, ↓, Shift+Space, ↑ | Keep · The first key opens the list on the displayed text. The next key moves. | `FirstConvertKeyTest.Typing`, `LiveConversionSpaceConvertsTheTextNotThePredictions` |
| D · Correction shown that Mozc can write | Space, ↓, Shift+Space, ↑ | Current · The first key opens the list with the correction chosen; Mozc's text is in the list. | `ZenzLiveSpaceOnTheFixOpensItsCandidates`, `ZenzLiveSpaceOrDownKeepsTheFixShown` |
| D · Correction shown that Mozc cannot write | Space, ↓, Shift+Space, ↑ | Current · The first key keeps the correction shown and live conversion goes on. Pressed again, the list of Mozc's text opens at its first row. This differs from the first key of the Keep row above and has no recorded agreement; it is re-checked in [#159](https://github.com/nissy/Titiq/issues/159). | `ZenzLiveSpaceOrDownKeepsTheFixShown` |
| D · Display held after Backspace | Space, ←/→, Tab, Esc, Enter, typing | Current · Space, ← and → act on the text checked at that moment. Tab requests predictions. Esc returns to the reading. Enter commits what is shown. A plain letter converts again. A shifted letter and direct punctuation commit what is shown first. ↑ and ↓ are not tested (needs re-check). | `LiveDisplayHeldForDeletionByOperationTable` |
| D | Tab | Current · Request predictions. Keep the text if none are available. | `TabDuringLiveConversionFocusesPredictionCandidates`, `TabWithoutPredictionKeepsTheLiveConversionText` |
| B–E | Kana twice, Ctrl+K, F7 | Current · Change the whole reading in B/C, the last segment in D, the focused segment in E. | `SameAsCtrlKThenCtrlJ`, `KindOfCharactersChanged` |
| B–E | Esc | Current · Clear the reading in B/C. Return to the reading in D/E. | `EscapeUnchanged`, `SpaceAfterEscapeWithLive` |
| E · Conversion selected | ←/→ then Space/↓, Shift+Space/↑ or Enter | Keep · Returning preserves order and selection. Move next, previous or commit the choices shown. | `ReturningToSegmentKeepsCandidateOrder`, `EnterAfterReturningCommitsBothChoices` |
| E | Tab or a candidate number | Current · Tab advances in the conversion list. A number shortcut selects its row. | `TabAndNumberInConversionList` |
| E | Type after Space, then Enter | Keep · Live on keeps the choice editable and commits the whole text once. Live off commits the conversion as typing resumes. | `TypingAfterConversionByState`, `EarlierChoiceRemainsEditableAfterTyping` |
| E | Shift+←/→, type, Backspace, retype | Keep · In live mode preserve untouched choices and boundaries. Editing into a segment releases its boundary. | `KeepResizedSegmentWhenTyping`, `LiveMinimumDoesNotDelayResumingEditedSegments`, `EditingInsideResizedSegmentReleasesBoundary` |
| E · Live off or on | After choosing a number width changes the next number, move to it, type, delete the new text or press Enter | Keep · Keep the linked width on the untouched reading. Live off commits the shown number before typing resumes. Choosing the number again explicitly takes precedence. | [LinkedNumberWidthFollowsTheVisibleChoiceWhenEditing](../src/session/session_test.cc) |
| E · Live off or on | Resize the next segment, then commit all, the first segment or through the focus | Keep · Respect the edited boundary. For `amd`, splitting `あ` + `md` into `あ` + `m` + `d` leaves `あmd` intact. Each commit consumes just the reading it displays. | `ResizeEnglishSuffixPreservesReadingAndSelection`, `ResizeEnglishSuffixCommitsOnlyCoveredSegments` |
| E · Live off or on | Return to the first segment and explicitly select the whole word | Keep · Choosing `AMD` covers the entire reading once. Enter commits and learns that choice when learning is enabled. | `ResizeEnglishSuffixAllowsExplicitWholeCandidate` |
| E · Live off or on | Commit the first segment or submit the focused candidate, but the conversion rejects the request | Keep · Do not consume the reading, insert text, learn, or replace the last Undo. A row selected before submission failed can still be the current choice. | `RejectedCandidateCommitKeepsEarlierUndo`; [commit outcomes and lower-layer tests](titiq_architecture.md#変換の一部を確定できない場合) |
| E · Live off or on | Commit only the first segment while the focus stays farther right | Keep · Commit just the first segment. Keep the same visible choice on the unchanged reading to the right. If that candidate is no longer available on the same range, leave the current conversion editable instead of restoring the old choice. | [PreserveAChoiceOutsideTheCommittedPrefix](../src/session/session_test.cc) |
| D / E | Backspace | Current · Delete from the end of the reading. Live on preserves unaffected text. Live off shows the reading. | `LiveDisplayHeldForDeletionByOperationTable`, `BackspaceInConversion` |
| D · Deletion leaves only kana | Type the deleted kana again | Keep · When conversion failed or the reading became too short, keep the kana until a fresh result arrives. | `RetypingAfterDeletionKeepsTheReadingWhileChecking` |
| D · A correction is visible | Type a kana, then type again or press Backspace before the reply | Keep · Extend the displayed correction or remove the new kana. Ignore the cancelled reply. | `EditAgainWhileCheckingAfterVisibleCorrection`, `ActualLiveOldZenzCallbackAfterContinuedTyping` |
| D · After Backspace or while checking | Type a direct-commit punctuation mark | Keep · Commit all visible text, including the trailing kana, then the punctuation. | `LiveDisplayHeldForDeletionByOperationTable`, LiveEditor `punctuation_after_live_deletion` |
| D · Pending roman input | Type a direct-commit punctuation mark | Keep · Let the input table finish the pending syllable. Preserve the last letter of an already converted word. | `DirectPeriodWhileLiveCheckIsPending`, `DirectPeriodKeepsFinalNInsideConvertedWord`, `MiddleDotReplacesPendingZAfterChoice` |
| B–F · Candidate list | Click a row | Keep · Select the displayed row or commit a passive suggestion. Ignore a missing or replaced row without changing the selection, learning or undo. | `UnknownCandidateIdDoesNotCommitFocusedRow`, `SubmitCandidateChecksCategoryAndText`, [Mac interaction tests](../src/renderer/mac/mac_candidate_interaction_test.cc) |
| F · Prediction selected | Space, ↓, Tab, Esc or Enter | Current · Advance within predictions, cancel to the typed input or commit the prediction. | `ChosenPredictionThenSpace`, `SpaceOnChosenPrediction`, `SpaceDownTabByState` |
| F | ←/→ or Kana twice | Current · Arrows return to conversion of the typed reading with live on and hide the list with live off. Kana twice adopts the entire prediction's reading. | `ArrowsOnChosenPrediction`, `KanaTwiceOnChosenPrediction` |
| G · Conversion restored by undo | Type, revise, Enter | Keep · Resume editing the restored choice in live mode. Learn the revised text once. | `KeepChoiceWhenTypingAfterUndo` |
| Correction pending or shown | Type, Space or Enter | Keep · A late reply cannot replace a manual choice or cause a second commit. | `ZenzCheckStateByOperationTable`, `ZenzLiveSpaceOnTheFixOpensItsCandidates` |
| Correction still visible after disabling it | Enter or direct punctuation | Keep · Commit the visible spelling until the app receives a new display. | `ZenzCheckDroppedWhenTheSettingIsTurnedOff` |
| Partial or direct commit | Commit a segment or type configured punctuation | Keep · Undo restores a segment. A direct commit has no text Undo, except the shown text of a correction or of a held display (#485); its learning follows the rule of a commit by Enter (#330). | `UndoForMultipleSegments`, `LiveChoiceLearningAtDirectCommit`, `ExplicitLearningCancelRollsBackLearningOutsideUndo`, `PunctuationCommitFollowsTheRuleOfEnter` |

When picking a number makes a neighboring number change from `2` to `２`,
live typing or deleting a new suffix leaves the untouched number as `２`.
The changed width is not a second manual choice: learning uses what was
committed, and another deliberate selection supersedes the linked width.
Only the same digits on the same reading range retain this width. A
same-looking candidate covering another segment is a separate choice.
Changing the width does not erase a boundary you resized. If navigation
passes through the linked `１２` and then displays `1️⃣２`, the right
width still holds. Selecting `1️⃣` directly need not link the right side.
The real-dictionary test uses keyboard navigation and visible row IDs;
the [provenance and coverage test](../src/engine/engine_converter_test.cc)
also checks an unchanged number and a multi-segment alternative.

For example, after choosing `箸` in `この｜箸`, committing just `この`
leaves `箸` selected. Return can then commit `箸`. Typing another character
keeps `箸` editable with live conversion on; with it off, `箸` commits
before the new reading. This is the first-segment command, such as
Ctrl+Down in the MS-IME keymap: Return in the default macOS keymap commits
the whole conversion. Submitting a candidate through the focused segment
similarly leaves any uncommitted later choices alone.

### Conversion settings on Mac

Punctuation has one action. The two underlying switches and the separate
sets of marks keep their existing meanings. Changing the action does not
change either set of marks. Only Apply or OK saves the change.

| Action in Settings | Live conversion afterwards | Punctuation afterwards |
| --- | --- | --- |
| Choose conversion | Off | Convert |
| Choose commit or no action | Unchanged | Commit or no action |
| Turn live conversion on | On | Convert becomes no action, otherwise unchanged |
| Turn live conversion off | Off | Unchanged |

The live conversion threshold (1–20) and correction threshold (2–20) are
independent lengths of the reading. Both default to two. Correction also
applies to conversion with Space. An optional field of interest supplies
the existing profile string. A new value may contain at most 64 Unicode
scalars. Longer stored strings survive unrelated edits. Old topic, style and
settings strings remain stored but neither enter the prompt nor invalidate a
pending check. Changing the field or correction threshold still invalidates
work started with the old settings. See `LiveCorrectionUsesOnlyFieldAndReadingMinimum`
and `LongContextReviewSettingsKeepSpaceButForgetPrompt`.

Reading-only display, the first conversion list and examples or dictionary
comments are on 表示と外観. They use Apply and OK. Theme, font and font
size are still saved immediately. The selection shortcut is on 一般.
See [the input page tests](../src/mac/settings/testing/InputPageParityTest.swift)
and [the settings window tests](../src/mac/settings/testing/SettingsLifecycleTest.swift).

### Candidate keys by state

These are the horizontal macOS and Kotoeri bindings in Titiq. Use the
same row for ordinary input, Kana twice, Ctrl+K and F7. Changing the
kind of a segment in D selects it, so the next key uses E.

| State before the key | Space | ↓ | ↑ or Shift+Space | Tab |
| --- | --- | --- | --- | --- |
| B / C · Reading, suggestions available | Convert the reading | Select a suggestion | No selection | Select a prediction |
| B / C · Reading, no suggestions | Convert the reading | No selection | No selection | Request predictions for the reading |
| D · Live text | Open on the displayed text | Same as Space | Same as Space | Request predictions |
| E / RC · Whole text during a retry round | Open on the displayed word | Same as Space | Same as Space | Next |
| E / F · Conversion or prediction selected | Next | Next | Previous | Next |

While suggestions are shown during typing, the first row has a small `tab`
key at its right end if the current bindings let Tab enter the predictions.
After selection, the rows show their number keys, if enabled, in that place.
Conversion lists, vertical writing and a list outside the panel have no `tab`
key. The settings preview illustrates the default binding. Tab selects that first row:
the suggestions shown that are still candidates stay at the front of the
predictions, in their order
([#521](https://github.com/nissy/Titiq/issues/521)). If the suggestions are
hidden for a new reading, Tab predicts for that reading.

On Mac, dictionary suggestions and manual predictions include conversions
regardless of the former separate switch. During typing, omit full text
candidates identical to the marked text, keeping partial and command rows.
For example, with 食べる in the text and 食べる, 食べるな, タベルナ in
the results, Tab selects 食べるな and the next Tab selects タベルナ.
If only the matching text remains, hide the panel but let Tab select that
text first. Tab alone never commits it. After selection, expanding the list
can add the same spelling at the end. A failed expansion keeps the selection.
Changing the automatic limit retires passive rows only.
See `PassiveSuggestionTest` in [session_test.cc](../src/session/session_test.cc).

See `FirstSuggestionShowsTabWhileTabEntersPredictions` in
[session_test.cc](../src/session/session_test.cc),
`SuppressedSuggestionDropsTheListOfTheLastReading` in the same file,
`PredictKeepsTheSuggestionsShownFirst` in
[engine_converter_test.cc](../src/engine/engine_converter_test.cc) and the
session scenario `tab_selects_first_suggestion_shown`.

For [#57](https://github.com/nissy/Titiq/issues/57), both full-width and
half-width katakana use the reading in a copy of the input. Displaying タベル
still lets Tab find 食べる for たべる. The lookup cursor follows input chunks,
so `ﾀﾍﾞ|ﾙ` maps to `たべ|る`. A failed lookup leaves the displayed
spelling and cursor intact. English spellings remain literal lookup keys.
Automatic suggestions keep their own settings.
See `PredictUsesReadingWithoutEditingTheDisplay` in
[engine_converter_test.cc](../src/engine/engine_converter_test.cc).

[Apple's shortcuts](https://support.apple.com/ja-jp/guide/japanese-input-method/jpim10263/6.3/mac/26)
document Space for conversion and the same next and previous keys in
candidate selection. They do not specify Tab after a character kind change.
[azooKey's input states](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/Core/Sources/Core/InputUtils/InputState.swift#L124-L335)
use Tab to accept a prediction while typing. Space previews the first
candidate with live conversion off and opens selection with it on.
During selection the same four keys move between candidates and Tab
is consumed without movement. Titiq retains its existing list navigation.
The comparison uses documentation and source code. Physical right Command
remapping ([#58](https://github.com/nissy/Titiq/issues/58)) and prediction
ranking ([#59](https://github.com/nissy/Titiq/issues/59)) have separate checks.

### Consecutive Kana presses on Mac

Use the same pairs with live conversion on and off. Consecutive key-down
events less than 0.5 seconds apart can form a pair. Another key, a click,
a focus change or an interval of 0.5 seconds or longer starts a new sequence.
A pair of Eisu presses follows the same rule: a click between them starts a
new sequence, so the second press is not a double press
([#223](https://github.com/nissy/Titiq/issues/223)).

| State before the first press | Second press | Third press | Fourth press |
| --- | --- | --- | --- |
| Editing text | Change the script | Start a new pair | Change the script again |
| Selected text available for reconversion | Mark the selection unchanged | Keep the restored text | Change its script once |
| No selection, last commit can be undone | Restore that commit | Keep the restored text | Change its script once |
| No edit occurred and the context stayed the same | Attempt restoration | Retry if still eligible | Retry only if the previous attempt also made no edit |

See `DoubleTapKanaStartsANewPairAfterRestoringText` and the other Kana tests
in [the Mac controller tests](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm).
LiveEditor checks the marked text and final document in
`kana_pairs_after_reconversion` and `kana_pairs_after_undo`.

### Another text of the same reading

Ctrl+Z (`RetryConversion`) replaces a word of the text shown with another of
the same reading, or with what was meant by a mistyped key or a wrong particle,
without a list
([#541](https://github.com/nissy/Titiq/issues/541)). It is bound in the macOS,
Kotoeri and ATOK keymaps. In MS-IME, Ctrl+Z stays Cancel.
Rows marked Keep and the Keep statements below were decided for #541. Rows
marked Proposed are details that wait for the same confirmation.

| State before the key | Ctrl+Z | State after | Tests in `RetryKeyTest` |
| --- | --- | --- | --- |
| DIRECT, A | Keep · Goes to the application. | same | `DoesNothingWhereThereIsNoText` |
| B, C, D, E or G, ASCII input mode (before their rows below) | Keep · Nothing. Proposed · Also the ASCII of Shift+letter. | same | `DoesNothingInAsciiInput` |
| R, R_READY, RC, ASCII input mode | Keep · The rows of these states: a reconversion starts in the input mode before it (decided 2026-12-25). | their rows | `ReplacesASelectionInAsciiInput` |
| B / C, R_READY | Keep · Show the usual first conversion without the list. It starts the round. In R_READY with an ASCII input mode, Space types a space but the key converts. | E, RC | `OnAReadingDoesWhatSpaceDoes`, `ReplacesASelectionInAsciiInput` |
| D | Keep · Another text. | D | `GoesRoundTheTextsOfOneReading` |
| D · Display held after Backspace | Keep · Shows the text checked at that moment. The next press replaces it. | D | `AHeldDisplayIsShownFirst` |
| E / RC, with or without the list | Keep · Closes the list and shows another text. | E, RC without a list | `GoesRoundTheTextsOfOneReading` |
| D / E / RC · Correction shown | Keep · The text before the correction comes first, or second where [letters left in the reading](#another-text-of-the-same-reading) are read as what was meant (decided 2026-12-26), with the list open or closed, also when Space or an arrow took the correction from D to E. A word the user chose stays. | same, without a list | `TheTextBeforeTheFixComesFirst`, `TheFixTakenFromTheLiveTextIsPutAsideFirst`, `TheTextBeforeTheFixKeepsTheChosenWord`, `WordsChosenStayInTheTextBeforeTheFix`, `AFixMozcCannotWriteComesBackAsItWas` |
| F | Keep · Nothing. | F | `DoesNothingOnAPrediction` |
| G | Keep · The row of the state undo came back to. | that state | `UndoBringsTheReplacedTextBack` |
| R | Keep · Reads the selection as Space does and shows the conversion if it differs from the selection, otherwise the next text. | RC without a list | `ReplacesASelectionAndComesBackToIt` |

- **Whole text.** Keep · While converting, show the uncommitted part as
  one underline, without a candidate list, a highlighted segment or dividers
  in the reading. The reading panel stays visible in explicit conversion.
  This includes the first conversion, a newly revealed
  correction, a round with no alternative, redraws and the original when
  it returns. Keep the committed prefix and text outside a reconversion
  unchanged. The selection range and live conversion mode do not change
  to obtain this appearance.
- **One round.** Keep · At most six texts, none twice, in an order set at the
  first press. After the last one the original comes back with its
  segments, choices, correction and focus, and committing it is as if the key
  was never pressed. What was turned down before stays so
  (`ASelectionBackKeepsWhatWasTurnedDown`). Keep · A list open before
  stays closed when the original returns. Ctrl+Delete then turns Space's
  correction down instead of removing the candidate. Keep · A round from R ends in the selection as it was edited,
  with its width and cursor.
- **End of a round.** Keep · Any other operation that changes the reading,
  text, state, segments, choice, list or input mode, new settings, a change in
  input protection, a change of owner, or the end of the edit. The next
  press starts from the text shown then. An unassigned key that changes nothing does not end it
  (`OtherKeysEndTheRound`).
- **Not seen, not passed over.** Keep · When the check that the key waits for
  brings a text that was not on screen, or a change of the settings left one
  undrawn, that press only shows it (`ATextNotSeenIsShownFirst`,
  `ATextNotDrawnIsShownFirst`). R is the exception.
- **A correction taken from D.** Proposed · Space or an arrow in D keeps a
  record of the correction for this key only (`Session::zenz_fix_taken_`).
  Moving the focus keeps it. It ends for good when another text is shown, also
  when the user then chooses the same words again, when the text is typed on
  or converted anew, when the correction is turned off, when the protection of
  the input changes, and with the conversion
  (`TheFixTakenEndsWithTheSettingAndTheProtection`). A round brings it back with its
  original. Ctrl+Delete in E does not use it and acts as before.
- **Words left alone.** Keep · A word chosen from the list, a changed kind of
  characters and a linked number width. A resized segment keeps its length but
  not its word. A word the key itself put there is replaced again. Proposed · A
  word chosen by going back to the first row counts as chosen
  (`LeavesTheUsersWords`).
- **Texts never shown.** Keep · In a reconversion, another particle or reading
  (`AReconversionChangesNoParticleOrReading`). Everywhere, the same word in
  another width or kind of kana, and symbols, letters or digits. Proposed ·
  Another case of the same letters, anything in place of letters, a mark or a
  number typed as such (the reading has no kana or kanji),
  candidates that run a command or are not learned (dates, times,
  calculations), and another style of the same number: 1,000円 or 0x3e8円 for
  千円 (`MarksAndNumbersStay`, `NeverShowsACommand`).
- **Another reading.** Keep · In D and E, a text can also be of the reading one
  key away from the one typed (しりょう for しちょう, なくした for なくしtw), or
  have another particle (雨が for 雨は) (decided 2026-12-26). The keys stay as
  typed. The ruby shows the reading meant and marks it; the もしかして row is not
  used (`ShowsTheReadingMeant`). Letters left at the end are taken as a finished
  syllable while the correction is shown: なくしtw, corrected and followed by a,
  is なくしたあ (`LettersAtTheEndAreReadWithTheWord`). A single n there is ん
  for good, as after Space (`ALoneNAtTheEndStaysTheSyllable`). Left and Right
  keep the correction, and in D what is typed then goes on after it. Another
  length of the word corrected brings the reading typed back; one of another word
  leaves the correction. Tab goes on with predictions for the reading typed
  (`TheSegmentsAndTabAfterAReading`). Proposed · In the candidate
  list a mistyped word has the arrow and note of an automatic correction, a
  particle has none. Not looked for: readings with two mistyped keys, with a
  consonant left out, or of fewer than 4 or more than 48 keys. Words the user
  chose or registered, capitals, digits and words typed as letters stay.
- **Place of another reading.** Keep · Zenz scores the texts without their
  reading. A correction of letters left in the reading comes first when it is
  10 better than the best text of the reading typed and 3 better than the
  letters as typed (macを for まcを). Then it is shown at the first press, before
  the text without an automatic correction, which is the second (decided
  2026-12-26). Only the likeliest one is; any other comes after that text. One
  that is the text shown, or the one without the correction, is not added
  again. Without the scores letters are not read, and that text stays the first
  (`WhatLettersMeantComesBeforeTheTextWithoutTheFix`,
  `LettersReadByAWordOfTheUserAreNotRepeated`, `LettersReadAreNotReadAgain`).
  Letters left in a word typed alone come first
  too, by the same limits: ありがとう for ありがtぷ (decided 2026-12-26).
  Otherwise what is 3 better comes after the best text, and one that is
  1 better after the second. At most two corrections, two particles, and three
  in all. For a word alone in kana, at most two come after the best one, down to
  1 worse; a key left out or one too many costs 1 there: 市長, 使用, 資料 for しちょう (decided 2026-12-26).
  Proposed · Corrections of kana alone and particles do not come first: with
  examples not used to set the limits, too few were right (`RetryReadingsTest`,
  `kReadingsFirst`).
- **The wait for another reading.** Keep · 0.25 seconds at most from the press
  (decided 2026-12-26), whatever is slow (`OnePressTakesAQuarterOfASecondAtMost`).
  When not every correction has its score by then, none is shown in that round,
  and the texts of the reading typed stay (`ALateReadingIsNotShown`). Where only
  particles are too late, the corrections are shown without them
  (`LateParticlesLeaveTheCorrections`). Proposed · With less than 0.1 seconds
  left once the texts of the reading typed are known, neither corrections nor
  particles are begun, and those texts are shown at once
  (`WithLittleTimeLeftReadingsAreNotBegun`). In a text of more than 48 keys no
  particle is looked for (`ALongTextKeepsItsParticles`). Keep · Without the
  scores, one correction of kana that the dictionary finds far likelier comes
  after the second text (`ReadingsWithoutZenz`). In a protected field there is
  none (`AProtectedTextKeepsItsReading`).
- **After waiting for nothing.** Proposed · A round that was begun, ran out of
  time and had neither to show counts as one, whatever took the time. After two
  running, neither is begun for 30 seconds; the texts of the reading typed are
  shown as ever (`Session::retry_reading_pause_`, `WaitingForNothingEnds`,
  `ASlowSearchIsLeftAlone`). Only a round that ends in time, a change of the
  corrections setting and those 30 seconds start the count again. A round not
  begun, or with a correction to show, does not count.
- **Learning of another reading.** Keep · Nothing is learned of a correction or
  a particle the key chose (decided 2026-12-26): neither the next conversion
  nor the next automatic correction changes, for the keys mistyped or typed
  right, however it is committed: at once, typed on, by parts or by the field
  losing the focus (`NoReadingIsLearned`). The other words of the text are
  learned as ever (`WordsBesideAReadingAreLearned`). Ctrl+Delete on its row
  keeps it from being shown again (`AReadingTurnedDown`).
- **A mark, digits or letters for a reading in kana.** Proposed · They are
  replaced as any word: 1 for いち by 位置 or 市, ○ for まる by 丸, Suica for
  すいか by 西瓜, with a particle or without
  (`RetryConversionTest.AMarkOrLettersForAReadingAreReplaced`). 一 is another
  word only for 1 alone: 一に is not shown for 1に, nor 一人 for 1人. A reading
  of only ー or ・ is a mark, not kana.
- **The reading in kana.** Keep · Neither the hiragana nor the katakana of the
  reading is a text (`RetryConversionTest.TheReadingIsNotProposed`): in real
  sentences it took the place of the words wanted (おくる before 市長). The
  exception is the text before a correction: where Zenz made ください 下さい,
  ください comes first.
- **Far or cut words.** Keep · A word far from the best one is left out.
  Proposed · Far is more than 6.0 nats by the dictionary's costs (500 to a nat)
  from the best word of the same segment, the one shown included. A segment
  with no other word near stays as it is, and 極める for 決める is only in the
  list. A word without a cost counts as near and is no measure for the others
  (`RetryConversionTest.FarWorseWordsAreLeftOut`, `WordsWithoutACostStay`).
  Keep · A word that lacks the end of the one shown is never a text: the name
  続 for 続く (`EngineConverterTest.RetrySegmentsLeaveOutAWordCutShort`).
  Proposed · Nor is one that takes the particle into the word: 教派 for 今日は.
  The other way is: where 教派 is shown, 今日は is a text
  (`EngineConverterTest.RetrySegmentsKeepTheParticle`).
- **The order.** Keep · With corrections on, Zenz scores each whole text, with
  the prompt of its check, and the likeliest comes first. A text more than 8
  worse than the best of those with another word in the same place, the one
  shown included, is left out, unless it is better than the one shown or the
  text is a single word (decided 2026-12-26). Without the scores it is the
  dictionary's order, and nothing is left out by a score. Proposed · A single
  word is a text with one segment in kana or kanji, marks not counted
  (`ScoresOrderTheTexts`, `RetryConversionTest.BrokenTextsAreLeftOut`,
  `EachPlaceHasItsOwnBest`, `NothingIsLeftOutOfOneWord`).
- **When Zenz is asked.** Keep · For the texts of the reading typed a press
  waits 0.2 seconds at most, the check of the live text it waits for included;
  past that it is the dictionary's order (decided 2026-12-26: 0.15 was too short
  for long texts). From R, 0.08 for the check on Space come before it
  (`TheCheckAndTheScoresShareTheLimit`, `ScoresOfTheReadingHaveAFifthOfASecond`).
  Where they take so long, little is left of the 0.25 seconds for another
  reading. A check cut short there is not
  started again: that text gets no correction afterwards. Proposed · Once for a
  round, at its
  first press, and all the scores are used or none. A key typed meanwhile waits
  and acts on the text shown. The conditions are those of the check on Space:
  not in a password field, not with corrections off, and not in an ASCII input
  mode (`Session::RefuseZenz`); secret mode changes nothing
  (`ScoredInSecretMode`). Zenz is asked about the text shown first, whose
  answer chooses at most eight texts to ask about, then about the text with
  every word replaced that is better than the one shown, up to three. When two
  or more answers, the first not counted, show that the rest will be late, it
  stops at once (`WithoutEveryScoreTheOrderIsTheDictionarys`,
  `OneSlowTextIsWaitedFor`, `NothingLeftIsRemembered`,
  `AReconversionInAsciiIsNotScored`, `ScoresHaveThePromptOfTheCorrection`,
  `TwoWordsZenzPrefersAreReplacedTogether`).
- **After late scores.** Proposed · Late in two rounds running, the scores are
  not asked for in that input field for 30 seconds
  (`Session::retry_score_pause_`). A round with less than 0.1 seconds left for
  them and a refusal do not count. A round with its scores starts the count
  again, and turning corrections on or off ends the pause
  (`ASlowScorerIsLeftAlone`).
- **The user's own words.** Keep · A word of the user's dictionary, and one that
  learning has put first, are left out by neither limit, however bad the score
  (`ARegisteredWordStays`, `RetryConversionTest.TheUsersOwnWordsStay`).
  Proposed · The best two have their places kept among the eight and the six;
  more of them compete for the rest as any word does
  (`RegisteredWordsDoNotTakeEveryPlace`).
- **How the texts are made.** Proposed · Only the first 24 candidates of a word
  are looked at, and eight of them that are not far. Nothing Zenz answered is
  kept after the press. In E and RC, a text made from the corrected one keeps
  the record of the correction, as moving to another candidate does.
- **After the key.** Keep · While converting, the first Space opens the
  list on the displayed word without advancing. The existing exception
  for a live correction that cannot be represented by a candidate still
  applies. The first Space keeps that correction, the second opens the
  ordinary list (D above). Tab keeps its own binding. Resume segment navigation
  at the original position, or at the first segment for a new conversion.
  Enter commits the displayed text once. Escape, typing on and deletion
  follow the state after the key. Back in R, Space looks up the edited
  selection again. Proposed · A final n has become ん, as after Space.
- **Learning.** Keep · Only the text committed, as when chosen from the list
  (`LearnsTheWordCommitted`). Committing the text before a correction turns
  nothing down, but typing on it keeps the correction away for the rest of the
  composition. Proposed · Committing the text of a correction turned down
  before lifts that (`CommittingATextTurnedDownLiftsIt`).
- **Settings.** Proposed · When live conversion is turned off with a text of
  the key on screen, it stays as an explicit conversion
  (`SettingsKeepTheTextShown`). Typed on, it returns to the reading, as any
  live text does.
- **Custom keymaps.** Keep · Ctrl+Z is added once to Composition and
  Conversion if no state at all uses it, Precomposition and Suggestion
  included; a copy of the MS-IME keymap uses it for Cancel. Rows removed later
  stay removed. Proposed · A row that cannot be read or names an unknown
  command counts as using the key
  (`CustomKeymapMigrationAddsRetryKeyWhereFree`).

Limits. The key acts as any other Control+letter while the rest of a partial
commit is written, and when a second press comes before the reply to the first.
After the converter restarts, the keys are sent again without waiting for a
correction. With corrections on, the first Ctrl+Z then only shows a text, so
the mark does not match (`KeysSentAgain`, Session's side only). By the code of
the client the [recovery](titiq_swift_input.md#失敗と復旧) then ends in its
failure path instead of committing another text; this has not been tested end
to end.
A word cannot be turned into its hiragana with the key (下さい to ください, 事
to こと), nor into one written with less at its end (話し to 話). The candidate
list has them. Other spellings of the same word (変る, 云う) take places of the
six. The score tells how likely the letters are for the reading, not whether
the text makes sense: 石を伝える stays, and a rare name or an old form of a
letter (西塔さん, 庖丁) can be left out. For a single word its order says little.
Broken texts still come: with one wrong word on screen, about a third of them
were left out in the measurements (142 of 434). A word committed by mistake that
learning has put first is the user's own from then on, and no limit leaves it
out. Where 枯葉 is shown, 彼は can come, as 今日は for 教派.
A correction can read well and not be what was meant: 打たれた for つあれた,
船を多く for 船を漕ぐ. It can have the reading meant in other letters.
When the scorer is late the same text can bring another order, also after the
converter restarts.
In E, Space's check reads a mistyped word as typed, but the scores are of the
corrected reading.
A user who had removed Ctrl+Z from a custom keymap before this version gets it
once.

### Editing a selection on Mac

The menu and two Kana presses request `CONVERT_REVERSE` with
`defer_reconversion`. Right Command works here only when mapped to Kana.
Without a selection, the existing undo path still applies. Other clients
can request immediate reverse conversion as before.

Status of this table: the rows follow [#154](https://github.com/nissy/Titiq/pull/154) and [#166](https://github.com/nissy/Titiq/issues/166), adopted in the [#150 scope decision](https://github.com/nissy/Titiq/issues/150#issuecomment-7703243101) (Keep), and are confirmed by the tests named (Current). The real application is re-checked in [#139](https://github.com/nissy/Titiq/issues/139).

| State | Operation | Both live settings | Regression coverage |
| --- | --- | --- | --- |
| Selected text | Start editing | Mark the exact spelling without opening candidates or requesting a correction. | `reconversion_keep_original` |
| Editing the selection | Type or delete | Edit in place without live conversion. The next ordinary composition uses the user's setting. | `reconversion_edit_live_on`, `reconversion_edit_live_off` |
| Editing the selection | Space | Look up the current text and open conversion on its reading. Keep the edit if lookup fails. | `reconversion_romaji_on_space`, `DeferredReconversionTest` |
| Still editing the same selection after Esc, Ctrl+K or F7 | Space | Convert the reading with the ordinary initial-list setting and correction wait. Still use only the preceding text supplied for the selection; do not substitute the last commit. | `ReconversionKeepsOnlyItsOwnPrecedingTextUntilEscape` |
| Editing the selection | Ctrl+Z | Look up the text as Space does, without a list. [The round](#another-text-of-the-same-reading) ends in the selection as edited. | `ReplacesASelectionAndComesBackToIt`, `AnEditedSelectionComesBackAsEdited`, `ASelectionThatCannotBeReadStays` |
| Editing the selection | Enter or Esc | Enter accepts the displayed spelling. Esc restores the original, including its width. | `reconversion_keep_original` |
| Candidate selected | Enter or Esc | Accept the chosen candidate, or return to the reading. A second Esc restores the original selection. | `reconversion_commits_explicit_prediction`, `reconversion_escape_gives_the_text_back` |

`Composer::SetSelectionForReconversion` keeps the editable text separate
from `source_text()`, the original for Esc. `Session::PrepareSelectionReading`
derives a reading only for an explicit conversion or kana script operation.
`ImeContext::use_live_conversion()` applies the per-composition rule without
changing the shared configuration.

For correction, an explicit answer about the text before the selected range
takes precedence, including an empty answer. An unavailable answer stays
unavailable throughout that selection edit, even after its reading has been
prepared. A later key's caret can be inside or after the mark, so it does not
replace the selection's context. The first Space on the untouched selection
still waits synchronously and opens the candidate list; it is the original
range, not that waiting path, that controls the preceding text. A second Esc
from conversion restores the original spelling and ends the edit. The next
ordinary composition uses the usual context rules again.

### Opening word registration on Mac

The menu and the key binding share one launch path in both live modes.
Read the selection only while its input field, edit and protection are unchanged.
The input method never writes a selected word into its own environment.

| Selection at launch | Initial word and reading |
| --- | --- |
| Stable, readable selection | Trim surrounding whitespace, remove CR and LF, then take the first 100 Swift Characters. Pass just this word to the registration app and let it complete the reading. |
| None, protected, changed or unavailable | Open with empty fields, including after cancellation or a failed launch. |
| Standalone launch with explicit word and reading | Use the original two parameters when the input method supplied no selection parameter. |

If the field is left or another field takes over while the selection is read,
the operation that chose word registration is replaced, but it still opens the
registration once, with empty fields; no other tool opens from a replaced
operation (#261, `ReplyTests.wordRegisterOpensEmptyWhenTheFieldChangesWhileReading`,
`ReplyTests.onlyTheWordRegisterOpensForAReplacedOperation`).

`WordRegisterScopesTheSelectionToOneLaunch` intercepts the application launch
and checks the parent and child settings. `WordRegisterInitialTest` covers
standalone launches and the truncation boundary.

### Reading text before the cursor on Mac

In both live modes, check the active field, the edit and Secure Event Input
before and after asking the application for a position or text. These calls
can run another input event before they return.

| State during the operation | Normal key | Reconvert selection |
| --- | --- | --- |
| Same unprotected edit | Read the preceding text once. Retry a rejected long range with a shorter one, also when the application raises an exception for it, unless the field or protection changed meanwhile ([#223](https://github.com/nissy/Titiq/issues/223)). Keep complete Unicode characters at each boundary. | Use the same rules for the text before the selection. |
| Protected from the start | Send the key as password input without reading the document. | Only the explicitly selected text can be read. Send it as password input without surrounding text. |
| Protection starts during a query | Stop reading, discard both copies of the preceding text and send the key as password input. | Stop reading and cancel the request. |
| Focus changes or another edit takes over | Stop the old key, including any retry after reconnection. | Abandon the old selection. |

If the selection moves while reading the preceding text, cancel reconversion.
A change in protection after sending a normal key does not invalidate the
reply for the same edit. Check protection again before any new read.
After a failed reconnection, match the original edit and its original
protection before finishing the mark. Recheck the field before retrying a
new character. The retry carries no preceding text and keeps any protection
already observed for that key.

See `KeyContextStopsReadingWhenProtectionOrFocusChanges`,
`KeyContextKeepsTheReplyWhenProtectionChangesDuringSend`,
`FailedReplayStopsWhenProtectionStartsDuringCaretRead`,
`ReconvertStopsWhenTheCaretMovesInTheSameField`,
`ReconvertStopsWhenItsSurroundingReadIsInterrupted`,
`ReconvertDistinguishesNoPrecedingTextFromNoAnswer`,
`PrecedingContextRejectsAnInactiveFieldBeforeReading` and
`ReconvertDoesNotReadTextUnderSecureInput` in the
[Mac controller tests](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm).

### Editing across input fields on Mac

The input client owns its marked text, original keys and conversion, in
both live modes. A controller can outlive the client that began the edit.

| Event | Effect on the edit | Regression tests |
| --- | --- | --- |
| Reactivate the same client without leaving it | Keep the reading, original keys and candidates. Repeated activation during a range query must not interrupt the current key. | `RepeatedActivationDuringReturnKeepsTheCommit`, `NewClientCannotCommitThePreviousClientsComposition` |
| Return to the same client after leaving it | Resume the conversion only if the original range, marked text and selection still belong to the edit. Check again after measuring the window and before sending or applying the first edit. A client may report the end caret as the start of the mark. Replace only the verified original span. | `ReturningWithAMarkResumesOnlyTheSameReading`, `CorrectionResumesOnlyForTheSameUnfinishedMark` |
| The application ended the mark or changed its text | Drop the old list and reset the conversion. If the change preceded the request, do not submit the old word. If it happened in flight, discard the stale reply without replaying the key. Route new input to the current selection. | `ReturningToAnEndedMarkCannotSubmitTheOldEdit`, `ReturningWithAMarkResumesOnlyTheSameReading`, `EnterAfterResetDoesNotLearnTheAbandonedConversion` |
| Reuse the controller for B before A finishes | Detach A's edit without reading or committing in either field. A late deactivation cannot clear B. A commit requested in B before typing does nothing. | `NewClientCannotCommitThePreviousClientsComposition` |
| Lose the connection during or after the switch | Discard the old replay and undo history before reconnecting. Restore only the input mode. B's first key starts a new reading. | `ChangingFieldsDiscardsThePreviousEditBeforeReplay` in [client_reconnect_test.cc](../src/session/client_reconnect_test.cc) |
| The new client has a different live conversion or text deletion policy | Apply the new client's capabilities before its first key. A late activation cannot overwrite a newer policy. | `ActivationCannotOverwriteTheNextFieldsInputPolicy`, `FirstKeyWaitsForTheNewClientsCapabilities`, `ANewFieldsCapabilitiesApplyBeforeItsFirstKey` |
| Leave temporary Latin input started with Shift | Keep it during the same edit, even after a reconnect. At a change of client, return to the selected input mode. | `FieldSwitchDoesNotKeepTemporaryAscii`, `ChangingFieldsEndsTemporaryAscii`, `ReconnectingWithinAnEditKeepsTemporaryAscii` |
| Reactivate while waiting for a correction | Only resume the original correction for the same verified mark. Leave changes made by the app or a new edit alone. Never repeat a user action. | `CorrectionResumesOnlyForTheSameUnfinishedMark` |
| Return to A after its session was reset | Check any interrupted mark in A before editing. Finish it locally once if still present. If the app already finished it, keep its current caret and text. | `NewClientCannotCommitThePreviousClientsComposition`, `FailedReplayKeepsInterruptedMarksInTwoFields` |
| The mark is unavailable or conflicts with the current selection | Never resume or commit that edit. A new character can start at an explicit selection or caret outside the interrupted span. Verify the replacement capability, mark, selection and selected text before sending and before writing. Discard the reply if the target changes. | `ReturningToASeparateSelectionRequiresAnExplicitTarget` |
| A field with a document length of 0 answers other text at the mark | Treat the text as unavailable: Chrome answers from a copy without the marked text, so this is the text after the mark. Never write it. Where a length is reported, the app changed the mark and its text is kept. The same letters after the mark cannot be told apart ([#543](https://github.com/nissy/Titiq/issues/543)). | `ReturningToChromeLeavesTheTextAfterTheWordAlone`, `FailedReplayInChromeKeepsTheWordAndTheTextAfterIt`, `ReturningToChromeBeforeTheSameLettersGoesOn` |

The [return-to-field checks](https://github.com/nissy/Titiq/issues/164) apply
with or without a candidate window. A new window ID identifies the active
input field. It cannot prove that the application kept the same edit.
Under input protection, do not read the selection or document to resume
an interrupted conversion. A matching length alone cannot establish that
the spelling stayed the same. If the client lacks explicit replacement
support or cannot confirm that the mark ended, leave the key to the
application. See `ProtectedReturnCannotReplaceAnUnverifiableMark`.

### Continuing an edit in the same Mac field

The same input client can end its marked text without handing the old
composition back to Titiq. [#173](https://github.com/nissy/Titiq/issues/173)
uses the same ownership check as a return to an earlier field. These checks
apply with live conversion on or off.

Status of this table: the rows follow [#173](https://github.com/nissy/Titiq/issues/173), adopted in the [#150 scope decision](https://github.com/nissy/Titiq/issues/150#issuecomment-7703243101) (Keep), and are confirmed by the tests named (Current). Rows about input protection are tracked in the open [#257](https://github.com/nissy/Titiq/issues/257) for the Swift input. The real application is re-checked in [#139](https://github.com/nissy/Titiq/issues/139).

| State and operation | Behaviour | [Regression tests](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm) |
| --- | --- | --- |
| A click leaves the original mark, text and selection within it | Keep the existing conversion. Check the original span before sending a key or command and again before applying it. An end-caret report can still identify the same mark. | `SameFieldCommitChecksTheMarkAgainAfterTheReply` |
| The mark ends, with or without a click notification | Do not send the old composition or reapply it to the new selection. Drop the old candidates. A normal character starts a new edit at most once. An Enter at the new selection belongs to the app if the reset IME does not use it. | `SameFieldEndedMarkDoesNotReplaceCurrentSelection` |
| The host ends the mark while handling a request or measuring candidate position | Check again before writing or redrawing. Do not revive the mark or resend the reply. This cannot undo a server action that already completed. | `SameFieldCommitChecksTheMarkAgainAfterTheReply`, `SameFieldEndedMarkDoesNotRedrawCandidates` |
| Input protection starts | Do not read the selection or surrounding text to verify an interrupted mark. An ordinary protected key can still use its own unbroken composition. A reply to a key, a candidate click, a correction, a resumed command sequence, Kana or Eisu twice, or a submit or a request to turn input off from the application is written under the protection it arrived with, also when protection starts or ends during the send ([#257](https://github.com/nissy/Titiq/issues/257)). | `SameFieldEndedMarkDoesNotReplaceCurrentSelection`, `KeyContextKeepsTheReplyWhenProtectionChangesDuringSend` |

A reported zero-length mark, including one at the caret, means the mark
has ended. An unavailable range alone cannot establish that.

For an uninterrupted edit, the [Objective-C++ controller](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm) before Swift (`verifyContinuingComposition:afterDispatch:toolTarget:`)
checks for the end of the mark using its range alone. [Preparing the request](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm) (`prepareEditingRequest:checkForEndedMark:`)
can separately read the selection. In Swift, [observing an ordinary key](../src/mac/swift_input/HostAdapter.swift) (`HostAdapter.observe`)
also queries the selection when allowed. Unless that query is forbidden,
[Executor](../src/mac/swift_input/Executor.swift) asks for the document length.
Under protection, both limit this check to the marked range.

### Candidate windows when switching input fields on Mac

The input session that receives candidate clicks also owns the candidate,
reading and correction windows. The same rules apply with live conversion
on and off. Only the latest update can publish a position from the host.

| Event | Expected behavior | Mac controller test |
| --- | --- | --- |
| Leave a field before its first display or while an update is pending | Hide its windows once. Late updates and clears cannot affect another field. | `CandidateFocusLeavesTheOtherFieldVisible` |
| Return to the same edit | Measure the latest list again on the next event. Use the current line rectangle if the baseline is missing. Never reuse an old field’s position. | `CandidateFocusReturnsAtTheNewPosition`, `CandidateFocusDoesNotReusePositionAfterFailedQuery`, `CandidateFocusUsesHostLineWhenBaselineIsMissing` |
| Change fields or replace the list during a position query | Discard the old position and content together. A late deactivation cannot clear the new field. | `CandidateFocusChangesDuringPositionRead`, `CandidateFocusReusesControllerForAnotherClient` |
| Update the marked text while the app changes focus or sends a new list | Keep the newer update. Restore candidates only for the text sent to the client. | `CandidateFocusNewerUpdateDuringSetMarkedTextWins`, `CandidateFocusCannotRestoreAnUnsentEdit`, `CandidateFocusCannotRestoreReplacedText` |
| Change fields while the host switches input mode | Only the new field may schedule its correction. | `CandidateFocusKeepsTheNewCallbackDuringModeChange` |
| Switch fields before a click or a pin menu action arrives, including a return to the original field or reuse of its controller | Ignore the old action even if both fields show identical rows. Only a new action may select, commit, pin or unpin. | `CandidateFocusRejectsDelayedRendererActions` |

### Window position and writing direction on Mac

The same rules apply with live conversion on and off. The renderer bridge
measures the application and
[RendererLayout](../src/mac/swift_input/RendererLayout.h) decides the command.

- **A failed position query keeps a shown window where it was** (#260). When
  the application cannot locate the line this time (an exception, or no
  baseline and no line rectangle), a shown window stays at its last line. The ruby, the word bounds
  and the correction are measured only against a line measured now, so none
  is carried from an earlier spelling. A window that is not shown does not
  appear at an old position, and leaving the field forgets the position. A failed query never
  skips the check that the mark still exists: a mark the application ended,
  or one it cannot report, hides the window.
- **The direction is written only when the application states it** (#259).
  Otherwise the renderer infers it from the shape. A stated direction belongs
  to one edit: it lasts while that edit continues, also while its window is
  hidden, and the next edit, or no edit, starts without one. Displays, hides
  and requests name their edit, so an edit that the application ended without
  a display never lends its direction to the next. A request sends the
  vertical context only for the edit whose direction is vertical.

`RendererLayoutTest` checks both rules in both live settings, and
`ReplyTests.displaysAndRequestsNameTheirEdit` checks the edit each display and
request names.

A long reading does not widen the window past half of the display (#416,
horizontal writing). Over the candidates the reading shows the chosen segment
and what is around it, while typing its end, and "…" stands for the rest. A
segment that does not fit alone shows its end, and at least one character
always stays. A cut reading keeps the window at that one width. Candidates are
never cut: a longer one still widens the window, and the reading then uses
that width. `live_reading_test.mm` checks what is shown, and `long_reading` in
the LiveEditor the width on the display.

Each uninterrupted activation owns one random ID. The Mac receiver adds it
to the copy of the list sent to the renderer, including nested lists, and
removes it before forwarding a valid action to the converter. The ID never
enters the conversion history.

The Swift controller keeps three facts apart (#238):

1. [Core](../src/mac/swift_input/InputState.swift) lets a list authorize candidate
   actions only after the bridge accepted the request to present it
   (`CandidateDisplay.shown`, through the executor's `CandidateReceipt` for
   that very request), and only in that activation: leaving the field keeps
   the reply for a redisplay but not the right to act. The executor delivers
   a renderer choice to the list Core shows (`Core.candidateTarget`); it
   keeps no list of its own (#370). A
   display the bridge hid instead (no data, or secure input) is not
   accepted. A list keeps its local ID only when it is
   presented again in the same activation on a click, or when a correction
   poll proves that the same pending suggestion list continues: the same
   edit, session, pending correction command and serialized display.
   Identical rows alone never identify a list.
2. [The bridge](../src/mac/swift_input/RendererBridge.mm) keeps the receiver's
   UUID and the issued rows only when reissuing that same list for the
   current owner, outside secure input and without suppressing the
   candidates. An output without rows retires the actions but still draws
   the reading or correction.
3. The renderer accepting a command does not prove what is on screen. The
   bridge clears the need to hide only after a hide was accepted and no
   display started meanwhile, so a failed hide is sent again.
   A hide the renderer has not answered is also kept by
   [`RendererLink`](../src/renderer/renderer_link.h) and sent once the
   renderer answers, even if the field has gone.
4. All fields of one IME process share one `RendererLink`, and only the field
   that last asked for a display can hide it. While the renderer starts, only
   the latest command is kept. The renderer is ready when it answers a `NOOP`,
   not when a process or the shared event exists (#487, #488). The input asks
   launchd at most once for each command, and never requests a start itself.
5. A renderer that ended is requested again only for a display, or when a field
   becomes active. How long that waits depends on the last request:
   - The renderer answered: no wait, once for each answer.
   - It was refused, brought no process, or ended before an answer: 30 seconds
     since that request.

   Both kinds count as failures in a row, the first only if the renderer ended
   within 30 seconds of its answer. After five, requests are 5 minutes apart.
   Being seen running 30 seconds after its answer clears the count. The count is
   the same for every field, and requests never stop for good. launchd itself
   starts the renderer at most once in 10 seconds, so its window can take that
   long to come back. Time during sleep does not count. Text input and
   conversion do not depend on it.

| The renderer | Window and hide | Start and interval | Test in `RendererClientTest` |
| --- | --- | --- | --- |
| No process is running | The window has gone. A display that got no answer may still arrive, so its hide is kept for 30 seconds, and the next hide after that starts over. | A display requests a start, at once if the last one answered. A visible command with nothing to draw does not. | `RequestedAtOnceAfterALongRun`, `VisibleWithoutOutputNeverStarts`, `LostCommandWithoutOutputNeverStarts`, `HideFollowsADisplayThatWasStillArriving`, `HideFollowsALostDisplayAfterTheWatchEnded` |
| launchd refuses the request | The display is dropped. A hide is kept as above. | A failure, also right after one for ending early. | `KeepsTryingLessOftenAfterFailures`, `RefusalAfterAnEarlyEndIsASecondFailure` |
| It was requested, but no process appears | The latest command is kept for 30 seconds since the request. | A failure after that. | `ProcessMayAppearLater`, `RequestsAgainWhenTheProcessNeverAppears` |
| launchd does not say whether one is running | The latest command is kept for 30 seconds. | None is requested, and nothing is counted. If launchd then says that none is running, a display that is still wanted requests the start. | `SilentLaunchdIsNotAFailure`, `DisplayIsNotLostWhenLaunchdAnswersLate` |
| Another process than the one that answered is running | It may have drawn the display, so the hide is sent once it answers. | None is requested. | `DisplayDrawnByALaterProcessIsHidden` |
| It ends before it receives | Nothing is sent before its file names the process, or 2 seconds have passed. The renderer writes the file late in its start. Only reading the settings and starting to receive come after it. | A failure, once for each request, so the interval applies. | `CrashAtStartLeavesNothingInTheMailbox`, `EarlyDeathCountsOnceAsAFailure` |
| It answered, then ended | As in the first row. A display that a connected renderer lost is requested once without another key. One lost right after the start is dropped, but the next display requests at once. | No interval. A failure if it ended within 30 seconds of its answer, and after five in a row 5 minutes. Seen gone later than that, it is neither counted nor cleared. | `AnsweredRendererIsRequestedAtOnceEachTime`, `DisplayLostByAShortRunIsRequestedAtOnce`, `DisplayAfterOneLostAtTheStartRequestsAtOnce`, `RendererThatEndsOnEveryDisplayIsNotRequestedOnItsOwn`, `TypingToARendererThatEndsOnEveryDisplayIsLimited`, `RendererThatKeepsEndingIsRequestedLessOften`, `RunIsMeasuredFromItsAnswer`, `FailureAfterAnAnswerKeepsTheInterval` |
| It ended within 10 seconds of its start and was requested again | launchd accepts the request and starts it 10 seconds after the previous start (measured on macOS 27.2). The latest command of the field that asked last is kept, and a hide leaves nothing to show. A display that may still arrive is hidden after the start. | None is requested meanwhile, and the wait is not a failure. | `ThrottledStartShowsOnlyTheLatest`, `ThrottledStartAfterAHideShowsNothing`, `ThrottledStartShowsTheFieldMovedTo`, `ThrottledStartHidesADisplayThatArrivesLate` |
| Another process started it | As if this one had. | Its answer counts like any other, but clears earlier failures only after 30 seconds. | `RendererStartedByOthersIsUsedAtOnce`, `ProcessStartedByOthersDoesNotForgetFailures` |
| An old version from before an update | The latest command waits for the new one. | It is ended, and the new one is requested without an interval. | `OldRendererIsReplacedOnceItHasEnded` |
| The version we requested is old as well | The display is dropped. | It is ended. A failure, so the interval applies, and nothing happens until the next display. | `InstalledOldRendererIsNotReplacedOnItsOwn` |
| An old version that does not end within 30 seconds | No candidates. The latest command is kept until it ends. | A failure. It is ended again after the interval. | `OldRendererThatDoesNotEndIsEndedAgain`, `OldRendererAfterAnAnswerIsEndedAtTheInterval` |
| It is frozen | The latest command is kept as long as the process runs. After 30 seconds it is tried every 5 seconds. | Neither ended nor counted. | `HideWaitsAsLongAsTheRendererIsFrozen` |

Two cases can leave a `NOOP` that the renderer never receives: it takes more
than 2 seconds to fail without writing its file, or it fails between writing
the file and receiving. Whether launchd then starts it again by itself, more
often than the interval, is not measured yet.

| Pointer operation | Expected behavior | Renderer or receiver test |
| --- | --- | --- |
| The mark enters recovery during a press, for example when a correction fails to restore the session (both modes, #237) | Leave the mark for recovery. The list and its reserved correction expire with it ([`Core.enterRecovery`](../src/mac/swift_input/InputState.swift)), and hiding its window is requested before the operation ends, or at the next boundary when a revoked Undo preview ends the operation without one. Neither redraw nor release may send a candidate command or finish the mark. | `CandidateDisplayTests.failedCorrectionRetiresPressedRowsWithoutFinishingTheMark` |
| A live correction poll republishes the same suggestion while the pointer is down (both modes) | Keep the press only for the same edit, session, pending command and identical serialized display. Another row, session, generation or missing proof expires the action. | `CandidateDisplayTests.onlyTheSamePendingSuggestionKeepsThePress` |
| Redraw or drag within the same field | Keep a valid press and its highlighted row in either layout. A suggestion follows the last dragged candidate. A selection must also match the release row. A new list, even with the same rows, expires it. | `RedrawKeepsPressedRowUntilSingleRelease`, `RefreshPreservesTheLastDraggedRowInOneField`, `CandidateDisplayTests.onlyRedisplayingTheSameCandidateListKeepsItsAction`, `RendererBridgeTest.OnlyARedrawOfTheIssuedListKeepsItsRows` |
| The request to present a list fails | The list authorizes no action; a later presentation is a new list. | `CandidateDisplayTests.failedCandidateRedisplayRetiresTheOldAction` |
| A hide is not accepted, or a display starts while a hide is sent | The actions expire at once. The next withdraw sends the hide again, and an older hide never marks a newer display hidden. | `RendererBridgeTest.FailedHideIsSentAgain`, `RendererBridgeTest.HideInFlightDoesNotForgetANewDisplay` |
| Leave while holding a button or using a context menu | Further dragging cannot revive the press. The menu acts only on its original row, reading and pin state. | `DragCannotReviveAnotherFieldsPress`, `PinMenuCapturesItsOwnActionAndInputSession` |
| Deliver an untagged or expired action | Drop it before it can change the text, learning or undo history. | `OnlyMatchingClicksReachTheControllerWithoutTheirSessionID`, `ClicksExpireOnLeavingEvenWhenReturningToTheSameController` |

## Commands, visible text and late corrections

Use the state above together with the operation below. A status query and a
candidate click can both arrive between two physical keys. The row applies
even if the previous key changed the script or moved a segment.

| Operation | Reading and choice | Display and correction | Regression tests |
| --- | --- | --- | --- |
| Query status | Leave the reading, segments and selection alone. | No redraw. Keep the displayed text and any check in progress. | `ZenzCheckStateByOperationTable`, `ZenzCheckDroppedWhenTheSettingIsTurnedOff` |
| Select or highlight a displayed row | Check the reading, list, row ID and any supplied category and spelling. Try the move once, using current input settings. Do not use suggestions left over when password input starts; an explicit password conversion is still allowed without learning. | Only a successful selection takes precedence over a late correction. An invalid or unselectable row leaves the current display and check intact, apart from independent settings or protection changes. | `CandidateClickWhileLiveCheckIsPending`, `SubmitCandidateChecksCategoryAndText`, `LiveSuggestionUsesCurrentPrivacySetting`, `PasswordFieldCommitWithoutContextLearnsNothing` |
| Submit a suggestion by its row, compatibility ID or first-suggestion key | A successful text commit consumes only the confirmed reading. Explicitly submitting a setting row can complete without text, learning or a new Undo entry; the first-suggestion key still only commits text. Backend rejection leaves the original edit and Undo unchanged. | An accepted action ends the old check. A rejected attempt does not advance a chained key binding or become a commit on reconnect. | `SuggestionCommitOutcomeDoesNotConfuseFailureWithCommand`, `MobilePartialPrediction` |
| Select and submit a conversion through its focused segment | If selection succeeds and submission fails, keep the selection but do not consume reading or add learning/Undo. | Keep the new choice, not a late automatic correction. | `RejectedCandidateCommitKeepsEarlierUndo` |
| A notification from an earlier list arrives after Space hid that list | Retire the suggestions when the list closes. The old ID and spelling no longer identify an available row, even for pin, unpin or history deletion. | Keep the original Space request and its deadline. The next Enter commits the same text as without the notification. | `ZenzCheckStateByOperationTable`, `StaleCandidateWhileSpaceCheckIsPending`, `StaleCandidateAfterListClosesKeepsChoice` |
| Navigate the conversion by key or change page | Work on the resulting conversion and its segments. | Wait for the applicable check. Navigation can start a check on the shortened reading after deletion. | `ZenzCheckStateByOperationTable`, `LiveDisplayHeldForDeletionByOperationTable` |
| Replace a word by Ctrl+Z | Keep the reading and the choices. Replace [another word of the same reading](#another-text-of-the-same-reading). | Wait for a running check, but only show a text not seen yet. A late reply does not replace the text, and nothing is asked of the correction again. | `ATextNotSeenIsShownFirst`, `ALateAnswerDoesNotReplaceTheText` |
| Type or delete during live conversion | Keep only unaffected choices and boundaries. An unfinished roman syllable can retain the last visible list. | Cancel the old check. Deletion holds the surviving text and kana. Further input can start another check. | `PendingRomanDoesNotReviveDeletedSuggestion`, `LiveDisplayHeldForDeletionByOperationTable` |
| Enter or submit | Commit once. [Learning depends on the request and the field](#when-an-input-source-says-not-to-save). | Wait for a running check. After deletion, commit the visible text without starting another check. | `ZenzCheckStateByOperationTable`, `ZenzCheckWaitEndsAtItsLimit` |
| Change live or correction settings | Disabling live conversion returns automatic conversion to the reading. Explicit conversion stays selected. | Discard checks made under the old setting. Until redraw, a commit still uses the visible spelling. | `DisableLiveBeforeRedrawWithoutCorrection`, `ZenzCheckDroppedWhenTheSettingIsTurnedOff` |
| Receive a callback | Match the generation and reading. A live check also requires the original conversion. | An old callback does not request a redraw or take over the new timer. A ready valid answer is considered first; expiration prevents a new check. | `OldCheckAfterRetypingSameReading`, `HeldLiveDeadlineRejectsLateFirstVerification`, `ReadyCorrectionWinsAtTheExistingDeadline`, `ReadyButUnconfirmedCorrectionDoesNotStartAnotherCheckLate`, Mac `IgnoredCorrectionDoesNotRedrawOrReplaceTheTimer` |
| Undo after committing held text | Restore the editable reading and remove exactly the committed characters. For example, remove the three characters of 会議し and restore かいぎし. | Discard unseen results and leave earlier learning alone. | `LiveDisplayHeldForDeletionWithoutZenz`, `UndoRestoresEditableReadingAfterPrivacySwitch`, LiveEditor `undo_after_held_deletion` |
| Reconvert a selection on Mac | Verify the selected text and its position again when the response arrives. | A successful replacement uses the selected range once. A declined multiline selection must not affect typing after moving the caret. | Mac `ReconvertWithoutTextNeverReplacesAnEarlierSelection`, `ReplacementRangeIsUsedOnceForTheMarkedText`, LiveEditor `reconversion_declined_then_typing` |
| Commit or undo when the app reports the caret as the mark location | Keep the original UTF-16 span. Verify the text and caret there before using an end-caret report. | After undo, Ctrl+K can change 日本 to ニホン, even if the app had no marked range before undo. Leave a different mark on the next word alone. | Mac `DoubleKanaUsesTheSameSpanBeforeAndAfterRecommit`, `UndoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter`, `UndoDoesNotClaimAnIdenticalAdjacentMark` |
| First edit after an inferred restoration | Recheck the original span before dispatch and before writing. Reuse the read size that worked at commit, including for a longer reading. | If the text or caret cannot be verified, do not send a commit. A later key can retry the check. Roll back a declined preview only if its original span and text still match. Do not replay the earlier key. | Mac `UndoNeedsTextAndCaretToVerifyAnInferredMark`, `UnverifiedRestorationDoesNotCommitOrLearn`, `UndoWithCaretMarkAndLongerReadingLeavesSuffixAlone` |
| Restored mark across a field change, input protection, or failed reconnection | Keep the original range with its owner. Verify it again before resolving the mark. Never read protected text. | The next key must leave adjacent words intact, including an identical word. If the app has already ended the mark, accept the first new character. A candidate choice or a correction arriving while the mark is queried does not drop the key ([#223](https://github.com/nissy/Titiq/issues/223)). | Mac `ReturningToSelectedRestoredWordKeepsTheFirstKey`, `FirstKeySurvivesWhenTheAppEndsTheRestoredMark`, `CancellationDuringMarkQuerySupersedesTheKey` (the old controller dropped the key), Swift `noticeDuringTheRestoredMarkQueryKeepsTheKey`, `UndoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical`, `UndoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix` |
| Undo on Mac by Ctrl+Backspace or Kana twice with no selection | Check the caret, the committed span and its text before requesting undo. The session checks the commit ID before reversing learning. | Replace that same span only if still valid on reply. For 前😀後 the emoji occupies two UTF-16 units starting at index 1, even though the session counts it as one character. | Mac `UndoReplacesOnlyTheCommittedUtf16Range`, `UndoChecksSelectionAgainWhenTheResponseArrives`, `UndoChecksCommitIdBeforeRevertingLearning` in SessionTest, LiveEditor `undo_supplementary_characters` |
| Undo interrupted on Mac | Preview the editable text without changing learning. Stop if the caret, text, input field or privacy setting changes during verification. | Keep the original learning if the app declines the replacement. Once the app accepts it, apply the undo preference once for that commit ID. | Mac `UndoChecksTheCaretAndPrivacyAfterReadingText`, `UndoRequiresTheApplicationToAcceptTheMark`, Session `UndoLearnsAccordingToTheAppliedReplacement`, `ZenzTurnDownsTakenBackUndoByUndo` |
| Undo a commit through a deletion-capable Session client | Restore only the text identified by that commit. A first-segment submission can be undone before it has learned anything. | Never use another commit's learning. When a prefix already submitted stays in the document after undoing the final commit, it can still account for the retained learning. | `UndoUsesLearningFromTheSpecificCommit` |
| Backspace after a commit, once characters typed after it were deleted, or after a punctuation commit | The typed characters never reached the document, so this Backspace deletes the commit's text. A punctuation commit has no text Undo. | Revert the learning of that commit by the same rule as after Enter: what ends text Undo (pass-through keys, a reset, a field change, turning the IME off) and the next commit end it and keep the learning; deleting, editing or canceling inside the composition does not, nor does a mode, field type or protection change (#329). Typed or committed under protection it is not kept, and an Undo passed to the application ends it (#330). | `BackspaceAfterDeletedTypingRevertsTheCommit`, `PunctuationCommitFollowsTheRuleOfEnter`, `ModeChangeKeepsTheLearningOfTextUndo`, `PunctuationTakesOverTheLearningOfItsCommit`, scenarios `b8690065_scenario.txt` and `undo_learning_after_input.txt` |
| A cancel key the precomposition keymap does not bind (Esc, MS-IME's Ctrl+Z), after a commit | Pass it to the application. | Like any other pass-through key it ends text Undo and keeps the learning, whatever came before. A keymap that binds Revert to it keeps that role (#330). | `CancelKeyAfterCommitGoesToTheApplicationAndKeepsLearning`, `CancelKeyEchoBackKeepsTheLearningOutsideUndo`, `PunctuationCommitFollowsTheRuleOfEnter` |
| A key or command after the client changed its context revision (a key or a click that went to the application, a tool's text) | The caret may have left what Titiq committed. | Before acting, end text Undo and Backspace's learning revert, as the client's own Undo ends. A probe (`TEST_SEND_KEY`, `PREPARE_UNDO`, `GET_STATUS`) answers as if they had ended and changes nothing. No revision, or the first one seen, changes nothing (#328). | `ClientRevisionChangeEndsUndoAndLearning`, `ClientRevisionChangeEndsTextUndo`, Swift `onlyInputOutsideTitiqSeparatesTheNextWord` |
| With no mark, a key after the application moved the caret or made a selection without a key or a click that reached Titiq (Cmd+V, a menu, a drag; Swift) | The selection read for the key is not where Titiq's last write left the caret. | Advance the context revision before the first request, with the result of the row above. The same after a commit with no Undo, and after text typed since was deleted. A selection that cannot be read, protection and a caret back at the same place change nothing (#415). | Swift `aMovedCaretEndsWhatDeleteCouldRevert`, `aProbeAlreadyCarriesTheNewRevision`, `anOvertakenWriteLeavesNoPlace` |
| Explicitly cancel the last learning | Leave the committed text and its text Undo intact. | Cancel only the reversible learning actually created by the commit. Seeing the same text before the next key does not put its learning back. A later text Undo cannot cancel it a second time. | `ExplicitLearningCancellationDoesNotRelearnUnchangedText`, `ExplicitCancelLastLearningKeepsTextUndo`, `CancelOnlyNewPreferencesWithoutUsingText` |
| Undo after committing a shown correction | Restore the reading and remove exactly the committed characters. Without a correction, Undo restores the conversion instead: Mozc may not be able to write the corrected text. So the next Esc clears the restored reading, where it first returns a restored conversion to its reading; and with the MS-IME keymap a second Ctrl+Backspace deletes the last character of the reading, where it first returns a restored conversion to its reading. A space or punctuation committed by the same key leaves no text Undo. | The correction itself learns nothing. Leave the learning of the commit before alone. If a manual choice was learned with it, the ordinary commit's Undo applies. | `UndoOfShownFixTest` (`SecondCtrlBackspace`), `CorrectionReconnectTest`, `LiveChoiceLearningAtDirectCommit` |
| Undo and edit | A directly submitted suggestion returns to the reading. Enter after selection restores the selected spelling. | Replace only the committed range. Invalidate earlier callbacks. | `UndoAfterHeldLiveSuggestionCommitRestoresComposition`, `KeepChoiceWhenTypingAfterUndo`, LiveEditor `undo_after_candidate_edit` |

### Finishing a composition on Mac

In both live modes, the app can start an edit or change fields while accepting
a commit. Finish only the edit that requested it. Once the app takes its text,
a second commit cannot consume the same mark. Do not clear a new mark, its
candidate list or its input mode when the older call returns.

A request from macOS to change input mode can affect the edit.
For example, the [Swift controller](../src/mac/swift_input/IMKController.mm) (`setValue:forTag:client:`)
passes the request to [Core](../src/mac/swift_input/Admission.swift) (`Core.Reduction.admits` and `Core.Reduction.accept`, `.mode`).
With an existing mark, a request for half-width Latin input keeps the edit.
[Without a mark](../src/mac/swift_input/tests/RecoveryTests.swift) (`halfASCIIWithoutAMarkRequestsDirectOnlyOnce`), it requests direct input.
After a successful [settings refresh](../src/mac/swift_input/Completion.swift) (`Core.Reduction.refreshed`, the answer `.settingsRefreshed`),
an actual [switch to direct input](../src/mac/swift_input/Mode.swift) (`Core.switchMode`) sends `OFF`.
Updating the displayed mode alone does not request a commit.
Once the converter has answered, the change of mode stands even when a click or a change
of field cuts the rest of the switch short. Cut short before the answer, nothing changes.
The input menu is asked to show the mode as the switch ends or, if it was cut short,
as the next operation in an active field ends, once. An application that cannot show the mode is
not asked, and leaves it to the next field that can.
macOS gives direct input and half-width Latin the same name. If it sends that name back
while Titiq is in direct input, nothing changes, even with a mark still to be ended
([`ModeDisplayTests`](../src/mac/swift_input/tests/ModeDisplayTests.swift),
[#403](https://github.com/nissy/Titiq/issues/403)).
See the [mode and correction rules](titiq_swift_input.md#補正の確かめ中).

| Request | Normal completion | During insertion of 日本 the client starts あ |
| --- | --- | --- |
| Enter | Commit the result once. A response may also start a new preedit. | Keep 日本あ with only あ marked. |
| Application requests a commit | Commit the result once, or the displayed spelling if the result is unavailable. | Keep 日本あ and the new list. |
| Switch to direct input | Commit the result or the displayed text on connection failure. A successful cancellation discards the mark. | Keep 日本あ and the mode of the new input. |

The [Mac controller tests](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm)
check these transitions through the next key and final commit in
`CommitOnlyFinishesTheEditThatRequestedIt`. `OriginalKeysBelongOnlyToTheCurrentComposition`
checks the original keystrokes after a commit, a combined commit and new
preedit, and an interrupted reconnect. `OriginalKeysDoNotFollowFocusBeforeMarkingText`
checks a change of field during insertion or a caret query. Keep the keys
and the marked text together. Neither belongs to the new field. The Swift
input does not keep the original keys: on macOS 27.2.1 only an input method's
own `cancelComposition` asks for `originalString:`, an application's
`discardMarkedText` arrives as `commitComposition:`, and Titiq never cancels
that way ([#254](https://github.com/nissy/Titiq/issues/254)).
`WritingDirectionFollowsTheRemainingMark` checks that direct insertion ends
the candidate list and clears the previous writing direction. A partial
commit keeps the direction for the next arrow key on the remaining text.

### Inserting the rest of a combined commit on Mac

[#174](https://github.com/nissy/Titiq/issues/174) applies in both live modes,
whether a segmented conversion leaves a suffix or the same key starts a
new edit. The first write owns the old mark or selection. For a new edit (`replay_key_after_commit`), place the first character once.
For a remaining clause, retain the original conversion.

If protection or host policy excludes selection from the outset, both Mac
implementations keep the first part marked with the remaining clause in the same edit
([#214](https://github.com/nissy/Titiq/issues/214)). A separate insertion
could send the clause to a caret that moved without notice. While the mark
continues, the next key edits the remaining clause. If the application ends
the mark, reset the conversion once before sending the next key. Neither
case requires reading the selection or the protected text.

In the legacy input, a character, Space, Return or Delete that arrives
while publishing this combined mark must wait for a retry. Keep the
conversion intact. Also consume these keys if the converter declines
them while the prefix is held. Passing them through can replace both
parts of the mark.

If the field allows selection queries but excludes surrounding text from
the outset, Swift also keeps the clauses together
([#348](https://github.com/nissy/Titiq/issues/348)). Once the caret moves
after a separate commit, it cannot verify the prefix at the original
location. When the same reply starts a new edit, update the whole mark
once with the previous spelling and the new input. Give the new edit its
own identity. Escape removes only the new input and retains the spelling.
While a prefix is held, never delegate a rejected character, backslash,
Space, Return or Delete to the application. It could replace the entire
mark. Keep the mark and let the user retry the key.

For a new edit in a field that excludes selection, implicit placement
is allowed only immediately after a successful insertion with unchanged
owner and protection and no contrary evidence. With selection but no
surrounding text, the legacy input checks the expected empty caret for
both operations.
Never downgrade to implicit placement on a failed read or a changed selection.

If the application refuses the first write and still reports a mark,
a native Return or character can replace the entire word. Once the
destination has been retired, consume replacement keys until the field
reports the end of that mark. A failed query cannot release this guard.
The user may need to retype the key ([#220](https://github.com/nissy/Titiq/issues/220)).

If the mark has shortened during a protection change, stop before the
first write. Never read protected selections or text to resolve a mismatch
([#218](https://github.com/nissy/Titiq/issues/218)).

If protection changed between the start of the request and its reply, the
remainder has no proven place. Do not begin with the first part: commit the
whole text at once and reset the conversion, so neither part is lost. The
remainder can no longer be converted, and the commit offers no Undo
([#257](https://github.com/nissy/Titiq/issues/257)). The reply's caret and Undo describe the first part
only, so the whole commit uses neither. If the first part was typed with a
new key, an unfinished romaji letter in it is committed as it is.

A field that reports a document length of 0 while the mark ends later, as
Safari does, cannot prove where a first part would land when that proof
needs the length. Decided on 2026-12-18 ([#211](https://github.com/nissy/Titiq/issues/211#issuecomment-7831141157)):
write no first part there. Keep the whole text marked, the committed first
part ahead of the remaining clause, in both live modes. The first part is
*held*: it belongs to this edit only and goes ahead of every later reply of
the same edit, never ahead of a new destination. Return or a commit writes
the held part and the result once; Escape or an empty preedit commits the
held part alone; a commit requested by the application or a tool result
puts the held part first; a split that protection blocks commits all of it
and resets. Undo takes back only the session's last commit, the text after
the held part. The candidate window and the ruby are measured after the
held part. The converter already committed the first part, so learning is
the same as in a field with a length.

If the required length no longer agrees just before the first write,
stop that write ([#348](https://github.com/nissy/Titiq/issues/348)).
For a remaining clause in the same edit, keep both parts marked only
after checking the original text, mark and selection again. If that
check fails, leave the field untouched. This does not authorize a retry
once the first write has begun.

### Protection that changes around a write

Decided on 2026-12-18 ([#257](https://github.com/nissy/Titiq/issues/257)). Three rules apply to every
operation, a key, a candidate click, a correction, a request from the
application and a tool result alike:

- **Privacy lasts the whole operation.** Once an operation meets protection,
  it reads no text, sends the field as protected and learns nothing from it,
  even if protection ends before the operation does.
- **A write follows the field as it is now.** A reply is written under the
  protection it arrived with, however often protection changed. If protection
  changes after a write was planned but before it began, an ordinary write to
  a mark whose place was never fixed, or with no mark, is planned once more
  under the new protection; a write planned again is not planned a third time. Nothing is
  sent to the conversion again. If protection changes while the field is
  looked at, the field is looked at once more.
- **Evidence that protection invalidated never returns.** The write still
  records where it went when that place was known, so a later operation can
  use the mark. A write with no mark planned again after protection ended
  records no place, like any mark written under protection; a later split then
  keeps only its first part (a known limit of #257). Text and
  carets seen before the change neither verify the write nor move its caret,
  and it makes no Undo target. When protection changes just before a write, a
  split part, a mark whose place must be proved, a recovery and an Undo are
  not planned again: nothing is written and the shown mark stays.

An ordinary write to a mark whose place was never fixed checks only that the
mark has not ended, because the application owns it and its report can lag
several keys. This holds after a change of protection as for every key. A
stricter check would belong to that rule as a whole, not to protection.

If protection begins after the first insertion, do not write the remainder
under protection. The [Swift recovery table](titiq_swift_port.md#後半を書くか待つか捨てるか)
distinguishes stopping this write from discarding the unwritten text.

| After the first insertion | Next action | [Mac regression tests](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm) |
| --- | --- | --- |
| The original field has no mark, a verified committed prefix and the expected UTF-16 caret | Mark the remainder at that exact insertion point. | `SplitCommitNeverUsesTheMovedSelectionForItsPreedit` |
| Immediately after our located insertion, the verified old mark changes to `{NSNotFound, NSNotFound}` | Apply the same prefix, field, protection, caret and length checks below. Only this first attempt can use the transition. | `TextEditTraceReplay` |
| The caret moves, the app selects a suffix or protection prevents verification | Do not apply the remainder or its candidate list. Never read protected text or selection. With a known destination, arrow keys can still move the caret back without discarding the remainder. | `SplitCommitNeverUsesTheMovedSelectionForItsPreedit`, `SplitCommitChecksTheCaretAfterReadingTheLastMark` |
| On the next key with a known destination | The Swift input defers Return when the caret alone is unreadable ([#213](https://github.com/nissy/Titiq/issues/213)). Retry only after checking the original destination again. A caret known to have moved discards the remainder on Return and passes the key to the app. See [the rules by destination and key](titiq_swift_port.md#後半を書くか待つか捨てるか). | [Waiting for the caret](../src/mac/swift_input/tests/RemainderTests.swift), [last report before writing](../src/mac/swift_input/tests/RemainderReportTests.swift) |
| The app reports the same prefix and caret but can still be showing the original longer text | Verify the expected length change as well. If the first write is unconfirmed, do not insert a second copy of the remainder. | `SplitCommitNeverUsesTheMovedSelectionForItsPreedit` |
| An editing key arrives at the original verified caret | Restore only the unwritten mark before sending the key. With a connection, continue that conversion. If the old session cannot be reconstructed, the Mac can finish the now-verified remainder locally and try a new character once. Never submit the prefix again. | `SplitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey`; [Client test](../src/session/client_reconnect_test.cc) `PrefixCommitIsNeverReplayedToReconstructItsRemainingMark` |
| There is no verifiable origin, a new character starts an edit elsewhere, or another key arrives inside the first insertion | Retire the old server edit instead of disabling fresh input. Do not send the new key to the unfinished old edit. Let the application handle the key if it could still own a mark or the insertion is in flight. | `SplitCommitCannotDisableTheNextFreshKey`, `SplitCommitBlocksReentrantServerRequestsDuringFirstWrite` |

**Agreed correction, 2026-12-17.** The [#191](https://github.com/nissy/Titiq/pull/191)
check for a zero-length mark rejected both TextEdit traces. The replay on
[the earlier `main` revision `7c52585d3`](https://github.com/nissy/Titiq/blob/7c52585d3/src/mac/mozc_imk_input_controller.mm#L1877-L1892)
kept the suffix. Preserve that outcome and the checks against writing at
a moved caret. For the transition above, require a nonempty reported mark
with the full old UTF-16 length at the recorded start. A report at the
end is also usable only for an explicit replacement of the original range
after independently verifying the original text and selection. Require a normal return
from our insertion and an as-yet unoffered remainder in the same edit.
Check the committed text at its original position and the expected empty
selection immediately before writing. Recheck ownership and protection across
host calls. Keep the length check when the old text could already contain
the prefix and should shrink. No length change is needed for an equal-length
commit. A failed query, a malformed range or a previously unavailable mark
does not establish this transition. Never carry this evidence into a retry.

An unwritten mark never belongs to a different input client or a newer
edit. Changing fields or cancelling an unprovable continuation discards
it. A write already offered to the application is not automatically
offered again when its result is uncertain. Receiving a server result,
displaying its remainder and learning that result are separate events.

**A character during the second write ([#174](https://github.com/nissy/Titiq/issues/174)).**
In both implementations and live modes, a field that ended the mark takes
the key. Otherwise, passing the key through could overwrite the remainder.
In Swift, consume this interrupting character without storing or replaying
it. For a plain character with a verified separate destination, keep only
the evidence needed to finish the remainder. An empty caret at either edge
counts as separate even if it did not move. After the call returns, require
explicit replacement support and verify the mark, selection and both texts.
Commit only the mark with its own spelling. Never insert the interrupting
character, even if the selection stays put. Let the user select again if
needed and retype. An Option-modified character has no plain spelling and
cannot initiate this commit. The legacy input could also insert the saved
character after checking the destination again.

Before finishing the mark, recheck its spelling and the selection after
querying the mark. A field may change the spelling at the same range during
that query. AppKit exposes separate reads and writes, so a change after the
last observation cannot be ruled out. The nested key sequence remains
unconfirmed in real applications.

**A new character outside an interrupted mark ([#284](https://github.com/nissy/Titiq/issues/284)).**
In Swift, when the application still reports the old mark and a separate
selection, check the original range and spelling before committing it
unchanged. Never assume the client respects a replacement range.

When returning to a field with this visible mark, consume the first plain
character even if finishing the mark leaves the selection intact. Do not
convert, delegate or replay that character. Retyping uses the current
selection. This rule applies only to recovery at a separate destination.
It does not stop a second key for the same mark or affect a character
typed after the field has explicitly ended the mark.

Without a recorded absence, for a key without a plain spelling (including
Option), or after one stopped key, keep the existing continuation. Convert
only after the mark ends and the destination still matches. Recheck before
writing. If either check fails, consume the key
and allow retyping. A visible mark also rules out delegation when the
selection cannot be queried or the mark stops answering during the check.
After protection ends, an outside selection cannot authorize an implicit
commit of the protected spelling. Do not read protected text. The separate-selection
path for an unavailable mark report remains unchanged. A hidden mark in
a field that ignores replacement ranges is still a limitation.
See [the two live modes](../src/mac/swift_input/tests/SeparateSelectionTests.swift).

### Reconnecting during input

| Before disconnection | Recovery before handling the next key | Regression tests |
| --- | --- | --- |
| A key committed the previous choice and started another word | Replay only the key starting the new word. A partial commit within a word does not start a new word. | `TypingAfterChoiceKeepsOnlyTheEditableText`, `PendingRomanJoinsTheNextVowel` |
| Undo restored an edit | Replay the input preceding that commit, then restore the edit as Undo left it in a step of its own (`RESTORE_UNDONE_EDIT`): the reading if Undo showed the reading, otherwise the conversion. Keep private text out of the undo backup. | `UndoRestoresTheChoiceWithoutReplayingTheCommit`, `SpaceAfterUndoContinuesTheRestoredConversion`, `UndoThatRestoredAReadingSurvivesAReconnect`, `ReplayEndsInTheUndoneEdit`, `UndoWithoutItsWholeHistoryIsNeverReplayed` |
| Settings or candidate rows changed | Reject changed settings before interpreting a key. Do not repeat a commit, deletion or pin. Compare spelling, reading, segmentation and cursor before continuing. | `ChangedLiveSettingCannotCommitDuringReplay`, `ReplayCannotHideTheNextCandidate`, `PlaybackCannotCommitWhenAKeyChangesMeaning` |
| Reconstruction failed | Discard the partial session. Mac finishes the existing mark in the same field and can retry a new character once. A changed selection, input protection or a newer edit takes precedence. | `LostSessionDuringPlaybackStopsBeforeRetry`, Mac `FailedReplay*` |
| The app edited the mark during recovery | Read the current text at the recorded start of the edit. A reported mark may point at the caret. Verify the selection and mark again after reading. | Mac `FailedReplayKeepsTextChangedInsideTheApplicationsMark` |

The client holds a bounded list of inputs in memory. Only the session knows
whether the key started a new composition. The application owns the document
and its marked range. Diagnostics contain no replay data.

#### When protection interrupts recovery on Mac

If protection changes before the Mac can finish the old mark, stop the
current operation. The application may still show text that the new session
cannot restore. Each input field owns its interrupted mark. Check that mark
before applying a new edit in either live mode, including after another
field has also lost its connection. If protection was already on before
the failed request, check the mark before attempting to finish it.

| State at the next operation | Expected behavior |
| --- | --- |
| The app has already finished the mark | Keep its current selection and process the new key there. Never insert the old word again. |
| Protection has ended, and the mark is readable and its start was proven | Check the selection and range around the read. Finish what the app now contains once, including edits made in the app. |
| Protection remains on and the start of the mark was proven | Ask only for the marked range. Finish the displayed text only if the start and length still match. Never query the selection or document text. |
| The mark met protection and its start was never proven | The app may report its caret there, so compare only the length and name no place. A key that replaces the mark or the selection by itself (a character, Space, Return, Delete) first lets the displayed text take the place of the mark, as an ordinary commit does. This is tried once; a mark that stays, any other key and any other length leave the key to the app. The same holds once protection has ended, without reading the text at the reported place ([#401](https://github.com/nissy/Titiq/issues/401)). |
| There is too little information to identify the mark | Let the app handle the key. Do not guess a replacement range or apply a new conversion to the old mark. |
| The input field changes or a new edit takes over | Keep the newer edit. Do not send a second commit to the converter. |

A script switch can also be interrupted while checking the mark or waiting
for the reply. Only send and apply it to the original edit. See
`ScriptSwitchCannotReplaceANewerEdit`.

**Known limitation (decided 2026-12-18).** While protection is on, Titiq
can compare only the start and length of the mark, not its text. When both
still match a mark the app has not been seen to edit, Titiq finishes it with
the text it displayed, as Google Japanese Input and azooKey do in
`commitComposition`. When the app may already have edited the mark (an
anchored mark), Titiq only tries an empty insert at its end after an
interruption. In the first case, if the app changed the text inside the mark
to another text of the same length, Titiq's text may replace the app's edit
([#239](https://github.com/nissy/Titiq/issues/239)). Writing nothing instead
was rejected: in the Swift model, the next key replaced the app's mark and
dropped the text the user typed. Stopping keys until the mark can be read
was rejected too: none of the input methods examined for #239 does that,
and input would stop while another app leaves secure input on.
[#285](https://github.com/nissy/Titiq/issues/285) is a proposed improvement
that would shorten the time this applies by treating only the current app's
secure input as protection.

**Known limitation (decided 2026-12-20, #401).** For a mark whose start
was never proven, an app that ended the mark but still reports it gets the
displayed text a second time, and Delete then removes only its last
character. An app's own edit of the same length is overwritten as above.
Nothing beyond what the key itself would replace is lost.

While protection is on, the range alone cannot reveal a change of text
with the same start and length. A client reporting the cursor as the start
of the mark may also prevent a match. See `FailedReplayDoesNotReinsertAnAlreadyProtectedMark`,
`FailedReplayKeepsOrphanedMarkThroughTheNextKey`,
`FailedReplayKeepsInterruptedMarksInTwoFields`,
`FailedReplayDoesNotMoveAnUnreportedCaretBackToTheMark`,
`FailedReplayLeavesANewerEditDuringMarkLookupAlone` and
`FailedReplayFinishesTheMarkOnceBeforeOtherActions` in the
[Mac controller tests](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm).

### Candidate pins and incognito mode

A pin belongs to a single reading. Either the setting or the input source
can turn on incognito mode. `ConversionRequest::IsIncognitoMode` combines
them. A conversion also respects its per-call override via `incognito_mode()`.
The Mac settings panel changes Config. The tests also set Request directly.

Status of this table: Current. The rows are confirmed by the tests named; no agreement is recorded for them yet. The real application is re-checked in [#139](https://github.com/nissy/Titiq/issues/139).

| State and operation | Expected result in both input modes | Regression tests |
| --- | --- | --- |
| Start a conversion | A matching single-segment pin leads and protects the entire spelling from automatic correction, including any suffix after a dictionary or history word ([#439](https://github.com/nissy/Titiq/issues/439)). In incognito mode ignore the pin, even if that word happens to lead. Hide the marker and pin actions. | [PinProtectsSuffixEvenWithDictionaryOrHistory](../src/engine/pin_privacy_test.cc), [IgnoresStoredPinsWhenEitherPrivacyFlagIsSet](../src/engine/pin_privacy_test.cc) |
| Pin or unpin from an open list | Check privacy again when handling the command. In incognito mode leave the file and visible selection alone. Refresh markers on the next output. Normal pinning moves the word to the top, unpinning lets the next conversion determine the order. | [PinAndUnpinUsePrivacyAtCommandTime](../src/session/pin_privacy_test.cc) |
| Change privacy during a live check or after deletion | Evaluate the final settings at the next input. Recompute only the unseen conversion. Continue typing or commit from the visible text. Navigation can use the new ranking. | `EnterKeepsShownTextAndPendingPinsStayHidden`, `PendingConsonantExtendsTheDisplayBeforeTheSwitch`, `PrivacyMovesBetweenSourcesBeforeRedraw` |
| Change privacy while Space waits with live conversion off | Keep the conversion request. Finish it under the new settings without waiting for the earlier correction. | `PendingSpaceSurvivesPrivacyChangeWithoutLiveConversion` |

When incognito mode ends, an unseen conversion can use the pin again
(\`ReturningToNormalRestoresPinsOnUnseenConversion\`). Ctrl+Delete during a
live check ends it and shows the current conversion. Enter commits that
same text (\`CancelCheckUsesCurrentRankingThenCommitsThatText\`).

### When an input source says not to save

`Context.is_private_input` is separate from the user's learning preference
and incognito mode. An explicit `true` from the host allows normal conversion
and reads existing personalization, but neither adds nor removes learning.
An omitted value does not lift the last declaration in the session. An
explicit `false` applies to the next new edit; the already marked text,
including the remainder after a partial commit, keeps its restriction.
A delayed callback or status query does not change the declaration.
A password field is different: it is seen when the command is sent, not
copied from an earlier one. Any command that arrives with one protects the
edit from then until it is committed: a key, the rest of a delayed key
binding, the callback of an AI correction or a status query. Secure Event
Input is a state of the whole Mac. If another application enables it after
the keys were typed, the word being typed in an ordinary field is not learned
either and shows no external dictionary entry. The next new edit is ordinary
again once Secure Event Input is off.
The Client can resend the last explicit host restriction when the IPC
session is replaced, without replaying a commit. A context reset ends the
edit, not the declaration. An identified owner change retires the old
declaration. The host must declare policy for the new owner; the Client
does not infer an external declaration from incognito or a reply. If a
non-replayable operation restricted the old edit and its protection cannot
be reproduced, matching marked text alone is not enough to restore it.

Status of this table: the rows follow [#175](https://github.com/nissy/Titiq/issues/175) and [#167](https://github.com/nissy/Titiq/issues/167), adopted in the [#150 scope decision](https://github.com/nissy/Titiq/issues/150#issuecomment-7703243101) (Keep), and are confirmed by the tests named (Current). The real application is re-checked in [#139](https://github.com/nissy/Titiq/issues/139).

| State and operation | Expected result in both live modes | Regression tests |
| --- | --- | --- |
| Ordinary Enter / focus loss without a host restriction | Enter follows the learning preference. On focus loss, `SUBMIT` suppresses prediction and segment history updates. It can still record an explicit rejection of a correction or withdraw that rejection ([#167](https://github.com/nissy/Titiq/issues/167)). Leaving without turning the correction back records no rejection (Keep, [#167](https://github.com/nissy/Titiq/issues/167#issuecomment-7699274063)). Leaving in the real application and keeping the record after a restart are not checked yet ([#139](https://github.com/nissy/Titiq/issues/139)). | [ExternalNoLearningGovernsEachStoreAtCommitTime](../src/session/session_test.cc) |
| Host restricts learning at the start, during selection, or on Enter / `SUBMIT` | Commit what the user saw. Do not change prediction or segment learning, or save or remove a correction rejection. The same applies when the commit callback omits the declaration. | [ExternalNoLearningGovernsEachStoreAtCommitTime](../src/session/session_test.cc), [PrivateCommitKeepsBothStoresUnchangedOnDisk](../src/session/external_persistence_test.cc) |
| The flag is omitted or a delayed callback carries an older value | The restriction stays in effect. An explicit release permits learning from the next new edit, not from either part of the previous one. Do not learn a prediction link from that previous private text. | [ExternalNoLearningFollowsTheUncommittedRemainder](../src/session/session_test.cc), [MissingAndStaleDeclarationsDoNotReopenLearning](../src/session/external_persistence_test.cc), [ANewPublicWordDoesNotLinkToAPrecedingPrivateWord](../src/session/external_persistence_test.cc) |
| Undo while saving is restricted | Restore the editable text if it is still eligible for Undo. Do not change either learning store, including records from an earlier ordinary commit. | [PrivateUndoChangesTextWithoutRevertingPublicLearning](../src/session/external_persistence_test.cc) |
| Reconnect after a commit or reset for the same owner | Pass the last explicit declaration to the new session. Do not replay the commit, use a private result as the next public edit's preceding text, or assume a server reply is a declaration. A known change of owner drops the old declaration. | [ReconnectRestoresTheHostDeclarationWithoutReplayingACommit](../src/client/client_test.cc), [SameOwnerResetKeepsPrivatePolicyUntilTheOwnerChanges](../src/session/client_reconnect_test.cc), [ReplayingACompletePrivateEditKeepsItsPolicy](../src/session/client_reconnect_test.cc) |
| Reconnect to a marked edit whose restriction was not captured by the replay | Decline the restoration without sending the next commit. Do not start using the old reading as new public input. | [ReplayWithoutTheEditsPrivatePolicyCannotCommit](../src/session/client_reconnect_test.cc) |
| Predict or convert while an earlier ordinary Undo has delayed learning changes | Read the existing candidates. Do not run the deferred predictor or segment-history writes from the protected input. | [PartialRevert](../src/prediction/user_history_predictor_test.cc), [CheckConversionKeepsPendingRevert](../src/rewriter/user_segment_history_rewriter_test.cc), [ProtectedOperationsKeepTheWaitingUndo](../src/session/session_test.cc) |
| Any operation that converts or predicts again: a segment's length, the kind of characters before a conversion or on a chosen prediction, Tab on live conversion, the end of the predictions ([#483](https://github.com/nissy/Titiq/issues/483)) | Send the context of the edit, with its protection and preceding text, as Space does. Under protection, show no external dictionary entry and keep nothing for other fields. | [EveryOperationSendsTheContextOfTheEdit](../src/session/session_test.cc), [ProtectedReadingIsNotOfferedAsACorrection](../src/session/session_test.cc), [ProtectedInputShowsNoEntryAfterAnyOperation](../src/session/external_dictionary_session_handler_e2e_test.cc) |
| A callback or status query arrives with a password field during an ordinary edit, such as the rest of a delayed key binding | Protect the edit from then until the commit. An old declaration in the callback does not change the edit. The test covers the delayed binding. | [PasswordDuringADelayedSequenceProtectsTheEdit](../src/session/session_test.cc) |
| The field ends (reset, moved caret, closed session) under protection or incognito while an ordinary Undo has delayed segment changes | Write nothing. Complete the undo, with no text left, before the next conversion or commit that may write, in any field. | [FieldEndUnderProtectionWaitsToUndoLearning](../src/session/session_test.cc), [EndUnderProtectionWaitsForAnyWrite](../src/rewriter/user_segment_history_rewriter_test.cc) |
| Password field, or incognito from the request or settings | Password input still does not acquire surrounding text or use Zenz. Incognito also suppresses reads of personalization. Neither is treated as an ordinary field exit. | [ExternalNoLearningGovernsEachStoreAtCommitTime](../src/session/session_test.cc), [PinAndUnpinUsePrivacyAtCommandTime](../src/session/pin_privacy_test.cc) |

The regression tests supply the declaration through the session protocol.
The standard macOS input path has not been observed supplying this flag;
Secure Event Input is covered by its separate password-field mechanism.

A page can replace the value of an active field while the IME is still
composing. The IME can receive the same request to finish as when the
user moves to the next field. In both cases the rule for ordinary
`SUBMIT` above applies, even after a candidate selection. A repeat must
produce no second result. [WebFocusSubmitKeepsBothHistoriesReadOnly](../src/session/session_test.cc)
checks the prediction store and the selected candidate’s segment history
against an explicit Enter in both live modes. See the
[Safari observations](titiq_vm.md#safari-and-learning) for [#306](https://github.com/nissy/Titiq/issues/306).

### Following one operation

- **Choose the policy.** In [session.cc](../src/session/session.cc),
  `CommandPolicy::For` sends candidate notifications to
  `ExecuteCandidateCommand`. It uses the action's outcome, not the protocol's
  `consumed` flag. Only an accepted action interrupts a pending operation.
  `OutputUnappliedAction` returns the visible state for rejected candidate
  actions or stale callbacks without publishing an edit or replacing a
  callback. `GetLiveTextUse` classifies conversion keys.
  `PrepareLiveText` applies the shared rules. A click identifies a row
  already visible, while navigation needs the conversion to be ready.
  With live conversion off, a physical key after Space resolves the pending
  conversion before key lookup. A click addresses the list still on screen.
- **Validate the choice.** The composer owns the reading. The converter owns
  selected spellings and boundaries. `PassiveSuggestionSnapshot` keeps the
  displayed list with its converter. `HasUsableLiveSuggestion` applies the
  same eligibility rule to drawing, acting and carrying a list into an edit.
  A setting transition that hides the list retires it; redraw does not
  change its ownership. `LiveSuggestionForAction` validates the list
  before `RefreshSuggestionInput` brings in current settings, including
  privacy and key bindings. `SubmitSuggestion` evaluates a single attempt and
  replaces the active edit only on success. `AcceptCandidateSelection` ends the
  old check after the selection or suggestion submission is established.
- **Resolve the check.** `BeginZenzCheck` assigns a generation. A live check
  can start verification on its first callback or on a forcing key before its
  display budget expires. Explicit conversion supplies
  a conversion immediately, including Space during a selection edit. `AdvancePendingZenzLiveCorrection` consumes a
  ready answer before checking for timeout. A callback waits up to 10 ms.
  `CurrentZenzCheckDeadline` is shared by callback and key. It uses 80 ms for
  Space and, for a live check, the earlier 300 ms limit of the held display
  and running request. A delete-only hold has no active deadline.
  `CancelPendingZenzLiveCorrection` invalidates the generation.
  Taking a live fix (`ShowZenzLiveFix`) moves what the fix shown needs into
  `ZenzLiveShown` and drops the check at once, with its prompt, which may hold
  the text before the cursor. No request of the check is still out, so the
  generation is not advanced. A late callback of that check finds no check
  and changes nothing (`TakingALiveFixDropsItsCheck`, #338). What stays, the
  fix's reading and text and Zenz's changes, is only what the display, the
  commit and a turn-down need, until the fix is no longer shown.
- **One live correction state.** `zenz_live_` holds a check, the fix it took,
  or neither, never both (#354). `ZenzCheck()` gives the check and
  `VisibleZenzFix()` the fix while the live text is still the one it fixed
  (the same reading and Mozc's text: a safety re-check). Held displays,
  presentations kept for the next edit and `live_text_until_redraw_` live
  apart, as their lifetimes differ.

  | State | Event | Next |
  |---|---|---|
  | none | an edit makes live text | live check (`StartLiveConversion`) |
  | none | Space with live conversion off, reconversion | Space's check (a reconversion waits for it within its command) |
  | check | Zenz's fix taken (`ShowZenzLiveFix`) | fix; the generation is not advanced |
  | check | no fix, timeout, an edit | none (an edit may start a new check) |
  | check | a callback of another generation | unchanged |
  | live check | secret mode or a password field | none |
  | Space's check | secret mode | Space's check with only its conversion request (`ConversionRequestOnly`): the prompt, which may hold the text before the cursor, and the sentences go at once |
  | Space's check | a password field | none |
  | fix | typing | none, then a new check while the display is held |
  | fix | deleting | none; the display is held without a check |
  | fix | Space or ↓, Mozc writes it | none (the conversion) |
  | fix | Space or ↓, Mozc cannot write it | fix, kept: the next Space or ↓ opens Mozc's list |
  | fix | Ctrl+Delete | none (`zenz_rejection_reverted_`) |
  | fix | Ctrl+Z | none (`zenz_fix_put_aside_` while a text without it is shown); the end of the round brings the fix back |
  | fix | commit | none |
  | fix | a password field | none; the text on screen is kept for the operation's commit |
  | fix | secret mode | fix |
  | any | Zenz or live conversion turned off, end of input | none (`ClearZenzLiveCorrectionState`) |

  `PrepareReadingEdit` ends a fix before an edit, and `StartLiveConversion`
  again before a check starts. `CancelPendingZenzLiveCorrection` ends only a
  check, and `ClearZenzLiveCorrectionState` both.
- **Publish once.** `FillLiveDisplay` displays the adopted view and its
  validated suggestion list without moving the selection, taking a one-shot
  commit/config result, or scheduling work. `FinishInput` preserves a held display when needed and
  supplies a settled result only when the operation supplied no text or list.
  `RememberLiveTextUntilRedraw` keeps one copy of the text still on screen
  after an internal change. A commit consumes it. `UpdateLiveTextAfterOutput`
  releases it on replacement, an edited reading or the end of composition.

## Where to change behaviour

Start in [session.cc](../src/session/session.cc).

- **Live start.** `CheckLiveConversionStart` checks eligibility for edits and
  display. Its callers handle pending corrections and the display after deletion.
- **Key dispatch.** Check the [keymaps](../src/data/keymap/) first.
  `SendKeyCompositionState` handles B/C. In D–F, `ResolveConversionBinding`
  resolves the binding before waiting for a live correction. `SendKeyConversionState` calls
  `ConversionBinding::LiveAction` on the live text after the wait.
- **First list.** `Session::Convert` decides whether the first conversion
  opens the list (live conversion, or `show_candidate_window_on_initial_conversion`)
  and passes the same value to `MaybeStartZenzVerifyOnSpace`. On live text,
  `OpenListOnShownText` opens the list on the displayed text and makes a
  shown correction the conversion. See `InitialConversionOptionCanBeDisabled`
  and `ZenzLiveSpaceOrDownKeepsTheFixShown`.
- **Another text of the reading.** `Session::RetryConversion` prepares the
  converted text and `ShowNextRetry` shows the next one of `retry_round_`,
  which holds the original and every text of the round.
  Every member of `Session` is in one of the lists `kRetryRestored`,
  `kRetryRestoredInPart` and `kRetryLeftAlone` in
  [session.h](../src/session/session.h), which say what comes back.
  `EndRetryRoundIfChanged` compares what is shown after each operation.
  `ProposeRetries` ([retry_conversion.cc](../src/session/retry_conversion.cc))
  makes and orders the texts and holds no state. The converter tells which
  words are the user's (`EngineConverter::GetRetrySegments`).
- **Correction acceptance.** `CheckZenzFix` decides whether a checked
  correction may replace the text: the privacy of the reading and of the
  text, words the user chose (each stays in its place), the typing and
  spelling corrections shown (each keeps its surface) and English kept as a
  candidate only. For a live correction, `PrepareLiveChoiceForLearning`
  checks for an explicit live choice. For an ordinary commit, the converter
  rechecks the selected reading and surface before recording a replacement.
  A prediction can still be committed and undone when its boundaries cannot
  be verified for [segment history](titiq_architecture.md#予測の確定と通常文節の照合).
- **Uppercase romaji ([#419](https://github.com/nissy/Titiq/issues/419)).**
  In both live and Space conversion, keep the Japanese word if the proposed
  replacement is its reading written in uppercase romaji. For example,
  成果の stays 成果の and イケア stays イケア. Compare the content word's
  reading, so both seika and seica work. The check ends on the last accepted
  sentence. This leaves the ordinary candidates, user choices and learned
  spellings available, and records no rejection on the user's behalf.
  See `WouldRomanizeJapanese` and the two `zenz_keep_japanese` editor tests.
- **Dictionary spellings during AI checks.** In live and Space conversion,
  for short readings without context, or when the proposed token leads by
  less than 3 log-probability units (about 20:1), compare the current
  sentence with exact dictionary entries
  for the entire hiragana reading. Keep a spelling of two or more kanji if
  it is the only eligible spelling and no competing or excluded entry is
  present. This includes words assembled across segments, such as 双務的.
  For a common noun with hiragana between two kanji, keep the spelling when
  the proposal starts replacing the last kanji with hiragana (乾き物 → 乾きもの).
  Recheck on further input so that 総務的な仕事 remains possible. The guard
  leaves candidate selection and replay alone. See `KeepsDictionarySpelling`
  and the `zenz_adjacent_compound` editor tests.
- **Compound nouns in live and Space conversion.** For an automatic
  correction that splits a single noun into multiple kanji words over
  exactly the same reading, compare both paths with the proposed neighbours
  on either side. Keep the last accepted conversion if the intact kanji
  noun has lower dictionary and connection cost (監理銘柄 vs 管理 + 銘柄).
  For non-geographic nouns both ends must have content noun tags. For a place name
  the ending must be preserved and tagged as a geographic suffix on at
  least one path (いりなか駅 vs 入中 + 駅). This check does not veto a
  correction into a phrase with kana, such as 秋田市 to 飽きたし. See
  `ReplacesPreferredWord`, `zenz_compound_live`, `zenz_place_space` and
  `zenz_split_correction`.
  A general noun beginning with a kanji numeral (一強他弱) also qualifies
  if the proposed split retains the same leading numeral as a separate word.
  Numeric prefixes written with digits and standalone numbers stay exempt.
- **One-character katakana proposals.** The same cost comparison applies
  to a single katakana noun spelling out the reading of a kanji. It covers
  a noun prefix split from an unchanged stem (未入力 → ミ + 入力), and a
  one-character common noun at the start of the lattice before a particle
  and an adverb or conjugating word (背がずいぶん高い → セがずいぶん高い).
  The check runs on an AI proposal, not when replaying a selected candidate.
  See `zenz_keep_particle_live` and `zenz_keep_prefix_space`.
- **Calendar boundaries.** For a single free conversion without history or
  manual resizing, an independent date competing with a noun prefix gets a
  small preference when a common noun ending in び (日) completes the
  reading, optionally before punctuation. The following noun must have the
  common noun tag on both its left and right sides. A different user entry
  or cheaper noun for the same span prevents this preference. An AI suggestion that crosses
  this boundary and leaves a more costly split with an isolated 日
  (今日 | 給料日 → 供給量 | 日) is declined during the suggestion check.
  Typing further recalculates the boundary (供給量 | 微増). See
  `calendar_boundary_live`, `calendar_boundary_space` and
  `zenz_calendar_boundary_space`.
- **Kanji words in a check.** The conversions of a check take a
  `SurfacePrefixConstraint`. For a reading of eight characters or fewer
  without preceding text, `keep_kanji_words` makes `ImmutableConverter`
  refuse a path that puts kana inside a word of two or more kanji on Mozc's
  own best path (a number with its counter is not such a word). Changing `CheckZenzFix` alone does not change this.
- **Standalone predicates.** On the first automatic check of a short
  reading, require explicit empty values for both the general and scorer
  preceding text. Clearing private history leaves only the general field
  present. When both are explicitly empty, keep a dictionary predicate
  such as 夜が明ける if forcing a katakana prefix splits it into
  a general noun and a differently spelled predicate of the same inflection
  at a higher total path cost. The checked text must match the original
  path, with no competing kanji spelling for the same predicate. Only
  unchanged kana function words may follow. This does not apply to manual
  choices, replays, corrected readings, protected words, omitted context
  or a fallback to an empty commit history. See
  `zenz_keep_conjugated_live` and `zenz_keep_conjugated_space`.
- **Typing.** `InsertCharacter` gives `TryCandidateShortcut` the first
  chance to use a number in a conversion list. `CanContinueConversion`
  decides whether to resume the choice. Shifted letters can start a new
  word. Direct punctuation commits the visible spelling with its suffix.
  See `TabAndNumberInConversionList` and `TypingAfterConversionByState`.
- **Editing.** `InsertReadingCharacter` and `DeleteReadingCharacter`
  call `PrepareReadingEdit` before changing the reading. It takes the
  prefix the client saw and cancels the old check. `OutputEditedReading`
  starts a new conversion or shows the reading and drops the old prefix.
  With live conversion off, a completed conversion commits before the
  next word. [EngineConverter](../src/engine/engine_converter.cc) owns
  manual choices and boundaries in `RememberLiveEdit` and `RestoreLiveEdits`.
- **Waiting for a reply.** `StartLiveConversion` retains the preedit for
  redraw and the whole segments that can be reused on the next edit.
  [ResolvePendingPrefix](../src/session/live_conversion_presentation.cc)
  first tries the visible text, then its proven segments. It can recover
  boundaries from the converter only when none survive. A query, raw input
  and spelling can have different lengths, and typing a vowel can replace
  a trailing consonant. [Boundary tests](../src/session/live_conversion_presentation_test.cc)
  cover this distinction and the annotations. The session still owns the
  cursor, the transient suffix and when to start a check. Deletion holds
  the display without starting one.
- **Clicks.** `ResolveCandidateOwner` checks the list, ID and displayed text
  before either selection or submission. The converter resolves IDs within
  its own list. Only a successful click can replace the live conversion.
- **Commit.** Callers choose the text, learning target and undo record.
  `ShownLiveConversionText` captures the displayed spelling and reading.
  `CommitDisplayedCorrection` and `MaybeCommitLivePunctuation` use
  `PrepareLiveChoiceForLearning` to distinguish a manual choice from a fix.
  `CommitStringDirectly` keeps the Undo entry, the direct commit and the
  result that Undo measures together. `FinishCommit` updates the session and
  output for full, prefix and direct commits. In the removed [Objective-C++ controller](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm),
  `ReportsMarkAtEnd` identifies a possible caret report
  at commit and undo. A mark that moves to another span cannot authorize
  undo. A previously verified caret can lie inside the expanded reading.
  Recheck its original span at recommit (`RecommitUsesTheVerifiedSpanAtAnInteriorCaret`).
  `invokeUndo` reads a snapshot with `PREPARE_UNDO`.
  Use the verified document range for reading and replacement. A mark
  expanded at the old caret can still identify the new edit in TextEdit
  (`UndoWithMarkAtOldCaretKeepsTextOnNextKey`).
  Skip the preview when the field cannot report a length covering the
  commit. Verify the change in UTF-16 units before accepting the preview. If the field inserted the entire
  preview at the caret instead of replacing the commit, decline Undo.
  Remove only that extra mark, after verifying its range and selection,
  document length, and the original spelling around it in the same
  unprotected field. A matching word next door is insufficient evidence.
  If the length becomes unavailable, neither approve nor delete the preview
  (`UndoMustNotInsertBetweenIdenticalNeighbors`,
  `UndoMustNotInsertAtTheStartOfTheCommit`, #468).
  Only an accepted edit sends `UNDO` with the same ID. Abandoning the
  preview needs no reset. See [Undo.swift](../src/mac/swift_input/Undo.swift)
  for the Swift preview and approval path. Other clients can still send `UNDO` directly.
