<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# Swift 入力と統合版の試験対応

[#223](https://github.com/nissy/Titiq/issues/223) で追う Swift 版の試験対応表。旧ブランチの `d37e791f9` からの検証記録は各時点の結果として残す。
先行確認版 `7a405ebd3` を [#222](https://github.com/nissy/Titiq/pull/222) で `main` の `c759ed183` に統合した。以後の結果には対象コミットとビルドで選んだ[入力処理](titiq_architecture.md)を添える。
[設計の移植契約](titiq_swift_design.md#コードレビュー後の移植契約)と[実アプリの4操作](titiq_swift_input.md#再検証が必要な実アプリの操作)を分けて追う。
比較元は [統合版 `1c4a350f6` の Mac 試験](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm) 166本。数える単位は旧試験名で、Swift Testing が各引数に展開する件数とは異なる。
末尾の対応表では旧試験を `1c4a350f6` に固定し、Swift の試験は本書と同じ版のファイルを参照する。比較元に含まれない [#211 の修正後の条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)は[第6回以降の検査](#第6回レビュー後の検査211)で別に追う。

旧試験は [コントローラー生成時](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L479-L491) に Client と描画先を注入し、専用サブクラスから内部の処理を呼ぶ。
このため旧試験全体をリンク先の変更だけで共用することはできない。製品に試験専用の呼び出し口は設けない。
Swift 側では [CoreRig](../src/mac/swift_input/tests/CoreRig.swift) と [FakeDocument・DocumentClient](../src/mac/swift_input/tests/FakeDocument.swift) を共有し、本文・報告内容・呼び出し結果・割り込み時点・各欄を別々に設定する。CoreRig は製品の Executor と HostAdapter をそのまま動かす。欄の答え方（反映しない・例外・問い合わせ中の出来事）は偽の Client で、変換の応答・表示・時計・タイマーは CoreRig が ExecutorHost として与える。欄の切り替えなどの割り込みは、Executor が各段階を実行する前の観測と、変換・編集の呼び出しの中に差し込む（[#316](https://github.com/nissy/Titiq/issues/316)）。
実際の保護設定は変更せず、保護の変更は模型で再現する。入力の分類・通信・学習と実際のアプリ動作は、この試験だけでは保証できない。

**②の開始時点**　`71d02e565` では同名47本、別名15本、Swift 側の対応未確認104本。過去の分類を示し、同名でも全分岐の同等性を意味しない。

**普段の入力を照合した後**　同名47本、[別名24本](#別名で移した条件)（今回の[9本](#普段の入力で移した条件)を含む）、対応が残る95本の計166本。95本の内訳は今回[一部を移した9本](#普段の入力で一部を移した条件)と、それ以外の86本。旧試験ごとの対応を数え、試験の合否、実アプリの確認、機能の有無は別に扱う。

**取り消しを照合した後**　同名66本、別名24本、[対応が残る76本](#旧試験でのみ照合した項目)の計166本。今回、[取り消しと再変換の19本](#同名で移した試験)を両モードの試験に移し、`UndoNeverGuessesBetweenIdenticalSpans` は一部だけを移した。対象は統合先の `67f7ce0ff` と試験・資料の差分で、製品コードは変更していない。開発用・最適化版とも257本中、失敗は下記①で分類済みの6本だけ。いずれも変換応答を与えた模型で、実アプリの動作と学習結果は未確認。

## 未決だった3場面の決定（2026-12-17）

2026-12-17 の[ユーザーの決定](https://github.com/nissy/Titiq/issues/223#issuecomment-7803424063)により、下記の表と比較記録にある「要承認」「変更未承認」の3条件を次のとおり扱う。過去の検査結果は当時の記録として残す。実アプリで前提が起きるかは、いずれも未確認。

| 条件 | 決定 | 検査 |
| --- | --- | --- |
| 再変換の下線をアプリが付けなかった後の Space | 変換は始まっていないので、ふつうの Space とする。選択した文字は空白に置き換わる。直前の失敗でキーの役割を変えない | [Swift](https://github.com/nissy/Titiq/blob/e0f144663/src/mac/swift_input/tests/SplitSafetyTests.swift#L733)と旧受け口の同名の試験。期待値を決定に合わせて変更 |
| 部分確定の後半の位置は分かっているが、今のカーソル位置だけを読めない（保護中を除く） | Swift 版は編集キーを消費し、後半を保留する。書き込み先の照合とキーごとの扱いは[下の表](#後半を書くか待つか捨てるか)を参照 | [待つキー](../src/mac/swift_input/tests/RemainderTests.swift)（`editingKeyWaitsForTheCaretOfTheRemainder`）、[書き込み直前に読めない場合](../src/mac/swift_input/tests/RemainderTests.swift)（`editingKeyWaitsWhenTheCaretDisappearsBeforeTheWrite`）、[その他のキー](../src/mac/swift_input/tests/RemainderTests.swift)（`otherKeysStillLeaveTheUnplacedRemainder`）、[別の位置と保護](../src/mac/swift_input/tests/RemainderTests.swift)（`editingKeyDoesNotWaitAfterTheCaretMovedOrProtectionBegan`）、[本文の不一致](../src/mac/swift_input/tests/RemainderTests.swift)（`editingKeyDoesNotRestoreAfterAChangedPrefix`）、[下線の報告との矛盾](../src/mac/swift_input/tests/RemainderReportTests.swift)（`reportedMarkOutweighsAnUnreadableCaret`）、[遅れた補正](../src/mac/swift_input/tests/RemainderTests.swift)（`lateCorrectionKeepsTheUnplacedRemainder`）、[最後の報告が書き込み先か](../src/mac/swift_input/tests/RemainderReportTests.swift)（`remainderNeedsItsOwnCaretInTheLastReport`）、[結果不明を再送しない](../src/mac/swift_input/tests/RemainderReportTests.swift)（`ignoredRemainderIsNotWrittenAgain`）。旧受け口は変更せず、`SplitCommitUnavailableCaretDefersReturn` は旧受け口でのみ不合格 |
| 後半の下線を書いている間の文字入力 | [#174](https://github.com/nissy/Titiq/issues/174) で両版の扱いを統一。下線が終了済みならアプリに渡す。残っている場合は本文を守り、[位置を照合できたときだけ一度入力](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac) | `nativeKeyDuringRemainderPreservesTheClause`と旧受け口の同名試験。実アプリでの割り込みは未確認 |

### 後半を書くか、待つか、捨てるか

**現行の Swift 版、ライブ変換オン・オフ共通。** 前半の確定後、同じ欄・同じ編集に、元の位置が分かる未送信の後半がある場合を扱う。前半直後の照合で書き込みを見送った場合、次のキーで改めて照合する。書き込みを開始した後は、結果が分からなくても再送しない。

[書き込み先の照合](../src/mac/swift_input/EditProof.swift)（`verifyCommit`）は、前半の本文を読む前後に行う。カーソルを読めない間は本文を読まない。前半を確定した同じ呼び出しの中で、置換前の下線と文書長を確認できた場合だけ、位置の一時的な取得失敗に対して一度だけ照合をやり直す。確定や書き込みを繰り返さない。前半の表記が変わる場合も取得できた文書長を使い、後半が既に残っている場合の重複を防ぐ（[#252](https://github.com/nissy/Titiq/issues/252)、[両モードの試験](../src/mac/swift_input/tests/ChangedSplitPrefixTests.swift)）。必要な文書長や前半の本文を照合して不一致・取得失敗なら復帰不可。下線の終了と挿入位置は最後の報告で確かめる。

| 下線の報告 | 元の位置に選択なし | カーソルを読めない | 別の位置・範囲選択あり |
| --- | --- | --- | --- |
| 長さがある | 復帰不可 | 復帰不可 | 復帰不可 |
| 終了（長さ0） | 続ける | 未確認 | 復帰不可 |
| 隠れている（位置・長さとも `NSNotFound`） | 前半直後の[条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)を満たす場合だけ終了と扱う。再試行では最後まで隠れていれば未確認 | 未確認 | 復帰不可 |

次の打鍵では、保護中や、すでに別の位置・範囲選択を観測した場合は、書き込みを試さず「復帰不可」に進む。対象外のキーも復帰を試さない。照合に成功した場合は後半だけを一度戻してからキーを処理する。下表は次の打鍵で書き込みを開始できなかった場合の[保留の判断](../src/mac/swift_input/WritePlan.swift)と[キーの返し先](../src/mac/swift_input/InputState.swift)。「破棄」は未送信の後半だけを指す。

以下はアプリに打鍵を渡しても旧下線を置換しない場合の扱い。後半の位置を再照合できる欄では、保留できる変換操作は最後の照合まで待つ。旧下線が残っていて復帰できない場合は後半の予約を破棄し、本文の保護だけを残す。終了が分かるまで、文字や Return はアプリに渡さない。途中の照会失敗を下線の終了とみなさない（[#220](https://github.com/nissy/Titiq/issues/220)）。

| キー | 未確認 | 復帰不可 |
| --- | --- | --- |
| Return・Space・Delete・Tab・Ctrl+N などの変換操作 | 保留してキーを消費 | 破棄してアプリへ渡す |
| 矢印 | 保留してアプリへ渡す | 保留してアプリへ渡す |
| Shift などの単独押し（`modifier(.other)`） | 保留してアプリへ渡す | 破棄してアプリへ渡す |
| Esc | 破棄してキーを消費 | 同左 |
| 新しい文字 | 破棄し、下線の終了を確認できれば新しい入力として処理。確認できなければアプリへ渡す | 同左 |
| 英数・かな | 破棄して入力モードを切り替える | 同左 |
| 対象外のショートカット | 破棄してアプリへ渡す | 同左 |

例えば「前この後」の「この」を確定し「箸」が未送信なら、カーソルを読めない間の Return では改行しない。別位置での Return では「箸」を破棄する。別位置や保護中でも矢印なら保留し、元の位置に戻り保護が解けて照合に成功すると「箸」だけを戻せる（[移動後の復帰](../src/mac/swift_input/tests/SplitCommitTests.swift) の `splitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey`、[本文の不一致](../src/mac/swift_input/tests/RemainderTests.swift) の `editingKeyDoesNotRestoreAfterAChangedPrefix`、[下線とカーソルの照合](../src/mac/swift_input/tests/RemainderReportTests.swift) の `hiddenMarkDoesNotExcuseAnotherMismatch`）。

**隠れている報告の扱い**　隠れた報告は「下線なし」と「答えられない」のどちらにも使われ、区別できない。書ける根拠にはせず、捨てる根拠にもしない（[2026-12-17 のユーザーの決定](https://github.com/nissy/Titiq/issues/223#issuecomment-7805622580)「残して待つ」）。隠れた報告を根拠に書けるのは前半直後の1回だけ（[条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)）。前半直後の根拠や本文の変化を次のキーに持ち越す案は、一部だけ反映された場合に後半を二重に書き得るため採用しない。[#252](https://github.com/nissy/Titiq/issues/252) で追う。

**限界**　下線の報告が隠れ続けるアプリでは、後半は戻らず、Return・Space・Delete・Tab などが効かない状態が続く。TextEdit の実測では隠れた報告が続いたため、後半を前半の直後に書けなかった場合に起き得る。抜けられるのは Esc・次の文字・英数・かな・Cmd を使うキー・別の欄への移動で、次の文字は変換されずにアプリへそのまま渡る（[待ち続ける場合](../src/mac/swift_input/tests/RemainderReportTests.swift)（`hiddenMarkKeepsTheRemainderUntilItsEndIsReported`）、[抜けるキー](../src/mac/swift_input/tests/RemainderReportTests.swift)（`hiddenMarkNeverTrapsTheUser`））。待っている間にクリックしてもカーソルを読めなければ待ち続ける。実アプリでの頻度は未確認。

**文書長を確認できない欄**　[#252](https://github.com/nissy/Titiq/issues/252) では、文書長が取得不能、または元の下線の末尾に届かない場合にも #211 の扱いを広げた。前半の表記が変わっても、同一の変換内で文節を分けるときは、前半を書かず、全文を下線のまま持つ（[当初の決定](https://github.com/nissy/Titiq/issues/211#issuecomment-7831141157)、[比較と仮想 Mac の実測](https://github.com/nissy/Titiq/issues/211#issuecomment-7831125611)、[仕様](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)）。この場合は上の表の対象外で、後半を変換し続けられる。読み返しで証明する案は、Safari が読み取りに空を返したため採らなかった。

**選択位置を照会しない欄**　保護中や Word 相当の欄で同じ変換の文節が残るときは、両版で[前半と後半を一緒に下線に残す](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)（[#214](https://github.com/nissy/Titiq/issues/214)）。[次の打鍵の試験](../src/mac/swift_input/tests/SplitCommitTests.swift)は、応答を「い」に固定すると後半の誤挿入を見落とすため、次打前の本文と変換側に残った読みを使った結果を確認する。旧受け口の `SplitCommitCannotDisableTheNextFreshKey` でも次打と確定まで確認する。新しい編集を始める打鍵の扱いは変更していない。

当時の Swift 版の既知の不合格は6本から4本（上記の割り込み、`SplitCommitCannotDisableTheNextFreshKey`、`ignoredInsertWithIdenticalReports`、`reportStillHiddenAfterSuccessfulMark`）になった。

## ② 普段の入力（2026-12-17）

[#223](https://github.com/nissy/Titiq/issues/223) の最初の操作群。対象は `main` の `71d02e565` と今回の試験差分。製品コードは変更していない。

- `TITIQ_SWIFT_INPUT=1` の開発用・最適化版で表生成と独立した IMK 属性試験に合格。Swift は各220/226本。追加10本とキー表119通りが通り、失敗は下記①で分類済みの6本と同じ。119通りは1つの試験名の引数で、合計に足さない。
- [仮想Macの手順](titiq_vm.md#everyday-typing-in-textedit)で製品コードが同じ署名・公証済み Swift 先行確認版 `7a405ebd3` を使用。計測なし、macOS 27.2、TextEdit、ことえり配列。空文書で日本語入力を確認し、新規文書の `nihonn` がライブオンで「日本」、オフで「にほん」。両方とも Space で「日本」、次の Space で「にほん」を選択。確定後の「い」、英数で ABC に移り `a` と半角空白を入力して空白を削除、かなに戻して「あ」を確定。候補・下線を画面で確認し、保存前後の本文とファイルが「にほんいaあ」に一致した。
- 手元の記録は `tools/titiq_vm/out/223-daily-on-2` と `223-daily-off-4`。導入許可画面が出なかった2回、入力メニューを特定できなかった1回、[英字のまま入った1回](https://github.com/nissy/Titiq/issues/221)は準備で停止し、合格に含めていない。英数の入力元を ABC または Titiq Roman に絞った後も、同じ手順を `223-review-on` と `223-review-off` で再実行し、両方とも ABC で同じ本文を保存した。成功した4回は再起動を要せず、再起動による自動再確認は未実測。物理キーと Titiq 内の英数直入力、マウスでの候補選択はこの実測の範囲外。

## 基本の仕上げ①　失敗条件の分類（2026-12-17）

以下は①の検査範囲。統合直前の未合格項目と文書長が0と報告される欄の疑義は [#139](https://github.com/nissy/Titiq/issues/139) で追う。

対象は `e994c95b9`。第8回の `b735f4c32` との差は設計書だけ。[第8回の検査](https://github.com/nissy/Titiq/issues/211#issuecomment-7784961396)と[第6回以降の実測](https://github.com/nissy/Titiq/issues/211#issuecomment-7783053907)を試験の入力条件と照合した。統合版は同じ作業ツリーの旧受け口、公開版は実際の v2.1.0 パッケージを指す。

**実アプリで再現**　[#211](https://github.com/nissy/Titiq/issues/211) の部分確定と変換後の追加入力の欠落は過去の Swift 版で実測した。修正後の[第7回の4操作](#第7回レビュー後の検査211)で欠落は再現しなかった。現在失敗する各6本で、失敗時の前提と症状の両方を実アプリで確認したものはない。未検査のアプリや条件まで解消したとは扱わない。

**今回の再実行**　Swift は開発用・最適化版とも210/216本、統合版は188/194本。失敗名は各構成で前回の6本と一致した。再接続、セッション、ツール起動、表生成は4対象とも合格。キー表の119通りは表データと応答を模した入力処理の両方で通った。同じ条件を検査しているため二重に数えず、実際のアプリでの合格と区別する。

**模型だけで再現**　失敗数の単位は試験名。Swift の通常・取り消し後の挿入拒否は引数違いの1本、統合版では2本。右端の未確認は実際のアプリで起きるかを指す。通常操作が成功しても、反例の期待値は変更しない。

| 条件と試験名 | Swift / 統合版 | 模型での失敗 | 実アプリとの照合 |
| --- | --- | --- | --- |
| [再変換の下線拒否](../src/mac/swift_input/tests/ReconversionTests.swift) `ReconvertRejectedMarkPreservesSelectionOnSpace`（現 `reconvertRejectedMarkLeavesSpaceOrdinary`。[決定後の扱い](#未決だった3場面の決定2026-12-17)） | 1 / 1 | 選択が残ったまま Space で「日本」を全角空白に置換 | 公開版では下線が付いて候補が開いた。拒否時は未確認 |
| 同上の `SplitCommitUnavailableCaretDefersReturn`（[決定後の扱い](#未決だった3場面の決定2026-12-17)） | 1 / 1 | 位置が取得できず後半を失い、Return が改行になる | 公開版では「前この橋後」を保存。選択位置を取得できない前提は未確認 |
| 同上の `nativeKeyDuringRemainderPreservesTheClause`（統合版は先頭大文字） | 1 / 1 | 下線が残る間に選択変更と打鍵が割り込み、「前この箸a」の代わりに「前このa後」 | 公開版では「はしあ」の読みになった。書き込み中の選択・再入は未確認 |
| 同上の `SplitCommitCannotDisableTheNextFreshKey` | 1 / 1 | 保護中に通知なしで位置が移動。統合版は次打前の本文が不一致。Swift は次打の本文・保護・本文照会なしの確認は通るが、リセットの要求順が不一致 | 保護欄への移動だけではこの前提を確認できない。位置を知るために保護中の本文や選択を読まない |
| [通常と取り消し後の挿入拒否](../src/mac/swift_input/tests/TextEditTraceReplay.swift) `ignoredInsertWithIdenticalReports`（統合版は `IgnoredInsertWithIdenticalReports` と `IgnoredRestoredInsertWithIdenticalReports`） | 1 / 2 | 確定が反映されず、報告は成功時と同じ。アプリが明示した挿入位置も無視し、後半が旧下線を置換 | 実測した成功時の値に拒否を組み合わせた反例。実アプリでの拒否は未確認 |
| 同上の `reportStillHiddenAfterSuccessfulMark` | 1 / 0 | ライブオフで後半 h の下線を置けた後も位置不明が続くと「日本hは」 | TextEdit の成功時は h の位置が返り「日本は」。後半を**送る前**の両値 NSNotFound と区別する。統合版の同条件は当時未判定。[後日の旧受け口での結果](https://github.com/nissy/Titiq/issues/216#issuecomment-7903215839) |

**第2-C での追加確認**　以下は[第8回の記録](#第8回の限定レビュー後の検査211)の後に模型で確認した範囲。実際の Word で下線の報告が遅れるかどうかは [#217](https://github.com/nissy/Titiq/issues/217) に残す。

- [#218](https://github.com/nissy/Titiq/issues/218)　変換の応答を待つ間に保護が切り替わり、下線が短くなると、従来版では「今日は雨」が「今日はは雨」になった。前半を書けるかどうかは後半の送信可否とは別に判断する。元の範囲と矛盾したら書かない。保護中は本文と選択を読まない。
- [#220](https://github.com/nissy/Titiq/issues/220)　前半の確定を拒否され、旧下線が残っていれば次の文字や Return をアプリに渡さず本文を保つ。下線終了後に打ち直せる。[Swift 版](../src/mac/swift_input/tests/ChangedSplitPrefixTests.swift)と[従来版](../src/mac/mozc_imk_input_controller_test.mm)で、両ライブ設定を検査する。
- [#219](https://github.com/nissy/Titiq/issues/219)　[設定の取得](../src/mac/swift_input/MozcBridge.mm)と配列指定が終わり、同じ入力先と操作が有効な場合だけ、キー割り当て・円キー・変換設定などをまとめて反映する。配列指定の例外や途中の失効を検出する。アプリが正常に戻って指定を無視した場合までは判定できない。[試験](../src/mac/swift_input/tests/MozcBridge_test.mm)では拒否、再試行、入れ子の設定変更を区別する。


## 同一操作列の比較

以下は各レビュー当時の記録で、新しい検査から順に並べた。各回の「統合版」は当時の従来の入力処理を指す。追加した比較試験などを含む各回の実行件数と、冒頭の比較元の旧試験166本は分けて数える。
未コミット版の検査に添えた `1535a855e` へのリンクは、その後にコミットされた対応箇所を示す。実行時の差分との完全な一致は未確認。
部分確定を確かめる Ctrl+N の操作例は、どの回も MS-IME のキー表（変換中の Ctrl+N が先頭文節の確定）を前提にする。既定のことえりと macOS の標準キー表では、Ctrl+N は次の候補への移動になる（[キー表の前提](titiq_swift_design.md#第6回レビューの合意2026-12-17両モード)）。

### TextEdit の実測と耐性試験（2026-12-21）

[Swift の試験](../src/mac/swift_input/tests/TextEditTraceReplay.swift)では、前半を確定した直後に下線の位置・長さがともに NSNotFound でも、後半を書けた時点でその範囲が返ることを `TextEditTraceReplay` で照合する。
当時は Swift の次の2本を `TextEditStressTests` に分け、同じ `input_contract_test` で実行していた。現在は従来版の挿入拒否2本と合わせ、[専用の耐性試験として毎回比較する](titiq_verification.md#textedit-stress-comparison)。実測を再生する試験と、拒否を検出できる対照は通常試験に残す。

- [#215](https://github.com/nissy/Titiq/issues/215) の模型は、通常と取り消し後のどちらでも確定を拒み、成功時と同じ本文・選択・下線情報を返し、次の置換位置も無視する。元の選択が残って拒否を検出できる対照は `TextEditInsertionSafety` で調べる。
- [#216](https://github.com/nissy/Titiq/issues/216) の模型は、後半の h を書けた後も位置不明を返す。旧受け口でも同じ条件を一時的に加えて変換のリセットを確認した。次の a に「は」を返す固定応答での「日本hは」は実機の入力結果ではない。

仮想 macOS 27.2 の TextEdit で[座標と文字属性も調べた](https://github.com/nissy/Titiq/issues/215#issuecomment-7903569477)。未確定でも座標の照会は下線外を返し、文字属性でも判別できなかった。通常の確定時点や下線は変えず、実アプリで反例が確認された場合に再調査する。

### 第8回の限定レビュー後の検査（#211）

2026-12-17、`50741b243` からの変更。初回準備でだけアプリと入力欄の情報を取得し、同じ欄でのモード通知には準備済みの能力を渡す。辞書ツール3種の正確な識別は [共通の判定](../src/mac/split_mark.h)を両版で使用する。

- [同じ欄の設定更新](../src/mac/swift_input/tests/FieldSettingsTests.swift)と[更新中の次打・別欄への移動](../src/mac/swift_input/tests/FieldPreparationTests.swift)（`newInputRetiresAnOutstandingSettingsRefresh`）を両モードで検査した。Swift の最適化版と開発用は各210/216本、統合版は188/194本合格。各6本の失敗名は第7回と同じ。再接続・セッション・ツール起動・試験表生成は4対象とも合格。
- 公証済みの仮想 Mac 専用ビルドで TextEdit の A→B→A を確認。4回の有効化でアプリ照会は4回、同じ欄へのモード通知4回では再照会0回。Aに戻ったあと「い」だけに下線が付き、Return 後は A に「日本い」、B は空で保存した。
- 残る確認は、前半の反映までに保護の変化と下線の短縮が重なった場合の本文。後半を書けるかと、元の下線を置換してよいかは別の判断であり、今回の共通化では扱いを変えていない。
- 限定レビューでの指摘（未再現）。[設定の取得](../src/mac/swift_input/MozcLink.swift)でキー割り当てが先に変わり、続くキーボード配列の指定が失敗・失効すると、編集側には旧設定が残り得る。設定の採用時点をそろえ、円キーなどの判定を次打まで検査することが次の検討事項。

### 第7回レビュー後の検査（#211）

2026-12-17、`50741b243` への作業差分。[共通判定](../src/mac/split_mark.h)の変更に対して[両版の一致条件](titiq_swift_design.md#第6回レビューの合意2026-12-17両モード)を検査した。

- アプリ情報の取得例外、送信前後の保護の変化、選択のみ読める欄の末尾報告、元の下線が短くなる場合を検査。追加入力と残りの文節の区別は応答の `replay_key_after_commit` に従う。Office 相当での追加入力は次の u と Return 後の本文まで比較。保護の切り替えは模型での検査。
- Swift の最適化版と開発用は各208/214本、統合版は188/194本合格。失敗した試験名はそれぞれ前回の6本と一致。再接続・セッション・ツール起動・試験表生成は4対象とも合格した。
- macOS 27.2 の使い捨て仮想 Mac で Swift 計測版を使用。TextEdit でライブオンの Ctrl+N は「今日はいい天気」、オフの変換後の i は「今日はい」、取り消し後の ha は「日本は」、欄を往復して i は「日本い」で、他方の文書は空。いずれも後半だけに下線が付き、Return 後に改行なしで保存した。
- 操作の前に導入確認で2回、入力元の準備で6回停止し、これらは未判定。Ctrl+N と欄の往復では準備中にかなキーを1回押し、確認用文書で実際の入力を照合した。Word は未導入。確定直後に古い下線の報告が続くか、次打と Return までの最終本文は Word で要確認。

### 第6回レビュー後の検査（#211）

2026-12-17、`c7b4f3e66` に対する作業差分。[両版の判定](../src/mac/split_mark.h)と[新しい入力と文節の区別](titiq_swift_design.md#第6回レビューの合意2026-12-17両モード)を検査。

- [Swift](../src/mac/swift_input/tests/CombinedCommitTests.swift) は通常・Office 相当・開始時から保護中・Evernote 相当の4種類で、両モードの「今日は」→ i → u → Return と Ctrl+N → Return に相当する応答を検査。計16条件で本文と下線、確定と次打を確認。保護の変化と選択の変化、旧下線の残存も検査した。統合版では `SplitCommitRespectsOriginalFieldCapabilities` と共通判定の真理値表が合格。
- [中断した確定](../src/mac/swift_input/tests/InterruptedTests.swift)は両モードで欄の往復と復元失敗を比較。[古い下線の報告後](../src/mac/swift_input/tests/InterruptedMarkTests.swift)、再照会で終了が分かった場合にだけ最初の「い」が続く。2回目の報告が取得不能・保護切替の場合は続行しない。
- Swift は最適化・開発用とも205/211本、統合版は186/192本合格。再変換の拒否後の Space、位置不明での Return、後半への割り込みの3条件と、成功時と同じ値を返す拒否（Swift 1本、統合版2本）は未解決。さらに両版で、保護中の通知なしのカーソル移動を識別できず `SplitCommitCannotDisableTheNextFreshKey` が失敗した。
- Swift ではさらに、後半の下線を**実際に置けた後**も範囲不明が続くと仮定した `reportStillHiddenAfterSuccessfulMark` で「日本hは」になった。これは耐性試験。前回の失敗時に計測したのは、後半が**未送信**で次打にも両値 NSNotFound が続く順序。未送信のまま別の選択に移った場合は旧編集からの書き込みを拒否した。

#### 仮想 Mac の TextEdit で保存まで確認

macOS 27.2、署名・公証済みの Swift 計測版。操作ごとに別の使い捨て環境を使った。前半の直後には4例とも下線の位置・長さがともに NSNotFound になり、後半を書いた後は下表の範囲を取得できた。次の打鍵でもその範囲が返った。数値は UTF-16 単位。

| 設定と操作 | 後半の下線 | 保存した本文 |
| --- | --- | --- |
| オン、Ctrl+N → Return | {3,4}「いい天気」 | 今日はいい天気 |
| オフ、「今日は」変換中に i → Return | {3,1}「い」 | 今日はい |
| オフ、「日本」確定 → かな2回 → h → a → Return | 取り消し要求を確認。{2,1}「h」から「は」へ | 日本は |
| オフ、Aで「日本」変換中 → 空のB → A → i → Return | 元の入力先の編集を再開、{2,1}「い」 | Aは日本い、Bは0バイト |

いずれも表示と保存結果が末尾改行なしで一致。入力元・フォーカスの準備で止まった6回は対象操作に未到達。入力元 ID だけでは英字のままの例があり、オフの検証では入力メニューで明示選択し、TextEdit のフォーカスと「にほん」の入力を確認した。Word は未導入。Office・Evernote・保護中と、統合版の今回の変更は模型のみ。実機と逆のライブ設定での各操作は未確認。

### 第5回レビュー後の追加検査（#211）

2026-12-17、`4efc74a3b` とそこからの作業ツリー。仮想 Mac（macOS 27.2、26B123、arm64）の TextEdit、ライブ変換オフ。対象は Swift 計測版。保存ファイルは改行を含めて比較する。

| 操作 | 変更前の計測 | 変更後の計測 |
| --- | --- | --- |
| 「日本」確定 → かな2回 → h → a → Return | 取り消し承認あり。元の範囲と選択は {0,2}、下線報告だけ {2,2}。{0,2} の明示置換直後に選択 {2,0}、下線は両値 NSNotFound。後半が送られず「日本a」と改行を保存 | h 直後は「日本h」で半角 h だけに下線。a 後は「日本は」。取り消し承認、前半の明示置換、後半の反映を各1回確認し、Return 後も改行なしで「日本は」を保存 |
| Aで「日本」変換中 → 空のB → A → i → Return | 別々の受け口。Aの下線報告 {0,2}、明示置換 {0,2}。A「日本い」、B空。離席した同じ編集を再照合して継続 | 同じ離席経路で「い」だけに下線。A「日本い」を改行なしで保存し、Bは0バイト |

対象操作の前に変更前1回・変更後3回、入力元の確認または導入許可で停止した。これらは未判定として上表に含めない。

実測の二文書往復では、同一の受け口で編集を中断し、復旧の確定をアプリが拒む経路には入らなかった。こちらは [InterruptedTests](../src/mac/swift_input/tests/InterruptedTests.swift) で両モードを検査する。`returningFieldDoesNotReplaceARefusedCommit` は下線が残るときの最初の「い」を本文へ渡さず、次の「う」と Return 後に「前日本う後」となる。最初の一打は打ち直しが必要で、継続して拒否された場合の入力保証はない。[protectedRemainderDoesNotRestoreAnUnconfirmedSpelling](../src/mac/swift_input/tests/InterruptedProtectionTests.swift) は保護開始時に「橋」を「箸」に戻さず、本文・選択の追加照会なしで「この橋い」を残す。両試験は変更前に失敗、変更後に合格した。

[共通の実測表](../src/mac/textedit_trace_fixture.h)を Swift と統合版の模型が使う。範囲は UTF-16 単位。変更前の `RestoredWord` は両版で、`ReturnToField` は統合版で失敗。変更後は両版で実測4例・対照2例が合格。統合版の今回の追加2例は模型のみ。

**未解決**　同じ長さの前半をアプリが反映せず、下線を残したまま選択位置と報告だけを成功例に合わせ、明示した挿入位置も無視すると、後半が元の本文を置き換える。選択が動かない対照では防げる。成功時と報告が一致する模型では通常変換と取り消し後の両方で失敗した。変更前は通常変換で失敗し、取り消し後は本来の成功例も拒んでいた。この組み合わせを実アプリで確認した記録はない。

Swift は最適化・開発用ともに205本中201本、統合版は190本中185本合格。失敗は[保留中の3条件](titiq_swift_design.md#第3回コードレビューの合意と変更理由)と上記の拒否で、拒否は Swift 側では1本の引数2通り、統合版では2本。失敗したアサーションの数は試験の本数に含めない。

### TextEdit の部分確定と追加入力（#211）

2026-12-17、`1535a855e` からの作業ツリー。[#211](https://github.com/nissy/Titiq/issues/211) の判定は[部分確定の条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)に従う。
[Swift の TextEditTraceReplay](../src/mac/swift_input/tests/TextEditTraceReplay.swift) と [旧受け口の同名試験](../src/mac/mozc_imk_input_controller_test.mm) は、変換結果から後半を置いて Return を押すまでを照合する。実機の打鍵、学習、ファイル保存はこの試験に含めない。

| 対象 | 位置・長さともに NSNotFound（実測2条件） | 長さ0の対照2条件 |
| --- | --- | --- |
| v2.1.0 タグ、差し替え版相当の main | 各2件合格 | 各2件合格 |
| 統合版・Swift 版の修正前 | 各2件で後半が欠落 | 各2件合格 |
| 両受け口の修正後 | 各2件合格 | 各2件合格 |

過去版はリポジトリ直下で [tools/titiq_verify/replay_textedit.zsh](../tools/titiq_verify/replay_textedit.zsh) を引数なし（元のタグ）、または `7c52585d3`（差し替え版相当）で実行する。過去の受け口を一時ディレクトリに展開し、現在の旧受け口の試験から共通の4件だけを加える。タグや作業ツリーは書き換えない。

追加の負例は両モードで、カーソル移動、前半の変更、古い後半の残存、初回の照合失敗と再試行などを検査した。
初回の証拠を再利用せず、下線なしを新たに確認した後だけ後半を1回戻す。
Swift は開発用と最適化の両方で199本中196本、旧受け口は最適化で184本中181本合格。両方とも下記の第4回から保留した3本は失敗のまま。再接続77本・変換562本・ツール3本・表生成2本はすべて合格。

[仮想 Mac の TextEdit](titiq_vm.md#trace-a-combined-commit-in-textedit) では、同じ作業ツリーから計測を無効にして両受け口を個別にビルド・公証した。
各版でライブオンの Ctrl+N 後は「いい天気」、オフの i 後は「い」だけに下線が残った。Return を押した後の表示と保存した本文はそれぞれ「今日はいい天気」「今日はい」で、末尾の改行なし。対象4操作は各1回、全件合格。入力元の確認や導入許可画面で止まった6回は対象操作の前なので別に記録した。物理 Mac や他のアプリは未確認。

### 第4回の割り込み検査

2026-12-17、`1535a855e` からの作業ツリー。番号は[入り得る順番](titiq_swift_design.md#第4回で確認した入り得る順番)に対応する。
同じアプリで同じ通知順が起きたことを示す検査ではない。製品が実際に呼ぶ場所での割り込みと、変換先やアプリの状態変化を模型で再現した。

| 第4回の指摘 | Swift の検査 | 判定に使う結果 |
| --- | --- | --- |
| ① 下線の更新中のクリック | `clickDuringOrdinaryMarkDoesNotRepeatTheReading` | 更新前後にクリックを挟んでも「あい」は1回だけ確定 |
| ② 位置を照会できない同じ欄の再有効化 | `sameFieldWithoutSelectionKeepsTheReading` | 旧読みを消さず、次打後の下線と最後の本文が一致 |
| ④ 初打の照会中の確定要求 | `submitDuringInitialObservationKeepsTheFirstKey` | 下線のない欄で最初の「あ」を1回だけ送る |
| ⑤ 入力欄の準備中の通知 | `preparingANewFieldKeepsItsSettings` | 次の欄の設定だけを使用。準備失敗時の委譲と再準備も確認 |
| ⑥ 保護開始と初期化失敗 | `firstProtectedKeyAfterClickStartsAFreshReading` | 本文と選択の読み出しを増やさず「きょういう」を保持 |
| ⑦ 保護開始と復元失敗、同じ長さの変更 | `protectionDuringFailedReplayPreservesTheApplicationsSpelling` | アプリの「東京」を「日本」に書き戻さず「東京い」を保持 |

①⑥は [ClickDuringWriteTests](../src/mac/swift_input/tests/ClickDuringWriteTests.swift)、②は [PageExpiryTests](../src/mac/swift_input/tests/PageExpiryTests.swift)、④⑤は [FieldPreparationTests](../src/mac/swift_input/tests/FieldPreparationTests.swift)、⑦は [InterruptedProtectionTests](../src/mac/swift_input/tests/InterruptedProtectionTests.swift)。
置き換え前は上記6本（対照含め28条件）の各試験に失敗例があった。⑤の準備失敗2条件を追加した後の30条件を両モードで検査。
③の同期通信中の打鍵など、製品で同じ再入を確認していない注入試験は `ResilienceTests` として区別する。
「処理中に保護状態が変わる」と「同期通信の途中に別のキー処理が実行される」は別の条件。
[変換側の模型](../src/mac/swift_input/tests/FakeSession.swift)は入力モード・読み・確定・初期化に独自の記録を持つ。表記を指定する試験では辞書の精度や学習の永続化は判定しない。

#### 追加の照合と結果

- [前文の再取得](../src/mac/swift_input/tests/ContextQueryTests.swift)で通常の長さと短い再取得の両方を通し、対象を変えたら未送信となることを確認した。`returningToASeparateSelectionRequiresAnExplicitTarget` は別位置の照合中の変更を送信直前と直後に分ける。
- `scheduledPageAndCorrectionExpireTogether` は別欄への移動・下線終了・新しい一覧の表示後に前のクリックと補正通知を返す。`visitingAProtectedFieldDoesNotReplayEitherReading` は入力欄と保護欄の往復を確認する。実際の画面位置を照会している最中の割り込みと、SDK 呼び出し中のシステム全体の保護変更は未確認。
- `ResilienceTests` は同期通信中の割り込みを含む。③の `shortcutInjectedDuringUndoGetsItsOwnAnswer` は変換対象外のショートカットを返し、取り消しを一度だけ承認できるかを検査する。任意の文字入力をこの時点で受けた実測ではない。

| 検査 | 結果 |
| --- | --- |
| Swift 製品経路の回帰試験と契約の検査 | 184本中181本合格。追加した6本30条件は全て合格 |
| Swift 状態機械の耐性試験 | 12本合格。上の184本には含めない |
| Swift 全体 | fastbuild と opt の両方で196本中193本合格。失敗3本、6条件、検査箇所20。終了コード3 |
| 表生成、ツール操作 | 2本と3本が合格 |
| 統合版の受け口 | 既存166本が合格。比較13本中10本合格、Swift と同じ3本が失敗。終了コード3 |
| 共有する接続と変換 | `client_reconnect_test` 77本と `session_test` 562本が合格 |

両版の失敗は `ReconvertRejectedMarkPreservesSelectionOnSpace`、`SplitCommitUnavailableCaretDefersReturn`、`NativeKeyDuringRemainderPreservesTheClause`（Swift は先頭小文字）の両モード。
[比較の前提](titiq_swift_design.md#第3回コードレビューの合意と変更理由)を維持し、アプリから返る情報や操作の結果を実測と区別する。

#### 第5回レビュー前の TextEdit での再検査

2026-12-17、上記の Swift 版を有効にした検証用パッケージを、仮想 Mac の使い捨て複製に導入。合成入力後の画面・本文・保存内容を照合した。↵ は改行。

| [対象操作](titiq_swift_input.md#再検証が必要な実アプリの操作) | 条件と結果 |
| --- | --- |
| 部分確定 | MS-IME、オン。「今日はいい天気」→ Ctrl+N の直後に「今日は」だけになり、Return 後「今日は↵」を保存。前後に文字がある例と「この橋」でも後半が消えた |
| 変換に続けて入力 | ことえり、オフ。「今日は」のあと i を1打で「今日は↵」、2打で「今日はi↵」を保存。2打目の i は半角英字 |
| 選択再変換 | ことえり、オフ。メニュー、Ctrl+Shift+R、かな2回とも選択部分に下線が付き、Space → Return 後に「前日本後」を保存 |
| 確定取り消し | ことえり、オフ。「日本」→ Ctrl+Backspace → Ctrl+K → Return で「ニホン」を保存。かな2回の検査は最初の確定語が「ニホン」で比較を保留 |

**配布保留。** 前半確定と後半の未確定入力が連続する2操作で欠落した。模型の位置取得不能・下線拒否と同じ条件が実際に起きたかは未計測。各操作の反対モードは未確認。配布版では日本語入力の準備を確認できず、保留の2場面×両モードは判定していない。

#### TextEdit での追加計測と模型の再生

2026-12-17、[検証専用の記録](titiq_vm.md#trace-a-combined-commit-in-textedit)を有効にして各操作を1回実行した。以下は直前の未計測の結果と区別する。対象は Swift 版。配布版での発生は未判定。

| 操作 | 前半の挿入と残りの書き込み | Return |
| --- | --- | --- |
| MS-IME・オン、Ctrl+N | 確定3・未確定4。前半の位置を特定して挿入し、選択 {3,0}、文書長3。後半は未実行 | 後半を再照合して未実行。変換を初期化しアプリに返した |
| ことえり・オフ、i | 確定3・未確定1。前半の位置を特定して挿入し、選択 {3,0}。後半は未実行 | 選択 {3,0}、文書長3のまま。前の例と同じ経過 |

両例とも前半の挿入後、下線の位置・長さは繰り返し両方とも `NSNotFound`。修正前の [verifyCommit](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/EditProof.swift#L113-L132) は前半の本文照合に到達せず、後半の `setMarkedText` は0回。入力欄と有効化番号は変わらない。最終保存は「今日は」と改行。従来の模型の下線なし報告 `{NSNotFound,0}` では両例が成功し、この報告だけを実測値に替えると両例で同じ欠落が再現した。比較は一時的な試験で実行し、通常の試験件数には加えていない。[先行実験](titiq_swift_mark_experiment.md#観測)のとおり、取得不能の値だけで下線が終了したとは判断できない。

### 第3回の置き換え後の結果

2026-12-17、`codex/swift-input-v2` の `d37e791f9` に重ねた未コミット版。以下は単体試験の結果。Swift と統合版では試験の構成が異なり、同じ本数でも全てが対ではない。

| 検査 | 結果 |
| --- | --- |
| 下表①〜⑧の反例をライブ変換オン・オフで再実行 | Swift 固有だった①〜⑦の14条件が合格。⑧の2条件は両版で失敗。対照16条件は合格 |
| 第2回の追加38条件 | Swift 34合格、4失敗。再変換の下線を拒否された直後の Space と、部分確定の挿入位置を取得できない Return が両モードで失敗 |
| Swift `//mac/swift_input:input_contract_test` | fastbuild・opt とも179本中176本合格。失敗は上記3本の6条件（検査箇所20）。終了コードは両方とも3 |
| 統合版 `//mac:mozc_imk_input_controller_test` | opt で既存166本合格。比較13本中10本合格、同じ3本で失敗（検査箇所18）。終了コード3 |
| キー表と補助試験 | 表の値と台本による再生は各119条件合格。表生成2本、ツール操作3本合格 |
| 共有部品 | opt で `//session:client_reconnect_test` 77本、`//session:session_test` 562本合格 |

[FakeSession](../src/mac/swift_input/tests/FakeSession.swift) はアプリへの反映より先に変換側の読みと確定を更新する。台本の表記を使う試験と、②④などで模型の読みから次の応答を作る試験を分けた。実際の辞書の順位・学習結果を検証したものではない。
[再有効化・修飾キー・候補の無効化](../src/mac/swift_input/tests/CoreTests.swift)、[遅着した旧書き込みの実行有無を区別する8条件](../src/mac/swift_input/tests/TransitionTests.swift)、[固定した種での操作列](../src/mac/swift_input/tests/GeneratedSequenceTests.swift)も合格した。

実行は `bazelisk test --config=oss_macos --jobs=5 --local_test_jobs=1 --nocache_test_results`。Swift は `--define=TITIQ_SWIFT_INPUT=1` を指定し、`-c fastbuild //mac/swift_input:all` と `-c opt --features=swift.enable_testing //mac/swift_input:input_contract_test` で比較した。

**第3回時点で未確認**　9状態と全ての出来事の直積の網羅、下線なしで候補だけが表示された場合の同欄再有効化、[実アプリの4操作](titiq_swift_input.md#再検証が必要な実アプリの操作)。3本の失敗はユーザー判断待ちで期待値を緩めていない。その後の結果は[仮想 Mac での再検査](#第5回レビュー前の-textedit-での再検査)を参照する。

### 第3回の設計変更前の比較

2026-12-17、`d37e791f9` に第2回の置き換えを含む未コミット変更を重ねた版。[編集の状態機械を一つにする設計](titiq_swift_design.md#第3回コードレビューの合意と変更理由)と、そのための模擬セッションを入れる前の結果。
[統合版の比較試験](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7859)は製品側を変更せず、同じ操作列を従来の受け口に与えた。
表の試験名は Swift 側。統合版は `InputComparisonTest` に属し、名前の先頭を大文字にする。

| 番号 | Swift の試験 | 失敗した操作と模型での影響 | 失敗した版 |
| --- | --- | --- | --- |
| ① | [returnCannotOverwriteAChangeDuringTheFinalMarkRead](../src/mac/swift_input/tests/UnconfirmedWriteTests.swift) | Return 最後の範囲照会中に変更された「東京」を「日本」で上書き | Swift |
| ② | [sameFieldActivationDuringFirstMark](../src/mac/swift_input/tests/CoreTests.swift) | 最初の下線の反映前に同じ欄が有効化。「あい」の「あ」が消える | Swift |
| ③ | [failedUndoPreservesTheApplicationsEditWhenProtectionStarts](../src/mac/swift_input/tests/RecoveryReentryTests.swift) | 取り消し拒否と保護開始の間に更新された「東京」が次打で「よみ」に戻る | Swift |
| ④ | [reactivationDuringUndoConfirmationDoesNotDuplicateTheRestoredWord](../src/mac/swift_input/tests/RecommitTests.swift) | 承認中に同欄へ戻る。次打で変換側が旧読みを含む応答を返す条件で「きょうは」が重複 | Swift |
| ⑤ | [consecutiveClauseCommitsKeepTheLastClause](../src/mac/swift_input/tests/SplitCommitTests.swift) | 残りを戻した後の次の部分確定で末尾の「天気」が消える | Swift |
| ⑥ | [firstProtectedCharacterAfterClickSurvives](../src/mac/swift_input/tests/ClickDuringWriteTests.swift) | クリック後に保護が始まり次の「い」が入らない | Swift |
| ⑦ | [firstCharacterAfterHostCommitSurvivesResetFailure](../src/mac/swift_input/tests/UnconfirmedWriteTests.swift) | アプリが先に確定して初期化要求が失敗した後の「い」が入らない | Swift |
| ⑧ | [nativeKeyDuringRemainderPreservesTheClause](../src/mac/swift_input/tests/SplitCommitTests.swift) | 「この」の確定後、「箸」の下線に割り込む a がアプリ側で「箸」を置換 | 両版。変更未承認 |

各行はライブ変換オン・オフの両方で確認。Swift は8本の反例16条件で失敗し、対照16条件では合格した。
[実行記録](#実行記録)と同じ構成で、従来分を含む Swift は173本中163本合格・10本失敗（62箇所）、統合版は179本中176本合格・3本失敗（18箇所）。
失敗本数は両版で保留している第2回の2本を含む。これは模型上の再現で、実アプリや通信先の動作確認を含まない。
変更後の比較と台本に依存する範囲は[第3回の結果](#第3回の置き換え後の結果)に記録した。

### 第2回の置き換え後の結果

2026-12-17、`codex/swift-input-v2` の未コミット版。下の変更前と同じ操作列・確認値で再実行した。

| 範囲 | 結果 |
| --- | --- |
| 統合版と対にした18条件 | 両版合格14、両版失敗4。保護中の欄の往復、部分確定中の再有効化、取り消し承認前の再有効化の計8条件で Swift 固有の失敗が解消 |
| Swift 追加38条件（上の18条件を含む） | 12合格から34合格へ。未解決は両モードの再変換拒否後の Space、部分確定で選択位置が取れないときの Return。利用者に見える扱いは未承認で変更していない |
| 従来の Swift 試験 | 150本すべて合格。元の38条件のほかに下記の5本16条件を追加し全て合格 |
| 統合版の受け口 | 既存166本すべて合格。比較用の追加5本中3本合格、2本失敗 |

[部分確定の前半](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/SplitSafetyTests.swift#L791)と[取り消しの下線](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/RecoveryTests.swift#L546)は、許可済みでアプリの本文がまだ変わっていない時点にも再通知を入れた。
[確定の結果が不明](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/WriteBoundaryTests.swift#L436)な場合は、元の「にほん」と確定結果「日本」が異なっても、実際に残った表記を次打と Return まで保持した。
差分レビュー後の[中断してから離席](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/WriteBoundaryTests.swift#L456)と[ツールの反映中にクリック](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/WriteBoundaryTests.swift#L479)は修正前に8条件とも失敗。離席後の表記を再照合し、操作の中断時に実行中の状態を引き継ぐ処理を共通化して再確認した。

[実行記録](#実行記録)の2コマンドと、Swift の `-c fastbuild` を `-c opt --features=swift.enable_testing` に替えた試験を順番に実行。
Swift は両構成とも165本中163本合格、保留2本で計16箇所の不一致。統合版は171本中169本合格、保留2本で計14箇所の不一致。どの対象も終了は失敗のまま。除外や期待値の緩和はしていない。実機、仮想 Mac、学習の確認は含まない。

### 第2回の置き換え前の結果

2026-12-17、製品の置き換え前の単体試験。統合版 `1c4a350f6` と同じ旧受け口に [InputComparisonTest](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7587) を追加し、Swift の未コミット版と比較した。
比較の5本は元の166本に含めない。両モードで同じ初期本文、操作順、割り込み位置、変換応答を用いる。下線、選択、本文、次打に至るまでの送信を比べ、アプリに返されたキーは各模型で実際に反映する。
旧版は IMK の模擬クライアント、Swift は分類後の操作を Core に渡す。アプリ、実際の変換・学習、時刻の再現ではない。本文や打鍵を守るために置いた検査値は、未承認のユーザー操作を仕様として確定するものではない。

| 操作と試験（統合版／Swift） | 統合版 | Swift | 差の扱いと理由 |
| --- | --- | --- | --- |
| A の「きょう」→ B → A の下線内を「あした」に変更 → A で「い」。[ProtectedReturnAfterFieldSwitchPreservesChangedMark](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7649)／[Swift](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/SplitSafetyTests.swift#L668) | 保護の有無を問わず「前あしたい後」 | 保護開始時だけ「前きょうい後」 | Swift の差。離席時の照合条件を保持する。保護中の本文照会で補わない |
| 「この箸」の「この」を書く途中に同じ欄を再有効化 → i。[SplitCommitSurvivesRepeatedActivationDuringInsert](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7704)／[Swift](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/SplitSafetyTests.swift#L698) | 次打送信時に元の位置なら「箸」の下線あり。移動時は送信前にリセット1回 | 元の位置でも送信時に「前この後」。移動時もリセットなし | Swift の差。操作が失効しても後半の復帰先が必要。「箸い」は試験応答なので最終本文だけでは検出できない |
| 「日本」取り消しの下線反映中、承認前に同じ欄を再有効化 → i → Return。[SameFieldActivationDuringUndoCannotExposeAnUnconfirmedMarkToTyping](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7817)／[Swift](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/RecoveryTests.swift#L99) | 「日本い」 | 「い」 | Swift の差。両版とも取り消し承認は送っていない。未承認の下線を次打の置換先にしない |
| 「前日本後」の「日本」を再変換 → Space。[ReconvertRejectedMarkPreservesSelectionOnSpace](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7741)／[Swift](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/SplitSafetyTests.swift#L731) | 下線受理で「前二本後」、拒否で「前　後」 | 同じ | 共通の本文消失。拒否後に空白の確定応答を与えた場合。選択の保護と Space の扱いは要承認 |
| 「この箸」の前半反映後に選択位置が取得不能 → Return。[SplitCommitUnavailableCaretDefersReturn](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7778)／[Swift](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/SplitSafetyTests.swift#L755) | 位置が読めると「前この箸後」。読めないとリセットし「前この\n後」 | 同じ。後半の保持も確認できない | 共通の欠落と意図しない改行。旧版ではリセット・本文・委譲、Swift ではさらに内部の残りを検査。残りを復帰できないときのキー処理は要承認 |

同じ18条件のうち、両版で合格6、統合版でのみ合格8、両版で失敗4。**利用者に見える差を新たに採用したものはない**。共通の失敗を互換性の正解にせず、[実アプリ4操作](titiq_swift_input.md#再検証が必要な実アプリの操作)も未解決のまま扱う。これらの模型の条件が実機で起きたかは未確認。

### 比較を補う Swift の試験

- 旧試験2本を追加移植。下表の `UnverifiedRestorationDoesNotCommitOrLearn` では読み取り再開後の応答「日本い」に対して「日本日本い」。`CommitCompositionChangesTheRevision` は下線なしの確定要求で世代が変わらない。いずれも旧版の既存試験は合格。
- [確定結果不明後の次打](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/WriteBoundaryTests.swift#L355)は、実際に「日本」が確定した場合は保持。反映されず下線が残った場合に「前い後」。旧版の模擬クライアントには同じ失敗通知がなく両版の差は未判定。
- [最後の下線と一覧](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/WriteBoundaryTests.swift#L380)は Esc・Delete 後に描画側の模型に候補が残った。[未送信の補正](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/swift_input/tests/WriteBoundaryTests.swift#L396)は通常時に成功。単語登録または下線照会中の離席・復帰で再照会されなかった。実際の窓・タイマーや旧版との同条件比較は未確認。

### 実行記録

`src/` から1対象ずつ実行。両対象とも追加試験で失敗。検査式の失敗数と試験数を分けた。

- `bazelisk test --config=oss_macos -c opt --jobs=5 --local_test_jobs=1 --nocache_test_results //mac:mozc_imk_input_controller_test` は既存166本合格、追加5本のうち3本合格・2本失敗（14箇所）。
- `bazelisk test --config=oss_macos -c fastbuild --define=TITIQ_SWIFT_INPUT=1 --jobs=5 --local_test_jobs=1 --nocache_test_results //mac/swift_input:input_contract_test` は従来の150本合格。追加10本の全てに失敗条件があり、引数で分けた追加38条件のうち12合格・26失敗（62箇所）。

## 第2回の比較試験を追加する前の確認範囲

- Swift 入力の `input_contract_test` は `--define=TITIQ_SWIFT_INPUT=1` で開発用と最適化した試験用（`-c opt --features=swift.enable_testing`）の両方で150件合格。開発用では `tool_actions_test` 3件と `generate_matrix_test` 2件も合格した。
- 既存の `client_reconnect_test`、`mozc_imk_input_controller_test`、`session_test` は試験を変更せずに合格。旧受け口の合格は Swift 側の合格に含めない。
- クリック後に下線を読み直せず Return が変更後の「東京」を消し得る場合の[既存の Swift 試験](../src/mac/swift_input/tests/CoreTests.swift)は維持した。統合版との返却差と、実アプリでの4操作は当時の仮想 Mac での確認計画に残した。

## 第2回の独立レビューで挙がった確認条件

**第2回時点で要再確認**　`d37e791f9` に対する移植後の未コミット版を3担当が独立に読んだ結果。下記は当時の懸念と確認案。実アプリでの観測と区別し、試験にした条件と結果は[同一操作列の比較](#同一操作列の比較)で確認する。ほかは未検証。統合版でも起こり得る経路は Swift 固有の回帰と断定しない。
以下の Swift へのリンクは統合後に対応する処理と試験を探すためのもの。未コミット版で指摘した経路が現在も残るかは、操作ごとに照合する。

### 本文と取り消しを優先して調べる

| 操作と懸念 | 照合箇所と追加する確認 |
| --- | --- |
| A の「きょう」→ B → A の下線内を同じ長さの「あした」に変更 → 保護中に A に戻る。古い「きょう」を書き戻すおそれ | [欄の退避](../src/mac/swift_input/InputState.swift)（`leaveOwner`）で表記の保証を失効させ、[保護時の復旧](../src/mac/swift_input/Interrupted.swift)（`resolveProtectedMark`）で分岐が変わる。[統合版の離席](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L1051)と、離席せず同じ欄が再通知される逆の条件を比べる |
| 「日本」確定時にアプリが呼び出しに失敗し下線も残す →「い」。元の文字を暗黙に置換し得る | [結果不明の試験](../src/mac/swift_input/tests/UnconfirmedWriteTests.swift)（`uncertainCommitPreservesTheWordThroughTheNextKey`）で実反映の有無を分ける。[許可時の下線保持](../src/mac/swift_input/InputState.swift)（`issuePermit`）と[結果の処理](../src/mac/swift_input/WritePlan.swift)（`written`）を比較。確定の再送がなく、本文が残ることを両方見る |
| 取り消しの下線を付けている間に次打か再有効化が入る。変換側の受理前に通常入力が始まり得る | [取り消しの受理](../src/mac/swift_input/Undo.swift)（`undoWritten`）前後で割り込む。承認前の表示、実際の下線、変換側での取り消し回数、次打を別に見る |
| 取り消し直後の下線が一時的に読めない。Return の再入力や次打で下線の置換・意図しない確定が起こり得る | [統合版の読取不能](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5852)と[Swift の照合結果](../src/mac/swift_input/EditProof.swift)（`check`）を比較。「変更」と「取得不能」、[下線を報告しないが実在する場合](https://github.com/nissy/Titiq/blob/e0f144663/src/mac/swift_input/tests/SplitSafetyTests.swift#L322)と実際に終了した場合を次打まで分ける |
| 部分確定の先頭を書いている間に同じ欄が再有効化され、後半がサーバーだけに残る可能性 | [再入時の有効化](../src/mac/swift_input/InputState.swift)（`activate`）と[前半の完了](../src/mac/swift_input/WritePlan.swift)（`afterPrefix`）の間に通知を入れる。カーソル移動後に残りが別位置へ入らず、先頭も重複しないことを調べる |
| 「日本」を確定 → 下線のない状態で確定要求または離席 → 同じ位置に同じ表記 → かな2回。古い取り消し対象が残り得る | [Swift の確定要求](../src/mac/swift_input/Admission.swift)（`Core.Reduction.submit`）と[統合版の世代更新](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L2946)を比較。[下線有無の両条件](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7551)で以前の学習まで取り消さないことを調べる |
| 復元失敗時に下線が残って選択だけ移動する、または照合後に同じ位置で「日本」が「東京」に変わる | [終了の判定](../src/mac/swift_input/Interrupted.swift)（`resolveComposition`）と[書き込み直前の再確認](../src/mac/swift_input/Interrupted.swift)（`recoveryDestination`）を比較。別の選択上の再変換でアプリが範囲指定を無視する場合も、統合版と並べて確認する |

### 補正と候補表示

- [補正予約](https://github.com/nissy/Titiq/blob/a52e33175/src/mac/swift_input/InputState.swift#L1063-L1068)が発火してから送信するまでに離席する、別の操作中に発火する、単語登録を開く。未送信の照会を失わず、送信済みのものを重ねないか確認する。
- Esc や最後の1文字の削除で [候補の記録](../src/mac/swift_input/InputState.swift)（`stageCandidates`）から選択権を外した後、[非表示要求](../src/mac/swift_input/Mode.swift)（`present`）が[描画側の番号](../src/mac/swift_input/RendererBridge.mm)（`forget`）と一致するか確認する。内部の候補と画面の両方を見る。
- 同じ欄で押下中の候補が再描画された場合と、欄が交代した場合を区別する。[一覧の作り直し](../src/mac/swift_input/RendererBridge.mm)（`invalidateList`）と[同じ欄での押下継続の試験](../src/renderer/mac/mac_candidate_interaction_test.cc)（`RefreshPreservesTheLastDraggedRowInOneField`）を照合する。

## 同名で移した試験

Swift 側の試験は、Swift の命名規則に合わせて先頭を小文字にしている（#315。例: `ReturningToASeparateSelectionRequiresAnExplicitTarget` → `returningToASeparateSelectionRequiresAnExplicitTarget`）。先頭以外は統合版と同じ名前なので、その名前で検索できる。資料の中で先頭が大文字の名前は、統合版の試験を指す。

| 統合版 | Swift 側 | 範囲と相違点 |
| --- | --- | --- |
| [ReturningToASeparateSelectionRequiresAnExplicitTarget](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1728) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L319) | 19条件。照合中の変更を含む |
| [ProtectedReturnCannotReplaceAnUnverifiableMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1832) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L289) | 対応する操作と確認値を移植 |
| [SplitCommitNeverUsesTheMovedSelectionForItsPreedit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3670) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L34) | 本文が旧文のままの条件は次の打鍵まで延長 |
| [SplitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3723) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L75) | 対応する操作と確認値を移植 |
| [SplitNextKeyChoosesTheCurrentRecoveryRecordOnce](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3801) | [保持・終了](https://github.com/nissy/Titiq/blob/9ee56f6ba/src/mac/swift_input/tests/SplitSafetyTests.swift#L464)・[欄交代](../src/mac/swift_input/tests/SplitReentryTests.swift)（`switchingFieldsWhileReadingTheSplitMarkRetiresTheKey`） | 部分確定後、次の i で下線を照会中に別欄を有効化。旧欄の無効化あり・なしで、両欄の本文・選択・下線を保ち、古いキーの送信・委譲・書き込みがなく、保護中は本文・選択を取得しないことを模型で検査。続く入力は旧欄の残りを引き継がず、新欄だけに「う」の下線を付ける。候補だけを差し替える旧試験の操作は Swift の入力イベントにないため未移植。実画面の候補消去は未確認 |
| [UnwrittenNextKeyRechecksTheOldEditAtEachBoundary](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3910) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L493) | 取消・リセット後の初打を移植。リセット前と下線取得直後は未移植 |
| [SplitCommitUsesTheResultCaretInUtf16](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4001) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L122) | 対応する操作と確認値を移植 |
| [SplitCommitDoesNotFollowAReusedControllerToAnotherField](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4030) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L131) | 対応する操作と確認値を移植 |
| [SplitCommitCannotResumeAfterAnotherControllerTakesFocus](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4069) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L149) | 別コントローラーの取得は無効化通知で代替 |
| [SplitCommitBlocksReentrantServerRequestsDuringFirstWrite](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4107) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L166) | 旧版の下線照会中の割り込みは許可の直前で代替 |
| [SplitCommitChecksTheCaretAfterReadingTheLastMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4154) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L188) | 対応する操作と確認値を移植 |
| [SplitCommitBlocksReentrantRequestsWhileMarkingItsRemainder](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4178) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L207) | 対応する操作と確認値を移植 |
| [SplitCommitCannotDisableTheNextFreshKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4225) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L237) | 対応する操作と確認値を移植 |
| [ReconvertResultReplacesTheSelectionOnlyOnce](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4755) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L410) | 対応する操作と確認値を移植 |
| [ReplacementRangeIsUsedOnceForTheMarkedText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4772) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L605) | 再変換・再描画・読みへの復帰・確定。選択範囲を使う回数を照合 |
| [ReconvertWithoutTextNeverReplacesAnEarlierSelection](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4806) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L446) | 空文字の確定結果も追加 |
| [ReconvertChecksTheSelectionAndItsTextAfterTheResponse](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4826) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L426) | 対応する操作と確認値を移植 |
| [UndoReplacesOnlyTheCommittedUtf16Range](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5212) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L297) | 対応する操作と確認値を移植 |
| [UndoRejectsDeletionOutsideTheLastCommit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5476) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L561) | 対応する操作と確認値を移植 |
| [UndoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5660) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L639) | 末尾報告、2文字上限、全選択とカーソル。Ctrl+K に対応する応答は模擬 |
| [UndoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5945) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L537) | 対応する操作と確認値を移植 |
| [UndoDoesNotClaimAnIdenticalAdjacentMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5986) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L519) | 対応する操作と確認値を移植 |
| [UndoRequiresTheApplicationToAcceptTheMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6012) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L322) | 対応する操作と確認値を移植 |
| [UndoRequiresTheSameTextInsideTheMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6032) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L333) | 対応する操作と確認値を移植 |
| [UndoWithAReportedMarkButNoMarkedSubstring](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6055) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L351) | 対応する操作と確認値を移植 |
| [UndoWithCaretMarkAndLongerReadingLeavesSuffixAlone](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6082) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L363) | 対応する操作と確認値を移植 |
| [UndoWithoutMarkedRangeDoesNotLeaveAnAmbiguousMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6102) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L379) | 対応する操作と確認値を移植 |
| [UndoWithoutMarkedRangeChecksTheCaretForOverlappingText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6120) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L390) | 対応する操作と確認値を移植 |
| [UndoRestoresOnlyItsOwnMarkOnFailure](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6142) | [SplitSafetyTests](https://github.com/nissy/Titiq/blob/71d02e565/src/mac/swift_input/tests/SplitSafetyTests.swift#L400) | 対応する操作と確認値を移植 |
| [FailedReplayPreservesTheMarkBeforeTheNextKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6351) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L554) | 対応する操作と確認値を移植 |
| [FailedReplayKeepsTextChangedInsideTheApplicationsMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6380) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L136) | 対応する操作と確認値を移植 |
| [FailedReplayFollowsAMarkMovedByTheApplication](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6431) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L176) | 対応する操作と確認値を移植 |
| [FailedReplayDoesNotReadPastAnUnknownCaret](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6449) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L194) | 対応する操作と確認値を移植 |
| [FailedReplayRetriesOnlyTheNewCharacter](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6469) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L58) | 対応する操作と確認値を移植 |
| [FailedReplayDuringModeSwitchPreservesTheDisplayedText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6484) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L120) | 対応する操作と確認値を移植 |
| [FailedReplayLeavesAChangedSelectionOrCaretAlone](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6513) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L211) | 対応する操作と確認値を移植 |
| [FailedReplayDoesNotReinsertAnAlreadyProtectedMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6557) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L250) | 対応する操作と確認値を移植 |
| [FailedReplayStopsWhenProtectionStartsDuringCaretRead](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6602) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L580) | 照会途中の変更通知を入力して確認 |
| [FailedReplayKeepsInterruptedMarksInTwoFields](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6699) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L70) | 対応する操作と確認値を移植 |
| [FailedReplayKeepsOrphanedMarkThroughTheNextKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6754) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L407) | 対応する操作と確認値を移植 |
| [FailedReplayDoesNotMoveAnUnreportedCaretBackToTheMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6868) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L103) | 対応する操作と確認値を移植 |
| [FailedReplayLeavesANewerEditDuringMarkLookupAlone](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6938) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L611) | 旧版の出力直接注入を新たな打鍵で代替 |
| [FailedReplayFinishesTheMarkOnceBeforeOtherActions](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6961) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L521) | 旧候補通知を直接注入する枝は未移植。Swift の一覧照合を迂回しない。修飾キーは分類済みの入力で代替 |
| [FailedReplayDoesNotReadOrEditAfterSecureInputStarts](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7037) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L274) | 対応する操作と確認値を移植 |
| [FailedReplayKeepsTextWhenTheApplicationCannotReportItsMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7057) | [InterruptedTests](https://github.com/nissy/Titiq/blob/5bd29ee1b/src/mac/swift_input/tests/InterruptedTests.swift#L482) | 対応する操作と確認値を移植 |
| [UnverifiedRestorationDoesNotCommitOrLearn](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5852) | [RecoveryTests](https://github.com/nissy/Titiq/blob/c45967bd3/src/mac/swift_input/tests/RecoveryTests.swift#L48) | 取り消し後の下線を末尾で報告。読めない間の Return と再開後の「い」。置き換え後は両条件で合格。学習ファイルは検査しない |
| [CommitCompositionChangesTheRevision](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7551) | [RecoveryTests](https://github.com/nissy/Titiq/blob/c45967bd3/src/mac/swift_input/tests/RecoveryTests.swift#L87) | 確定要求前後の世代。置き換え後は下線の有無を問わず合格 |
| [UndoRejectsInvalidSelectionBeforeRevertingLearning](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5264) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L73) | 選択の開始が1・4の2例と、選択なし・取得不可。旧例の「2文字目から1文字を選択」は Swift 版では明示の再変換になるため除く。旧例の「位置だけ有効で長さが不正」は取得不可で代替 |
| [UndoCannotReuseAnIdForAnIdenticalUntaggedCommit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5279) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L110) | 同じ「日本」を番号なしで確定し直すと要求しない |
| [UndoRequiresTheSameTextAtTheSamePosition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5293) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L121) | 本文が「東京」に変わった例と読めない例。旧版の読み取り中の例外は未移植 |
| [UndoNeverReadsOrReusesSecureText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5311) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L131) | 保護中は本文を読まず、保護中の確定を後から戻さない |
| [UndoDoesNotMatchAnotherClientWithTheSameTextAndCaret](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5325) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L151) | 有効化していない別欄の番号での要求、別欄を有効化した後、元の欄に戻った後。入力元のオブジェクトを欄の番号に対応させる `InputDriver` の照合は、この模型では未検査 |
| [UndoChecksTheCaretAndPrivacyAfterReadingText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5336) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L179) | 旧版の2回の照合に加え、下線を書く直前の照合中の変更も追加 |
| [UndoStopsIfTheClientDeactivatesDuringTheRead](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5375) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L200) | 照合中の離席 |
| [UndoResponseCannotReplaceOrResetANewerCommit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5386) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L219) | 準備の応答より先に次の語を確定 |
| [UndoResponseCannotReplaceOrResetANewerComposition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5412) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L239) | 準備の応答より先に次の語へ下線 |
| [UndoDiscardsTheResponseIfOnlyTheInputFieldChanged](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5432) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L255) | 準備の応答中のクリックまたは離席 |
| [UndoChecksSelectionAgainWhenTheResponseArrives](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5456) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L268) | 準備の応答中にカーソルが移動。長さが不正な報告は取得不可で代替 |
| [RecommitUsesTheVerifiedSpanAtAnInteriorCaret](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5552) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L307) | 下線の途中のカーソルを返す欄で、戻す→確定→再び戻す |
| [UndoWithMarkAtOldCaretKeepsTextOnNextKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5631) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L375) | 復元した読みの次打と Return。前後の本文を照合 |
| [UndoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5731) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L400) | 隣の同じ語を変えない。承認中に離席する例は期待値が異なる。旧版は同じ編集が続き「ニホン日本」、Swift 版は変換側の編集を破棄するため、復元した「日本」を残して次の「い」を新しい編集にする（「日本い日本」） |
| [ReturningToSelectedRestoredWordKeepsTheFirstKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5774) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L431) | 復元した語が選択された状態で戻った最初の打鍵 |
| [UndoNeedsTextAndCaretToVerifyAnInferredMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5805) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L451) | 下線の位置を推定した後、本文かカーソルを確かめられない例と本文が変わった例 |
| [FirstKeySurvivesWhenTheAppEndsTheRestoredMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5879) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L477) | アプリが下線を終えた後の最初の打鍵。初期化→打鍵の順で、保護中は本文と選択を追加で照会しない |
| [UndoChecksALongerReadingInASizeLimitedClient](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6069) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L499) | 一度に読める長さに上限がある欄 |
| [ReconvertResponseCannotReplaceOrResetANewerEdit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4854) | [UndoSafetyTests](https://github.com/nissy/Titiq/blob/b24e51ea5/src/mac/swift_input/tests/UndoSafetyTests.swift#L281) | 再変換の応答中に次の打鍵 |

## 別名で移した条件

| 統合版 | Swift 側 | 範囲と相違点 |
| --- | --- | --- |
| [SameFieldEndedMarkDoesNotReplaceCurrentSelection](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1429) | [endedMarkUsesOnlyTheNewSelection](../src/mac/swift_input/tests/ProofHostTests.swift) | アプリが先に下線を終了した後の選択 |
| [ReturningWithAMarkResumesOnlyTheSameReading](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1648) | [protectedReturnEndsOnlyTheOriginalMark](../src/mac/swift_input/tests/InterruptedProtectionTests.swift) | 保護中の本文の変更有無 |
| [RepeatedActivationDuringReturnKeepsTheCommit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1858) | [repeatedActivationDuringReturnKeepsTheCommit](../src/mac/swift_input/tests/ProofHostTests.swift) | 同欄の再有効化 |
| [CorrectionResumesOnlyForTheSameUnfinishedMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2041) | [interruptionDuringCorrectionDoesNotReplayASentRequest](../src/mac/swift_input/tests/RecoveryReentryTests.swift) | 照会後の中断と次打、Return。全15経路の比較は未完了 |
| [CandidateFocusNewerUpdateDuringSetMarkedTextWins](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2257) | [nestedKeyOwnsTheVisibleCandidatePage](../src/mac/swift_input/tests/PageExpiryTests.swift) | 新しい出力を次の打鍵で注入 |
| [CandidateFocusCannotRestoreAnUnsentEdit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2274) | [activationRestoresOnlyThePageForTheVisibleMark](../src/mac/swift_input/tests/WriteBoundaryTests.swift) | 送出前の無効化。描画位置は対象外 |
| [CandidateFocusCannotRestoreReplacedText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2291) | [activationRestoresOnlyThePageForTheVisibleMark](../src/mac/swift_input/tests/WriteBoundaryTests.swift) | 送出後に再開する候補の内容 |
| [CommitOnlyFinishesTheEditThatRequestedIt](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4273) | [submitAfterInstallingTheMarkFinishesItOnce](../src/mac/swift_input/tests/UnconfirmedWriteTests.swift) | 下線の反映直後の確定要求 |
| [NewClientCannotCommitThePreviousClientsComposition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4383) | [switchingFieldsKeepsTheOfferedMarkWithItsOriginalClient](../src/mac/swift_input/tests/WriteBoundaryTests.swift) | 欄移動の前後と保護。別欄への確定要求も調べる |
| [ActivationCannotOverwriteTheNextFieldsInputPolicy](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4505) | [nestedActivationCannotInstallTheEarlierClientsCapabilities](../src/mac/swift_input/tests/WriteBoundaryTests.swift) | 能力の違う欄への移動 |
| [FirstKeyWaitsForTheNewClientsCapabilities](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4542) | [interruptedPreparationCannotLeakAPreviousField](../src/mac/swift_input/tests/RecoveryReentryTests.swift)（`interruptedProtectedFieldCannotReplayThePreviousSpelling`） | 初期化中のキーの扱いと設定の引き継ぎ |
| [FieldSwitchDoesNotKeepTemporaryAscii](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4574) | [switchingDuringTemporaryASCIIUsesTheSelectedMode](../src/mac/swift_input/tests/WriteBoundaryTests.swift) | リセット失敗を含む |
| [ReconvertRejectsPrivacyChangeDuringSelectionRead](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4742) | [interruptedSelectionReadCannotSendTheOldSelection](../src/mac/swift_input/tests/WriteBoundaryTests.swift) | 選択の取得中に保護が変わる両方向 |
| [DoubleTapKanaStartsANewPairAfterRestoringText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4986) | [restoringTheSelectionConsumesThePairOnlyOnce](../src/mac/swift_input/tests/RecommitTests.swift) | 選択ありでの連打。実キーボードは対象外 |
| [KeyContextKeepsTheReplyWhenProtectionChangesDuringSend](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7351) | [ordinaryResponseStaysWithTheSameFieldAcrossProtectionChanges](../src/mac/swift_input/tests/WriteBoundaryTests.swift) | 通常の打鍵と入力継続 |

### 普段の入力で移した条件

[MarkPresentationTests](../src/mac/swift_input/tests/MarkPresentationTests.swift) では変換応答を与え、標準の代替属性で本文・下線の範囲、太さ、色、属性の種類、選択位置を照合する。位置は UTF-16 単位。位置属性の照会回数は下線の書き込みまでを対象とし、候補の描画は含めない。

[MarkLookTests](../src/mac/swift_input/tests/MarkLookTests.swift) は macOS の IMKInputController による通常・強調の属性を製品の初期化関数に渡す。「abcdef」の中の「bc」を強調し、入力欄が受け取った各範囲の属性名・太さを IMK、色を Titiq の指定と照合する。強調が本文の外に出るときは、下線を書かないことも確かめる（[#302](https://github.com/nissy/Titiq/issues/302)）。実際の IME 起動や変換応答の生成はこの試験の対象外。

モードは [ModeSwitchTests](../src/mac/swift_input/tests/ModeSwitchTests.swift) で要求の種類と順序、応答後の状態を確認する。通信形式や画面の描画は対象外。

| 統合版 | Swift 側 | 操作と期待値 |
| --- | --- | --- |
| [UpdateComposedString](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L733) | [emptyThenMixedAnnotationsUseTheDisplayedRanges](../src/mac/swift_input/tests/MarkPresentationTests.swift) | 下線のない欄に未確定文字のない応答が届いても書き込まない。次に a・bc・def を細線・太線・細線で表示。def の申告長は旧例どおり2で、表示は3文字。旧例が省略したカーソルは既定値0を指定 |
| [ExplicitConversionPreservesFocusedClauseCursor](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L770) | [focusedClauseUsesTheCurrentReplyRatherThanThePreference](../src/mac/swift_input/tests/MarkPresentationTests.swift) | 初回とライブ表示直後のそれぞれで「どういうこと」を明示変換すると「どういう」だけが太線、「こと」は細線。カーソルは4 |
| [LiveConversionUsesUnfocusedTextAndUnspecifiedSelection](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L800) | [focusedClauseUsesTheCurrentReplyRatherThanThePreference](../src/mac/swift_input/tests/MarkPresentationTests.swift) | 同じ2文節をライブ表示すると全体が細線、選択位置は未指定。下線の反映時に文字位置の属性を照会しない |
| [ProcessOutputAppliesLiveConversionPresentation](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L833) | [liveOutputThenCompositionRestoresTheSpecifiedSelection](../src/mac/swift_input/tests/MarkPresentationTests.swift)（`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine`） | 処理済みの応答で「愛」に強調指定と位置1があっても、ライブ表示では細線、位置は未指定 |
| [CompositionConvertsCodePointCursorToUtf16](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L855) | [focusRangeCountsUTF16UnitsAndNoneUsesAThinLine](../src/mac/swift_input/tests/MarkPresentationTests.swift) | 「😀あ」の1文字目の直後は UTF-16 で位置2。続く「😀bcdef」でも太線は位置2から2単位 |
| [LiveConversionUsesDisplayedValueWithoutClauseFocus](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L869) | [liveSelectionDoesNotRequireReadingAndDisplayLengthsToAgree](../src/mac/swift_input/tests/MarkPresentationTests.swift)（`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine`） | 読み「あい」、位置2、表示「愛」のライブ応答では「愛」だけを細線で表示し、位置は未指定 |
| [ExplicitCompositionRestoresSpecifiedSelectionAfterLiveConversion](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L891) | [liveOutputThenCompositionRestoresTheSpecifiedSelection](../src/mac/swift_input/tests/MarkPresentationTests.swift)（`focusRangeCountsUTF16UnitsAndNoneUsesAThinLine`） | ライブ表示「愛」の位置未指定に続き、通常入力「あ」では位置1、長さ0を指定し直す |
| [SwitchMode](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3161) | [onlyLeavingDirectTurnsOnBeforeChangingMode](../src/mac/swift_input/tests/ModeSwitchTests.swift) | 直入力からひらがなへは有効化、モード指定の順。次の半角カタカナへはモード指定だけ。同じ指定の繰り返しでは送信なし。空の成功応答とモード指定を含む応答の両方で確認 |
| [SwitchToDirectDistinguishesCancelFromMissingResponse](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4622) | [switchingToDirectResolvesTheMarkOnce](../src/mac/swift_input/tests/ModeSwitchTests.swift) | 「前日本後」の「日本」が未確定のまま直入力へ。取消応答なら「前後」、応答なしなら「前日本後」。どちらも下線を終了し直入力になる |

**旧166本と別に追う操作**　以下は[状態表](titiq_swift_input.md#状態とキー)から続けた両モードの検査。変換の応答は模型で与える。実際の変換結果や OS による入力ソースの変更は別に確かめる。

- [確定・次打と補正の応答順](../src/mac/swift_input/tests/RecommitTests.swift)（`successfulCorrectionCannotRewriteTheNextEditAfterReturn`）では、同じ欄で補正の成功応答を先に渡す場合と、Return と次の「い」より後に渡す場合を両モードで比べる。どちらも Session の模型が先に補正を受理し、「箸」の確定は1回。「い」の下線だけが残り、遅着による追加の送信・書き込み・再予約はない。[補正命令の模型](https://github.com/nissy/Titiq/blob/5402953b5/src/mac/swift_input/tests/ReplyFixture.mm#L11) は [Session と同じ形式](../src/session/session.cc)（`ToZenzWorkerDeadline`）の応答から補正命令を取り出す。予約後、模型が送信要求として受け取ったデータを読み戻し、命令の種類・世代・読みを検査する。[実際の送信](../src/mac/swift_input/MozcLink.swift)（`send`）・期限切れ・実際の補正の待ち時間や [#205](https://github.com/nissy/Titiq/issues/205) の実モデル応答は別に追う。
- [Delete の復元失敗](../src/mac/swift_input/tests/InterruptedTests.swift)（`failedDeleteFinishesTheMarkWithoutRepeatingTheKey`）では、両モードの「前あい後」を通常は「あ」に短縮し、復元失敗時は元の「あい」を1回だけ確定する。Delete の再送・アプリへの委譲がなく、次の「う」だけが新しく入力されて Return で確定することを、本文・下線・送信順で比較する。
- [直入力とかな](../src/mac/swift_input/tests/ModeSwitchTests.swift)では、英数の後の a・Space・Delete を1打ずつアプリに渡し、かな→「あ」→Return で「前aあ後」にする。
- [下線中の英数](../src/mac/swift_input/tests/ModeSwitchTests.swift)では「あ」に半角の a を追加。復帰先の指定がない場合、Return で「あa」を確定し、直入力で次の a をアプリに渡す。両方の試験で OFF の応答あり・なしを分け、モード指定と ON・OFF の種類・回数・順番を照合する。
- [変換候補を選んでからの追加入力](../src/mac/swift_input/tests/MatrixReplayTests.swift)（`coreWithScriptedClient`）では「確定後開始」は文字によらず別の編集になり、「追加」「継続」では同じ編集が続くことを番号で確認する。「今日は」「きょうは」のそれぞれに「い」を2回続けて Return。ライブオンは全体を1回、オフは選んだ語と「いい」を分けて計2回確定し、下線と候補を残さない。「いい」は模型の表示例。実変換では選んだ語と続く読みの保持を調べる。

## 旧試験でのみ照合した項目

旧試験の期待値が Swift 側で未確認のものを含む。今回一部を移した試験も、残る条件を照合するまでここで追う。

### 普段の入力で一部を移した条件

[CoreRig](../src/mac/swift_input/tests/CoreRig.swift) は表示要求を記録し、候補を描画する処理や OS のモード変更は実行しない。下記の操作を両モードの試験にし、実際の通知・送信・描画で再確認する条件を分けた。

| 統合版 | Swift 側 | 移した条件と残る確認 |
| --- | --- | --- |
| [SwitchModeToDirect](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3137) | [switchingToDirectResolvesTheMarkOnce](../src/mac/swift_input/tests/ModeSwitchTests.swift) | 下線付きの abcdef から直入力へ。OFF の結果 foo を1回だけ確定し、下線と候補の記録を消す。実際の描画先での非表示は未確認 |
| [SwitchDisplayMode](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3190) | [modeSelectionRespectsTheApplication](../src/mac/swift_input/tests/ModeSwitchTests.swift) | 英数→かなで通常欄には直入力→ひらがなの表示指定、Word の欄には指定なし。旧例の同一クライアントでのアプリ変更、実際の `selectInputMode:` の回数と Roman の識別子は未確認 |
| [CandidateFocusRejectsDelayedRendererActions](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1126) | [candidateActionBelongsToTheCurrentField](../src/mac/swift_input/tests/CandidateActionTests.swift) | A の無効化が B の有効化より後になる順と、先に無効化してから遅れて再通知される順を検査。同じ「今日」で所有者・一覧番号の両方または片方だけ古い操作を拒否し、B の一覧を保つ。B の選択・強調・確定・固定・解除は各1回送り、所有者・一覧番号・両欄の本文と下線を照合。別コントローラー、A に戻る各経路、再描画と下線終了の前後、描画側から受け渡す識別子と固定用の読みは未照合 |
| [ClearCandidates](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2345) | [focusedPageWithoutPreedit](../src/mac/swift_input/tests/MatrixReplayTests.swift) | 候補を出した後の Esc で非表示要求は1回。旧例の初期状態からの直接消去と描画先の状態は未確認 |
| [UpdateCandidates](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2352) | [focusedPageWithoutPreedit](../src/mac/swift_input/tests/MatrixReplayTests.swift) | 下線なしで abc の候補を要求し、空の応答で消す。初回の空更新、座標、再表示時の位置の再利用、位置照会・描画の回数は未確認 |
| [ShowFocusedConversionCandidateWindowWhileLiveConversionEnabled](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2479) | [focusedPageWithoutPreedit](../src/mac/swift_input/tests/MatrixReplayTests.swift) | ライブ設定オンでも変換候補 abc の先頭が選択された一覧を渡す。実際の表示と描画回数は未確認 |
| [TabShowsPredictionCandidateWindowDuringLiveConversion](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2503) | [focusedPageWithoutPreedit](../src/mac/swift_input/tests/MatrixReplayTests.swift) | Tab 後に「ありがとう」「ありがたい」の予測一覧を先頭選択で渡す。物理キーから TAB への変換と実際の表示は未確認 |
| [DownKeepsFocusedPredictionWindowVisibleDuringLiveConversion](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2548) | [focusedPageWithoutPreedit](../src/mac/swift_input/tests/MatrixReplayTests.swift) | 予測中に矢印キーの応答で abc・def の2番目を選択。模型では矢印の向きが分かれず、↓の送信と実際の表示は未確認 |
| [CandidateClickUsesCurrentInputProtection](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5099) | [candidateClickUsesCurrentInputProtection](../src/mac/swift_input/tests/CandidateActionTests.swift) | 未選択の予測を表示後に保護が始まり「二本」をクリック。確定要求の種類と ID を確認。本文・選択の追加照会なしで保護付きの要求を送る。旧例の送信直前の PASSWORD 指定と通常の変換と補正の両方で前文を送らないことは、[変換箇所](https://github.com/nissy/Titiq/blob/e42133860/src/mac/swift_input/MozcLink.swift#L117)と[通信側](../src/mac/swift_input/MozcBridge.mm)（`initWithRevision`）のコード照合のみ |

### その他の受け口の動作。旧コントローラー固有の状態や呼び出しと Swift 側の照合が残る

- [EditingRoutesKeepTheSameActiveEditChecks](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L950) は [everyRouteKeepsTheSameChecksDuringItsSend](../src/mac/swift_input/tests/ReceiverTests.swift) で、キー・候補のクリック・補正の3経路と、変化なし・別欄・入れ子のキー・保護中・送信中の保護の開始と終了・下線を読めない場合を両モードで照合。送信中に保護が変わっても、どの経路も応答が届いたときの保護で結果を書く（2026-12-18 のユーザー決定、[#257](https://github.com/nissy/Titiq/issues/257)）。補正・連続操作の再開・かな2回・英数2回・アプリからの確定要求と入力を切る要求も、同じ試験で見る。部分確定の応答は、保護が変わったら全文を1回で確定する（[candidateSegmentCommitKeepsTheRest](../src/mac/swift_input/tests/ProtectionChangeTests.swift)）。`client` の差し替えは模型にないので、仮想 Mac で見る
- [ReturningToAnEndedMarkCannotSubmitTheOldEdit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1321) は [returningToAnEndedMarkCannotCommitTheOldEdit](../src/mac/swift_input/tests/ReceiverTests.swift) で、戻ったあとの Enter・直入力・文字・離席中の確定要求を両モードで照合（RESET は1回、「今日」を確定しない）。Swift は戻るときに読みを確定するので、戻ったあとの Enter の送信中に下線が終わる場面はない。位置の読み取り中に終わる場合は描画の範囲で、仮想 Mac で見る
- [SameFieldCommitChecksTheMarkAgainAfterTheReply](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1551) は [enterCommitsOnlyWhileTheMarkLasts](../src/mac/swift_input/tests/ReceiverTests.swift) で、下線が続く・応答中に終わる・書き込み前の照合で終わるの3つを両モードで照合。Swift は書き込み時に下線を1回だけ読むので、旧版の2回目の読み取りは書き込み前の照合に当たる
- [IgnoredCorrectionDoesNotRedrawOrReplaceTheTimer](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1922) は [unusedReplyKeepsThePendingCorrection](../src/mac/swift_input/tests/ReceiverTests.swift) で、使われない応答のあとも下線と補正の予約が残り、後から補正されることを両モードで照合
- [SuppressUnfocusedSuggestionOutsideLiveConversionOutput](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2412)。判定の規則は旧版と同じ（`Presentation.swift`）。模型は描画を通らないので、「ライブ変換オンで予測が出ない／Tab では出る」を仮想 Mac で見る
- [NewPreeditDuringCommitSurvivesTheOldResponse](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3208) は [aKeyNestedInACommitKeepsTheWord](../src/mac/swift_input/tests/ReceiverTests.swift) で両モードを照合。書き込みの呼び出しが始まったあとの割り込みは、キーをアプリへ渡して RESET する。書き込み前なら、表示中の語を確定してから、割り込んだキーを変換する（#258 で変更）。旧試験は、書き込み前は語を失い「あ」だけを期待していた。ただし旧試験は、変換済みの応答を直接注入して確かめたもので、割り込んだキーを変換することや実機の動きまでは示していない。実機で起こり得るかは [#258](https://github.com/nissy/Titiq/issues/258) で確かめる
- [ScriptSwitchCannotReplaceANewerEdit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6897) は [newKeyDuringAScriptSwitchWins](../src/mac/swift_input/tests/ReceiverTests.swift) で、照会中と送信中、保護の有無を両モードで照合（切替の送信は 0回と1回、本文は「前い後」）
- [ClickWhileComposingLeavesTheComposition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7518) は [redrawDoesNotStartANewEditOrSendACommand](../src/mac/swift_input/tests/RecoveryTests.swift)（両モード）と [clickDuringOrdinaryMarkDoesNotRepeatTheReading](../src/mac/swift_input/tests/ClickDuringWriteTests.swift)

### 取り消しと再編集。旧クライアントの個別の応答・学習結果や再入時点の移植が残る

[失効の契機](../src/mac/swift_input/tests/UndoSafetyTests.swift)（`leavingOrSubmittingExpiresTheUndoTarget`）は旧版の世代更新に合わせ、未入力での確定要求・離席と復帰・別欄との往復の後に取り消さないことを両モードで検査する。離席の通知なしに同じ欄が再度有効化されたときも、旧版の[世代の更新](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L993)に合わせて失効させる（[#247](https://github.com/nissy/Titiq/issues/247)）。下線は残す。処理中に届いた再有効化も世代を進める。ただし、旧版の `checkingMark_` と同じく[下線の照合中](../src/mac/swift_input/tests/ContextChangeTests.swift)（`activationWhileCheckingTheMarkKeepsTheUndo`）と[観測中](../src/mac/swift_input/tests/ContextChangeTests.swift)（`activationWhileObservingTheMarkKeepsThePairOfKana`）は進めない。[確定の書き込み中](../src/mac/swift_input/tests/ContextChangeTests.swift)（`contextChangeDuringACommitLeavesNothingToUndo`）の再有効化と対象外の打鍵では、確定は残し、取り消し対象にしない。[確定要求の割り込み](../src/mac/swift_input/tests/UndoReentryTests.swift)（`submitDuringUndoKeepsTheCommittedWord`）は、最初の照会・選択の取得・3回の本文照合・準備の応答待ちのどこで届いても取り消しをやめることを両モードで検査する（[#244](https://github.com/nissy/Titiq/issues/244)）。確定直後の[最初の一打](../src/mac/swift_input/tests/UndoReentryTests.swift)（`submitDuringTheKeyAfterACommitKeepsThatKey`）は、旧版ではこのとき失われるが、Swift 版は残す。下線の書き込み中と承認待ちの確定要求は検査していない。操作は始めたときの世代を持ち、確定要求・再有効化・アプリへ渡す対象外の打鍵で世代が変わったら本文を戻さない（[#246](https://github.com/nissy/Titiq/issues/246)）。[再変換](../src/mac/swift_input/tests/ContextChangeTests.swift)（`reconversionStopsWhenItsContextChanges`）は、選択の取得・送信前・応答・照合・書き込み許可の前の5時点で検査する。送信前なら送らず、応答後なら変換側を初期化する。[かなの1打目の後](../src/mac/swift_input/tests/ContextChangeTests.swift)（`contextChangeEndsAPairOfKanaPresses`）と[取り消しの中断後](../src/mac/swift_input/tests/ContextChangeTests.swift)（`interruptedKanaUndoCannotStartTheNextPair`）の次のかなは1打目として数える。アプリの選択が変わって[再変換を断られた後](../src/mac/swift_input/tests/ContextChangeTests.swift)（`declinedReconversionStillStartsTheNextPair`）は、次のかなを2打目として数える。[英数2回](../src/mac/swift_input/tests/ContextChangeTests.swift)（`contextChangeKeepsAPairOfEisuPresses`）は再有効化を挟んでも続ける。前の欄から残った下線を[同じ打鍵で片付けた後](../src/mac/swift_input/tests/ContextChangeTests.swift)（`reconversionStartsAfterTheInterruptedMarkEnded`）の再変換は始める。[確定の書き込み](../src/mac/swift_input/tests/UndoReentryTests.swift)（`submitOutsideTheCommitCallEndsItsUndo`）の呼び出しの前と、呼び出しから戻った後の照合中に届く確定要求は、世代を進める。確定は一度だけ書き、取り消しの対象にしない。旧版は呼び出し前なら挿入をやめ、届いた確定要求の側で表示中の文字を確定する。確定する文字はおおむね同じだが、確定結果のカーソル位置（括弧の内側など）は反映されないことがある。`insertText` の呼び出し中は、旧版と同じく無視する。呼び出しに伴う再入とみなすため。呼び出しの中か戻った後かは、許可（`Permit`）による呼び出しが戻ったことを Core に知らせて区別する。部分確定の書き込み中は従来どおり無視する。[取り消しの下線の書き込み中](../src/mac/swift_input/tests/UndoReentryTests.swift)（`unmappedKeyDuringTheUndoMarkStopsTheUndo`）にアプリへ渡した対象外の打鍵でも世代を進め、取り消しを送らない。その場では何も書かず、下線が自分のものと確かめられた場合だけ、次の操作の復旧で元の語に戻す。アプリが下線を終えた、または本文を変えた場合は戻さない（旧版も、同じ場合に元の語へ戻すとは限らない）。復旧で置き換える範囲の文字は、範囲を指定する場合も下線ごと置き換える場合も、書き込みの許可の直前にもう一度読んで照合する。照合の後にアプリが本文を変えた場合も上書きせず、ほかの照合の失敗と同じくキーをアプリへ渡す。部分確定の[後半の照合中の再有効化](../src/mac/swift_input/tests/RemainderTests.swift)（`reactivationDuringTheCheckKeepsTheRemainder`）では、後半を一度だけ書き、キーも続ける（[#246](https://github.com/nissy/Titiq/issues/246)）。準備時に下線がなく承認時に下線がある順序は、既存の `UnverifiedRestorationDoesNotCommitOrLearn` で検査する。

- [DoubleKanaUsesTheSameSpanBeforeAndAfterRecommit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5494) は [両モードの模型](../src/mac/swift_input/tests/RecommitTests.swift)（`doubleKanaKeepsTheOriginalSpanAcrossRecommit`）で、かな2回→再確定→かな2回→次打を照合する。下線の開始・末尾を返す欄と、UTF-16 で位置がずれる隣接同一語、明示選択を比較。確定 ID ごとに事前確認・下線への反映・承認が各1回、隣の語を残して次打が続くことを調べる。明示選択は [#154](https://github.com/nissy/Titiq/pull/154) に従い、原文に下線を付けた後、Space で変換語だけに下線が付き、Return まで確定しないことを確かめる。旧試験の直接確定は移していない。実際の変換・学習・物理キーは未確認。
- [UndoNeverGuessesBetweenIdenticalSpans](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5582) は [両モードの模型](https://github.com/nissy/Titiq/blob/203ece1b2/src/mac/swift_input/tests/UndoSafetyTests.swift#L336)で隣接する同じ語を区別する。下線の報告中に保護が始まる経路は [protectionAtTheMarkReportLeavesIdenticalWordsAlone](../src/mac/swift_input/tests/ReceiverTests.swift) で照合。
- [UndoCannotConfirmOrReplaceANewerEdit](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6171) は [newKeyWhileTheUndoPreviewIsVerifiedKeepsTheWord](../src/mac/swift_input/tests/ReceiverTests.swift) で、取り消しの照合中の新しいキーを両モードで照合。Swift は確かめた「日本」を戻してから打つので、語が残る（旧試験は「東京」だけを期待）。UNDO の送信中の割り込みは [newKeyWhileUndoIsSentPreservesThePreview](../src/mac/swift_input/tests/ReceiverTests.swift) で、変換対象の打鍵を消費して仮表示の置換を防ぎ、取り消しを続ける。割り込んだ打鍵は打ち直す（[#258](https://github.com/nissy/Titiq/issues/258)）。旧試験は変換済みの応答の注入で、実機の動きまでは示していない

### 候補と描画。旧 Renderer の呼び出しや座標の比較を行う試験は本文模型だけでは代替できない

[#259](https://github.com/nissy/Titiq/issues/259)・[#260](https://github.com/nissy/Titiq/issues/260) で、位置と書字方向の判断を純粋な関数 [RendererLayout](../src/mac/swift_input/RendererLayout.h) に切り出し、[両ライブ設定の試験](../src/mac/swift_input/tests/RendererLayout_test.cc)にした（PR [#266](https://github.com/nissy/Titiq/pull/266)）。座標を測る `MeasureLine` などアプリへの問い合わせと、描画の回数は [描画の橋渡し](../src/mac/swift_input/RendererBridge.mm) の中にあり、Renderer を差し替えられないため単体では数えられない。下表の「実アプリ」はまとめての確かめで確認する。2026-12-18 に [#223](https://github.com/nissy/Titiq/issues/223) で照合した。

| 統合版 | 区分 | Swift 側 | 残る確認 |
| --- | --- | --- | --- |
| [SameFieldEndedMarkDoesNotRedrawCandidates](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1608) | 一部 | [markEndedByTheApplicationResetsOnceBeforeTheNextKey](../src/mac/swift_input/tests/ToolAndDisplayTests.swift)、[描画中の下線の確認](../src/mac/swift_input/RendererBridge.mm)（`display`） | 旧版は描画の途中で `RESET_CONTEXT` を送る。Swift は描画では隠すだけで、次の操作の初めに1回送る。以後の表示は新しい編集だけ（両モード・保護の有無で試験）。最終の本文と送信回数は同じ。描画中に隠すことは実アプリ |
| [CandidateFocusKeepsTheNewCallbackDuringModeChange](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1882) | 一部 | [switchingFieldsInvalidatesTheResume](../src/mac/swift_input/tests/ReplyTests.swift) | 旧版のモード変更中の入れ子の割り込みは Swift にない（モード変更で表示を挟まない）。A の予約が無効になることは試験済み |
| [CandidateFocusLeavesTheOtherFieldVisible](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L1967) | 未移植 | [今の欄だけを隠す](https://github.com/nissy/Titiq/blob/162aa128a/src/mac/swift_input/RendererBridge.mm#L190-L193)、[欄の離脱](../src/mac/swift_input/RendererBridge.mm)（`deactivate`） | 描画の回数。実アプリ |
| [CandidateFocusReturnsAtTheNewPosition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2022) | 一部 | [HiddenWindowNeedsAMeasuredLine](../src/mac/swift_input/tests/RendererLayout_test.cc) | 新しい位置での描画。実アプリ |
| [CandidateFocusDoesNotReusePositionAfterFailedQuery](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2193) | 一部 | [ShownWindowKeepsItsLastLine](../src/mac/swift_input/tests/RendererLayout_test.cc)、[HiddenWindowNeedsAMeasuredLine](../src/mac/swift_input/tests/RendererLayout_test.cc) | #260 の決定（表示中は前の位置で出し続ける）。欄の出入りで位置を忘れる経路は実アプリ |
| [CandidateFocusUsesHostLineWhenBaselineIsMissing](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2213) | 未移植 | [MeasureLine](https://github.com/nissy/Titiq/blob/c8be6e36a/src/mac/swift_input/RendererBridge.mm#L58-L62) | 座標の計算。実アプリ |
| [CandidateFocusReusesControllerForAnotherClient](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2224) | 未移植 | [持ち主の確認](../src/mac/swift_input/RendererBridge.mm)（`current`） | 描画の差し替えが要る。実アプリ |
| [CandidateFocusChangesDuringPositionRead](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2314) | 未移植 | [描画中の持ち主の確認](../src/mac/swift_input/RendererBridge.mm)（`display`） | 同上 |
| [PreLiveReadingKeepsRendererVisibleWhileSuggestionIsSuppressed](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2436) | 一部 | [ShownWindowKeepsItsLastLine](../src/mac/swift_input/tests/RendererLayout_test.cc) | 抑止時に候補欄を外す処理（[描画処理](../src/mac/swift_input/RendererBridge.mm)（`display`））と、読みが残る画面。実アプリ |
| [OnlyActiveCorrectionRequestsWordGeometry](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2590) | 一部 | [ShownWindowKeepsItsLastLine](../src/mac/swift_input/tests/RendererLayout_test.cc) | 補正の矩形の問い合わせと折り返し後の位置。実アプリ |
| [UpdateCandidatesForLiveConversionWithoutCandidateWindow](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2649) | 未移植 | [ルビの位置](../src/mac/swift_input/RendererBridge.mm)（`display`） | 位置0で下線の矩形を再利用する座標。実アプリ |
| [LiveConversionSuggestionUsesCandidateWindowPosition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2683) | 未移植 | 同上 | 位置1と0を別々に測ること。実アプリ |
| [LiveConversionRecalculatesRendererPosition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2752) | 一部 | [ReadingKeepsItsLeftEdge](../src/mac/swift_input/tests/RendererLayout_test.cc)、[LeftEdgeEndsWithTheReading](../src/mac/swift_input/tests/RendererLayout_test.cc) | 読みの左端を測り直す経路。実アプリ |
| [VerticalWritingDirectionPropagatesToRendererAndKeyContext](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2787) | 一部 | [StatedDirectionLastsForItsEdit](../src/mac/swift_input/tests/RendererLayout_test.cc)、[displaysAndRequestsNameTheirEdit](../src/mac/swift_input/tests/ReplyTests.swift) | 縦書きの指定を変換側の文脈へ渡す経路（[MozcLink](../src/mac/swift_input/MozcLink.swift)→[MozcBridge](../src/mac/swift_input/MozcBridge.mm)）。実アプリ |
| [HorizontalWritingDirectionOverridesGeometryHeuristic](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2841) | 一部 | [ShownWindowKeepsItsLastLine](../src/mac/swift_input/tests/RendererLayout_test.cc)、[LineStatesTheDirectionBeforeTheRuby](../src/mac/swift_input/tests/RendererLayout_test.cc) | IMK の向きの属性から方向への変換（[属性の読み取り](https://github.com/nissy/Titiq/blob/162aa128a/src/mac/swift_input/RendererBridge.mm#L74-L76)）は実アプリ |
| [MissingWritingDirectionKeepsRendererOrientationUnknown](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2878) | 一部 | [UnstatedDirectionIsNotWritten](../src/mac/swift_input/tests/RendererLayout_test.cc) | 属性がないときの読み取りは実アプリ |
| [WritingDirectionFollowsTheRemainingMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3236) | 一部 | [restOfAPartialCommitKeepsItsEdit](../src/mac/swift_input/tests/ReplyTests.swift)、[toolResultCommitEndsTheEditForDirection](../src/mac/swift_input/tests/ToolAndDisplayTests.swift)、[NoEditNeverKeepsADirection](../src/mac/swift_input/tests/RendererLayout_test.cc) | 編集番号から変換側の縦書きの指定へ渡す経路（[MozcLink](../src/mac/swift_input/MozcLink.swift)）は実アプリ |
| [PositionZeroAfterACommitIsNothingBefore](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7534) | 移植済み | [startOfAFieldHasNothingBefore](../src/mac/swift_input/tests/ToolAndDisplayTests.swift)（打鍵）、[再変換](../src/mac/swift_input/tests/PrecedingTextTests.swift)（`reconversionDistinguishesNoTextBeforeFromNoAnswer`） | なし。補正用の前の文も空になることを同じ試験で確かめる。Swift は確定した文を覚えないため、位置0では確定の有無によらず空 |

### 外部ツール・設定。起動や通知を受ける環境の差し替えが必要

- [OpenLink](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L2908)
  - [起動先を差し替えた試験](../src/mac/swift_input/tests/ToolActions_test.mm)（`LaunchesUseTheCorrectAppAndOnlyTheCurrentSelection`）で通常の欄からの URL 起動要求が1回、SecurityAgent と入力元不明の場合は0回。旧試験のコントローラーを経由する呼び出しと実際のブラウザー起動は検査していない。
- [WordRegisterScopesTheSelectionToOneLaunch](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3022)
  - [単語登録の模型](../src/mac/swift_input/tests/ToolActions_test.mm)（`LaunchesUseTheCorrectAppAndOnlyTheCurrentSelection`）で選択の整形と起動失敗後に別の選択を持ち越さないことを調べる。[メニューの試験](../src/mac/swift_input/tests/ToolActions_test.mm)（`MenuOutletsAndActions`）は接続先の存在まで。メニューとキーからの実行、親プロセスの設定の有無と起動成功の組み合わせは未確認。
- [OnlyTheDisplayedPrefixIsSent](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3046)
- [UnavailableTextOpensEmpty](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3057)
- [ProtectionStopsFurtherQueries](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3069)
- [InactiveOrChangedFieldsCannotSupplyAWord](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3105)
- [ToolResultKeepsItsOriginalEditAcrossClientQueries](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3289)
- [ToolResultKeepsPrivacyAndNewUndoAcrossClientQueries](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3518) の新しい確定が入る条件を [両モードの模型](../src/mac/swift_input/tests/WriteBoundaryTests.swift)（`staleToolResultCannotReplaceTheNewFieldsUndo`）で照合する。「補」を書く前の同じ下線照会に通し、切替なしでは旧欄に1回だけ書き込み、補助出力の ID が取り消し対象に残ることを確かめる。切替ありでは、本文と選択が同じ別欄を有効化して「補」を確定する。切替時のリセット1回だけで、旧欄への書き込みも古い ID の取り消しもなく、新 ID で別欄の「補」だけを「よみ」に戻す。Swift 版では書き込み前の照会に第三の欄は要らない。旧試験の保護切替と暗黙挿入、外部ツールから届く実通知、実際の学習は未確認。
- [handleConfig](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4884)
  - [設定の取得](../src/mac/swift_input/MozcBridge.mm)（`configureDeletion`）と辞書の制約は、下記の設定値を与える試験と区別する。[ブリッジの試験](../src/mac/swift_input/tests/MozcBridge_test.mm)で変換クライアントを差し替え、円記号、ライブ変換、補正、日本語配列の指定と文字削除の能力を1回の設定から読み、次の読み込みで前の値を持ち越さないことを確かめる（[ReadsEverySettingFromOneConfig](../src/mac/swift_input/tests/MozcBridge_test.mm)、[FieldWithoutDeletionSaysSo](../src/mac/swift_input/tests/MozcBridge_test.mm)、[UnreadableConfigFails](../src/mac/swift_input/tests/MozcBridge_test.mm)）。かな入力の設定で A キーが「ち」を送り、新しい持ち主でも引き継ぐことは [KanaInputFollowsTheSetting](../src/mac/swift_input/tests/MozcBridge_test.mm) で確かめる。日本語配列での US 配列への上書き（[bind:japaneseLayout:](../src/mac/swift_input/RendererBridge.mm)）は実アプリ。
- [SuppressLiveConversionForDictionaryTools](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4905) は一部対応。旧試験は辞書ツール3種だけを完全一致で識別し、設定をオン→オフ→オンと読み直しても欄ごとのライブ変換抑止と補正の設定を保つことを確認する。Swift の [ID 判定](../src/mac/swift_input/tests/FieldSettingsTests.swift)（`onlyTheDictionaryToolsSuppressLiveConversion`） は同じ3種を対象とし、接尾辞や別の接頭辞を除外する。
  - [設定再読込の模型](../src/mac/swift_input/tests/FieldSettingsTests.swift)（`settingsRefreshCarriesTheCurrentFieldCapabilitiesToTheNextKey`） は辞書ツールと対象外の `.Other` の欄を両方向に切り替え、設定の再読込要求と次打が新しい欄の抑止指定を持つことを検査する。補正の設定をオンにする模擬応答を与え、次打が補正用の事前照会を経てから送られることも見る。
  - [辞書から戻る初打](../src/mac/swift_input/tests/FieldSettingsTests.swift)（`returningFromDictionaryUsesOrdinarySettingsBeforeAnyModeNotification`） は通常欄（対象外の `.Other`）→辞書ツール3種のいずれか→元の通常欄の順に移る。辞書欄にはライブオフ、通常欄にはオンの設定値を与え、切替後のモード通知を挟まず、初打の事前照会と本送信の入力先・抑止指定・補正設定・ライブ設定、下線と Return 後の本文を検査する。戻った通常欄ではオン→オフ→オンの設定を順に読み直すたびに同じ操作を行う。辞書欄で設定から抑止後の値を求める処理は通らない。
  - 共通の [Session 試験](../src/session/session_test.cc)（`SuppressLiveConversionPreservesExplicitConversion`） は抑止中も Space の明示変換が働くこと、[補正の試験](../src/session/session_test.cc)（`ZenzVerifyOnSpaceKeptWhenAnotherSettingIsSavedInSuppressedApp`） は別の設定を保存しても Space で始めた補正の待ち状態が維持されることを検査する。補正応答の完了までは確認していない。[Client 試験](../src/session/client_reconnect_test.cc)（`ANewFieldsCapabilitiesApplyBeforeItsFirstKey`） は辞書ツール相当の欄と通常欄の設定が先頭打鍵に間に合い、同じ指定の再適用や再接続後の確定でも入力結果が期待どおりであることを検査する。
  - [ブリッジでの設定取得と抑止の計算](../src/mac/swift_input/MozcBridge.mm)（`configureDeletion`） は [SuppressionOutlastsRepeatedConfigReads](../src/mac/swift_input/tests/MozcBridge_test.mm) で、抑止の有無ごとにオン→オフ→オンと読み直し、抑止の能力、ライブ変換が「設定かつ抑止なし」、補正の設定が保たれることを確かめる。実アプリの通知・設定の再取得を通じて、辞書ツール3種の抑止、通常欄への復帰、Space の補正が維持されるかは未確認。


2026-12-18 の照合（[#223](https://github.com/nissy/Titiq/issues/223)）で、単語登録と外部ツールの結果を次の試験に移した。

- [UnavailableTextOpensEmpty](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3057) は [wordRegisterOpensEmptyWithoutReadableText](../src/mac/swift_input/tests/ToolAndDisplayTests.swift)（両モード、キーとメニュー）で、選択なし・読めない本文・選択位置の答えなしのいずれも空で1回開く。模型の選択の読み取りも製品の `HostAdapter.selection` を通る（[#268](https://github.com/nissy/Titiq/issues/268)）。
- [ProtectionStopsFurtherQueries](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3069) は [protectionOpensTheWordRegisterEmpty](../src/mac/swift_input/tests/ToolAndDisplayTests.swift)（両モード、下線の有無）で、最初から保護中と選択の照会中に保護が始まる場合に空で開き、保護中の本文の読み取りが0回。照会の回数は製品の読み取りを直接呼ぶ [selectionQueriesStopWhereProtectionStarts](../src/mac/swift_input/tests/ToolAndDisplayTests.swift) で、旧試験の3段階（最初から・選択位置の照会中・本文の読み取り中）と同じく数える。
- [InactiveOrChangedFieldsCannotSupplyAWord](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3105) は、欄の交代と離席を [wordRegisterOpensEmptyWhenTheFieldChangesWhileReading](../src/mac/swift_input/tests/ReplyTests.swift) で調べる。非アクティブな欄からのメニューは [IMKController](../src/mac/swift_input/IMKController.mm)（`registerWordClicked`） が空で開く（実アプリ）。
- 別の操作の途中に入れ子で届いた単語登録、離席中・別の持ち主への要求は、旧版と同じく開く（空で1回）。[wordRegisterOpensEmptyWhenNoOperationCanTakeIt](../src/mac/swift_input/tests/ToolAndDisplayTests.swift)（両モード）で確かめる。単語登録を開く途中に届いた要求は、進行中の操作の1回の起動（自分の選択）にまとめる（[#269](https://github.com/nissy/Titiq/issues/269)）。持ち主の欄がないメニューの経路は実アプリ。
- [ToolResultKeepsItsOriginalEditAcrossClientQueries](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3289) と [ToolResultKeepsPrivacyAndNewUndoAcrossClientQueries](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3518) の保護と新しい編集は [#257](https://github.com/nissy/Titiq/issues/257) の試験（[ProtectionChangeTests](../src/mac/swift_input/tests/ProtectionChangeTests.swift)、[WriteBoundaryTests](../src/mac/swift_input/tests/WriteBoundaryTests.swift)）で両モードを調べる。後半の書き込み待ちに届いた結果は使わず、次のキーが後半を1回だけ書くことを [toolResultAndSubmitWaitForTheRemainder](../src/mac/swift_input/tests/RemainderTests.swift)（両モード。IMK の確定要求も同じ）で確かめる。旧試験の読み取り回数は数えていない（模型の読み取りは製品の経路を通るので、数える試験は足せる）。

### 物理キー・モード・世代。分類済みのキーや最終結果だけでは旧版のイベント経路全体と比較できない

- [OriginalKeysBelongOnlyToTheCurrentComposition](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4639)。macOS 27.2.1 の InputMethodKit・AppKit・HIToolbox を調べた範囲では、`originalString:` を呼ぶのは `cancelComposition` だけで、`cancelComposition` を呼ぶのは IME 自身だった。アプリの `discardMarkedText` は `commitComposition:` として届き、`cancelComposition` は呼ばれない。Swift は `cancelComposition` を呼ばないので、`originalString:` を持たない（2026-12-19 ユーザー決定、Codex と合意。将来の OS や動的な呼び出しまでは否定しない。調査は [#254](https://github.com/nissy/Titiq/issues/254)）。旧試験は比較の資料として残し、移さない
- [OriginalKeysDoNotFollowFocusBeforeMarkingText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4695)。下線と本文は [switchingFieldsKeepsTheOfferedMarkWithItsOriginalClient](../src/mac/swift_input/tests/WriteBoundaryTests.swift) で照合済み。打鍵列は上と同じ理由で持たない
- [DoubleTapKanaReconvert](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4951) は [clickStartsANewPairOfKanaPresses](../src/mac/swift_input/tests/KeySequenceTests.swift) で両モードを照合。`defer_reconversion` の付与はブリッジ内で、模型では見ない
- [KanaPairCannotReconvertANewSelectionDuringModeSwitch](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4971)。Swift はモードが変わらないとき表示を挟まないので、旧版の割り込み位置がない。クリックで連打が切れることは [clickStartsANewPairOfKanaPresses](../src/mac/swift_input/tests/KeySequenceTests.swift)。かなごとの表示の合わせ直しは [#254](https://github.com/nissy/Titiq/issues/254)
- [DoubleTapKanaWhileComposingToggles](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5067) と
- [DoubleTapKanaWhileComposingUnderSecureInput](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5114) は [kanaPairsWhileComposingToggleTheScript](../src/mac/swift_input/tests/KeySequenceTests.swift) で、両モード・保護の有無ごとに切替の回数と文脈（前の文なし、現在の世代、保護中は PASSWORD）を照合
- [CancellationDuringMarkQuerySupersedesTheKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5920)。旧版は照会中に届いた応答でキーと語を失う。Swift は入れ子の通知を受けず、キーを残す（[#223](https://github.com/nissy/Titiq/issues/223) のユーザー決定）。[noticeDuringTheRestoredMarkQueryKeepsTheKey](../src/mac/swift_input/tests/KeySequenceTests.swift) で、候補操作と補正の予約が届いても「きょうはい」になることを両モードで照合。届く通知はいずれも古い一覧・予約で、入れ子の受け付け拒否そのものは分けて見ていない

次のかな5本は[同じ確定に対する取り消し準備](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L703-L719)の比較。[連打の規則](titiq_input.md#consecutive-kana-presses-on-mac)に従い、[両モードの模型](../src/mac/swift_input/tests/RecommitTests.swift)（`declinedUndoCanStartTheNextPair`）では「日」を確定し、取り消しの準備に空の応答を与える。各行は打鍵時刻と準備を要求する打鍵を示す。各打鍵で「日」が下線なしで残り、次の「い」と Return 後の本文が「日い」であることを検査する。取り消し対象がない場合の499・500 ms の対照は[選択照会だけの試験](../src/mac/swift_input/tests/RecommitTests.swift)（`noUndoTargetCanStartTheNextPair`）に分けた。英数を含む6本とも分類済みのキーを使う。実際のキーイベント、入力元の切り替えと保存結果は未確認。

- [DoubleTapKanaUndo](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6203) は1000・1499 ms で2打目。
- [DoubleTapKanaUndoTimeOver](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6207) は1000・1500・2001 ms で要求なし。
- [SingleAndDoubleTapKanaUndo](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6211) は1000・2000・2250 ms で3打目。
- [TripleTapKanaUndo](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6215) は1000・1125・1250 ms で2・3打目。
- [QuadrupleTapKanaUndo](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6219) は1000・1125・1250・1375 ms で2〜4打目。
- [DoubleTapEisuCommitRawText](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6223) は[英数の模型](../src/mac/swift_input/tests/RecommitTests.swift)（`doubleEisuRequestsRawTextOnlyOnTheSecondPress`）で1000・1250 ms の2打目だけに `COMMIT_RAW_TEXT` を要求する。空応答を与え、次の a がアプリに渡ることも検査する。

- [KeyReadsTheTextOnceForMozcAndZenz](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7121)、
- [KeyWithoutZenzReadsForMozcOnly](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7157)、
- [KeyWhoseZenzRequestFailsReadsForMozcOnly](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7179) は [keyContextFollowsTheProbe](../src/mac/swift_input/tests/ContextQueryTests.swift) で、割り込みのない場合を両モードで照合（1回の読み取りで前の文20と補正用24）。Swift はキーごとの観測で `length` を読む
- [KeyContextStopsReadingWhenProtectionOrFocusChanges](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7228) の復元失敗後の保護継続・解除は [Swift の段階別模型](../src/mac/swift_input/tests/InterruptedProtectionTests.swift)（`retryKeepsProtectionObservedByTheFailedKey`）で照合する。保護中に元の下線を終えた処理の完了後、再観測を取得する直前だけ保護を外す。両設定で同じ打鍵に対する再送要求は、元の処理と同じトークンで1回、保護付き・前文なし。新しい下線は模型の応答文字だけ。解除後は現在の選択を観測する場合があるが、本文は照会しない。旧試験の挿入呼び出し中の解除、実際のキーイベントの再送、通信での保護状態の伝達は未確認。
- [KeysThatGoToTheApplicationChangeTheRevision](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7472) の世代の規則は、[両モードの模型](../src/mac/swift_input/tests/ContextChangeTests.swift)（`onlyInputOutsideTitiqSeparatesTheNextWord`）で次の語の要求に付く世代を調べる（[#247](https://github.com/nissy/Titiq/issues/247)）。Titiq の通常の確定と部分確定では変えず、変換側が使わない・応答しない Delete、直接入力の文字と「\\」、対象外の打鍵、クリック、確定要求、同じ欄の再有効化、離席と復帰では変える。旧版と同じく、ツールからの挿入では変えない（この模型では未検査）。前の文を読めない欄では、世代が変わると変換側が直前の語とのつながりを捨てるため、確定のたびに変えると次の語の変換が悪くなる。確定の書き込みの処理中に届く確定要求では、世代が進まない差が残る（#246）。実際のキーイベントは未移植。
- [ClickChangesTheRevision](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7505) は [clickRevokesAnOtherwiseAvailableUndo](../src/mac/swift_input/tests/CoreTests.swift) と [次の語の世代](../src/mac/swift_input/tests/ContextChangeTests.swift)（`performDirect`）

### 再変換と文脈

- [ReconvertSendsTheTextBeforeTheSelection](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5134) は [reconversionSendsTheTextBeforeTheSelection](../src/mac/swift_input/tests/PrecedingTextTests.swift)
- [ReconvertDistinguishesNoPrecedingTextFromNoAnswer](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5152) は [reconversionDistinguishesNoTextBeforeFromNoAnswer](../src/mac/swift_input/tests/PrecedingTextTests.swift)
- [ReconvertDoesNotReadTextUnderSecureInput](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5193) は、照合の経路を通る [protectedReconversionReadsOnlyTheSelection](../src/mac/swift_input/tests/PrecedingTextTests.swift) で、保護中は選択の範囲だけを読み、文脈が PASSWORD になること、読み直しの途中で保護が終われば取り消すことを両モードで照合。送る前の欄の扱いは [protectedExplicitSelectionOnlyReadsItsOwnRange](../src/mac/swift_input/tests/CoreTests.swift)
- [PrecedingContextFollowsTheApplicationAnswer](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6234) は [lossOfOwnershipStopsTheRetryAndDiscardsText](https://github.com/nissy/Titiq/blob/073c6dfba/src/mac/swift_input/tests/EditProofTests.swift#L466) と [raisingLongReadIsRetriedShorter](../src/mac/swift_input/tests/PrecedingTextTests.swift)。長い範囲の例外では、旧版は取得をやめるが Swift は短く読み直す（[#223](https://github.com/nissy/Titiq/issues/223) のユーザー決定）。同時に欄が変わるか保護が始まれば読み直さない。長さ0を返すウェブビュー・位置なし・範囲外の行は未移植
- [PrecedingContextRejectsAnInactiveFieldBeforeReading](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6320) は [inactiveFieldIsNotRead](../src/mac/swift_input/tests/PrecedingTextTests.swift)（`raisingLongReadIsRetriedShorter`）
- [PrecedingContextDropsAHalfCharacterAtTheStart](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6333) は [readStartingInsideACharacterDropsItsHalf](../src/mac/swift_input/tests/PrecedingTextTests.swift)（`raisingLongReadIsRetriedShorter`）
- [SecureEventInputSuppressesAllSurroundingContext](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7202) は [protectedKeysOmitTheProbeAndSelection](../src/mac/swift_input/tests/CoreTests.swift)（両モード、Tab を含む）
- [ReconvertStopsWhenTheCaretMovesInTheSameField](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7393) は [選択の読み取り中](https://github.com/nissy/Titiq/blob/073c6dfba/src/mac/swift_input/tests/EditProofTests.swift#L489)と、前の文の読み取り中の [changeWhileReadingTheTextBeforeStopsTheReconversion](../src/mac/swift_input/tests/PrecedingTextTests.swift)
- [ReconvertStopsWhenItsSurroundingReadIsInterrupted](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7419) は [changeWhileReadingTheTextBeforeStopsTheReconversion](../src/mac/swift_input/tests/PrecedingTextTests.swift) で、カーソル位置の問い合わせ中と前の文の読み取り中の両方で、欄の移動と保護の開始を両モードで照合。問い合わせ中に止まれば前の文を読まないことも見る。保護の状態は `HostAdapter` に渡して模型の欄から読む
