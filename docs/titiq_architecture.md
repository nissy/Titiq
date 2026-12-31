<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# Titiq の入力処理と責任分担

**対象は [#222](https://github.com/nissy/Titiq/pull/222) を取り込んだ [main `c759ed183`](https://github.com/nissy/Titiq/tree/c759ed183297c976ca06240ffdcfc05e6e98f5c1) の実装。**
第4回の再構築で採用した Swift 版（刷新2回目）の先行確認版 `7a405ebd3` と同じ内容。
`c759ed183` から [#159](https://github.com/nissy/Titiq/issues/159) の資料を反映した `fb8b89667` までの差分は文書のみ。
第2-C の統合ブランチ `codex/feature-swift-phase2c` では、その後 Swift 入力の製品変更（#257、#259〜#261、#269 など）が入った。この資料の共通の変換処理の記述は `f4b3ea25c` で照合した。Swift 側は [Swift 設計](titiq_swift_design.md)を正とする。
旧試作 `368810600` は比較用。新しい作業は `main` から始める。

Mac の入力処理は [Swift 版](../src/mac/swift_input/IMKController.mm)だけを[製品に組み込む](../src/mac/BUILD.bazel)（`mozc_macos_main_lib`）。
ビルドの指定では変えられない（[#226](https://github.com/nissy/Titiq/issues/226)）。変換・学習には既存の C++ を使う。
作り直す前の [Objective-C++ 版](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm)は取り除いた。その試験と Swift 側の対応は[旧試験の一覧](titiq_old_input_tests.md)で追う。
コードの統合、[品質の判定](https://github.com/nissy/Titiq/issues/139)、[旧の入力の撤去](titiq_swift_design.md#旧受け口と-swift-版の併存と撤去)は別々に行う。

| 知りたいこと | 最初に見る資料 |
| --- | --- |
| どの操作を維持するか | [通常の入力仕様](titiq_input.md)と[Swift のキー表・復旧条件](titiq_swift_input.md)。確定仕様と版ごとの観察を区別する |
| どこで判断し、どう変更するか | 下図と[Swift の設計](titiq_swift_design.md)、[共通の設計原則](titiq_design_principles.md) |
| どこまで確認したか | [旧試験との対応表](titiq_swift_port.md)、[既存機能の照合 #223](https://github.com/nissy/Titiq/issues/223)、[検証範囲と比較基準](titiq_quality.md#いつ何を比べるか) |

[第2-Aの調査](https://github.com/nissy/Titiq/issues/137#issuecomment-7688139883)は旧 `main` の `7c52585d3` が対象。
[第2-Bの設計判断](https://github.com/nissy/Titiq/issues/150#issuecomment-7703243101)と旧試験を移す際の比較元 `1c4a350f6` は経緯の確認に使う。
旧版との差が出たら[資料の扱い](titiq_quality.md#ドキュメントの運用)に従い、同じ操作で結果を比べる。

## 操作から反映まで

図は情報の流れを示す。関数の実行順や新しい通信の追加は規定しない。

```mermaid
flowchart TD
  M[Mac の入力通知] -->|通常ビルド| O[従来の入力処理]
  M -->|Swift 指定| I[IMKController と InputDriver]
  I -->|出来事と実行結果| K[Core 編集状態と次の判断]
  K -->|一度に一つの操作または返答| I
  I --> Lk[MozcLink と MozcBridge]
  Lk <--> C[Client 接続と復元]
  O <--> C
  C --> S[Session 操作と編集の進行]
  S -->|打鍵と編集| R[Mozc Composer]
  R -->|読みとカーソル| S
  S -->|読みと設定| V[Mozc 変換と Titiq の選択保持]
  V -->|文節と選択結果| S
  S -->|要求と保護範囲| Z[非同期補正]
  Z -->|要求に対応する結果| S
  S --> D[表示の組み立て]
  D -->|未確定文字と候補| C
  S -->|確定した範囲と結果| C
  I -->|本文への反映| W[HostAdapter]
  W -->|対象を照合し許可を消費| A[アプリの本文]
  O -->|対象を再確認して反映| A
  I --> P[候補などの表示]
  O --> P
  V --> L[Mozc の学習]
  S -->|補正の拒否と解除| H[Titiq の共有記録]
```

入力中・変換中・未入力の区別と、ライブ設定、一覧の有無、補正待ち、再編集の原文保持期間は別に扱う。
自動予測が見えても手選択とは限らず、確定結果と次の未確定文字が一つの応答に入ることもある。
同じ規則を一つの場所で決めても、アプリへの問い合わせ中に選択や保護状態が変われば再照合する。

## Swift で一打を追う

[Executor.run](../src/mac/swift_input/Executor.swift) は主スレッドで出来事を
[Core.reduce](../src/mac/swift_input/InputState.swift) に渡す。`Step.perform` が指す外部操作を一つ実行し、
結果を次の出来事として戻す。製品では InputDriver が、試験では模型（CoreRig。SDK の呼び出しを確かめる試験では ProofHost）が、変換・表示・時計・道具の起動だけを `ExecutorHost` として差し替える。本文の観測・照合・書き込みは、試験でも製品の `HostAdapter` を偽の欄の Client に通す。`run` は各段階を Core が決めた後、実行の前に `ExecutorHost.observe` に渡し、続けてよいかを受け取る（タイマーの発火による実行も同じ）。続けないと答えた実行は次の外部操作をせずに終える。製品は常に続け、模型は最初の誤りか、CoreRig は 64 段階、ProofHost は 32 段階を超えたところで止め、送信・書き込みの直前の出来事を差し込む。模型のタイマーは製品の発火の処理を保持し、試験が発火させる（[#316](https://github.com/nissy/Titiq/issues/316)）。キーへの返答は一度だけ行う。アプリへの照会中や書き込み中に別の通知が入ることもある。

編集の進行は `Core.state` が所有する。`EditStage` は要求や書き込みの進み具合も含み、
`Core.phase` はそこから取り出す本文の状態。打鍵ごとに独立した編集を作らない。
別の編集に移ったあと、未完了の呼び出しは `ExecutionLedger` で照合し、旧操作の結果で新しい編集を書き換えない。
[状態を抜ける条件](titiq_swift_design.md#書き込みの段階と残す情報)と[割り込みの試験](../src/mac/swift_input/tests/TransitionTests.swift)を対にして確認する。

| 操作 | 判断箇所 | 回帰検査の入口 |
| --- | --- | --- |
| 打鍵を渡し、候補を選ぶ | [KeyRouting](../src/mac/swift_input/KeyRouting.swift) から [MozcLink](../src/mac/swift_input/MozcLink.swift)・[MozcBridge](../src/mac/swift_input/MozcBridge.mm) を経て Client に渡す。変換の意味は Session が決め、[表示](../src/mac/swift_input/Presentation.swift)は結果を使う | [キー表の再生](../src/mac/swift_input/tests/MatrixReplayTests.swift)、[候補と入力先](../src/mac/swift_input/tests/CoreTests.swift) |
| 確定文と次の下線を反映する | [ReplyWrites](../src/mac/swift_input/ReplyWrites.swift) と [WritePlan](../src/mac/swift_input/WritePlan.swift) が手順を分ける。[HostAdapter.apply](../src/mac/swift_input/HostAdapter.swift) で対象を照合し、各書き込みに `Core.issuePermit` が発行した一回限りの許可を使う | [選択移動](../src/mac/swift_input/tests/SplitCommitTests.swift)と[後半の復帰](../src/mac/swift_input/tests/RemainderTests.swift)、[TextEdit の応答再生](../src/mac/swift_input/tests/TextEditTraceReplay.swift) |
| 入力欄を往復する、確定を取り消す | [中断](../src/mac/swift_input/Interrupted.swift)・[復旧](../src/mac/swift_input/Recovery.swift)・[取り消し](../src/mac/swift_input/Undo.swift)で元の欄と編集を照合。Client の復元結果だけで本文の反映を決めない | [二つの入力欄](../src/mac/swift_input/tests/InterruptedTests.swift)、[復旧](../src/mac/swift_input/tests/RecoveryTests.swift)と[取り消し](../src/mac/swift_input/tests/UndoSafetyTests.swift) |

たとえば「今日は」を確定して「い」を続ける場合、後半は新しい打鍵から生まれる。
先頭文節だけを確定した場合は元の変換の残りが後半になる。両者の由来は `replay_key_after_commit` で区別する。
Swift 版は[部分確定の判定](../src/mac/split_mark.h)で、最初から位置を照会できない欄と、途中で保護や位置が変わった場合を区別する。
実際の反映と照会結果が一致しない場合の限界は [#211](https://github.com/nissy/Titiq/issues/211) で追跡する。

## 現行の入口と変更目標

以下は共通の変換処理と、取り除いた従来の Mac 入力処理に対する第2-Bの受入条件。表は第2-Bの目標として [#150 の範囲決定](https://github.com/nissy/Titiq/issues/150#issuecomment-7703243101) で合意し、#138 で実装した。部分確定の残り（[#174](https://github.com/nissy/Titiq/issues/174)）と反映と照会の不一致（[#211](https://github.com/nissy/Titiq/issues/211)）は Swift 版で追跡中で、関わる行は完了とみなさない。Swift 版だけの保護の変化は [#257](https://github.com/nissy/Titiq/issues/257) で追う。
Swift での同等性を示すには、上の対応箇所と実アプリの結果も照合する。

| 現行の入口 | 更新する情報と失効の境界（目標） | 変更前から比較する操作 |
| --- | --- | --- |
| [Session](../src/session/session.cc) の SendCommand、ExecuteCandidateCommand | 操作の対象と成否を管理。行の照合と選択、選択と確定を区別。期限や編集が変わったら見直す | 補正待ちの古いクリック、有効な選択、移動失敗、確定途中の失敗 |
| [Composer](../src/composer/composer.cc) と Session の ConvertReverse | 読み・打鍵・カーソルは Composer。再編集の原文と由来は読みを準備しただけで失効させない。原文を保持する間は、補正に選択時の前文だけを使い、確定履歴で補わない。初回同期・一覧・失敗時の復旧とは別の判定。確定・中止で終了 | `ReconversionKeepsOnlyItsOwnPrecedingTextUntilEscape`：選択直後、Esc後、文字種変更後のSpace。前文の省略・明示空・指定・世代、古い応答を区別 |
| [EngineConverter](../src/engine/engine_converter.cc) と [Converter](../src/converter/converter.cc) | 通常変換・辞書は Mozc。Titiq は読み範囲と手選択を保持。境界変更・重なる編集時に再評価し、確定した分だけ消費 | 英単語の再分割、数字連動、右文節を選んだまま先頭だけ確定 |
| Session の AdvancePendingZenzLiveCorrection と [補正の実行](../src/session/zenz_live_corrector.cc) | Session が編集・設定・期限から応答の採否を決める。同じ編集で要求だけ更新する場合も古い応答を退ける | 期限の前後、同じ読みの再入力、取消後の応答、手選択後の遅延 |
| Session の FillLiveDisplay、OutputPendingLiveConversion と [表示](../src/engine/engine_output.cc) | 採用済みの状態から表示。削除後の表示保留は補正要求なしでも成立。再描画は期限を延長しない | 追記、削除、保留中の確定、候補に戻せない補正 |
| [Mac](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm) の applyEdit、handleEvent と [Client](../src/client/client.cc) の PushHistory | Mac は各書き込みの対象、Client は復元用の未確定分。受信と本文反映を区別。対象が変われば古い置換を止める | 同じ欄での下線終了、欄の往復、再描画、確定後の選択移動と再接続 |
| Session の FinishCommit、Undo と [拒否記録](../src/engine/zenz_rejection_store.h) | 確定ごとに学習先と結果を区別。別の確定の履歴を代用しない。全消去後に以前の記録を戻さない | 部分確定直後の取消、学習だけ取り消した後の本文取消、二つの欄で同じ拒否 |

## 変更例と反例

### 文節を変更したあとで全体候補を選ぶ

[#171](https://github.com/nissy/Titiq/issues/171) の対象は[状態表の E](titiq_input.md)。
「あ｜md」の後半を縮めると「あ｜m｜d」になる。「AMD」は先頭の候補一覧から明示的に選べる。
「AMD」を選ぶと、三文節分の読み「あmd」を覆う一つの未確定文節として表示する。
続く Enter で全体を一度だけ確定し、学習が有効なら「あmd」に対する「AMD」を学習する。
両モードの [`ResizeEnglishSuffixAllowsExplicitWholeCandidate`](../src/session/session_test.cc) で選択直後と確定後を分けて検査する。

- [Segments::Resize](../src/converter/segments.cc) は、変更した範囲にまたがる旧候補を前の文節から外す。固定した候補が外れたときは区切りだけを保ち、別の候補を固定しない。
- 手前で終わる固定済みの複数文節候補は、[Converter](../src/converter/converter.cc) が再変換前に読みを一つに結合する。先頭の読みだけに表記を固定すると、後ろの読みが再び変換されてしまう。
- [RewriterUtil](../src/rewriter/rewriter_util.cc) は全体候補を先頭に置けるかを判定する。手動で区切った複数文節に全体候補を出すときは、現在の選択を優先する。
- [EngineConverter](../src/engine/engine_converter.cc) は注目位置や手動の区切りをまたがない候補を自動で選ぶ。手動の区切りが有効な間は、同じ「1」でも先頭の数字と「1+0=」の計算結果を[別の候補](../src/engine/candidate_list.cc)として選べる。通常変換は表記でまとめ、補正候補で従来の順序を変えない。
- [表示](../src/engine/engine_output.cc)と[確定・学習前の結合](../src/converter/converter.cc)は選択された候補の文節数をそのまま使う。表示だけ短く数えると、先頭確定で後ろの読みまで消費し得る。

境界と候補の寿命は [`ResizeInvalidatesOnlyCandidatesCrossingTheChange` と `ResizeReleasesInvalidFixedValueButKeepsBoundary`](../src/converter/segments_test.cc)、
手前の固定は [`ResizeAfterFixedMultiSegmentCandidate`](../src/converter/converter_test.cc) で検査する。
再選択と注目位置は [`ResizeMultiSegmentBackToExistingBoundary`、`FocusKeepsWholeCandidatesOnEachSide`、`SameValueWithDifferentCoverageIsSelectable`](../src/engine/engine_converter_test.cc)、
通常の候補順は [`MixedLetterNamesKeepOrdinaryChoices`](../src/session/session_test.cc) と照合する。

### 補正中に候補を選ぶ

[既存の検査と例外](titiq_design_principles.md#まず一つの操作を追う)を先に確認する。
ライブ変換オフで最初の Space の後に古い通知が来ても要求を保つ。有効な選択が成立したら遅い補正から守る。
確定の途中失敗まで含めると、次の三つの判断を分ける必要がある。

1. 変換側で成立した読み範囲と残りを確かめる。候補一覧への掲載、自動昇格、明示選択を区別する。[上流との比較](https://github.com/nissy/Titiq/issues/178)で確認した境界保護を参考にし、通常の英語候補を維持する。
2. [#180](https://github.com/nissy/Titiq/issues/180) では Session の `ExecuteCandidateCommand` がその結果を使う。
   `ResolveCandidateOwner` は現在の読み・行・設定を照合する一度だけの操作入口で、成功の可否照会には使わない。
   キーとクリックの `SubmitSuggestion` は未知の行、確定拒否、文字なしの設定操作、本文確定を
   変換側の結果から区別する。拒否時は試行した変換状態を採用しない。
   選択は成立し確定だけが不成立なら、選択で補正待ちを終えるが確定・学習・Undo は進めない。
   [状態表と検査名](titiq_input.md#commands-visible-text-and-late-corrections)を参照。
3. 表示側は採用された状態から描画する。アプリへの再描画でも本文を置換し得るため、Mac は書き込み対象を再確認する。

下位の異常は応答を差し替えた模擬試験で確認し、通常の macOS 操作から同じ異常に到達する条件は未確認。
古い通知を受け付けないことと、物理キーやページ移動が現在の変換を待つ規則は別。表示の組み立てと期限の管理は
[#181](https://github.com/nissy/Titiq/issues/181) で扱う。

### 補正待ちの表示と期限

[#181](https://github.com/nissy/Titiq/issues/181) では、候補操作の成否を決める Session と、
採用済みの状態を出力に写す処理を分けた。表示の再生成は候補の選択、確定、学習、待ちの開始を行わない。

| 状態 | 更新者・失効する条件 |
| --- | --- |
| ライブ変換オンの追記 | 読みの編集が前の補正要求を取り消す。新しい変換ができたら、待つ間だけ以前の表記を保持できる。採用された応答または期限切れで、保持を解除する。 |
| ライブ変換オンの削除 | 該当する表記と新しい読みを表示するが、補正要求も期限も作らない。次の編集か、候補を使う操作で保持を終える。ここから実際に補正を開始する場合は、その時点で期限を持つ。 |
| ライブ変換オフの Space・再変換 | 読みを表示して以前の自動候補を退ける。現在の要求の応答または80 msの期限から通常変換を成立させる。設定・保護による独立の失効は維持する。 |
| 同じ読みの新しい編集・入力欄の切替 | 旧応答は再描画を起こさず、現在の予約を置き換えない。Mac は現在の下線と入力先を再照合してから書き込む。 |

ライブの300 msは、表示保留と実際の要求それぞれの起点を使い、早い方を採用する。
`CurrentZenzCheckDeadline` はコールバックと打鍵で共通。取り出せる応答は先に判定し、期限後に新しい検査を発行しない。
待機関連の既存の数値と、補正を候補にできない場合の操作は変えない。
[状態表と検査名](titiq_input.md#commands-visible-text-and-late-corrections)を参照。

### ひらがなへの補正で元の漢字を残す条件

通常補正で「荷物を宿に預けて」を「荷物を宿にあずけて」に変える提案が来たとき、
[Mozcの辞書経路](../src/converter/immutable_converter.cc)で提案位置の単語を照合する。
元の単語が確認中の文にもあり、読みと区間が一致し、次のどちらかに当たる場合に表記を維持する。

- 活用語や助詞を含む単語で、漢字とひらがなが混在し、元の単語と提案の左右の接続IDが一致する。
- 「予約した方」のように、漢字表記の非自立名詞や名詞接尾辞が同じ種類のひらがな表記に変わる。

同じ区間・読み・接続IDで別の漢字表記も候補経路にある場合は、元の漢字を固定しない。
「痛い」を「い＋たい」に直すように区切りが変わる場合も補正を続ける。
全文の比較案や表示済みの候補を再現する操作には、この単語の判定を適用しない。

表記を維持した位置は同じ補正中、そこまでの文字列が変わらない間だけ再提案と追加採点の対象から外す。
[ZenzVerifyFixer](../src/session/zenz_verify_fixer.cc) は直前の採点を使って後続の補正を探す。
この再開は最大3回で、待ち時間の起点は変えない。手選択・固定・ユーザー辞書等の保護とは独立して扱う。
[打鍵試験](../tools/titiq_verify/scenarios/session.json) の `zenz_spelling_guard.*` で
ライブとSpaceの表示およびEnter確定後の全文を確認する。

通常・ライブ変換の初回検証で、隣接する2文節の連語照合によって実際に先頭へ上がった文節は、
Zenzの提案が通常の採用基準を満たし、かつその位置での対数確率差が3以上の場合にだけ修正を試す。
弱い提案は飛ばして次の位置を調べる。2回目以降の検証や追加比較の基準は変えない。
対象は初期の検証用候補で両文節の読みと表記から計算した一時的な識別値が一致する場合に限る。
再変換、読み訂正、ユーザー由来の保護範囲がある場合には適用しない。
直前の履歴や副詞を挟む照合、複合語の辞書検索、元から先頭だった候補にはこの印を付けない。

### 補正後に文全体を比較する条件

通常の入力で3文節以上あり、先頭候補と同じ読みの別表記をZenzが支持するときは、
[ZenzVerifyFixer](../src/session/zenz_verify_fixer.cc) がその文節を差し替えた文を最大4通り用意する。
各文節の上位8候補を参照し、手選択・固定・辞書などで保護された範囲は変えない。
選択範囲の再変換や、すでに拒否した補正を見送った場合は追加採点しない。

[Session](../src/session/session.cc) は通常補正と同じ期限を使う。
完了した採点の所要時間から次の1回を見積もり、検証と反映のために16 msを残せない場合や、
得点差が十分な場合は次の依頼を送らない。採点済みの文だけを対象に、元の文を3点超上回り、
再変換結果が全文一致し、保護と拒否の確認を通った案を採用する。
追加採点の失敗・期限超過では通常補正の結果を維持する。

追加採点した文を再変換すると、変更していない文節まで別表記になる場合がある。
[EngineConverter](../src/engine/engine_converter.cc) は、文節数・読み・区切りが一致し、
変更する文節に採点した表記が出た場合に限り、ほかの文節を採点元の表記に戻せる。
同じ表記の候補があれば先頭へ移し、なければ採点元の候補を使う。文字列だけは差し替えない。
手選択、固定、辞書・履歴による保護や採点元の固有名詞があるときは復元しない。
変更先や復元先の固有名詞も保護する。復元の可否は全文を確認してから決める。
ライブ表示をSpaceで候補に移す際も同じ採点元と変更箇所を使う。
[打鍵試験](../tools/titiq_verify/scenarios/session.json) の `zenz_preserve_date.*` で表示と確定文を照合する。

遅れて届く応答と確定は [Sessionの回帰試験](../src/session/session_test.cc) で確認する。

### 変換の一部を確定できない場合

[#179](https://github.com/nissy/Titiq/issues/179) では、ライブ変換オン・オフとも、
一回の確定内で候補の一部だけが変換エンジンに残らないようにする。
以前は、下位で二つ目の候補に失敗したときでも、上位は指定された分を確定済みとしていた。
これは失敗を模擬して検査する条件で、通常入力での発生は未確認。

| 変換中の操作・条件 | 読み・表記と確定 | 学習・取消 |
| --- | --- | --- |
| 先頭確定または注目までの確定。一つ目または二つ目以降の候補が成立しない | 読みは減らさず、確定結果を出さない。候補クリックによる選択自体が成立したときは、その選択を表示する | 学習や取消の記録を追加しない。直前に成立した確定を取消の対象に保つ |
| 先頭または注目までの確定が成立し、後ろが残る | 対象の読みを一度だけ消費し、残りの変換を保つ | この操作の取消だけを追加。新たな変換学習はまだ行われず、前の確定の学習を取り消さない |
| 注目までの範囲が末尾まで届く、または先頭候補が全体を覆う | Enter と同じ全確定。いずれかの候補が不成立なら何も確定しない | 成功したときだけ通常の全確定と同じ学習・取消 |
| テキストを確定しない設定コマンドを選ぶ | 従来どおり設定コマンドを実行。変換の確定失敗とは別 | テキスト確定の取消を追加しない |

[Converter](../src/converter/converter.cc) は元の区切り上で候補の番号・範囲を一括検査し、
全部が成立する場合だけ固定・結合する。[EngineConverter](../src/engine/engine_converter.cc) は
成功したときだけ確定結果・注目位置・選択を進める。[Session](../src/session/session.cc) は
実際の成立後に読みと取消を更新する。不成立なら再描画だけを行い、次のキーは残った変換に対して処理する。

下位の原子性は [`CommitChoicesRejectAllBeforeChangingAnySegment`](../src/converter/converter_test.cc)、
選択・結果は [`RejectedCommitKeepsBothChoicesAndReading`](../src/engine/engine_converter_test.cc)、
前回の取消と、次の Enter・Esc・追記・削除は
[`RejectedCandidateCommitKeepsEarlierUndo` と `RejectedFullPrefixLeavesTheNextKeyEditable`](../src/session/session_test.cc) で検査する。
キーに割り当てられた一連の操作も不成立で止める
（[`RejectedPrefixStopsTheCommandSequence`](../src/session/session_test.cc)）。
結果を受け取ったアプリが本文に反映できたか、遅い補正をいつ失効させるか、すでに成立した学習の取消は、ここでは扱わない。

### 先頭確定後に残る候補

[#169](https://github.com/nissy/Titiq/issues/169) では、先頭だけが確定して右の注目文節が残る場合、実際に消費した読みで位置をずらし、同じ読み範囲・候補・由来が新しい一覧にあるときだけ注目し直す。一覧番号は候補の手がかりで、同じ表記でも覆う文節や由来が違えば代用しない。右へ移る前に固定した候補の並びと、#165 の数字連動の由来は変えない。再表示から候補選択の処理を再実行せず、連動や学習を増やさない。候補が消失・変化した場合は現在の候補に戻り、後の追記で旧表記を再生させない。

[両モードの実辞書検査 `PreserveAChoiceOutsideTheCommittedPrefix`](../src/session/session_test.cc) は MS-IME の Ctrl+Down、注目までの確定、全確定を比較する。[下位の模擬検査](../src/engine/engine_converter_test.cc) では一覧の番号変更・候補の消失・範囲と由来の相違・同音の区間での連続確定・文字種の候補も照合する。macOS の既定 Enter が先頭だけを確定する、という意味ではない。

### 同じ入力先で下線が終了した場合

[#173](https://github.com/nissy/Titiq/issues/173) の境界は、入力欄が同じかではなく、元の未確定編集が続いているか。
[従来版](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm)はクリック後の編集を、欄を離れたときと同じ
`AnchoredMark` で扱った。送信と描画の両方で元の範囲を確認し、確認が取れない古い編集は変換と候補を分離する。
照会中に新しい編集が入れば、古い返信で書き込まず、新しい編集も消さない。

アプリが下線の長さをゼロと報告した場合と、範囲を取得できない場合を区別する。
従来版の継続判定と、Swift 版が通常の打鍵時に行う照会の違いは
[両設定の動作表と検査](titiq_input.md#continuing-an-edit-in-the-same-mac-field)を参照。
Swift 版では [Recovery.swift](../src/mac/swift_input/Recovery.swift)（`observed`） が観測した下線と編集状態から、入力を続けるか、元の範囲を再確認するか、古い編集を終了するかを決める。
次の新しい入力の置換先と未反映分の復旧は [#174](https://github.com/nissy/Titiq/issues/174)。

### 同じ表記の学習方針だけを変える

| 判断 | 使う事実 | 混同を防ぐ対照 |
| --- | --- | --- |
| 順位 | Mozc の候補、辞書・履歴、固定や補正による並べ替え | 先頭候補でも明示選択とは限らない |
| 補正保護 | 手選択と辞書・履歴・固定などの対象範囲 | 保護対象でも学習が許可されるとは限らない |
| 手選択 | 操作が成立した読み範囲と現在の表記 | 連動で変わった数字、同じ表記で範囲が違う候補 |
| 学習 | 確定した範囲、由来、操作、保存制限、記録先別の成否 | AI の表記をそのまま確定、同じ表記を選択、選択に失敗 |
| 補正の拒否・解除 | 明示操作、対象の確定、外部の保存制限 | [通常の欄離脱の検査](https://github.com/nissy/Titiq/issues/167#issuecomment-7699274063)と[入力元が保存を禁じた場合](titiq_input.md#when-an-input-source-says-not-to-save)を比べ、予測・文節の学習と補正の拒否・解除を別々に確認する |
| 取消 | その確定で実際に生じた作用と後発操作 | 本文の確定 ID だけでは学習の成立を保証できない |
| 再入力 | [確定直後と再起動後の比較](titiq_quality.md#確定した本文と次回の候補を比べる)で、次の先頭候補と保存先ごとの記録を別々に見る | 同じ表記でも辞書・履歴・補正からの候補を区別する |

[#140](https://github.com/nissy/Titiq/issues/140) の[連語の順位調整](../src/rewriter/collocation_rewriter.cc)は、従来の照合が成立しないとき、通常・ライブの自動変換で入力全体が1〜2文節なら表記全体も照合する。上位12件、先頭とのコスト差3453以内で、一文節だけの置き換えで一致する表記が一つならその候補を先頭にする。初めから一致する場合や、手動で区切った場合、予測にはこの追加処理を適用しない。表記全体がひらがなだけなら読みそのものと区別できないため、この処理では順位を引き上げない。登録元は[既存の連語辞書](../src/data/dictionary_oss/collocation.txt)。照合は確率的なため、OSS版のフィルタ生成時の目標誤陽性率を一照会あたり `1e-10` に下げた。測定で変わった表記は登録元と照合する。

連語の右側は元の自立語に加え、先頭と比較する候補が同じ読みで、ともに漢字に「し」または「する」が同じ形で続く場合は漢字部分でも照合する。「原因を追究」で「原因を追究し」「原因を追究する」を扱い、従来の「追究し｜た」の照合も維持する。

連語による順位変更では、隣接文節、直前の履歴、副詞を挟んだ文節、表記全体のどれを使う場合も、現在の先頭と先頭に上げる候補の両方を調べる。ユーザー辞書の語を一部に含む候補、利用者が選んだ候補、変更禁止や先頭禁止の候補などは先頭から外さず、先頭への引き上げ対象にもしない。別の候補を先頭に上げると、残る候補の相対順は保たれるが、保護した候補も含めて途中の順位は一つずつ下がる。隣の文節を判断するために保護した表記を参照しても、その候補の属性は変更しない。

自動で二文節に分かれたときは、両方の読みがそれぞれ自立語部分と一致し、前が名詞で後ろが固有名詞でなく、片方以上が一般名詞なら、つないだひらがなの読みを変換辞書でも完全一致検索する。現在の辞書設定を使い、異なる表記やユーザー登録などが混じる場合はこの根拠を使わない。数字を含まない漢字表記が一つに定まれば、同じ品詞の一般名詞の候補だけを入れ替え対象とする。たとえば「統合」に続く「かんじ」で「統合漢字」に合う「漢字」を優先する。文節の区切りは維持し、連語との競合時には順位を変えない。後段のAI補正は従来どおり適用する。

通常・ライブで候補を選び直したときは、次の順で一つの操作を追う。表示のための照会だけで保存や取消を進めない。

1. [候補の移動と確定](../src/engine/engine_converter.cc)で、`FocusSelectedCandidate` が選んだ候補と、確定時の `SingleChoiceAt(0)` を照合する。ライブ編集の読み範囲の保持と、同じ文脈で次回の補正を防ぐための選び直しの記録は別に扱う。
2. [文節履歴](../src/rewriter/user_segment_history_rewriter.cc)が保存条件を確認する。次回の照会では履歴が一致しても順位が変わらない場合がある。[HistoryMatchIsIndependentOfPromotion と ContextualChoiceRequiresExactMatch](../src/rewriter/user_segment_history_rewriter_test.cc)で区別する。
3. [変換器](../src/engine/engine_converter.cc)の `FinishConversionRanking` は表示と補正の照合で共通。ライブ編集の復元で範囲や先頭が変わり得るため、復元後に固定を再照合する。`ConvertForCheck` で保護範囲を取り、[Session](../src/session/session.cc)で届いた補正案が範囲を守るか確かめる。
4. 確定を取り消したら、[その確定が持つ学習の記録](#今回の確定に対応する学習だけを取り消す)をたどる。予測の確定は[文節との照合](#予測の確定と通常文節の照合)も確認する。

[#428 工程3・4](https://github.com/nissy/Titiq/issues/428) の照合では、文節履歴の得点が正だった候補を `segment_history_match` で識別する。この値はその照会での一致だけを表す。順位の移動、明示選択、同じ前文での確定を保証しない。再照会では履歴を使えない場合も含めて初期化する。履歴削除や補正保護の根拠には従来の属性を使う。

| 条件 | 順位と保護の関係 |
|---|---|
| 自動順位で先頭禁止（`NO_TOP`） | 変換器の自動順位の制約を適用する。 |
| 通常の単文節に本人の固定がある | 固定の登録と再適用は読み・表記・対象文節数・コマンド除外を共用する。先頭禁止でも既存の固定が自動順位に優先する。 |
| 保護中または複数文節 | 固定を再適用せず、固定によるAI保護も行わない。 |
| 手選択・辞書・履歴属性と固定が重なる | ライブ編集は固定の後に復元する。復元後に初めて単文節になる場合も含め、最終的な単文節の先頭候補が固定の読み・表記に一致すれば、辞書・履歴属性の有無にかかわらず全体を守る。 |

[候補一覧の「固」](../src/renderer/mac/CandidateView.mm)は、表示中の単文節の読みと表記に保存済みの固定があることを示す。[一覧の操作](../src/renderer/mac/mac_candidate_interaction.cc)ではこの印から固定を解除できる。新規の固定や補正保護の可否は印だけでは決めない。たとえば文節の読みが「こうしょう」、表記が「考証」でも、候補自身の読みが「こうしょ」の場合、模型では `pinned` が真でも `pin_eligible` は偽で、固定による全体保護は付かない。[常設の反例試験](../src/engine/pin_privacy_test.cc)は保護範囲を検査する。表示用の値は[工程7の追加試験](https://github.com/nissy/Titiq/issues/428#issuecomment-7910243669)で確認した。実際の候補一覧にこの組が現れるかは未確認。

ライブと Space の補正は `BeginVerification` で同じ保護範囲から対象語と読み位置を取得する。保護語があれば最終候補を照合し直し、読み位置が分かる語は位置も照合する。ライブでの開始時機や応答の失効条件は別に管理する。

通常の Space とライブ変換で確認した保護範囲を示す。

| 重なる条件 | 確認した動作 | 回帰試験 |
|---|---|---|
| 人名・ユーザー辞書・文節履歴の一致 | 保護対象の人名は維持する。履歴得点だけでは保護せず、通常は保護しない地名もユーザー辞書にあれば守る。 | [ZenzVerifyProtectsUsersWordsAndNamesNotPlaces](../src/session/session_test.cc) |
| 同じ人名・組織名が繰り返される場合や、別の語に同じ表記が含まれる場合（[#490](https://github.com/nissy/Titiq/issues/490)） | 辞書の保護対象を出現ごとに判定する。先行する語の表記の長さが変わっても、保護した語は同じ読み位置に同じ表記で残す。候補に読みがない文節は文節の読みで後続の位置を数える。 | [ZenzProtectsEachOccurrenceOfAName](../src/session/session_test.cc)、[NameOffsetsAfterAnEmptyCandidateKey](../src/engine/engine_converter_test.cc) |
| 固定せず専門語「戻り値」を辞書に登録し、後ろの「方」から「型」への補正を提案 | 「戻り値」は維持する。同じ補正の拒否記録があれば「戻り値の方」、なければ「戻り値の型」で確定する。 | [ZenzCheckProtectsOnlyTheUsersWordInItsSegment](../src/session/session_test.cc) |
| 辞書・履歴に一致する単文節を固定（[#439](https://github.com/nissy/Titiq/issues/439)） | 「戻り値の方」を固定すると「方」も維持する。固定解除後は辞書・履歴の語の範囲だけを守る。 | [PinProtectsSuffixEvenWithDictionaryOrHistory](../src/engine/pin_privacy_test.cc)、[zenz_keeps_pinned_user_word_suffix](../tools/titiq_verify/scenarios/editor.json) |
| 打鍵「くだしあ」に訂正候補「下さい」がある | 訂正後の読み「ください」に対する固定だけではこの候補を先頭にせず、保護もしない。入力した読みに対する固定なら先頭にして全体を守る。 | [TypingCorrectionUsesThePinForTheTypedReading](../src/engine/pin_privacy_test.cc) |

[#427](https://github.com/nissy/Titiq/issues/427) では、通常・ライブとも単文節で先頭以外を明示的に選び、確定後の読み・表記・直前の確定表記が選択時と一致した場合に限り、文節履歴に専用の照合情報を追加する。前の文節は変換器が保持または再構成した直前の `HISTORY` を使う。前文がない場合、同じ読みの連続、予測、複数文節、読みと候補キーが異なる場合は対象外。以前の履歴から手選択を推定しない。本文から再構成した前文の読みが表記そのものの場合、今回の読みの候補に前の表記があれば連続の可能性があるため除外する。候補にない同音語までは判別できない。

手選択の記録は、同じ直前表記と読みの組ごとに最後に選び直して確定した語だけを残す。文節履歴の固定長4バイトに表記の指紋を保存するため、指紋の衝突は区別できない。アプリから前文が渡された場合は、その末尾に直前表記の全体が一致するときだけ記録・照合する。履歴削除は表示時の前文の照合結果を使い、後続の文節があっても先頭文節の該当する記録を消す。直近の確定を取り消すと削除済みのものを除き直前の記録に戻る。

選び直した語が同じ条件で文節履歴の照会時とAI照合時にともに先頭なら、AI照合でその文節全体を守る。履歴照会後に読み・表記・直前の確定表記が変わったら適用しない。通常変換とライブ変換の単文節で、文節履歴の最高点が同点なら、更新時刻より同じ文脈での手選択を優先する。候補の追加や履歴の点数変更は行わず、削除メニューの判定規則も変えない。専用の記録は同じ文脈での履歴削除と確定の取消に従い、Ctrl+Delete による補正拒否とは別に扱う。

[#140](https://github.com/nissy/Titiq/issues/140) では、同じ組に手選択の記録がない場合、先頭のまま確定した単文節の表記の指紋を同じ履歴に別枠で保存する。確定の前後で直前の表記・読み・表記が一致する場合に限り、予測・保護中・履歴無効・同じ読みの連続は除く。次回、履歴による並べ替え前の先頭と一致すればその位置を保つ。別の候補を引き上げたり、AI補正から保護したりはしない。取消や該当する履歴の個別削除が実行されたときは手選択と同様に処理する。先頭を確定した記録だけでは履歴削除メニューを出さない。既存の2万件の保存枠を共有する。

学習対象だけを変えるなら、[変換側の判定](../src/engine/engine_converter.cc)の `IsExplicitLiveChoice` と `FIXED_VALUE` の使用箇所を調べる。
[LiveChoiceLearningAtDirectCommit](../src/session/session_test.cc) は混在時の属性を確認する検査で、永続化は別途確認する。順位や補正保護まで変えていないか照合する。
現行の候補統合で由来を識別できない場合は記録し、表記の一致だけで学習範囲を広げない。

[#428 工程2](https://github.com/nissy/Titiq/issues/428) では、通常変換とライブ変換の候補操作が成立した時点で同じ候補IDを使い、先頭の訂正候補の明示選択とライブ用の記録を判定する。一覧の表示や部分確定後のフォーカス復元は新しい選択に数えない。変換取消後のひらがな確定は Session で別に判定し、再変換へ選択を持ち越さない。

両モードで部分確定後に残る候補と、ライブで再適用する編集には、元の文節から得た読みと文字単位の範囲（`ReadingRange`）を使う。訂正候補の読みや表示から範囲を推定しない。部分確定後は元の文節ごとの長さや候補の由来も照合する。ライブで複数文節の選択を一つに復元する場合は、結合した読みと範囲を使う。

[#165](https://github.com/nissy/Titiq/issues/165) では、文節フォーカスの連動で、右側の同じ数字・同じ読み範囲の全角・半角が実際に変わった場合にだけ、既存の `LiveEdit` に連動結果を残す。以前の表記を再適用せず、明示選択としても扱わない。`IsExplicitLiveChoice` は読み範囲と候補を照合してから補正保護・学習に渡す。右の候補を利用者が改めて選んだら、その操作が優先する。表記を更新しても、読み範囲が一致する手動の区切りは残り、同じ表記・異なる範囲を別に選べる。[両モードの実辞書検査](../src/session/session_test.cc) と [由来・範囲の単体検査](../src/engine/engine_converter_test.cc) がこの違いを検査する。先頭確定後の未編集部分の復元規則は [#169](https://github.com/nissy/Titiq/issues/169) で別に扱う。

[#175](https://github.com/nissy/Titiq/issues/175) では、Session が [`BeginInput`](https://github.com/nissy/Titiq/blob/71d02e565/src/session/session.cc#L1551-L1594) で入力元の指定と未確定の編集に残る制限を確認してから、[欄離脱時の `SUBMIT`](https://github.com/nissy/Titiq/blob/71d02e565/src/session/session.cc#L1693-L1700) に `is_private_input` を付ける。
この順序で、[予測と文節の履歴を読み取り専用にする処理](https://github.com/nissy/Titiq/blob/71d02e565/src/request/conversion_request.h#L305-L321)と、入力元の保存禁止による補正拒否の更新・学習取消の制限を区別する。
[文節履歴の保存条件](https://github.com/nissy/Titiq/blob/71d02e565/src/rewriter/user_segment_history_rewriter.cc#L717-L730)も確認する。
保護された変換・予測は、通常の Undo が残した保留中の保存変更も行わない。本文の確定・取消は別に扱う。

応答の `private_input` は Client に制限された操作だと知らせ、非公開の確定を再接続用の Undo 履歴に残さない。再生で未確定の制限を再現できない場合は、表記が一致しても復元を成立させない。明示解除後の新規編集の開始時は、直前の非公開語への学習リンクを切る。

### 入力履歴の学習と自動表示

[#158](https://github.com/nissy/Titiq/issues/158) で「辞書と学習」の「学習機能」に変換と予測の学習をまとめる。自動表示を切って「お世話になっております」を確定し、次に「おせわ」と打つと、入力中には履歴を出さず、標準の Tab で予測を求められる。学習対象、順位と件数の制約はそのまま。

[製品の初期値](../src/config/config_handler.cc) では、ルビだけの入力パネル、入力履歴とシステム辞書からのサジェスト自動表示をオフにする。項目ごとに未設定の場合と初期値へのリセットに適用し、明示的に保存した値を維持する。ライブ変換と学習は有効のままで、候補や訂正を表示するときのルビも維持する。

| 学習機能 | 変換と予測の新規学習 | 履歴からの手動予測 | 履歴からの自動予測 |
|---|---|---|---|
| 有効 | 可 | 可 | 自動表示がオンなら可 |
| 有効（新規学習はしない） | 不可 | 可 | 自動表示がオンなら可 |
| 無効 | 不可 | 不可 | 不可 |

シークレットモードでは履歴を記録・参照しない。入力先が保存を禁じた場合の書き込み禁止やパスワード欄の保護を優先する。プレゼンテーションモードは学習の選択を変えず、手動・自動の予測をともに止める。自動表示がすべてオフでも解除できる。

- [入力履歴の自動表示](../src/protocol/config.proto) は以前からの `use_history_suggest` をそのまま使う。以前オフを選んだ人も自動表示はオフのまま、「学習機能」に従って記録と Tab での履歴利用ができる。自動表示の切り替えは編集中の語の学習許可を変えない。
- 破損や空ファイルでは学習と参照を止める。読み込み直すか、本人が初期化して復旧する。ファイル自体の消失と初回起動、正規の旧設定と区別できない破損は判別できない。
- [予測の要求](../src/request/conversion_request.h) は混合変換などで自動でも予測種別が同じになるので、[明示した予測操作](../src/engine/engine_converter.cc) だけに印を付ける。表示済みの候補は末尾から展開しても元の順、消費範囲と学習元を保つ。履歴の消去や利用条件の変更では保持中の一覧を捨てる。手動選択済みの未確定文字は同じ編集の確定と取消に残し、以前の一覧をクリックして確定することはできない。

### 予測の確定と通常文節の照合

[#428 工程6](https://github.com/nissy/Titiq/issues/428) では、予測の確定結果をそのまま使い、通常変換の文節としても学習できるかを別に調べる。

| 操作 | [変換器](../src/engine/engine_converter.cc)が文節の照合を要求する条件 |
|---|---|
| 予測を直接、全体確定 | 混合変換とゼロ入力予測の設定がともにオフで、履歴を利用する場合 |
| 候補に移動してから全体確定 | 上と同じ条件に加え、予測の候補に移動した記録が残っている場合 |
| 通常変換、予測の一部だけを確定 | この照合を要求しない |

[確定処理](../src/converter/converter.cc)は保護設定や文節数などを確認した後、前回の保留中の取消を整理してから[通常文節との照合](../src/converter/suggestion_learning.cc)を行う。読み全体を通常変換し、文脈による並べ替え後の候補で表記を一意に説明できる複数文節を優先する。次に予測が持つ複数文節、逆引きした複数文節、元の単文節の順に、辞書と通常変換の双方で読み・表記・区切りを確かめる。順位は通常変換の候補から取る。

照合が成立したときだけ、元の取消 ID を持つ文節履歴用のデータを渡す。照合できなくても予測の確定・学習・取消は元の経路を通る。[直接確定と移動後の比較](../src/engine/engine_converter_test.cc)は `SuggestionLearningEligibilitySurvivesFocus`、[照合できない予測の取消](../src/converter/converter_test.cc)は `UnprovenSuggestionKeepsPredictorUndo` で確認する。

### 今回の確定に対応する学習だけを取り消す

[#168](https://github.com/nissy/Titiq/issues/168) では、本文の確定 ID と学習を戻すための ID を分ける。`FinishConversion` で予測・文節・文節の区切りのどれかの履歴に実際に取消記録ができたときだけ、`TakeLearningUndoId` でその ID を Session の本文 Undo 記録へ移す。本文 Undo のない句読点の直接確定は、同じ ID を本文 Undo の外の記録に持つ（下の表）。変換器の現在の文節や、直前に成功した別の確定からは借りない。文節の既存キーの更新を、今回新しく足した候補の記録として削除しない。文節と区切りの取消は、同じ [LearningUndo](../src/rewriter/learning_undo.h) が持つ（[#494](https://github.com/nissy/Titiq/issues/494)）。下の「文節」の決まりは区切りにも当たる。同じ読みの区切りを後の確定が書き換えたら、前の確定の取消ではその読みを戻さない。

[#428 工程5](https://github.com/nissy/Titiq/issues/428) では、本文の取消時に学習を残す設定を [Session::ResolveLearning](../src/session/session.cc) で判定する。Backspace と本文 Undo は取消時点の設定に従う。明示的な学習取消はその設定にかかわらず学習だけを戻す。本文の削除範囲の検証と補正拒否の取消は、それぞれの操作側に残す。

- [UndoConsumesOnlyTheStoresThatLearnedThisCommit](../src/converter/converter_test.cc) は予測のみ・文節のみ・両方・どちらもなしの4通りで、同じ確定に二度取消を要求しても、今回の取消記録だけを消費し、先行確定の取消記録が残ることを検査する。
- [OldCheckAfterRetypingSameReading](../src/session/session_test.cc) は同じ読みの再入力中と確定後に、前の補正要求のコールバックを再送し、予測の学習回数と取消対象を照合する。実モデルの応答を遅らせる試験は含まない。
- 通常の履歴削除は予測・文節の両方に要求し、打鍵訂正由来の候補は対応する訂正記録を削除する。非表示は抑制辞書への登録であり、[補正拒否](../src/session/external_persistence_test.cc) とも保存先が異なる。[削除と非表示の分岐](../src/converter/converter.cc)を参照。
- [#442](https://github.com/nissy/Titiq/issues/442) では、Backspace 後に残った部分の照合を元の入力欄に限定する。予測は取り消した分の再登録を保留し、文節は削除を保留する。変換器とその複製が共有する識別子を変換要求に渡し、両履歴とも保存時の識別子ごとに直近の保留を持つ。別の欄の入力や保護中の照会では消費しない。元の欄のリセットや移動で対応が切れた時点で、予測の再登録を取りやめ、文節の取消を残存部分なしで完了する。予測は取消直後から履歴が変わっていれば再登録しない。途中まで残った語から新たに作る短い語には取消時の記録がないため、削除された語や、確定後に予測履歴への登録（直接追加を含む）を挟んだ既存語は更新しない。保存しない保護中の確定は登録に数えない。文節は後の確定が更新したキーを削除対象から外す。
- 入力欄のリセットや外部操作で文脈が変わると識別子を更新する。古い識別子は再利用せず、保留の領域は各履歴の取消キャッシュと同じ設定で上限を設ける。識別子は保存・送信しない。[通常・ライブの欄切替と連続削除](../src/session/session_test.cc)と[削除済み予測の再登録防止](../src/prediction/user_history_predictor_test.cc)を参照。実アプリの通知順は段階末の確認に残す。
- [入力欄の終了と保留の上限（#446）](https://github.com/nissy/Titiq/issues/446)　Undo や候補照会の複製は元の欄と識別子を共有する。最後の所有者がなくなると、リセットと同じく予測の再登録をやめ、文節の取消を完了する。文節の保留は同じ変換器の履歴内で管理し、同じ欄の保留を置き換える前や、17件目で最古の保留を外す前に、その保留だけを残存部分なしで処理する。後の確定・明示削除は巻き戻さず、対象が空になった保留は件数から外す。[欄の破棄前後の履歴一致](../src/session/session_test.cc)と[上限前後の順位](../src/rewriter/user_segment_history_rewriter_test.cc)で確認する。
- [保護中の変換要求と欄の終了（#483）](https://github.com/nissy/Titiq/issues/483)　利用者の入力の変換要求は、`EngineConverter::RequestBuilder` が編集の context（保護と前の文）と欄の識別子から作る。別の要求の代わりに作る要求は `ConversionRequestBuilder::From` で写し、保護を引き継ぐ。どちらも通らない作り方は [check_learning.py](../tools/check_learning.py) で止める。保護中やシークレット中に欄が終わったときは、文節と区切りの取消を書き込まずに終了の印だけを付け（`LearningEnd::kWhenAllowed`）、書いてよい次の変換か確定の前に、残存部分なしで完了する。終わった欄の保留は、変換エンジンを入れ替えるときに新しい側へ移す。次の場合は移せず、取消は完了しないまま学習が残る。プロセスの終了、新しい側が履歴ファイルを後から読み直したとき、保留が上限に達しているとき。

| 状態・操作 | 本文 | 予測・文節の学習 |
| --- | --- | --- |
| 後ろを残す先頭提出 | 成立した先頭だけに本文 Undo が付く | まだ変換学習を確定しない。前の確定は確定も取消もしない |
| 通常確定、実質の全確定 | 同じ本文 ID の範囲だけを戻す | その確定の学習記録だけを、Undo 時の保持設定に従って一度扱う。保存禁止や記録なしも本文と区別 |
| 先頭を提出したあとに残りを確定 | 末尾の Undo では、すでに反映した先頭を残す | 今回学んだ範囲に提出済みの先頭も含まれ得る。残した先頭は次入力の文脈で照合する |
| 表示中の AI 補正の確定（手で選んだ語を学べた場合を除く） | 本文 Undo が付く。確定した表記の文字数だけを消し、読みの入力中に戻す（補正のない文は変換中に戻る。[#485](https://github.com/nissy/Titiq/issues/485)） | 補正は学習しない。前の確定の学習は確定も取消もしない |
| 明示的な学習取消 | 本文は変えず、後の本文 Undo は可能 | 今回の学習記録だけを消費。次の打鍵で同じ本文が前にあっても、取消分を登録し直さない |
| 確定のあと打って消した文字のあとの Backspace、本文 Undo のない句読点の確定 | 打った文字は本文に届いていないので、Backspace は確定した本文を消す。句読点の確定は本文 Undo を作らない | 最後の確定の学習で本文 Undo が持たないものは、Session の 1 か所（本文 Undo の外の記録）に置く。打鍵や下線の中の編集で本文 Undo から移したもの（複製しない）と、句読点やライブ変換の選択の直接確定のものが入る。扱いは本文 Undo の記録と同じで、Backspace（Revert）は Undo 時の保持設定に従い、明示的な学習取消は取り消す。本文 Undo を終える操作（パススルーのキー、リセット、入力欄の交代、IME のオン・オフ）と次の確定では、学習を残して終える。下線の中の削除・編集・変換の取消では終えない。モード変更、入力欄の種類の変更、保護の始まりでも終えない（[#329](https://github.com/nissy/Titiq/issues/329)）。保護中の打鍵・確定では置かず、アプリへ渡す Undo のあとは終える。句読点の直接確定は、同じキーで確定した語の記録を引き継ぐ（b8690065、[#315](https://github.com/nissy/Titiq/issues/315)、[#330](https://github.com/nissy/Titiq/issues/330)） |
| 確定のあと、確定前の状態で割り当てのない取消キー（Esc、MS-IME 配列の Ctrl+Z など） | アプリへ渡す | ほかのパススルーのキーと同じく、学習を残して本文 Undo と上の記録を終える。直前に確定したかでキーの役割を変えない。確定前の状態で Revert を割り当てた配列では、そのまま取り消す（[#330](https://github.com/nissy/Titiq/issues/330)） |
| クライアントの文脈の版（Context.revision）が変わったあと | アプリへ渡したキー、クリック、ツールの文字など、Session を通らない操作で、カーソルが確定した本文から離れたかもしれない | クライアントは、自分の本文 Undo の対象を終えるのと同じ所で版を進める（Swift 版は `advanceContext`、ツールの結果も含む）。Session は最後に見た版を持ち、実行する命令（SendKey・SendCommand）で版が変わっていたら、処理の前に本文 Undo と、Backspace による学習取消の記録を終える。照会（TEST_SEND_KEY・PREPARE_UNDO・GET_STATUS）は、変わっていれば使えないものとして答えるだけで、記録は変えない。版のない命令と最初の 1 回は、何もしない。本文は読まないので、同じ語がほかの場所にあっても取り違えない（[#328](https://github.com/nissy/Titiq/issues/328)）。Cmd+V のように、キーもクリックも Titiq に届かないままアプリが本文を変える場合がある。Swift 版は、最後の書き込みがカーソルを置いた位置（`Resting`）を下線のない間だけ持ち、次の観測で読めた選択がそこから動いていたら（選択範囲ができた場合も）、最初の要求の前に版を進める。本文 Undo のない確定と、打って消したあとにも位置を持つ。版が進むと位置も失う。位置を答えない欄、保護中、確定の位置を確かめられなかったとき、カーソルが同じ位置に戻る変更は、見分けられない。カーソルの位置を遅れて答えるアプリでは、動いていなくても版が進み、学習が残ることがある（[#415](https://github.com/nissy/Titiq/issues/415)） |
| 別の入力欄で同語を後から保存 | 先の確定に対する本文 Undo は独立 | 後発の操作が変更した予測項目は、古い状態で上書きしない。安全に差を分けられない項目は取り消さない。後発の明示選択と共通する文節履歴キーも削除しない |

先に単独で学んだ語、本文 ID が失効した通知、無変更の下位拒否や照会は別扱い。Mac が下線の残る部分確定を通常操作で取り消せることを前提とせず、削除対応を指定した Session に直接要求して調べる。`UndoUsesLearningFromTheSpecificCommit`、`ExplicitLearningCancellationDoesNotRelearnUnchangedText`、`EarlierUndoDoesNotOverwriteALaterSameWord`、`CancelOnlyNewPreferencesWithoutUsingText` を参照。共有の補正拒否を発生順に戻す規則は [#176](https://github.com/nissy/Titiq/issues/176) で別に扱う。

変換した語が同じ確定の前文にもある場合、予測の頻度と前文からの連鎖を一つの項目として一度だけ、確定前まで戻す。`RevertRestoresAWordThatWasAlsoTheLeftContext` がこの重複と通常取消・学習のみの完全取消を検査する。

### 別の入力欄で同じ AI 補正を拒否・解除したとき

[#176](https://github.com/nissy/Titiq/issues/176) では、読み・変換前・補正後が同じ組に対して、各欄の確定で成立した拒否・解除を共有ストアで順序づける。同じ決定がすでに有効でも、その後の独立した確定は別の決定として扱う。Session は対応する本文 Undo にだけ取消用の印を持ち、本文の取消が成立して保存の制限がなければ、その決定だけを取り除く。新しい方から見て最初に残っている決定が有効になる。候補表示・旧通知・準備だけの Undo はストアを書き換えない。予測・文節の学習取消 [#168](https://github.com/nissy/Titiq/issues/168) とは別。

| ライブ変換 ON・OFF 共通 | 最初の Undo の後 | 両方の Undo の後 |
| --- | --- | --- |
| 無登録 → A 拒否 → B も拒否 | どちらを先に戻しても残った拒否が有効 | 無登録 |
| 登録済み → A 解除 → B も解除 | どちらを先に戻しても解除されたまま | 元の拒否が有効 |
| 無登録 → A 拒否 → B 解除 | A のみを戻すと解除のまま。B のみを戻すと A の拒否が有効 | 無登録 |
| 登録済み → A 解除 → B 拒否 | A のみを戻すと B の拒否が有効。B のみを戻すと A の解除が有効 | 元の拒否が有効 |
| 両欄の判断後に履歴全消去 | 旧 Undo で追加・解除しない | 全消去を維持。消去後に成立した新しい判断も旧 Undo で変更しない |
| 保存禁止の欄で同じ判断 | 保存にも他の欄からの Undo にも影響しない | 禁止中の本文 Undo も共有ストアを変更しない |

永続ファイル `zenz_rejections.tsv` は有効な拒否の集合と順番だけを従来の形式で保持する。決定の所有と順序の比較は同じプロセスの共有ストア内だけ。Undo が失効した決定より古い操作には戻らず、その差分を永続化しない。同じ確定中の重複は一つにし、別の範囲で両方の判断がある場合は従来どおり解除を優先する。容量で忘れた拒否を旧 Undo から復活させず、解除の取消で他の拒否を追い出さない。

ファイルがあるのに読めない間は、ファイルに触れない（[#486](https://github.com/nissy/Titiq/issues/486)）。「ない」と確かめられたときだけ空で始める。その間の判断は起きた順にメモリに持ち、次に断る・解除する・取り消すときに読み直す。読めたら、ファイルの内容に順に当てて保存する。照会だけでは読み直さない。読めない状態が続くと、新しい判断は変換サーバーの終了まで効く。それまでの記録を守ることを優先する。待てる判断は1000件までで、超えると古いものから落とす。落ちたのが解除なら、読めた後に元の拒否が戻る。

予測の学習は、起動時にファイルから読み、読めたらその後は読み直さない。文節・区切りの学習のファイルは、起動時と変換データの差し替えのときに開く。どれも単語登録では読み直さず、そのとき読み直すのは利用者辞書だけ（[#491](https://github.com/nissy/Titiq/issues/491)）。変換データを差し替えるときは、予測の学習を保存前の分も含めてそのまま引き継ぐ。読めなかった場合は次の節。

### 学習のファイルや鍵を読めないとき

[#492](https://github.com/nissy/Titiq/issues/492) の決まり。読めないファイルを空の内容で上書きしない。判定は[保存ファイルの読み書き](../src/base/stored_file.h)にまとめる。

| 状態 | 条件 | ファイルの扱い |
| --- | --- | --- |
| ない | 親フォルダーを開けて、その中にないと確かめた。空のファイルも2回続けば同じ | 新しく作る |
| 読めた | 全部のバイトを読み、中身の検査も通った | 使う |
| 壊れている | 全部のバイトを読めたのに検査に通らない。変わっていないファイルで2回続いたときだけ | 元の名前に `.broken` を付けて一つだけ残し、新しく作る |
| 一時的に読めない | 上のどれとも確かめられない | 触れない |

鍵も同じ。鍵を読む処理は鍵を作らない。一度読めた鍵はメモリに持ち、鍵のファイルを失っても同じ鍵を書き戻す。書き込みは一時ファイルに書き、同期してから改名する。

**予測の学習**（[保存先](../src/prediction/user_history_storage.h)）は、読めない間の確定・追加・削除・消去を起きた順に[覚え](../src/prediction/user_history_operation_log.h)、読めたファイルに同じ関数で当て直す。確定と追加は1000件までで、超えると古いものから落とす。削除と消去は落とさない。読み直しは裏で行い、打鍵を待たせない。きっかけは保存の機会、変換データの差し替え、消去、終了。前の二つは30秒空ける。その間の保存は、覚えた操作があれば失敗を返す。取り込んだ後に、取り込む前の確定を取り消しても、ファイルにあった分は変えず、その確定の1回分が残る。

**文節・区切り・文字幅の学習**（[保存先](../src/storage/lru_storage_file.h)）は、読めない間は閉じたまま。学習が来たら裏で確かめ、確かめが済んだ次の学習で、最初の照会より前に開く。それまでの学習は持てない。文節の1件の削除だけは覚え、開いた直後に消す。`.merge_pending` は、読めたら一度だけ取り込んで消し、読めなければ残し、壊れていれば `.broken` を付けて残す。

| 利用者の消去 | 消すもの |
| --- | --- |
| 学習履歴のクリア | 文節・区切り・文字幅の本体・一時ファイル・`.broken`・`.merge_pending`。断った補正の本体・一時ファイル。予測のファイルの中の打ち間違いの学習。予測と鍵の `.broken`。壊れて読めない予測の本体（消すときは、壊れた鍵の本体も一緒に） |
| 全入力履歴の削除 | 予測の本体・一時ファイル・`.broken`、鍵の `.broken`、印のファイル。壊れた鍵の本体 |
| 1件の削除、未使用の履歴の削除 | 本体の中の対象だけ。`.broken` には消した語が残り得る |

打ち間違いの学習は予測のファイルの中にあるので、読めない間の学習履歴のクリアは、番号だけを書いた印のファイル（`.history.db.cleared`）に残す。次に読めたとき、その番号がファイルにまだなければ一度だけ当て、番号も一緒に保存してから印を消す。消せなかった消去は失敗を返す。全入力履歴の削除は、鍵をその場で2回読み、壊れていれば控えに残さず消す（[#509](https://github.com/nissy/Titiq/issues/509)）。使える鍵と、いま読めないだけの鍵は消さない。後の保存で壊れていると分かった鍵も、控えに残さず消す。

学習履歴のクリア・未使用の入力履歴の削除・全入力履歴の削除は、どれかの保存先に残った可能性があれば、設定画面まで失敗を返す（[#497](https://github.com/nissy/Titiq/issues/497)）。変換エンジンが予測・文節・区切り・断った補正の結果をまとめ、`Output.error_code` で返す。[ClientInterface::ClearResult](../src/client/client_interface.h) は、消せなかったことと、サーバーが答えなかったことを分ける。設定画面は、消せなかったときは「一部の学習が残っている可能性」を、答えがなかったときは今までの文を出す。サーバーの空の応答も、答えがなかったものとする。消すものがなければ成功。例外は二つ。ほかの学習の保存が失敗している間は、学習履歴のクリアと未使用の入力履歴の削除は、消すものがなくても失敗を返すことがある。未使用の入力履歴の削除は `.broken` に触れないので、そこに語が残っていても成功を返す。

残る限界:
- 終了まで読めなければ、その間の予測の学習と削除は失われる。消せなかった消去は、次の起動で戻ることがある（失敗として知らせる）。
- 読めない間は、空白をはさんだ起動前の語とのつながりを足せない。
- `.merge_pending` を取り込んだ後、消すことも空にすることもできないと、次の起動でもう一度取り込まれ、その間に消した項目が戻り得る。
- 起動後に 2 回続けて壊れて見えた入力履歴は、その後に正しく戻っても、次に学習して保存するまで読み直さない。
- 読み込んだ後に起きた読み取りの失敗と、電源断の直前の保存は守れない。
- 前の版の Titiq で保存すると、反映した消去の番号が消える。印が残っていれば、もう一度クリアが当たる。

実辞書・合成補正の両欄を使う `SharedZenzDecisionsFollowBothEditorsUndo` は両モードで最初・両方の Undo、本文の再通知、同じ入力の補正と一時ファイルの再読み込みを確認する。`PrivateReaffirmationDoesNotOutlivePublicUndo` で非保存の対照、`UndoCannotRestoreAcrossClearOrStoreRestart` と `UndoDoesNotRecreateEvictedDecisions` で共有ストアの失効を確認する。入力欄は別 Session として操作する検査であり、複数の OS プロセスによるファイル競合や、実アプリからその配置に自然に至ることを示すものではない。

### 一部だけ反映されたとき

送信前に編集が失効したら旧要求を止める。送信後に対象が変わったら旧応答で別の編集を書き換えない。
[#174](https://github.com/nissy/Titiq/issues/174) では「この」を挿入した後、本文の成立分と
UTF-16 の挿入位置を照合できる場合を扱う。アプリの選択が動いたら残りの「箸」を移動先へ挿入せず、
まだ書いていない文字と元の対象だけを同じ欄で保持。復旧できるのは元の位置を再確認できた場合だけ。
書き込み済みか不明な操作は再実行しない。Client の復元履歴はサーバー側の編集を表し、本文反映を示さない。
先頭を再送せず、接続継続と再接続の両方で次の打鍵まで確認する。
最終応答を失い成否を確認できなければ結果不明として扱う。下線が戻っても学習の一致まで保証しない。
最初から位置を取得できない欄の扱いは[動作表とテスト](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)を参照。
後半を書いている途中で選択変更と打鍵が割り込む条件は #174 で引き続き検証する。

[実装単位と取り込み順](https://github.com/nissy/Titiq/issues/138) ・
[保守性を測る固定5題](https://github.com/nissy/Titiq/issues/149#issuecomment-7688182778) ・
[統合検証](https://github.com/nissy/Titiq/issues/139)
