<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# 取り除いた旧の入力の試験と Swift の対応

[#226](https://github.com/nissy/Titiq/issues/226) で、作り直す前の Mac の入力（Objective-C++）と、その試験 210 本を今の版から取り除いた。
**この分類は精査前。**「根拠」が「対応表」の行は、対応表の記録を写したもので、コードを読み比べていない。移植は次の工程で 1 本ずつ精査してから行う。
この表はその精査の元で、移してよいことや消えてよいことを決めない。

## 精査

移植は、次の点を 1 本ずつ精査してから行う。闇雲に移さない。結果が決まるごとに行を直す。

1. 何を守る試験か（本文、保護、書く位置、学習、表示）。
2. Swift の作りに当てはまるか。旧の内部の呼び出しだけを見ていないか。
3. 同じ条件の試験が Swift にあるか。名前ではなく、操作・欄の答え・期待値で比べる。
4. 移して落ちたら、直すのは試験と製品のどちらか。期待値を変えた決定があれば、その出典を行に書く。

「①」も精査を省かない。分類のために旧の試験を流してはいない。「根拠」の列に、何を見て分けたかを書く。

- コード: 旧試験と Swift の試験のコードを読み比べた。
- 対応表: [試験対応表](titiq_swift_port.md)の記録による。コードは読み直していない。
- 名前だけ: 名前の一致だけを見た。

## 旧の試験を読む・動かす

```sh
git show 1750b5873:src/mac/mozc_imk_input_controller_test.mm
git worktree add ../titiq-old-input 1750b5873
cd ../titiq-old-input/src
bazelisk test --config=oss_macos -c opt //mac:mozc_imk_input_controller_test --nocache_test_results --test_output=all
```

最後の命令は、旧の動きを確かめたいときに使う。この命令はまだ流していない。
`--test_filter` での絞り込みは効かない見込み（未確認）。全部が流れる前提で、出力にある実行された本数を確かめる。1 本だけが流れたと読まない。
`1750b5873` の作業ツリーだけで流し、旧のファイルを今の版へ戻さない。

## 分類

| 分類 | 本数 | 意味 |
| --- | --- | --- |
| ① | 24 | 旧試験と Swift の試験のコードを読み比べ、同じ条件と見た。試験は流し比べていない |
| ①未精査 | 90 | 対応表に、残る点の記載なく移したとある。その記録による分類で、コードは読み比べていない |
| 一部 | 36 | 近い Swift の試験はあるが、残る点・代えた条件・期待値の違いがある |
| ② | 47 | 同じ入力の試験がないか、足りない条件が分かっている。移す候補。守りがあることは確かめていない |
| 別の枝 | 6 | 枝 `claude/226-swift-guards` に試験がある。未統合で、今の main にはない |
| ④ | 4 | 旧の作りだけの試験で、Swift に当てはまらない見込み |
| 未照合 | 3 | 名前だけを見た。中身は比べていない |

## 「②」の組

同じ根の試験を 1 組にまとめた。精査は組ごとに行う。

| 組 | 本数 | 内容 | 移す先の候補 |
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

順の案は、未照合の `RejectedPrefixProtectsTheWord`、本文と保護に関わる A〜E と「一部」、候補の窓の F と G、残りの H と I。
F と G は、描画を差し替えられる[描画の橋渡しの試験](../src/mac/swift_input/tests/RendererBridge_test.mm)があるので、実アプリを待たずに移せる見込み。
対応表の「描画を差し替えられない」という記録は、この試験ができる前のもの。

## 全 210 本

「行」は `1750b5873` の旧の試験のファイルの行。

| 行 | 旧試験 | 分類 | Swift 側の試験、残る点、「②」の組と残る条件 | 根拠 |
| --- | --- | --- | --- | --- |
| 753 | [UpdateComposedString](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L753) | ①未精査 | `emptyThenMixedAnnotationsUseTheDisplayedRanges` | 対応表 |
| 790 | [ExplicitConversionPreservesFocusedClauseCursor](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L790) | ①未精査 | `focusedClauseUsesTheCurrentReplyRatherThanThePreference` | 対応表 |
| 820 | [LiveConversionUsesUnfocusedTextAndUnspecifiedSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L820) | ①未精査 | `focusedClauseUsesTheCurrentReplyRatherThanThePreference` | 対応表 |
| 853 | [ProcessOutputAppliesLiveConversionPresentation](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L853) | ①未精査 | `liveOutputThenCompositionRestoresTheSpecifiedSelection`、`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 875 | [CompositionConvertsCodePointCursorToUtf16](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L875) | ①未精査 | `focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 889 | [LiveConversionUsesDisplayedValueWithoutClauseFocus](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L889) | ①未精査 | `liveSelectionDoesNotRequireReadingAndDisplayLengthsToAgree`、`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 911 | [ExplicitCompositionRestoresSpecifiedSelectionAfterLiveConversion](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L911) | ①未精査 | `liveOutputThenCompositionRestoresTheSpecifiedSelection`、`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine` | 対応表 |
| 970 | [EditingRoutesKeepTheSameActiveEditChecks](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L970) | 一部 | `everyRouteKeepsTheSameChecksDuringItsSend`、`candidateSegmentCommitKeepsTheRest`。残る点: `client` の差し替えは模型になく、仮想 Mac で見る | 対応表 |
| 1146 | [CandidateFocusRejectsDelayedRendererActions](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1146) | ② | I: 別のコントローラー、元の欄に戻る経路 | 対応表 |
| 1341 | [ReturningToAnEndedMarkCannotSubmitTheOldEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1341) | 一部 | `returningToAnEndedMarkCannotCommitTheOldEdit`。残る点: 位置の読み取り中に下線が終わる場合は仮想 Mac で見る | 対応表 |
| 1449 | [SameFieldEndedMarkDoesNotReplaceCurrentSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1449) | ①未精査 | `endedMarkUsesOnlyTheNewSelection` | 対応表 |
| 1571 | [SameFieldCommitChecksTheMarkAgainAfterTheReply](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1571) | 一部 | `enterCommitsOnlyWhileTheMarkLasts`。残る点: 旧の 2 回目の下線の読み取りを、書き込み前の照合で代えている | 対応表 |
| 1628 | [SameFieldEndedMarkDoesNotRedrawCandidates](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1628) | ② | F: 描画の途中で下線が終わったら隠す | 対応表 |
| 1668 | [ReturningWithAMarkResumesOnlyTheSameReading](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1668) | ①未精査 | `protectedReturnEndsOnlyTheOriginalMark` | 対応表 |
| 1779 | [ReturningToChromeLeavesTheTextAfterTheWordAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1779) | ② | A: 後ろに文がある語で、戻ったあとの確定要求とモードの切り替え（文字と Return は `aWordFinishedMeanwhileStandsOnce` にある） | コード |
| 1839 | [FailedReplayInChromeKeepsTheWordAndTheTextAfterIt](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1839) | ② | A: 復元に失敗した応答での Return と確定要求。長さの照会中に始まる新しい語 | コード |
| 1888 | [ReturningToChromeWithAnOldPlaceWritesNothing](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1888) | 別の枝 | `aRequestAtAnOldPlaceWritesNothing`（ReturnToMarkTests）。守りも足した。旧と同じ順（離れている間に選択が消えない）への直しを審査で求められた | 対応表 |
| 1912 | [ReturningToChromeBeforeTheSameLettersGoesOn](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1912) | 一部 | `aWordFinishedMeanwhileStandsOnce`（TextAfterMarkTests）。残る点: 期待値が違う。旧は同じ語を続け、Swift は次の語を始める | コード |
| 1930 | [ReturningToASeparateSelectionRequiresAnExplicitTarget](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L1930) | ①未精査 | `returningToASeparateSelectionRequiresAnExplicitTarget`（SeparateSelectionTests.swift） | 対応表 |
| 2034 | [ProtectedReturnCannotReplaceAnUnverifiableMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2034) | ①未精査 | `protectedReturnCannotReplaceAnUnverifiableMark`（InterruptedProtectionTests.swift） | 対応表 |
| 2060 | [RepeatedActivationDuringReturnKeepsTheCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2060) | ①未精査 | `repeatedActivationDuringReturnKeepsTheCommit`（ProofHostTests.swift） | 対応表 |
| 2084 | [CandidateFocusKeepsTheNewCallbackDuringModeChange](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2084) | ④ | モードの変更中に表示を挟まず、割り込む所がない。予約の無効は `switchingFieldsInvalidatesTheResume` | 対応表 |
| 2124 | [IgnoredCorrectionDoesNotRedrawOrReplaceTheTimer](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2124) | ①未精査 | `unusedReplyKeepsThePendingCorrection` | 対応表 |
| 2169 | [CandidateFocusLeavesTheOtherFieldVisible](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2169) | ② | F: 離れた欄が、別の欄の候補を消さない | 対応表 |
| 2224 | [CandidateFocusReturnsAtTheNewPosition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2224) | ② | F: 戻ったときに新しい位置へ出す | 対応表 |
| 2243 | [CorrectionResumesOnlyForTheSameUnfinishedMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2243) | ② | I: 補正の再開の 15 経路のうち残り | 対応表 |
| 2395 | [CandidateFocusDoesNotReusePositionAfterFailedQuery](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2395) | ② | F: 欄の出入りで古い位置を忘れる | 対応表 |
| 2415 | [CandidateFocusUsesHostLineWhenBaselineIsMissing](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2415) | ② | G: 基準線の答えがないときの座標 | 対応表 |
| 2426 | [CandidateFocusReusesControllerForAnotherClient](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2426) | ② | F: 位置の照会中に別の欄へ移る | 対応表 |
| 2459 | [CandidateFocusNewerUpdateDuringSetMarkedTextWins](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2459) | 一部 | `nestedKeyOwnsTheVisibleCandidatePage`。残る点: 直接入れる新しい出力を、次の打鍵で代えている | 対応表 |
| 2476 | [CandidateFocusCannotRestoreAnUnsentEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2476) | 一部 | `activationRestoresOnlyThePageForTheVisibleMark`。残る点: 描画の位置は対象外 | 対応表 |
| 2493 | [CandidateFocusCannotRestoreReplacedText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L2493) | ①未精査 | `activationRestoresOnlyThePageForTheVisibleMark` | 対応表 |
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
| 3247 | [UnavailableTextOpensEmpty](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3247) | ①未精査 | `wordRegisterOpensEmptyWithoutReadableText` | 対応表 |
| 3259 | [ProtectionStopsFurtherQueries](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3259) | ①未精査 | `protectionOpensTheWordRegisterEmpty`、`selectionQueriesStopWhereProtectionStarts` | 対応表 |
| 3295 | [InactiveOrChangedFieldsCannotSupplyAWord](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3295) | ② | H: 離れた欄のメニューから空で開く | 対応表 |
| 3327 | [SwitchModeToDirect](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3327) | 一部 | `switchingToDirectResolvesTheMarkOnce`。残る点: 描画先で候補が消えることは未確認 | 対応表 |
| 3351 | [SwitchMode](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3351) | ①未精査 | `onlyLeavingDirectTurnsOnBeforeChangingMode` | 対応表 |
| 3380 | [SwitchDisplayMode](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3380) | ② | I: `selectInputMode:` の回数と Roman の名前、同じ欄でのアプリの変更 | 対応表 |
| 3398 | [NewPreeditDuringCommitSurvivesTheOldResponse](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L3398) | 一部 | `aKeyNestedInACommitKeepsTheWord`。残る点: 期待値が違う（[#258](https://github.com/nissy/Titiq/issues/258) で変更）。実機で起きるかは未確認 | 対応表 |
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
| 4129 | [SplitCommitNeverUsesTheMovedSelectionForItsPreedit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4129) | ①未精査 | `splitCommitNeverUsesTheMovedSelectionForItsPreedit`（SplitCommitTests.swift） | 対応表 |
| 4182 | [SplitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4182) | ①未精査 | `splitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey`（SplitCommitTests.swift） | 対応表 |
| 4260 | [SplitNextKeyChoosesTheCurrentRecoveryRecordOnce](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4260) | 一部 | `splitNextKeyChoosesTheCurrentRecoveryRecordOnce`（SplitCommitTests.swift）、`switchingFieldsWhileReadingTheSplitMarkRetiresTheKey`。残る点: 候補だけを差し替える操作は未移植。画面で候補が消えることは未確認 | 対応表 |
| 4369 | [UnwrittenNextKeyRechecksTheOldEditAtEachBoundary](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4369) | ② | C: リセットの前と、下線を読んだ直後の変化 | 対応表 |
| 4460 | [SplitCommitUsesTheResultCaretInUtf16](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4460) | ①未精査 | `splitCommitUsesTheResultCaretInUtf16`（SplitCommitTests.swift） | 対応表 |
| 4489 | [SplitCommitDoesNotFollowAReusedControllerToAnotherField](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4489) | ①未精査 | `splitCommitDoesNotFollowAReusedControllerToAnotherField`（SplitReentryTests.swift） | 対応表 |
| 4528 | [SplitCommitCannotResumeAfterAnotherControllerTakesFocus](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4528) | 一部 | `splitCommitCannotResumeAfterAnotherControllerTakesFocus`（SplitReentryTests.swift）。残る点: 別のコントローラーへの切り替えを、無効化の通知で代えている | 対応表 |
| 4566 | [SplitCommitBlocksReentrantServerRequestsDuringFirstWrite](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4566) | 未照合 | `splitCommitBlocksOthersOnceItsWriteBegins` に名前と規則を変えた（`c6558a3a8`）。中身の差は読んでいない | 名前だけ |
| 4613 | [SplitCommitChecksTheCaretAfterReadingTheLastMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4613) | ①未精査 | `splitCommitChecksTheCaretAfterReadingTheLastMark`（SplitCommitTests.swift） | 対応表 |
| 4637 | [SplitCommitBlocksReentrantRequestsWhileMarkingItsRemainder](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4637) | ①未精査 | `splitCommitBlocksReentrantRequestsWhileMarkingItsRemainder`（SplitReentryTests.swift） | 対応表 |
| 4689 | [SplitCommitCannotDisableTheNextFreshKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4689) | ①未精査 | `splitCommitCannotDisableTheNextFreshKey`（SplitCommitTests.swift） | 対応表 |
| 4768 | [CommitOnlyFinishesTheEditThatRequestedIt](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4768) | 一部 | `submitAfterInstallingTheMarkFinishesItOnce`。残る点: Swift の試験は下線を書いた直後の確定要求だけ。確定を書いた直後に新しい入力が来る 4 経路と、別の欄へ移る場合が残る | 対応表 |
| 4878 | [NewClientCannotCommitThePreviousClientsComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L4878) | ①未精査 | `switchingFieldsKeepsTheOfferedMarkWithItsOriginalClient` | 対応表 |
| 5000 | [ActivationCannotOverwriteTheNextFieldsInputPolicy](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5000) | ①未精査 | `nestedActivationCannotInstallTheEarlierClientsCapabilities` | 対応表 |
| 5037 | [FirstKeyWaitsForTheNewClientsCapabilities](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5037) | ①未精査 | `interruptedPreparationCannotLeakAPreviousField`、`interruptedProtectedFieldCannotReplayThePreviousSpelling` | 対応表 |
| 5069 | [FieldSwitchDoesNotKeepTemporaryAscii](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5069) | ①未精査 | `fieldSwitchDoesNotKeepTemporaryASCII`（RecoveryTests.swift）、`switchingDuringTemporaryASCIIUsesTheSelectedMode` | 対応表 |
| 5117 | [SwitchToDirectDistinguishesCancelFromMissingResponse](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5117) | ①未精査 | `switchingToDirectResolvesTheMarkOnce` | 対応表 |
| 5134 | [OriginalKeysBelongOnlyToTheCurrentComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5134) | ④ | `originalString:` を Swift は持たない（[#254](https://github.com/nissy/Titiq/issues/254) の決定） | 対応表 |
| 5190 | [OriginalKeysDoNotFollowFocusBeforeMarkingText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5190) | ④ | 打鍵列は同じ理由で持たない。下線と本文は `switchingFieldsKeepsTheOfferedMarkWithItsOriginalClient` | 対応表 |
| 5237 | [ReconvertRejectsPrivacyChangeDuringSelectionRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5237) | ①未精査 | `interruptedSelectionReadCannotSendTheOldSelection` | 対応表 |
| 5250 | [ReconvertResultReplacesTheSelectionOnlyOnce](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5250) | ①未精査 | `reconvertResultReplacesTheSelectionOnlyOnce`（ReconversionTests.swift） | 対応表 |
| 5267 | [ReplacementRangeIsUsedOnceForTheMarkedText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5267) | ①未精査 | `replacementRangeIsUsedOnceForTheMarkedText`（ReconversionTests.swift） | 対応表 |
| 5301 | [ReconvertWithoutTextNeverReplacesAnEarlierSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5301) | ①未精査 | `reconvertWithoutTextNeverReplacesAnEarlierSelection`（ReconversionTests.swift） | 対応表 |
| 5321 | [ReconvertChecksTheSelectionAndItsTextAfterTheResponse](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5321) | ①未精査 | `reconvertChecksTheSelectionAndItsTextAfterTheResponse`（ReconversionTests.swift） | 対応表 |
| 5349 | [ReconvertResponseCannotReplaceOrResetANewerEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5349) | ①未精査 | `reconvertResponseCannotReplaceOrResetANewerEdit`（ReconversionTests.swift） | 対応表 |
| 5379 | [handleConfig](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5379) | 一部 | `ReadsEverySettingFromOneConfig`、`FieldWithoutDeletionSaysSo`、`UnreadableConfigFails`、`KanaInputFollowsTheSetting`。残る点: 日本語配列での US 配列への上書きは実アプリで見る | 対応表 |
| 5400 | [SuppressLiveConversionForDictionaryTools](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5400) | 一部 | `onlyTheDictionaryToolsSuppressLiveConversion`、`settingsRefreshCarriesTheCurrentFieldCapabilitiesToTheNextKey`、`returningFromDictionaryUsesOrdinarySettingsBeforeAnyModeNotification`、`SuppressionOutlastsRepeatedConfigReads`。残る点: 対応表は「一部対応」。実アプリの通知と設定の再取得を通した抑止・復帰・Space の補正は未確認 | 対応表 |
| 5446 | [DoubleTapKanaReconvert](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5446) | ② | I: `defer_reconversion` を付ける所 | 対応表 |
| 5466 | [KanaPairCannotReconvertANewSelectionDuringModeSwitch](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5466) | ④ | モードが変わらないときに表示を挟まず、割り込む所がない。クリックで切れることは `clickStartsANewPairOfKanaPresses` | 対応表 |
| 5481 | [DoubleTapKanaStartsANewPairAfterRestoringText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5481) | 一部 | `restoringTheSelectionConsumesThePairOnlyOnce`。残る点: 実キーボードは対象外 | 対応表 |
| 5562 | [DoubleTapKanaWhileComposingToggles](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5562) | ①未精査 | `kanaPairsWhileComposingToggleTheScript` | 対応表 |
| 5594 | [CandidateClickUsesCurrentInputProtection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5594) | ② | I: 送る直前に PASSWORD を付け、前の文を付けない | 対応表 |
| 5609 | [DoubleTapKanaWhileComposingUnderSecureInput](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5609) | ①未精査 | `kanaPairsWhileComposingToggleTheScript` | 対応表 |
| 5629 | [ReconvertSendsTheTextBeforeTheSelection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5629) | ①未精査 | `reconversionSendsTheTextBeforeTheSelection` | 対応表 |
| 5647 | [ReconvertDistinguishesNoPrecedingTextFromNoAnswer](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5647) | ①未精査 | `reconversionDistinguishesNoTextBeforeFromNoAnswer` | 対応表 |
| 5688 | [ReconvertDoesNotReadTextUnderSecureInput](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5688) | ①未精査 | `protectedReconversionReadsOnlyTheSelection`、`protectedExplicitSelectionOnlyReadsItsOwnRange` | 対応表 |
| 5707 | [UndoReplacesOnlyTheCommittedUtf16Range](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5707) | ①未精査 | `undoReplacesOnlyTheCommittedUtf16Range`（UndoPreviewTests.swift） | 対応表 |
| 5759 | [UndoRejectsInvalidSelectionBeforeRevertingLearning](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5759) | 一部 | `undoRejectsInvalidSelectionBeforeRevertingLearning`（UndoSafetyTests.swift）。残る点: 「2 文字目から 1 文字を選択」は除き、長さが不正な位置は取得不可で代えている | 対応表 |
| 5774 | [UndoCannotReuseAnIdForAnIdenticalUntaggedCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5774) | ①未精査 | `undoCannotReuseAnIdForAnIdenticalUntaggedCommit`（UndoSafetyTests.swift） | 対応表 |
| 5788 | [UndoRequiresTheSameTextAtTheSamePosition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5788) | ② | D: 本文を読む途中の例外 | 対応表 |
| 5806 | [UndoNeverReadsOrReusesSecureText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5806) | ①未精査 | `undoNeverReadsOrReusesSecureText`（UndoSafetyTests.swift） | 対応表 |
| 5820 | [UndoDoesNotMatchAnotherClientWithTheSameTextAndCaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5820) | ② | D: 入力元のオブジェクトを欄の番号に結び付ける所（`InputDriver`） | 対応表 |
| 5831 | [UndoChecksTheCaretAndPrivacyAfterReadingText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5831) | ①未精査 | `undoChecksTheCaretAndPrivacyAfterReadingText`（UndoSafetyTests.swift） | 対応表 |
| 5870 | [UndoStopsIfTheClientDeactivatesDuringTheRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5870) | ①未精査 | `undoStopsIfTheClientDeactivatesDuringTheRead`（UndoSafetyTests.swift） | 対応表 |
| 5881 | [UndoResponseCannotReplaceOrResetANewerCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5881) | ①未精査 | `undoResponseCannotReplaceOrResetANewerCommit`（UndoSafetyTests.swift） | 対応表 |
| 5907 | [UndoResponseCannotReplaceOrResetANewerComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5907) | ①未精査 | `undoResponseCannotReplaceOrResetANewerComposition`（UndoSafetyTests.swift） | 対応表 |
| 5927 | [UndoDiscardsTheResponseIfOnlyTheInputFieldChanged](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5927) | ①未精査 | `undoDiscardsTheResponseIfOnlyTheInputFieldChanged`（UndoSafetyTests.swift） | 対応表 |
| 5951 | [UndoChecksSelectionAgainWhenTheResponseArrives](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5951) | 一部 | `undoChecksSelectionAgainWhenTheResponseArrives`（UndoSafetyTests.swift）。残る点: 長さが不正な報告を取得不可で代えている | 対応表 |
| 5971 | [UndoRejectsDeletionOutsideTheLastCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5971) | ①未精査 | `undoRejectsDeletionOutsideTheLastCommit`（UndoPreviewTests.swift） | 対応表 |
| 5989 | [DoubleKanaUsesTheSameSpanBeforeAndAfterRecommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L5989) | 一部 | `doubleKanaKeepsTheOriginalSpanAcrossRecommit`。残る点: 旧の直接確定は未移植。実際の変換・学習・物理キーは未確認 | 対応表 |
| 6047 | [RecommitUsesTheVerifiedSpanAtAnInteriorCaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6047) | ①未精査 | `recommitUsesTheVerifiedSpanAtAnInteriorCaret`（UndoSpanTests.swift） | 対応表 |
| 6077 | [UndoNeverGuessesBetweenIdenticalSpans](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6077) | ①未精査 | `undoNeverGuessesBetweenIdenticalSpans`（UndoSpanTests.swift）、`protectionAtTheMarkReportLeavesIdenticalWordsAlone` | 対応表 |
| 6126 | [UndoWithMarkAtOldCaretKeepsTextOnNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6126) | ①未精査 | `undoWithMarkAtOldCaretKeepsTextOnNextKey`（UndoSpanTests.swift） | 対応表 |
| 6155 | [UndoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6155) | 一部 | `undoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter`（UndoPreviewTests.swift）。残る点: Ctrl+K への応答は模擬 | 対応表 |
| 6226 | [UndoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6226) | 一部 | `undoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical`（UndoSpanTests.swift）。残る点: 承認中に欄を離れる例は期待値が違う | 対応表 |
| 6269 | [ReturningToSelectedRestoredWordKeepsTheFirstKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6269) | ①未精査 | `returningToSelectedRestoredWordKeepsTheFirstKey`（UndoSpanTests.swift） | 対応表 |
| 6300 | [UndoNeedsTextAndCaretToVerifyAnInferredMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6300) | ①未精査 | `undoNeedsTextAndCaretToVerifyAnInferredMark`（UndoSpanTests.swift） | 対応表 |
| 6347 | [UnverifiedRestorationDoesNotCommitOrLearn](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6347) | 一部 | `unverifiedRestorationDoesNotCommitOrLearn`（RecoveryTests.swift）。残る点: 学習のファイルは検査しない | 対応表 |
| 6374 | [FirstKeySurvivesWhenTheAppEndsTheRestoredMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6374) | ①未精査 | `firstKeySurvivesWhenTheAppEndsTheRestoredMark`（UndoSpanTests.swift） | 対応表 |
| 6415 | [CancellationDuringMarkQuerySupersedesTheKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6415) | 一部 | `noticeDuringTheRestoredMarkQueryKeepsTheKey`。残る点: 期待値が違う（[#223](https://github.com/nissy/Titiq/issues/223) の決定）。入れ子の受け付けを断ることは分けて見ていない | 対応表 |
| 6440 | [UndoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6440) | ①未精査 | `undoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix`（UndoPreviewTests.swift） | 対応表 |
| 6481 | [UndoDoesNotClaimAnIdenticalAdjacentMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6481) | ①未精査 | `undoDoesNotClaimAnIdenticalAdjacentMark`（UndoPreviewTests.swift） | 対応表 |
| 6507 | [UndoRequiresTheApplicationToAcceptTheMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6507) | ①未精査 | `undoRequiresTheApplicationToAcceptTheMark`（UndoPreviewTests.swift） | 対応表 |
| 6527 | [UndoRequiresTheSameTextInsideTheMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6527) | ①未精査 | `undoRequiresTheSameTextInsideTheMark`（UndoPreviewTests.swift） | 対応表 |
| 6550 | [UndoWithAReportedMarkButNoMarkedSubstring](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6550) | ①未精査 | `undoWithAReportedMarkButNoMarkedSubstring`（UndoPreviewTests.swift） | 対応表 |
| 6564 | [UndoChecksALongerReadingInASizeLimitedClient](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6564) | ①未精査 | `undoChecksALongerReadingInASizeLimitedClient`（UndoSafetyTests.swift） | 対応表 |
| 6577 | [UndoWithCaretMarkAndLongerReadingLeavesSuffixAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6577) | ①未精査 | `undoWithCaretMarkAndLongerReadingLeavesSuffixAlone`（UndoPreviewTests.swift） | 対応表 |
| 6597 | [UndoWithoutMarkedRangeDoesNotLeaveAnAmbiguousMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6597) | ①未精査 | `undoWithoutMarkedRangeDoesNotLeaveAnAmbiguousMark`（UndoPreviewTests.swift） | 対応表 |
| 6615 | [UndoWithoutMarkedRangeChecksTheCaretForOverlappingText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6615) | ①未精査 | `undoWithoutMarkedRangeChecksTheCaretForOverlappingText`（UndoPreviewTests.swift） | 対応表 |
| 6637 | [UndoRestoresOnlyItsOwnMarkOnFailure](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6637) | ①未精査 | `undoRestoresOnlyItsOwnMarkOnFailure`（UndoPreviewTests.swift） | 対応表 |
| 6666 | [UndoCannotConfirmOrReplaceANewerEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6666) | 一部 | `newKeyWhileTheUndoPreviewIsVerifiedKeepsTheWord`、`newKeyWhileUndoIsSentPreservesThePreview`。残る点: 期待値が違う。旧は「東京」だけ、Swift は語を残す。実機の動きは未確認 | 対応表 |
| 6698 | [DoubleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6698) | 一部 | `declinedUndoCanStartTheNextPair`。残る点: 分類済みのキーを使う。実際のキー、入力元の切り替え、保存の結果は未確認 | 対応表 |
| 6702 | [DoubleTapKanaUndoTimeOver](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6702) | 一部 | `declinedUndoCanStartTheNextPair`。残る点: 分類済みのキーを使う。実際のキー、入力元の切り替え、保存の結果は未確認 | 対応表 |
| 6706 | [SingleAndDoubleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6706) | 一部 | `declinedUndoCanStartTheNextPair`。残る点: 分類済みのキーを使う。実際のキー、入力元の切り替え、保存の結果は未確認 | 対応表 |
| 6710 | [TripleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6710) | 一部 | `declinedUndoCanStartTheNextPair`。残る点: 分類済みのキーを使う。実際のキー、入力元の切り替え、保存の結果は未確認 | 対応表 |
| 6714 | [QuadrupleTapKanaUndo](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6714) | 一部 | `declinedUndoCanStartTheNextPair`。残る点: 分類済みのキーを使う。実際のキー、入力元の切り替え、保存の結果は未確認 | 対応表 |
| 6718 | [DoubleTapEisuCommitRawText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6718) | 一部 | `doubleEisuRequestsRawTextOnlyOnTheSecondPress`。残る点: 分類済みのキーを使う。実際のキー、入力元の切り替え、保存の結果は未確認 | 対応表 |
| 6729 | [PrecedingContextFollowsTheApplicationAnswer](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6729) | ② | E: 長さ 0 を返すウェブの欄、位置なし、本文より後ろの位置の行 | 対応表 |
| 6815 | [PrecedingContextRejectsAnInactiveFieldBeforeReading](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6815) | ①未精査 | `inactiveFieldIsNotRead`、`raisingLongReadIsRetriedShorter` | 対応表 |
| 6828 | [PrecedingContextDropsAHalfCharacterAtTheStart](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6828) | ①未精査 | `readStartingInsideACharacterDropsItsHalf`、`raisingLongReadIsRetriedShorter` | 対応表 |
| 6846 | [FailedReplayPreservesTheMarkBeforeTheNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6846) | ①未精査 | `failedReplayPreservesTheMarkBeforeTheNextKey`（InterruptedTests.swift） | 対応表 |
| 6875 | [FailedReplayKeepsTextChangedInsideTheApplicationsMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6875) | ①未精査 | `failedReplayKeepsTextChangedInsideTheApplicationsMark`（InterruptedMarkTests.swift） | 対応表 |
| 6926 | [FailedReplayFollowsAMarkMovedByTheApplication](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6926) | ①未精査 | `failedReplayFollowsAMarkMovedByTheApplication`（InterruptedMarkTests.swift） | 対応表 |
| 6944 | [FailedReplayDoesNotReadPastAnUnknownCaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6944) | ①未精査 | `failedReplayDoesNotReadPastAnUnknownCaret`（InterruptedMarkTests.swift） | 対応表 |
| 6964 | [FailedReplayRetriesOnlyTheNewCharacter](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6964) | ①未精査 | `failedReplayRetriesOnlyTheNewCharacter`（InterruptedTests.swift） | 対応表 |
| 6979 | [FailedReplayDuringModeSwitchPreservesTheDisplayedText](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L6979) | ①未精査 | `failedReplayDuringModeSwitchPreservesTheDisplayedText`（InterruptedTests.swift） | 対応表 |
| 7008 | [FailedReplayLeavesAChangedSelectionOrCaretAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7008) | ①未精査 | `failedReplayLeavesAChangedSelectionOrCaretAlone`（InterruptedMarkTests.swift） | 対応表 |
| 7052 | [FailedReplayDoesNotReinsertAnAlreadyProtectedMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7052) | ①未精査 | `failedReplayDoesNotReinsertAnAlreadyProtectedMark`（InterruptedProtectionTests.swift） | 対応表 |
| 7097 | [FailedReplayStopsWhenProtectionStartsDuringCaretRead](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7097) | ①未精査 | `failedReplayStopsWhenProtectionStartsDuringCaretRead`（InterruptedProtectionTests.swift） | 対応表 |
| 7194 | [FailedReplayKeepsInterruptedMarksInTwoFields](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7194) | ①未精査 | `failedReplayKeepsInterruptedMarksInTwoFields`（InterruptedTests.swift） | 対応表 |
| 7249 | [FailedReplayKeepsOrphanedMarkThroughTheNextKey](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7249) | ①未精査 | `failedReplayKeepsOrphanedMarkThroughTheNextKey`（InterruptedTests.swift） | 対応表 |
| 7363 | [FailedReplayDoesNotMoveAnUnreportedCaretBackToTheMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7363) | ①未精査 | `failedReplayDoesNotMoveAnUnreportedCaretBackToTheMark`（InterruptedTests.swift） | 対応表 |
| 7392 | [ScriptSwitchCannotReplaceANewerEdit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7392) | ①未精査 | `newKeyDuringAScriptSwitchWins` | 対応表 |
| 7433 | [FailedReplayLeavesANewerEditDuringMarkLookupAlone](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7433) | 一部 | `failedReplayLeavesANewerEditDuringMarkLookupAlone`（InterruptedMarkTests.swift）。残る点: 直接入れる出力を、新しい打鍵で代えている | 対応表 |
| 7456 | [FailedReplayFinishesTheMarkOnceBeforeOtherActions](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7456) | 一部 | `failedReplayFinishesTheMarkOnceBeforeOtherActions`（InterruptedTests.swift）。残る点: 旧の候補の通知を直接入れる枝は未移植。修飾キーは分類済みの入力で代えている | 対応表 |
| 7532 | [FailedReplayDoesNotReadOrEditAfterSecureInputStarts](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7532) | ①未精査 | `failedReplayDoesNotReadOrEditAfterSecureInputStarts`（InterruptedProtectionTests.swift） | 対応表 |
| 7552 | [FailedReplayKeepsTextWhenTheApplicationCannotReportItsMark](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7552) | ①未精査 | `failedReplayKeepsTextWhenTheApplicationCannotReportItsMark`（InterruptedMarkTests.swift） | 対応表 |
| 7616 | [KeyReadsTheTextOnceForMozcAndZenz](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7616) | 一部 | `keyContextFollowsTheProbe`。残る点: 割り込みのない場合だけ。`length` を読まないという旧の条件とは違う | 対応表 |
| 7652 | [KeyWithoutZenzReadsForMozcOnly](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7652) | 一部 | `keyContextFollowsTheProbe`。残る点: 割り込みのない場合だけ。`length` を読まないという旧の条件とは違う | 対応表 |
| 7674 | [KeyWhoseZenzRequestFailsReadsForMozcOnly](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7674) | 一部 | `keyContextFollowsTheProbe`。残る点: 割り込みのない場合だけ。`length` を読まないという旧の条件とは違う | 対応表 |
| 7697 | [SecureEventInputSuppressesAllSurroundingContext](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7697) | ①未精査 | `protectedKeysOmitTheProbeAndSelection` | 対応表 |
| 7723 | [KeyContextStopsReadingWhenProtectionOrFocusChanges](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7723) | ② | E: 復元の失敗後、書き込みの途中で保護が終わる場合。18 通りの行ごとの照合も残る | 対応表 |
| 7846 | [KeyContextKeepsTheReplyWhenProtectionChangesDuringSend](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7846) | ①未精査 | `ordinaryResponseStaysWithTheSameFieldAcrossProtectionChanges` | 対応表 |
| 7888 | [ReconvertStopsWhenTheCaretMovesInTheSameField](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7888) | ①未精査 | `changeWhileReadingTheTextBeforeStopsTheReconversion` | 対応表 |
| 7914 | [ReconvertStopsWhenItsSurroundingReadIsInterrupted](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7914) | ①未精査 | `changeWhileReadingTheTextBeforeStopsTheReconversion` | 対応表 |
| 7967 | [KeysThatGoToTheApplicationChangeTheRevision](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L7967) | 一部 | `onlyInputOutsideTitiqSeparatesTheNextWord`。残る点: ツールからの挿入は未検査。確定を書く途中の確定要求で世代が進まない差が残る（[#246](https://github.com/nissy/Titiq/issues/246)）。実際のキーは未移植 | 対応表 |
| 8000 | [ClickChangesTheRevision](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8000) | ①未精査 | `clickRevokesAnOtherwiseAvailableUndo`、`performDirect` | 対応表 |
| 8013 | [ClickWhileComposingLeavesTheComposition](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8013) | ①未精査 | `redrawDoesNotStartANewEditOrSendACommand`、`clickDuringOrdinaryMarkDoesNotRepeatTheReading` | 対応表 |
| 8029 | [PositionZeroAfterACommitIsNothingBefore](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8029) | ①未精査 | `startOfAFieldHasNothingBefore`、`reconversionDistinguishesNoTextBeforeFromNoAnswer` | 対応表 |
| 8045 | [ClientSeesTheProtectionOfTheMoment](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8045) | 一部 | `ClientCanAskAboutProtection`（MozcBridge_test）。残る点: 保護の有無を切り替えていない | コード |
| 8055 | [CommitCompositionChangesTheRevision](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8055) | ①未精査 | `commitCompositionChangesTheRevision`（RecoveryTests.swift） | 対応表 |
| 8199 | [ImmediatePermissionDependsOnOriginalCapabilities](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8199) | ① | 同じ名前と確認値で SplitMark_test へ移した | コード |
| 8241 | [ShorterMarkWhileSplitChangesProtection](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8241) | ① | `shorterMarkWhileSplitChangesProtection`（ChangedSplitPrefixTests.swift） | コード |
| 8283 | [SplitCommitRespectsOriginalFieldCapabilities](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8283) | ② | B: 欄 4 種と変化の組のうち、下線を隠す・本文を読めない・下線の照会の例外・クリックの通知 | コード |
| 8441 | [RejectedPrefixProtectsTheWord](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8441) | 未照合 | `rejectedPrefixProtectsTheWord`（ChangedSplitPrefixTests）。**最初に精査する**。旧は下線の報告が隠れたままの Return を 2 回とも止める。Swift の試験は隠さない。近い `anUnreadableRefusalStopsOneKey` は、2 回目の Return で語が置き換わるのを既知の制約（[#435](https://github.com/nissy/Titiq/issues/435)）とする。守りがない候補 | 名前だけ |
| 8482 | [ReentrantKeyCannotDisplaceTheHeldClauseOrItsRetry](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8482) | 別の枝 | `aKeyInsideAWriteCannotReplaceTheHeldPart`（HeldKeyTests）。守りも足した | 対応表 |
| 8562 | [EscapeCancelsOnlyTheRemainingClauseWithoutSelectionAccess](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8562) | 別の枝 | `escapeCancelsOnlyTheRestAfterEveryUnusedKey`（HeldKeyTests）。守りも足した | 対応表 |
| 8614 | [RepeatedImplicitSplitKeepsBothPrefixesAndStopsIfProtectionChanges](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L8614) | 別の枝 | `aSecondHeldPartIsCommittedOnceIfProtectionChanges`（HeldKeyTests） | 対応表 |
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
| 9143 | [FirstCharacterAfterHostCommitSurvivesResetFailure](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9143) | 一部 | `firstCharacterAfterHostCommitSurvivesResetFailure`（UnconfirmedWriteTests.swift）。残る点: 期待値が緩い。リセットに失敗したとき、旧は「い」だけを認め、Swift は生の i をアプリへ渡す結果も認める | コード |
| 9162 | [UndoMustNotInsertAtTheStartOfTheCommit](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9162) | ① | `undoMustNotInsertAtTheStartOfTheCommit`（UndoPreviewTests.swift） | コード |
| 9182 | [UndoLeavesAnInsertedMarkAloneWhenEvidenceChanges](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9182) | ② | D: 長さの 2 回目の照会中に後ろの本文が変わる場合 | コード |
| 9226 | [UndoMustNotInsertBetweenIdenticalNeighbors](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9226) | ① | `undoMustNotInsertBetweenIdenticalNeighbors`（UndoPreviewTests.swift） | コード |
| 9252 | [NativeKeyDuringRemainderPreservesTheClause](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9252) | ② | C: 場所の指定を無視する欄・受けない欄と、続く入力・取り消し | コード |
| 9307 | [OptionCharacterDuringRemainderRequiresAnEndedMarkToDelegate](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9307) | 別の枝 | `anOptionCharacterNeedsAnEndedMark`（SplitTypingTests） | 対応表 |
| 9332 | [NativeKeyDuringRemainderCannotReplaceChangedTextOrFollowACaret](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm#L9332) | 別の枝 | `aKeyDuringTheRestLeavesWhatChangedAlone`（SplitTypingTests） | 対応表 |
