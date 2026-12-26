<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# 取り除いた旧の入力の試験と Swift の対応

[#226](https://github.com/nissy/Titiq/issues/226) で、作り直す前の Mac の入力（Objective-C++）と、その試験 210 本を今の版から取り除いた。
試験は、Git の版 `1750b5873` を元に Swift の試験へ移していく。この表でその進みを追い、1 本移すごとに行を直す。

分類のために旧の試験を流してはいない。「根拠」の列に、何を見て分けたかを書く。

- コード: 旧試験と Swift の試験のコードを読み比べた。
- 対応表: [試験対応表](titiq_swift_port.md)の記録による。コードは読み直していない。
- 名前だけ: 名前の一致だけを見た。

## 旧の試験を読む・動かす

```sh
git show 1750b5873:src/mac/mozc_imk_input_controller_test.mm
git worktree add ../titiq-old-input 1750b5873
cd ../titiq-old-input/src
bazelisk test --config=oss_macos -c opt //mac:mozc_imk_input_controller_test --test_filter='*試験の名前' --test_output=all
```

最後の命令は、旧の動きを確かめたいときに使う。`1750b5873` の作業ツリーだけで流し、旧のファイルを今の版へ戻さない。

## 分類

| 分類 | 本数 | 意味 |
| --- | --- | --- |
| ① | 150 | 同じ条件の Swift の試験がある。残る点を実アプリで確かめるもの、期待値を決定で変えたものを含む |
| ② | 47 | Swift のコードに守りがある見込みだが、同じ入力の試験がないか、一部だけ。移す |
| ②済 | 6 | 枝 `claude/226-swift-guards` で移した。その枝が main に入るまでは、この版に試験はない |
| ③ | 0 | Swift に守りがない見込み。直しが要る。確かめた範囲では、②済の 3 本のほかに見つかっていない。②を移して落ちたら、ここへ移す |
| ④ | 4 | 旧の作りだけの試験で、Swift に当てはまらない |
| 未照合 | 3 | 名前だけを見た。中身は比べていない |

## 移す組

同じ根の試験を 1 組にまとめ、表の行ごとに移す。

| 組 | 本数 | 内容 | 移す先 |
| --- | --- | --- | --- |
| A | 2 | Chrome に戻る・応答の失敗 | [TextAfterMarkTests.swift](../src/mac/swift_input/tests/TextAfterMarkTests.swift) |
| B | 4 | 部分確定の許可 | [CombinedCommitTests.swift](../src/mac/swift_input/tests/CombinedCommitTests.swift) |
| C | 3 | 後半を書く前後のキー | [RemainderTests.swift](../src/mac/swift_input/tests/RemainderTests.swift)、[SplitCommitTests.swift](../src/mac/swift_input/tests/SplitCommitTests.swift) |
| D | 3 | 取り消しの照合 | [UndoPreviewTests.swift](../src/mac/swift_input/tests/UndoPreviewTests.swift)、[UndoSafetyTests.swift](../src/mac/swift_input/tests/UndoSafetyTests.swift) |
| E | 2 | 前の文と保護 | [ContextQueryTests.swift](../src/mac/swift_input/tests/ContextQueryTests.swift)、[PrecedingTextTests.swift](../src/mac/swift_input/tests/PrecedingTextTests.swift) |
| F | 13 | 候補の窓を出す・消す | [RendererBridge_test.mm](../src/mac/swift_input/tests/RendererBridge_test.mm) |
| G | 9 | 候補の窓の位置と向き | [RendererBridge_test.mm](../src/mac/swift_input/tests/RendererBridge_test.mm) |
| H | 6 | 単語登録と外部ツール | [ToolActions_test.mm](../src/mac/swift_input/tests/ToolActions_test.mm)、[ToolAndDisplayTests.swift](../src/mac/swift_input/tests/ToolAndDisplayTests.swift) |
| I | 5 | モードの表示・送る値・遅れた操作 | [CandidateActionTests.swift](../src/mac/swift_input/tests/CandidateActionTests.swift)、[ModeSwitchTests.swift](../src/mac/swift_input/tests/ModeSwitchTests.swift)、[MozcBridge_test.mm](../src/mac/swift_input/tests/MozcBridge_test.mm)、[RecoveryReentryTests.swift](../src/mac/swift_input/tests/RecoveryReentryTests.swift) |

順は、本文と保護に関わる A〜E、候補の窓の F と G、残りの H と I。
F と G は、描画を差し替えられる[描画の橋渡しの試験](../src/mac/swift_input/tests/RendererBridge_test.mm)があるので、実アプリを待たずに移せる見込み。
対応表の「描画を差し替えられない」という記録は、この試験ができる前のもの。

## 全 210 本

「行」は `1750b5873` の旧の試験のファイルの行。

| 行 | 旧試験 | 分類 | Swift 側の試験、または移す組と残る条件 | 根拠 |
| --- | --- | --- | --- | --- |
| 753 | [UpdateComposedString](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L753) | ① | `emptyThenMixedAnnotationsUseTheDisplayedRanges` | 対応表 |
| 790 | [ExplicitConversionPreservesFocusedClauseCursor](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L790) | ① | `focusedClauseUsesTheCurrentReplyRatherThanThePreference` | 対応表 |
| 820 | [LiveConversionUsesUnfocusedTextAndUnspecifiedSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L820) | ① | `focusedClauseUsesTheCurrentReplyRatherThanThePreference` | 対応表 |
| 853 | [ProcessOutputAppliesLiveConversionPresentation](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L853) | ① | `liveOutputThenCompositionRestoresTheSpecifiedSelection`、`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 875 | [CompositionConvertsCodePointCursorToUtf16](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L875) | ① | `focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 889 | [LiveConversionUsesDisplayedValueWithoutClauseFocus](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L889) | ① | `liveSelectionDoesNotRequireReadingAndDisplayLengthsToAgree`、`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 911 | [ExplicitCompositionRestoresSpecifiedSelectionAfterLiveConversion](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L911) | ① | `liveOutputThenCompositionRestoresTheSpecifiedSelection`、`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 970 | [EditingRoutesKeepTheSameActiveEditChecks](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L970) | ① | `everyRouteKeepsTheSameChecksDuringItsSend`、`candidateSegmentCommitKeepsTheRest` | 対応表 |
| 1146 | [CandidateFocusRejectsDelayedRendererActions](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1146) | ② | I: 別のコントローラー、元の欄に戻る経路 | 対応表 |
| 1341 | [ReturningToAnEndedMarkCannotSubmitTheOldEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1341) | ① | `returningToAnEndedMarkCannotCommitTheOldEdit` | 対応表 |
| 1449 | [SameFieldEndedMarkDoesNotReplaceCurrentSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1449) | ① | `endedMarkUsesOnlyTheNewSelection` | 対応表 |
| 1571 | [SameFieldCommitChecksTheMarkAgainAfterTheReply](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1571) | ① | `enterCommitsOnlyWhileTheMarkLasts` | 対応表 |
| 1628 | [SameFieldEndedMarkDoesNotRedrawCandidates](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1628) | ② | F: 描画の途中で下線が終わったら隠す | 対応表 |
| 1668 | [ReturningWithAMarkResumesOnlyTheSameReading](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1668) | ① | `protectedReturnEndsOnlyTheOriginalMark` | 対応表 |
| 1779 | [ReturningToChromeLeavesTheTextAfterTheWordAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1779) | ② | A: 後ろに文がある語で、戻ったあとの確定要求とモードの切り替え（文字と Return は `aWordFinishedMeanwhileStandsOnce` にある） | コード |
| 1839 | [FailedReplayInChromeKeepsTheWordAndTheTextAfterIt](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1839) | ② | A: 復元に失敗した応答での Return と確定要求。長さの照会中に始まる新しい語 | コード |
| 1888 | [ReturningToChromeWithAnOldPlaceWritesNothing](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1888) | ②済 | 枝 `claude/226-swift-guards`: `aRequestAtAnOldPlaceWritesNothing`（ReturnToMarkTests）。守りも足した | 対応表 |
| 1912 | [ReturningToChromeBeforeTheSameLettersGoesOn](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1912) | ① | `aWordFinishedMeanwhileStandsOnce`（TextAfterMarkTests）。旧は同じ語を続け、Swift は次の語を始める | コード |
| 1930 | [ReturningToASeparateSelectionRequiresAnExplicitTarget](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1930) | ① | `returningToASeparateSelectionRequiresAnExplicitTarget`（SeparateSelectionTests.swift） | 対応表 |
| 2034 | [ProtectedReturnCannotReplaceAnUnverifiableMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2034) | ① | `protectedReturnCannotReplaceAnUnverifiableMark`（InterruptedProtectionTests.swift） | 対応表 |
| 2060 | [RepeatedActivationDuringReturnKeepsTheCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2060) | ① | `repeatedActivationDuringReturnKeepsTheCommit`（ProofHostTests.swift） | 対応表 |
| 2084 | [CandidateFocusKeepsTheNewCallbackDuringModeChange](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2084) | ④ | モードの変更中に表示を挟まず、割り込む所がない。予約の無効は `switchingFieldsInvalidatesTheResume` | 対応表 |
| 2124 | [IgnoredCorrectionDoesNotRedrawOrReplaceTheTimer](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2124) | ① | `unusedReplyKeepsThePendingCorrection` | 対応表 |
| 2169 | [CandidateFocusLeavesTheOtherFieldVisible](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2169) | ② | F: 離れた欄が、別の欄の候補を消さない | 対応表 |
| 2224 | [CandidateFocusReturnsAtTheNewPosition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2224) | ② | F: 戻ったときに新しい位置へ出す | 対応表 |
| 2243 | [CorrectionResumesOnlyForTheSameUnfinishedMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2243) | ② | I: 補正の再開の 15 経路のうち残り | 対応表 |
| 2395 | [CandidateFocusDoesNotReusePositionAfterFailedQuery](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2395) | ② | F: 欄の出入りで古い位置を忘れる | 対応表 |
| 2415 | [CandidateFocusUsesHostLineWhenBaselineIsMissing](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2415) | ② | G: 基準線の答えがないときの座標 | 対応表 |
| 2426 | [CandidateFocusReusesControllerForAnotherClient](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2426) | ② | F: 位置の照会中に別の欄へ移る | 対応表 |
| 2459 | [CandidateFocusNewerUpdateDuringSetMarkedTextWins](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2459) | ① | `nestedKeyOwnsTheVisibleCandidatePage` | 対応表 |
| 2476 | [CandidateFocusCannotRestoreAnUnsentEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2476) | ① | `activationRestoresOnlyThePageForTheVisibleMark` | 対応表 |
| 2493 | [CandidateFocusCannotRestoreReplacedText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2493) | ① | `activationRestoresOnlyThePageForTheVisibleMark` | 対応表 |
| 2516 | [CandidateFocusChangesDuringPositionRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2516) | ② | F: 位置の照会中に離れる・差し替わる・消える | 対応表 |
| 2547 | [ClearCandidates](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2547) | ② | F: 消す指示を 1 回送る | 対応表 |
| 2554 | [UpdateCandidates](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2554) | ② | F: 空の更新、位置の再利用、照会と描画の回数 | 対応表 |
| 2614 | [SuppressUnfocusedSuggestionOutsideLiveConversionOutput](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2614) | ② | F: ライブ変換の応答でない、選んでいない予測を出さない | 対応表 |
| 2638 | [PreLiveReadingKeepsRendererVisibleWhileSuggestionIsSuppressed](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2638) | ② | F: 予測を出さない間も読みを残す | 対応表 |
| 2681 | [ShowFocusedConversionCandidateWindowWhileLiveConversionEnabled](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2681) | ② | F: 選んだ変換候補の描画 | 対応表 |
| 2705 | [TabShowsPredictionCandidateWindowDuringLiveConversion](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2705) | ② | F: Tab のあとの予測の描画 | 対応表 |
| 2750 | [DownKeepsFocusedPredictionWindowVisibleDuringLiveConversion](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2750) | ② | F: 下矢印のあとの予測の描画 | 対応表 |
| 2792 | [OnlyActiveCorrectionRequestsWordGeometry](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2792) | ② | G: 補正の印の矩形を問い合わせる条件 | 対応表 |
| 2851 | [UpdateCandidatesForLiveConversionWithoutCandidateWindow](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2851) | ② | G: 位置 0 での矩形の再利用 | 対応表 |
| 2885 | [LiveConversionSuggestionUsesCandidateWindowPosition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2885) | ② | G: 候補とルビの位置を別々に測る | 対応表 |
| 2954 | [LiveConversionRecalculatesRendererPosition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2954) | ② | G: 読みの左端を測り直す | 対応表 |
| 2989 | [VerticalWritingDirectionPropagatesToRendererAndKeyContext](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2989) | ② | G: 縦書きを描画と変換側の両方へ渡す | 対応表 |
| 3043 | [HorizontalWritingDirectionOverridesGeometryHeuristic](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3043) | ② | G: 横書きの答えを矩形の形より優先する | 対応表 |
| 3080 | [MissingWritingDirectionKeepsRendererOrientationUnknown](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3080) | ② | G: 向きの答えがなければ不明のまま | 対応表 |
| 3110 | [OpenLink](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3110) | ② | H: コントローラーを通る呼び出し | 対応表 |
| 3211 | [WordRegisterScopesTheSelectionToOneLaunch](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3211) | ② | H: メニューとキーの両方からの起動、続けて開いたときの持ち越し | 対応表 |
| 3236 | [OnlyTheDisplayedPrefixIsSent](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3236) | ② | H: 長い選択を切る所の結合文字・絵文字。対応表に Swift 側の記載がない | 対応表 |
| 3247 | [UnavailableTextOpensEmpty](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3247) | ① | `wordRegisterOpensEmptyWithoutReadableText` | 対応表 |
| 3259 | [ProtectionStopsFurtherQueries](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3259) | ① | `protectionOpensTheWordRegisterEmpty`、`selectionQueriesStopWhereProtectionStarts` | 対応表 |
| 3295 | [InactiveOrChangedFieldsCannotSupplyAWord](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3295) | ② | H: 離れた欄のメニューから空で開く | 対応表 |
| 3327 | [SwitchModeToDirect](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3327) | ① | `switchingToDirectResolvesTheMarkOnce` | 対応表 |
| 3351 | [SwitchMode](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3351) | ① | `onlyLeavingDirectTurnsOnBeforeChangingMode` | 対応表 |
| 3380 | [SwitchDisplayMode](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3380) | ② | I: `selectInputMode:` の回数と Roman の名前、同じ欄でのアプリの変更 | 対応表 |
| 3398 | [NewPreeditDuringCommitSurvivesTheOldResponse](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3398) | ① | `aKeyNestedInACommitKeepsTheWord` | 対応表 |
| 3542 | [SegmentTextEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3542) | ① | `partialCommit`（TextEditTraceReplay） | コード |
| 3543 | [SegmentControl](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3543) | ① | `partialCommit`（TextEditTraceReplay） | コード |
| 3544 | [ContinueTextEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3544) | ① | `continuingInput`（TextEditTraceReplay） | コード |
| 3545 | [ContinueControl](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3545) | ① | `continuingInput`（TextEditTraceReplay） | コード |
| 3547 | [RestoredWord](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3547) | ① | `restoredWord`（TextEditTraceReplay.swift） | コード |
| 3549 | [ReturnToField](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3549) | ① | `returnToField`（TextEditTraceReplay.swift） | コード |
| 3621 | [IgnoredInsertWithIdenticalReports](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3621) | ① | `ignoredInsertWithIdenticalReports`（TextEditTraceReplay.swift） | コード |
| 3625 | [IgnoredRestoredInsertWithIdenticalReports](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3625) | ① | `ignoredInsertWithIdenticalReports`（TextEditTraceReplay） | コード |
| 3629 | [IgnoredInsertKeepsSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3629) | ① | `ignoredInsertKeepsSelection`（TextEditTraceReplay.swift） | コード |
| 3633 | [IgnoredRestoredInsertKeepsSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3633) | ① | `ignoredInsertKeepsSelection`（TextEditTraceReplay） | コード |
| 3637 | [WritingDirectionFollowsTheRemainingMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3637) | ② | G: 部分確定・ツールの結果のあとの向き | 対応表 |
| 3690 | [ToolResultKeepsItsOriginalEditAcrossClientQueries](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3690) | ② | H: 照会の回数 | 対応表 |
| 3919 | [ToolResultKeepsPrivacyAndNewUndoAcrossClientQueries](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3919) | ② | H: 下線の照会中に保護が始まる場合（クリックの有無） | 対応表 |
| 4071 | [SplitCommitNeedsAnObservedTransitionAndVerifiedDestination](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4071) | ② | B: 書く前から下線の報告がない場合（ほかの 4 つは `transitionAloneDoesNotAuthorizeInsertion` にある） | コード |
| 4129 | [SplitCommitNeverUsesTheMovedSelectionForItsPreedit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4129) | ① | `splitCommitNeverUsesTheMovedSelectionForItsPreedit`（SplitCommitTests.swift） | 対応表 |
| 4182 | [SplitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4182) | ① | `splitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey`（SplitCommitTests.swift） | 対応表 |
| 4260 | [SplitNextKeyChoosesTheCurrentRecoveryRecordOnce](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4260) | ① | `splitNextKeyChoosesTheCurrentRecoveryRecordOnce`（SplitCommitTests.swift）、`switchingFieldsWhileReadingTheSplitMarkRetiresTheKey` | 対応表 |
| 4369 | [UnwrittenNextKeyRechecksTheOldEditAtEachBoundary](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4369) | ② | C: リセットの前と、下線を読んだ直後の変化 | 対応表 |
| 4460 | [SplitCommitUsesTheResultCaretInUtf16](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4460) | ① | `splitCommitUsesTheResultCaretInUtf16`（SplitCommitTests.swift） | 対応表 |
| 4489 | [SplitCommitDoesNotFollowAReusedControllerToAnotherField](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4489) | ① | `splitCommitDoesNotFollowAReusedControllerToAnotherField`（SplitReentryTests.swift） | 対応表 |
| 4528 | [SplitCommitCannotResumeAfterAnotherControllerTakesFocus](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4528) | ① | `splitCommitCannotResumeAfterAnotherControllerTakesFocus`（SplitReentryTests.swift） | 対応表 |
| 4566 | [SplitCommitBlocksReentrantServerRequestsDuringFirstWrite](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4566) | 未照合 | `splitCommitBlocksOthersOnceItsWriteBegins` に名前と規則を変えた（`c6558a3a8`）。中身の差は読んでいない | 名前だけ |
| 4613 | [SplitCommitChecksTheCaretAfterReadingTheLastMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4613) | ① | `splitCommitChecksTheCaretAfterReadingTheLastMark`（SplitCommitTests.swift） | 対応表 |
| 4637 | [SplitCommitBlocksReentrantRequestsWhileMarkingItsRemainder](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4637) | ① | `splitCommitBlocksReentrantRequestsWhileMarkingItsRemainder`（SplitReentryTests.swift） | 対応表 |
| 4689 | [SplitCommitCannotDisableTheNextFreshKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4689) | ① | `splitCommitCannotDisableTheNextFreshKey`（SplitCommitTests.swift） | 対応表 |
| 4768 | [CommitOnlyFinishesTheEditThatRequestedIt](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4768) | ① | `submitAfterInstallingTheMarkFinishesItOnce` | 対応表 |
| 4878 | [NewClientCannotCommitThePreviousClientsComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4878) | ① | `switchingFieldsKeepsTheOfferedMarkWithItsOriginalClient` | 対応表 |
| 5000 | [ActivationCannotOverwriteTheNextFieldsInputPolicy](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5000) | ① | `nestedActivationCannotInstallTheEarlierClientsCapabilities` | 対応表 |
| 5037 | [FirstKeyWaitsForTheNewClientsCapabilities](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5037) | ① | `interruptedPreparationCannotLeakAPreviousField`、`interruptedProtectedFieldCannotReplayThePreviousSpelling` | 対応表 |
| 5069 | [FieldSwitchDoesNotKeepTemporaryAscii](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5069) | ① | `fieldSwitchDoesNotKeepTemporaryASCII`（RecoveryTests.swift）、`switchingDuringTemporaryASCIIUsesTheSelectedMode` | 対応表 |
| 5117 | [SwitchToDirectDistinguishesCancelFromMissingResponse](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5117) | ① | `switchingToDirectResolvesTheMarkOnce` | 対応表 |
| 5134 | [OriginalKeysBelongOnlyToTheCurrentComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5134) | ④ | `originalString:` を Swift は持たない（[#254](https://github.com/nissy/Titiq/issues/254) の決定） | 対応表 |
| 5190 | [OriginalKeysDoNotFollowFocusBeforeMarkingText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5190) | ④ | 打鍵列は同じ理由で持たない。下線と本文は `switchingFieldsKeepsTheOfferedMarkWithItsOriginalClient` | 対応表 |
| 5237 | [ReconvertRejectsPrivacyChangeDuringSelectionRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5237) | ① | `interruptedSelectionReadCannotSendTheOldSelection` | 対応表 |
| 5250 | [ReconvertResultReplacesTheSelectionOnlyOnce](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5250) | ① | `reconvertResultReplacesTheSelectionOnlyOnce`（ReconversionTests.swift） | 対応表 |
| 5267 | [ReplacementRangeIsUsedOnceForTheMarkedText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5267) | ① | `replacementRangeIsUsedOnceForTheMarkedText`（ReconversionTests.swift） | 対応表 |
| 5301 | [ReconvertWithoutTextNeverReplacesAnEarlierSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5301) | ① | `reconvertWithoutTextNeverReplacesAnEarlierSelection`（ReconversionTests.swift） | 対応表 |
| 5321 | [ReconvertChecksTheSelectionAndItsTextAfterTheResponse](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5321) | ① | `reconvertChecksTheSelectionAndItsTextAfterTheResponse`（ReconversionTests.swift） | 対応表 |
| 5349 | [ReconvertResponseCannotReplaceOrResetANewerEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5349) | ① | `reconvertResponseCannotReplaceOrResetANewerEdit`（ReconversionTests.swift） | 対応表 |
| 5379 | [handleConfig](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5379) | ① | `ReadsEverySettingFromOneConfig`、`FieldWithoutDeletionSaysSo`、`UnreadableConfigFails`、`KanaInputFollowsTheSetting` | 対応表 |
| 5400 | [SuppressLiveConversionForDictionaryTools](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5400) | ① | `onlyTheDictionaryToolsSuppressLiveConversion`、`settingsRefreshCarriesTheCurrentFieldCapabilitiesToTheNextKey`、`returningFromDictionaryUsesOrdinarySettingsBeforeAnyModeNotification`、`SuppressionOutlastsRepeatedConfigReads` | 対応表 |
| 5446 | [DoubleTapKanaReconvert](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5446) | ② | I: `defer_reconversion` を付ける所 | 対応表 |
| 5466 | [KanaPairCannotReconvertANewSelectionDuringModeSwitch](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5466) | ④ | モードが変わらないときに表示を挟まず、割り込む所がない。クリックで切れることは `clickStartsANewPairOfKanaPresses` | 対応表 |
| 5481 | [DoubleTapKanaStartsANewPairAfterRestoringText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5481) | ① | `restoringTheSelectionConsumesThePairOnlyOnce` | 対応表 |
| 5562 | [DoubleTapKanaWhileComposingToggles](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5562) | ① | 対応表の本文にある | 対応表 |
| 5594 | [CandidateClickUsesCurrentInputProtection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5594) | ② | I: 送る直前に PASSWORD を付け、前の文を付けない | 対応表 |
| 5609 | [DoubleTapKanaWhileComposingUnderSecureInput](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5609) | ① | `kanaPairsWhileComposingToggleTheScript` | 対応表 |
| 5629 | [ReconvertSendsTheTextBeforeTheSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5629) | ① | `reconversionSendsTheTextBeforeTheSelection` | 対応表 |
| 5647 | [ReconvertDistinguishesNoPrecedingTextFromNoAnswer](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5647) | ① | `reconversionDistinguishesNoTextBeforeFromNoAnswer` | 対応表 |
| 5688 | [ReconvertDoesNotReadTextUnderSecureInput](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5688) | ① | `protectedReconversionReadsOnlyTheSelection`、`protectedExplicitSelectionOnlyReadsItsOwnRange` | 対応表 |
| 5707 | [UndoReplacesOnlyTheCommittedUtf16Range](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5707) | ① | `undoReplacesOnlyTheCommittedUtf16Range`（UndoPreviewTests.swift） | 対応表 |
| 5759 | [UndoRejectsInvalidSelectionBeforeRevertingLearning](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5759) | ① | `undoRejectsInvalidSelectionBeforeRevertingLearning`（UndoSafetyTests.swift） | 対応表 |
| 5774 | [UndoCannotReuseAnIdForAnIdenticalUntaggedCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5774) | ① | `undoCannotReuseAnIdForAnIdenticalUntaggedCommit`（UndoSafetyTests.swift） | 対応表 |
| 5788 | [UndoRequiresTheSameTextAtTheSamePosition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5788) | ② | D: 本文を読む途中の例外 | 対応表 |
| 5806 | [UndoNeverReadsOrReusesSecureText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5806) | ① | `undoNeverReadsOrReusesSecureText`（UndoSafetyTests.swift） | 対応表 |
| 5820 | [UndoDoesNotMatchAnotherClientWithTheSameTextAndCaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5820) | ② | D: 入力元のオブジェクトを欄の番号に結び付ける所（`InputDriver`） | 対応表 |
| 5831 | [UndoChecksTheCaretAndPrivacyAfterReadingText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5831) | ① | `undoChecksTheCaretAndPrivacyAfterReadingText`（UndoSafetyTests.swift） | 対応表 |
| 5870 | [UndoStopsIfTheClientDeactivatesDuringTheRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5870) | ① | `undoStopsIfTheClientDeactivatesDuringTheRead`（UndoSafetyTests.swift） | 対応表 |
| 5881 | [UndoResponseCannotReplaceOrResetANewerCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5881) | ① | `undoResponseCannotReplaceOrResetANewerCommit`（UndoSafetyTests.swift） | 対応表 |
| 5907 | [UndoResponseCannotReplaceOrResetANewerComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5907) | ① | `undoResponseCannotReplaceOrResetANewerComposition`（UndoSafetyTests.swift） | 対応表 |
| 5927 | [UndoDiscardsTheResponseIfOnlyTheInputFieldChanged](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5927) | ① | `undoDiscardsTheResponseIfOnlyTheInputFieldChanged`（UndoSafetyTests.swift） | 対応表 |
| 5951 | [UndoChecksSelectionAgainWhenTheResponseArrives](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5951) | ① | `undoChecksSelectionAgainWhenTheResponseArrives`（UndoSafetyTests.swift） | 対応表 |
| 5971 | [UndoRejectsDeletionOutsideTheLastCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5971) | ① | `undoRejectsDeletionOutsideTheLastCommit`（UndoPreviewTests.swift） | 対応表 |
| 5989 | [DoubleKanaUsesTheSameSpanBeforeAndAfterRecommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5989) | ① | `doubleKanaKeepsTheOriginalSpanAcrossRecommit` | 対応表 |
| 6047 | [RecommitUsesTheVerifiedSpanAtAnInteriorCaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6047) | ① | `recommitUsesTheVerifiedSpanAtAnInteriorCaret`（UndoSpanTests.swift） | 対応表 |
| 6077 | [UndoNeverGuessesBetweenIdenticalSpans](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6077) | ① | `undoNeverGuessesBetweenIdenticalSpans`（UndoSpanTests.swift）、`protectionAtTheMarkReportLeavesIdenticalWordsAlone` | 対応表 |
| 6126 | [UndoWithMarkAtOldCaretKeepsTextOnNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6126) | ① | `undoWithMarkAtOldCaretKeepsTextOnNextKey`（UndoSpanTests.swift） | 対応表 |
| 6155 | [UndoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6155) | ① | `undoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter`（UndoPreviewTests.swift） | 対応表 |
| 6226 | [UndoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6226) | ① | `undoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical`（UndoSpanTests.swift） | 対応表 |
| 6269 | [ReturningToSelectedRestoredWordKeepsTheFirstKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6269) | ① | `returningToSelectedRestoredWordKeepsTheFirstKey`（UndoSpanTests.swift） | 対応表 |
| 6300 | [UndoNeedsTextAndCaretToVerifyAnInferredMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6300) | ① | `undoNeedsTextAndCaretToVerifyAnInferredMark`（UndoSpanTests.swift） | 対応表 |
| 6347 | [UnverifiedRestorationDoesNotCommitOrLearn](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6347) | ① | `unverifiedRestorationDoesNotCommitOrLearn`（RecoveryTests.swift） | 対応表 |
| 6374 | [FirstKeySurvivesWhenTheAppEndsTheRestoredMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6374) | ① | `firstKeySurvivesWhenTheAppEndsTheRestoredMark`（UndoSpanTests.swift） | 対応表 |
| 6415 | [CancellationDuringMarkQuerySupersedesTheKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6415) | ① | `noticeDuringTheRestoredMarkQueryKeepsTheKey` | 対応表 |
| 6440 | [UndoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6440) | ① | `undoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix`（UndoPreviewTests.swift） | 対応表 |
| 6481 | [UndoDoesNotClaimAnIdenticalAdjacentMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6481) | ① | `undoDoesNotClaimAnIdenticalAdjacentMark`（UndoPreviewTests.swift） | 対応表 |
| 6507 | [UndoRequiresTheApplicationToAcceptTheMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6507) | ① | `undoRequiresTheApplicationToAcceptTheMark`（UndoPreviewTests.swift） | 対応表 |
| 6527 | [UndoRequiresTheSameTextInsideTheMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6527) | ① | `undoRequiresTheSameTextInsideTheMark`（UndoPreviewTests.swift） | 対応表 |
| 6550 | [UndoWithAReportedMarkButNoMarkedSubstring](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6550) | ① | `undoWithAReportedMarkButNoMarkedSubstring`（UndoPreviewTests.swift） | 対応表 |
| 6564 | [UndoChecksALongerReadingInASizeLimitedClient](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6564) | ① | `undoChecksALongerReadingInASizeLimitedClient`（UndoSafetyTests.swift） | 対応表 |
| 6577 | [UndoWithCaretMarkAndLongerReadingLeavesSuffixAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6577) | ① | `undoWithCaretMarkAndLongerReadingLeavesSuffixAlone`（UndoPreviewTests.swift） | 対応表 |
| 6597 | [UndoWithoutMarkedRangeDoesNotLeaveAnAmbiguousMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6597) | ① | `undoWithoutMarkedRangeDoesNotLeaveAnAmbiguousMark`（UndoPreviewTests.swift） | 対応表 |
| 6615 | [UndoWithoutMarkedRangeChecksTheCaretForOverlappingText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6615) | ① | `undoWithoutMarkedRangeChecksTheCaretForOverlappingText`（UndoPreviewTests.swift） | 対応表 |
| 6637 | [UndoRestoresOnlyItsOwnMarkOnFailure](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6637) | ① | `undoRestoresOnlyItsOwnMarkOnFailure`（UndoPreviewTests.swift） | 対応表 |
| 6666 | [UndoCannotConfirmOrReplaceANewerEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6666) | ① | `newKeyWhileTheUndoPreviewIsVerifiedKeepsTheWord`、`newKeyWhileUndoIsSentPreservesThePreview` | 対応表 |
| 6698 | [DoubleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6698) | ① | 対応表の本文にある | 対応表 |
| 6702 | [DoubleTapKanaUndoTimeOver](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6702) | ① | 対応表の本文にある | 対応表 |
| 6706 | [SingleAndDoubleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6706) | ① | 対応表の本文にある | 対応表 |
| 6710 | [TripleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6710) | ① | 対応表の本文にある | 対応表 |
| 6714 | [QuadrupleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6714) | ① | 対応表の本文にある | 対応表 |
| 6718 | [DoubleTapEisuCommitRawText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6718) | ① | `doubleEisuRequestsRawTextOnlyOnTheSecondPress` | 対応表 |
| 6729 | [PrecedingContextFollowsTheApplicationAnswer](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6729) | ② | E: 長さ 0 を返すウェブの欄、位置なし、本文より後ろの位置の行 | 対応表 |
| 6815 | [PrecedingContextRejectsAnInactiveFieldBeforeReading](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6815) | ① | `inactiveFieldIsNotRead`、`raisingLongReadIsRetriedShorter` | 対応表 |
| 6828 | [PrecedingContextDropsAHalfCharacterAtTheStart](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6828) | ① | `readStartingInsideACharacterDropsItsHalf`、`raisingLongReadIsRetriedShorter` | 対応表 |
| 6846 | [FailedReplayPreservesTheMarkBeforeTheNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6846) | ① | `failedReplayPreservesTheMarkBeforeTheNextKey`（InterruptedTests.swift） | 対応表 |
| 6875 | [FailedReplayKeepsTextChangedInsideTheApplicationsMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6875) | ① | `failedReplayKeepsTextChangedInsideTheApplicationsMark`（InterruptedMarkTests.swift） | 対応表 |
| 6926 | [FailedReplayFollowsAMarkMovedByTheApplication](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6926) | ① | `failedReplayFollowsAMarkMovedByTheApplication`（InterruptedMarkTests.swift） | 対応表 |
| 6944 | [FailedReplayDoesNotReadPastAnUnknownCaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6944) | ① | `failedReplayDoesNotReadPastAnUnknownCaret`（InterruptedMarkTests.swift） | 対応表 |
| 6964 | [FailedReplayRetriesOnlyTheNewCharacter](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6964) | ① | `failedReplayRetriesOnlyTheNewCharacter`（InterruptedTests.swift） | 対応表 |
| 6979 | [FailedReplayDuringModeSwitchPreservesTheDisplayedText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6979) | ① | `failedReplayDuringModeSwitchPreservesTheDisplayedText`（InterruptedTests.swift） | 対応表 |
| 7008 | [FailedReplayLeavesAChangedSelectionOrCaretAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7008) | ① | `failedReplayLeavesAChangedSelectionOrCaretAlone`（InterruptedMarkTests.swift） | 対応表 |
| 7052 | [FailedReplayDoesNotReinsertAnAlreadyProtectedMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7052) | ① | `failedReplayDoesNotReinsertAnAlreadyProtectedMark`（InterruptedProtectionTests.swift） | 対応表 |
| 7097 | [FailedReplayStopsWhenProtectionStartsDuringCaretRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7097) | ① | `failedReplayStopsWhenProtectionStartsDuringCaretRead`（InterruptedProtectionTests.swift） | 対応表 |
| 7194 | [FailedReplayKeepsInterruptedMarksInTwoFields](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7194) | ① | `failedReplayKeepsInterruptedMarksInTwoFields`（InterruptedTests.swift） | 対応表 |
| 7249 | [FailedReplayKeepsOrphanedMarkThroughTheNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7249) | ① | `failedReplayKeepsOrphanedMarkThroughTheNextKey`（InterruptedTests.swift） | 対応表 |
| 7363 | [FailedReplayDoesNotMoveAnUnreportedCaretBackToTheMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7363) | ① | `failedReplayDoesNotMoveAnUnreportedCaretBackToTheMark`（InterruptedTests.swift） | 対応表 |
| 7392 | [ScriptSwitchCannotReplaceANewerEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7392) | ① | `newKeyDuringAScriptSwitchWins` | 対応表 |
| 7433 | [FailedReplayLeavesANewerEditDuringMarkLookupAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7433) | ① | `failedReplayLeavesANewerEditDuringMarkLookupAlone`（InterruptedMarkTests.swift） | 対応表 |
| 7456 | [FailedReplayFinishesTheMarkOnceBeforeOtherActions](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7456) | ① | `failedReplayFinishesTheMarkOnceBeforeOtherActions`（InterruptedTests.swift） | 対応表 |
| 7532 | [FailedReplayDoesNotReadOrEditAfterSecureInputStarts](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7532) | ① | `failedReplayDoesNotReadOrEditAfterSecureInputStarts`（InterruptedProtectionTests.swift） | 対応表 |
| 7552 | [FailedReplayKeepsTextWhenTheApplicationCannotReportItsMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7552) | ① | `failedReplayKeepsTextWhenTheApplicationCannotReportItsMark`（InterruptedMarkTests.swift） | 対応表 |
| 7616 | [KeyReadsTheTextOnceForMozcAndZenz](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7616) | ① | 対応表の本文にある | 対応表 |
| 7652 | [KeyWithoutZenzReadsForMozcOnly](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7652) | ① | 対応表の本文にある | 対応表 |
| 7674 | [KeyWhoseZenzRequestFailsReadsForMozcOnly](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7674) | ① | `keyContextFollowsTheProbe` | 対応表 |
| 7697 | [SecureEventInputSuppressesAllSurroundingContext](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7697) | ① | `protectedKeysOmitTheProbeAndSelection` | 対応表 |
| 7723 | [KeyContextStopsReadingWhenProtectionOrFocusChanges](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7723) | ② | E: 復元の失敗後、書き込みの途中で保護が終わる場合。18 通りの行ごとの照合も残る | 対応表 |
| 7846 | [KeyContextKeepsTheReplyWhenProtectionChangesDuringSend](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7846) | ① | `ordinaryResponseStaysWithTheSameFieldAcrossProtectionChanges` | 対応表 |
| 7888 | [ReconvertStopsWhenTheCaretMovesInTheSameField](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7888) | ① | `changeWhileReadingTheTextBeforeStopsTheReconversion` | 対応表 |
| 7914 | [ReconvertStopsWhenItsSurroundingReadIsInterrupted](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7914) | ① | `changeWhileReadingTheTextBeforeStopsTheReconversion` | 対応表 |
| 7967 | [KeysThatGoToTheApplicationChangeTheRevision](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7967) | ① | `onlyInputOutsideTitiqSeparatesTheNextWord` | 対応表 |
| 8000 | [ClickChangesTheRevision](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8000) | ① | `clickRevokesAnOtherwiseAvailableUndo`、`performDirect` | 対応表 |
| 8013 | [ClickWhileComposingLeavesTheComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8013) | ① | `redrawDoesNotStartANewEditOrSendACommand`、`clickDuringOrdinaryMarkDoesNotRepeatTheReading` | 対応表 |
| 8029 | [PositionZeroAfterACommitIsNothingBefore](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8029) | ① | `startOfAFieldHasNothingBefore`、`reconversionDistinguishesNoTextBeforeFromNoAnswer` | 対応表 |
| 8045 | [ClientSeesTheProtectionOfTheMoment](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8045) | ① | `ClientCanAskAboutProtection`（MozcBridge_test）。保護の切り替えは試験では起こさない | コード |
| 8055 | [CommitCompositionChangesTheRevision](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8055) | ① | `commitCompositionChangesTheRevision`（RecoveryTests.swift） | 対応表 |
| 8199 | [ImmediatePermissionDependsOnOriginalCapabilities](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8199) | ① | 同じ名前と確認値で SplitMark_test へ移した | コード |
| 8241 | [ShorterMarkWhileSplitChangesProtection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8241) | ① | `shorterMarkWhileSplitChangesProtection`（ChangedSplitPrefixTests.swift） | コード |
| 8283 | [SplitCommitRespectsOriginalFieldCapabilities](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8283) | ② | B: 欄 4 種と変化の組のうち、下線を隠す・本文を読めない・下線の照会の例外・クリックの通知 | コード |
| 8441 | [RejectedPrefixProtectsTheWord](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8441) | 未照合 | `rejectedPrefixProtectsTheWord`（ChangedSplitPrefixTests.swift） | 名前だけ |
| 8482 | [ReentrantKeyCannotDisplaceTheHeldClauseOrItsRetry](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8482) | ②済 | 枝 `claude/226-swift-guards`: `aKeyInsideAWriteCannotReplaceTheHeldPart`（HeldKeyTests）。守りも足した | 対応表 |
| 8562 | [EscapeCancelsOnlyTheRemainingClauseWithoutSelectionAccess](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8562) | ②済 | 枝 `claude/226-swift-guards`: `escapeCancelsOnlyTheRestAfterEveryUnusedKey`（HeldKeyTests）。守りも足した | 対応表 |
| 8614 | [RepeatedImplicitSplitKeepsBothPrefixesAndStopsIfProtectionChanges](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8614) | ②済 | 枝 `claude/226-swift-guards`: `aSecondHeldPartIsCommittedOnceIfProtectionChanges`（HeldKeyTests） | 対応表 |
| 8672 | [SplitCommitWaitsForAClientPolicyAfterABundleException](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8672) | ② | B: 欄を調べ直せたあとの入力と部分確定（失敗した間は `bundleLookupExceptionLeavesTheFieldUnprepared` にある） | コード |
| 8698 | [SplitCommitRequiresTheWholeOriginalMarkBeforeInserting](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8698) | ② | B: 文書の長さの照会中に下線が動く場合 | コード |
| 8734 | [ProtectedReturnAfterFieldSwitchPreservesChangedMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8734) | ① | `protectedReturnAfterFieldSwitchPreservesChangedMark`（SplitReentryTests.swift） | コード |
| 8789 | [SplitCommitSurvivesRepeatedActivationDuringInsert](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8789) | ① | `splitCommitSurvivesRepeatedActivationDuringInsert`（SplitReentryTests.swift） | コード |
| 8828 | [ReconvertRejectedMarkLeavesSpaceOrdinary](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8828) | ① | `reconvertRejectedMarkLeavesSpaceOrdinary`（ReconversionTests.swift） | コード |
| 8864 | [SplitCommitUnavailableCaretDefersReturn](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8864) | ① | `splitCommitUnavailableCaretDefersReturn`（SplitCommitTests.swift） | コード |
| 8903 | [DeferredReturnRequiresTheOriginalCaretAndPrefix](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8903) | ② | C: Return を 1 回待たせたあとに、カーソルか前半が変わる順 | コード |
| 8947 | [SameFieldActivationDuringUndoCannotExposeAnUnconfirmedMarkToTyping](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8947) | ① | `sameFieldActivationDuringUndoCannotExposeAnUnconfirmedMarkToTyping`（RecoveryReentryTests.swift） | コード |
| 8989 | [ReturnCannotOverwriteAChangeDuringTheFinalMarkRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8989) | ① | `returnCannotOverwriteAChangeDuringTheFinalMarkRead`（UnconfirmedWriteTests.swift） | コード |
| 9013 | [SameFieldActivationDuringFirstMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9013) | ① | `sameFieldActivationDuringFirstMark`（CoreTests.swift） | コード |
| 9037 | [FailedUndoPreservesTheApplicationsEditWhenProtectionStarts](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9037) | ① | `failedUndoPreservesTheApplicationsEditWhenProtectionStarts`（RecoveryReentryTests.swift） | コード |
| 9066 | [ReactivationDuringUndoConfirmationDoesNotDuplicateTheRestoredWord](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9066) | 未照合 | `reactivationDuringUndoConfirmationDoesNotDuplicateTheRestoredWord`（RecommitTests.swift） | 名前だけ |
| 9096 | [ConsecutiveClauseCommitsKeepTheLastClause](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9096) | ① | `consecutiveClauseCommitsKeepTheLastClause`（SplitCommitTests.swift） | コード |
| 9124 | [FirstProtectedCharacterAfterClickSurvives](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9124) | ① | `firstProtectedCharacterAfterClickSurvives`（ClickDuringWriteTests.swift） | コード |
| 9143 | [FirstCharacterAfterHostCommitSurvivesResetFailure](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9143) | ① | `firstCharacterAfterHostCommitSurvivesResetFailure`（UnconfirmedWriteTests.swift） | コード |
| 9162 | [UndoMustNotInsertAtTheStartOfTheCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9162) | ① | `undoMustNotInsertAtTheStartOfTheCommit`（UndoPreviewTests.swift） | コード |
| 9182 | [UndoLeavesAnInsertedMarkAloneWhenEvidenceChanges](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9182) | ② | D: 長さの 2 回目の照会中に後ろの本文が変わる場合 | コード |
| 9226 | [UndoMustNotInsertBetweenIdenticalNeighbors](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9226) | ① | `undoMustNotInsertBetweenIdenticalNeighbors`（UndoPreviewTests.swift） | コード |
| 9252 | [NativeKeyDuringRemainderPreservesTheClause](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9252) | ② | C: 場所の指定を無視する欄・受けない欄と、続く入力・取り消し | コード |
| 9307 | [OptionCharacterDuringRemainderRequiresAnEndedMarkToDelegate](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9307) | ②済 | 枝 `claude/226-swift-guards`: `anOptionCharacterNeedsAnEndedMark`（SplitTypingTests） | 対応表 |
| 9332 | [NativeKeyDuringRemainderCannotReplaceChangedTextOrFollowACaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9332) | ②済 | 枝 `claude/226-swift-guards`: `aKeyDuringTheRestLeavesWhatChangedAlone`（SplitTypingTests） | 対応表 |
