<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# Titiq の入力処理を変更するときの設計原則

**一つの規則を変えるとき、その判断箇所と、影響する操作を確かめるテストを指せるようにする。**
最優先は、利用者が書いた本文を失わず、別の場所に書き込まないこと。

これは[設計監査](https://github.com/nissy/Titiq/issues/137)で現行実装を点検するための初版。
以下の原則はレビューの判断基準であり、現行実装がすべて満たすかは監査で確認する。
掲載した関数名とテスト名は [v2.1.0](https://github.com/nissy/Titiq/tree/v2.1.0) 時点のもの。
既存の振る舞いは[状態とキーの対応表](titiq_input.md)の `Keep`（合意済み）と
`Current`（観察した動作）を区別して読む。構成の変更は[目標設計と移行計画](https://github.com/nissy/Titiq/issues/150)で判断する。

## まず一つの操作を追う

例として、**補正を待つ間に届いた候補クリック**を考える。
「クリックが来たら補正を止める」とすると、もう閉じた一覧から届いた通知でも、最初の Space による変換が消えてしまう。

| 操作前の状態と出来事 | 守る結果 | [Session の回帰テスト](../src/session/session_test.cc) |
| --- | --- | --- |
| ライブ変換オフ。最初の Space で自動表示の一覧が消えた後に古い行の通知が届く | 最初の変換要求と期限を保つ。Enter の確定結果、学習、取り消しは通知がない場合と同じ。 | `StaleCandidateWhileSpaceCheckIsPending` |
| ライブ変換オン。自動表示中の候補を選ぶ | 操作が成立した場合だけ手選択を優先する。同じ番号でも表記が違う行で選択を変えない。 | `CandidateClickWhileLiveCheckIsPending` |
| 入力を取り消し（`REVERT`）、同じ読みを打ち直した後、前の要求の応答が届く | 読みが一致しても古い応答を採用しない。 | `OldCheckAfterRetypingSameReading` |

[入力先をまたぐ通知](titiq_input.md#candidate-windows-when-switching-input-fields-on-mac)は
Mac 側で送信元を照合する。[Session](../src/session/session.cc) では
`CommandPolicy::For` で操作を分類する。候補の選択・強調・確定は `ResolveCandidateOwner`、
固定・解除は `UpdatePinnedCandidate` で対象を調べる。
候補の移動や確定自体も失敗し得る。**通知の受信、対象の照合、操作の成功を区別する。**
有効な行が見つかった段階で先に待機を捨てない。
例えば、照合後の確定失敗と、文字を挿入しない正常な操作を区別できるかは、
上の表だけでは確認できない。[確定と学習の監査](https://github.com/nissy/Titiq/issues/147)で別途調べる。
処理を追う順序は[一つの操作の流れ](titiq_input.md#following-one-operation)を参照する。

## 状態を所有する場所

### 1. 一つの情報に更新責任を一つ定める

状態を増やす前に「何を表すか、誰が更新するか、いつ無効になるか」を答える。
同じ事実を複数箇所で独立に書き換えて手動同期しない。編集は入力先ごとに扱う。
同じコントローラーを再利用しても、A の未確定文字を B の入力に含めない。

履歴や表示のためには、異なる時点の値が必要になる。保存する範囲と用途を限定する。

- [選択範囲の再編集](titiq_input.md#editing-a-selection-on-mac)では、Esc で戻す原文、編集中の表記、変換に使う読みの寿命が違う。変換に失敗したら、現在の編集内容とカーソルを保つ。
- 表示した候補を保持しても、選択時の設定まで巻き戻さない。[入力設定の更新](../src/session/ime_context.cc)の `RefreshSuggestionInput` と `LiveSuggestionUsesCurrentPrivacySetting` を参照する。

### 2. 同じ判断は共有し、変わり得る事実は再確認する

キーとクリックで同じ規則を別々に実装しない。一方、アプリへの問い合わせ中に別の入力が始まることがある。
問い合わせの前後で、同じ規則を使って入力先・対象範囲・保護状態を再確認する。
重複を取り除く際は、**間に何が変わり得るか**を先に調べる。

### 3. 操作前の状態と設定からキーの意味を決める

[候補操作の表](titiq_input.md#candidate-keys-by-state)から対象行を選ぶ。
自動で予測が見えている入力中と、利用者が候補を選んだ状態を区別する。
ほかの状態から求められるフラグを重ねて持たない。
直前に F7 を押した、文節を移動した、という理由だけで Space に特別な経路を足さない。
連打自体を認識する場合は[かなキーの連続押下](titiq_input.md#consecutive-kana-presses-on-mac)のように、
認識の期限、どの打鍵を消費するか、何で途中の記録を解除するかを決める。

## 操作を実行して結果を反映する場所

### 4. 判断・実行・結果の反映を分ける

可否の照会だけで選択や学習を進めない。実行が失敗した場合に残す状態と取り消す処理を先に決める。
関数の戻り値やキーを処理したかを示す `consumed` だけで、編集や学習の成否を判断しない。
例えば Session の `TestSendKeyCancelKeyIsReadOnlyUntilSendKey` は、同じキーの照会と実行で
`consumed` がともに偽でも、変換の取り消しが実行時だけ起きることを確かめる。

結果を無視したり、同じ確定を成功するまで送り直したりしない。再試行するなら、再実行しても二重反映しない根拠を示す。

### 5. 表示は編集状態から作る

再描画を候補の手選択、確定、学習のきっかけにしない。表示文字列から元の読みや文節の境界を推測しない。
再描画前の確定に必要な「最後に利用者に見せた表記」は、次の表示や編集で失効する記録として扱う。
[表示中の接頭部を扱う処理](../src/session/live_conversion_presentation.cc)と
[境界のテスト](../src/session/live_conversion_presentation_test.cc)では、読みと表記の長さが異なる場合も確認できる。

### 6. 非同期処理には有効期間を持たせる

開始時に対象の編集と要求を識別する。取消後も応答は届き得る。
採用時は要求の世代、読み、対象の変換、手選択、現在の設定、応答と期限の順序を確認する。
固定時間の待機で順序を推測しない。時間切れでも通常の変換を失わないようにする。
[補正待ちの操作表](titiq_input.md#commands-visible-text-and-late-corrections)で、
入力継続、削除、選択、確定、無応答を比較する。
期限を過ぎて結果を取りに来た場合は、結果の用意と期限判定のどちらを先に処理したかを調べる。
現行の `AdvancePendingZenzLiveCorrection` では取得できる応答を先に扱う。

### 7. 本文の反映と学習・取り消しの対応を保つ

文字列の一致だけでは置換する場所を決められない。「日本日本」の隣の語や、
「😀🍎後」の先頭の絵文字だけを置換する場合を試す。😀 はセッションで 1 コードポイント、
[Mac の文字列](https://developer.apple.com/documentation/foundation/nsstring/length)では UTF-16 で 2 単位になる。
入力先、編集、位置、本文を必要な範囲で照合し、対象を特定できないときに推測で上書きしない。

Mac の `invokeUndo` は `PREPARE_UNDO` で内容を確認し、置換が成立したときに同じ確定 ID で `UNDO` を送る。
照会や置換の中断で学習を戻さない。取り消しが成立した場合、確定語の学習を残すかは設定に従う。
確定処理中に始まった新しい入力を、前の確定の後始末で消さない。
[再接続](titiq_input.md#reconnecting-during-input)で過去の確定や学習を再実行しない。
[Mac の回帰テスト](../src/mac/mozc_imk_input_controller_test.mm)の
`ReturningToSelectedRestoredWordKeepsTheFirstKey`、`UndoReplacesOnlyTheCommittedUtf16Range`、
`UndoRequiresTheApplicationToAcceptTheMark` と、
Session の `UndoLearnsAccordingToTheAppliedReplacement` を参照する。

## 変更の範囲を決める

### 8. Mozc の既存機能を活かす

[Composer](../src/composer/composer.h) が持つ読みと、[EngineConverter](../src/engine/engine_converter.cc) が持つ選択・文節を起点に調べる。
既存機能の利用、組み合わせ、責任の整理で足りるかを確認する。
例えば「選択を保つ」という要望でも、文節を行き来するときと読みが変わるときで調べる場所が異なる。

| 操作 | 判断を追う場所 | Session の回帰テスト |
| --- | --- | --- |
| 両モードで候補を選び、右、左と文節を移る | `SegmentFocusInternal` から `SegmentFix` と `RestoreSegmentFocus` を追う。往復しなかった場合と、次の候補の順序を比べる。 | `ReturningToSegmentKeepsCandidateOrder` |
| ライブ変換オンで「きょう」と「は」に区切り、削除して打ち直す | `RememberLiveEdit` と `RestoreLiveEdits` を追う。「は」だけを消すと区切りを保ち、「きょう」まで削り込むと解除する。 | `EditingInsideResizedSegmentReleasesBoundary` |

移動の直後だけ候補を選び直す処理を足さない。独自処理を選ぶ場合は理由と通常変換への影響を残す。

### 9. 文脈の取得と履歴の利用を別々に保護する

[Mac の入力保護](titiq_input.md#reading-text-before-the-cursor-on-mac)では、保護が始まった時点で扱いが変わる。

- 開始時から保護中なら、通常のキーは本文を読まずにパスワード入力として扱う。明示的な選択再変換だけは選択部分を読み、周辺文を付けずにパスワード入力として送る。
- 本文の照会中に保護が始まったら追加取得を止め、取得済みの周辺文を破棄する。通常のキーはパスワード入力として送り、選択再変換は要求自体を中止する。
- 通常キーの送信後に保護が始まっても、同じ編集への応答は受け取る。新たに本文を読む前に保護を再確認する。`KeyContextKeepsTheReplyWhenProtectionChangesDuringSend` を参照する。

履歴や検証データについても次を守る。

- [シークレットモードと固定候補](titiq_input.md#candidate-pins-and-incognito-mode)では、設定と入力元のどちらから指定されても固定候補の参照・変更を抑止する。候補表示後に設定が変わる経路も試す。
- 実際の入力内容をログ、常駐プロセスの環境変数、Issue に残さない。検証用の文字列と一時プロファイルを使う。

### 10. 変更は一つの責任範囲で説明できる大きさにする

変更前に同じ規則を通る経路を洗い出す。入力欄の間で書き換え可能な編集状態を共有しない。
巨大な共通クラス、過剰な分割や依存の追加、将来のためだけの抽象化、循環依存、テスト専用の本体分岐を避ける。
置き換えた処理と呼び出し元を一緒に整理する。移行中に新旧の経路を並存させる場合は理由、担当、旧経路を除く条件を記録する。

## レビューで残すこと

資料と実装が食い違ったら、[ドキュメントの運用](titiq_quality.md#ドキュメントの運用)に従って根拠と影響範囲を確認する。

変更の根拠、対象の状態表の行、影響するほかの操作、確認結果、戻し方を PR からたどれるようにする。
不具合修正では修正前に失敗する例と修正後の結果を示す。動作を保つ整理では同じテストが変更前後で通ることを示す。
例外が必要なときは、通常の規則を適用できない根拠、対象範囲、解除条件と反例のテストを示し、独立レビューで確認する。
ユーザーの合意が必要な仕様変更や本文・プライバシーの保護を、例外の記載だけで省略しない。

[実装箇所の探し方](titiq_input.md#where-to-change-behaviour) · [品質の判定方法](titiq_quality.md) · [各 PR の確認項目](https://github.com/nissy/Titiq/issues/138)
