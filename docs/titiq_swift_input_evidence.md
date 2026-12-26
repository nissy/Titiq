<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# Swift 版の初回実装の範囲と事前確認

**初回実装前の記録（2026-12-16）**　[引き継ぎ #139](https://github.com/nissy/Titiq/issues/139#issuecomment-7765016530)
の旧試作 `368810600` と実験用の入力ソースを調べた。本文の「今回」「未確認」は当時の調査範囲を指す。
統合後の作業は[第2-C の手順](titiq_swift_design.md#基本の仕上げから配布切替まで)、操作と実績は[状態とキー](titiq_swift_input.md)と[試験対応表](titiq_swift_port.md)を参照する。

## 一度に書く範囲

**提案**　最初の5項目を、実入力から本文への反映まで一度に通す。
既存機能はこの5項目に必要な接続を含める。入力処理の分岐を後で組み直さずに済むよう、
7キー以外も共通の変換・委譲経路を通せるようにする。

1. 日本語の a で「あ」が未確定になる。Return で一度だけ確定し、本文・下線・カーソルが合う。
2. 英数・かなの単打で切り替え、英字の通常入力・空白・削除と日本語入力が続く。
3. 両ライブ設定の入力・自動変換・候補一覧で Space、Delete、Esc が表どおり。補正待ち、手選択、
   既存の予測・再変換から同じ操作に入る場合も、行き先を前の打鍵で変えない。
4. 入力欄の往復、保護への遷移、処理中の新しい編集で、古い確定・候補・補正を誤反映しない。
5. 切断後に本文を失わず、確認できたモードで後続入力を再開する。受け口で独自に結果不明の操作を重ねない。既存 Client の内部再試行は別に確認する。

共通の応答判定、現在の入力欄と操作の照合、表示と入力の対応、接続の再作成までを含む。
試験専用の入口は製品の契約から外す。変換順位・学習方式の変更、全ショートカットやメニューの移植、
連打の追加対応、[Space の再設計 #210](https://github.com/nissy/Titiq/issues/210)、配布切替は別の区切り。
この範囲を通しても既存機能の全面移行やリリース完了にはならない。

## 記録で確認済み

以下は今回の Swift 実験より前に得られた記録、対象版のソースと設計判断。
実験用の入力ソースで観測した範囲は[今回確認](#今回確認)、製品経路に残る課題は[未確認](#未確認)を参照。

| 論点 | 記録が示す範囲と設計への反映 |
| --- | --- |
| 実 IME の現在地 | [#139](https://github.com/nissy/Titiq/issues/139#issuecomment-7765016530) は隔離5/6、製品受入0/6。VM は窓を確認できず入力ソース切替前に停止。通知の失敗を6回観測したわけではない。[README](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/README.md)では通常起動に編集先がなく、通知専用の試作は Swift を通らない。`626db58aa` の観測用アプリはビルド・リンク確認まで |
| 下線位置 | [#133](https://github.com/nissy/Titiq/issues/133)・[#134](https://github.com/nissy/Titiq/issues/134) で TextEdit が再編集時に末尾を報告する条件を確認。[先行の下線実験](titiq_swift_mark_experiment.md)では4アプリとも単純な新規下線の先頭を報告。操作が異なるため両方を考慮する |
| 本文と選択位置 | [PR #50](https://github.com/nissy/Titiq/pull/50) では Safari・Chrome・VS Code で文書長0でも直前の文を取得。Chrome は100 UTF-16単位を超える要求、VS Code は別行に制約。未確定範囲そのものの取得可否とは別。Word・Excel・PowerPoint の選択位置照会は [既存の除外](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm)を保つ。現在も必要かは未確認 |
| クリックと Tab | [PR #50 の追記](https://github.com/nissy/Titiq/pull/50#issuecomment-7629795520)ではクリック通知は Safari で届き、TextEdit・Chrome では届かない。[PR #8](https://github.com/nissy/Titiq/pull/8) では Zed・ターミナルは下線なしで Tab を先に処理。クリックの有無だけで同じ欄・編集と判断しない |
| 下線の終了 | [#164 の再現](https://github.com/nissy/Titiq/issues/164#issuecomment-7689125048)はテスト用アプリ自身が `unmarkText` を実行。[終了後も古い範囲が届いた例](https://github.com/nissy/Titiq/issues/164#issuecomment-7689674006)あり。先行の下線実験の4例は逆方向の IME からの操作で、直接呼べず、同じ文字の確定で最終本文を保持した |
| 遅い通知と再入 | [#119](https://github.com/nissy/Titiq/issues/119)・[#121](https://github.com/nissy/Titiq/issues/121)・[#173](https://github.com/nissy/Titiq/issues/173)・[#174](https://github.com/nissy/Titiq/issues/174)の旧経路で遅着、下線終了、確定中の選択変更を検査。Swift の `eeaede294` は無効化後の作用0件を隔離確認。この時点で `368810600` の製品経路での A→B→A は未確認。欄の参照一致だけに頼らない |
| 英数とかな | [#155](https://github.com/nissy/Titiq/issues/155)の外部割当例は102・104。[#58](https://github.com/nissy/Titiq/issues/58)はかな2打の間隔0.5秒未満。合成キーと物理右 Command は区別する |
| 未処理とモード | [Output](../src/protocol/commands.proto) の `consumed` は省略可能。[WireFacts](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/lifecycle_trial/WireFacts.mm) は有無も伝える。[EditProof](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/lifecycle_trial/EditProof.swift) の `confirmsMode` は空の編集での有効化・ひらがな等を照合。下線ありの成功条件をこれだけで満たしたことにはならない |
| 接続と再開 | [製品接続の前提](#製品接続の前提)を参照。[#97](https://github.com/nissy/Titiq/issues/97)は旧 launchd の PID 未発行と本当の失敗を区別。今回も準備の再確認とキー再送を分ける。Swift の接続実績には数えない |
| Return | 12月10日の [c220d3f36](https://github.com/nissy/Titiq/commit/c220d3f36)・[8d0730901](https://github.com/nissy/Titiq/commit/8d0730901) は従来の待機経路の根拠。[2026-12-16 の比較と決定](titiq_swift_input.md#return)で C を採用。[従来の規則](titiq_input.md#commands-visible-text-and-late-corrections)と待機を検査する期待値を維持する |
| E の追加入力 | [Mac 標準の実測](#mac-標準での操作)と [PR #55](https://github.com/nissy/Titiq/pull/55) が一致し、azooKey とは異なる。[比較条件の例外](titiq_swift_input.md#候補を選んでから文字を打つ場合)として E の文字だけ既存の設定差を維持する |
| 復旧中のキー | [処理中の1打だけを保持](titiq_swift_input.md#復旧中の次の一打)する方針で合意。ユーザーの異論があれば変わりうる。実装後に打ち直しが必要になる条件も確認する |

### 配布版と統合ブランチの復旧処理

[v2.1.0 の差し替え版](https://github.com/nissy/Titiq/issues/164#issuecomment-7690066560)は
`bcd0e7451` からビルドされ、ソースは main `7c52585d3` と同一。タグは初版 `85b5e2bb1` を指す。

- **配布版**　[再接続](https://github.com/nissy/Titiq/pull/102)では未確定部分だけを復元し、
  [復元が中断したとき](https://github.com/nissy/Titiq/pull/118)は入力欄ごとに残った下線を次の操作前に照合する。
  [別の欄への切替](https://github.com/nissy/Titiq/pull/132)で旧編集を切り離し、
  [確定取り消し](https://github.com/nissy/Titiq/pull/151)では末尾位置の報告を元の範囲・本文と照合する。
- **配布版の欄への復帰**　[PR #170](https://github.com/nissy/Titiq/pull/170) は
  [元の下線を扱う条件](https://github.com/nissy/Titiq/blob/7c52585d34f216981c5eedf1716e394b1f2ad6b4/src/mac/mozc_imk_input_controller.mm#L1621-L1702)と
  [新しい文字を入れる条件](https://github.com/nissy/Titiq/blob/7c52585d34f216981c5eedf1716e394b1f2ad6b4/src/mac/mozc_imk_input_controller.mm#L1590-L1617)を分けた。
  中断した下線を解消できない場合でも、保護がなく、明示置換に対応し、元の範囲と重ならない新しい入力先を
  送信前後に照合できたときはそこへ入力する。[仮想 Mac の28件](https://github.com/nissy/Titiq/issues/164#issuecomment-7689821888)
  は通常の往復や試験アプリが下線を終了した条件を含む。今回の[位置指定の28試行](#挿入位置の指定)とは別の検査。
  第2回の見直しでは、Swift も[統合版の対象照合と返却条件](titiq_swift_input.md#復旧中の次の一打)に合わせる方針だった。
  アプリが位置指定を無視する場合の消失リスクは[既知の弱点](titiq_swift_design.md#統合版から引き継ぐ既知の弱点)として区別する。
- **当時の統合ブランチでの変更**　[PR #190](https://github.com/nissy/Titiq/pull/190) は同じ欄で下線終了を検出したときの旧編集を失効させ、
  [PR #191](https://github.com/nissy/Titiq/pull/191) は部分確定後、確認できた位置に未反映分だけを戻す。
  隔離した入力欄で終了や選択変更を意図的に起こして確認した。[PR #201](https://github.com/nissy/Titiq/pull/201) は継続判定の集約で、仕様変更はない。
  その後、#191 で追加した下線長の条件は [#211 で修正した](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)。

### Mac 標準での操作

2026-12-16、使い捨ての仮想 macOS 27.2（26B123）と TextEdit 1.21。日本語ローマ字入力で
ライブ変換のメニューを確認して両設定を試した。System Events でキーを送り、
試験文書 `LM` の L と M の間だけを編集した。Titiq、azooKey の実行結果は含まない。

| 操作 | オン | オフ |
| --- | --- | --- |
| `kyouha` → Space 2回 → 一覧で「強は」が選ばれた状態 → `ii` | 「強はいい」全体に下線 | 同じ表示で「いい」だけに下線 |
| `ka` → ⌘C | 「か」に下線が残った | 同左 |
| `ka` → ⌘S | 「か」に下線が残り、保存ファイルは `LかM` | 同左 |
| `ka` → ⌘W | 元の窓が閉じ、保存ファイルは `LかM` | 同左 |

各ショートカットは別文書で確認した。⌘C・⌘S 後に Esc を2回押すと両設定で画面は `LM` に戻った。
コピー内容、保存時の内部処理、⌘W で閉じる直前の確定通知の有無は判定していない。
入力ソースの選択直後に英字が直接入った最初の試行は除外し、日本語の下線を画面で確認してから比較した。
通常の追加入力の検査は候補の表記を両設定でそろえた。手動で境界を動かした場合や予測・再変換には一般化しない。

[Apple のショートカット説明](https://support.apple.com/ja-jp/102650)にある操作の意味と、
今回観察した下線の動きは区別する。azooKey `dbadddf6` は通常の
[入力状態判定](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/Core/Sources/Core/InputUtils/InputState.swift#L15-L25)
で Command を通し、[コントローラ](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/azooKeyMac/InputController/azooKeyMacInputController.swift#L550-L556)が未処理を返す。
独自のショートカット設定と、アプリから別途届く
[確定要求](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/azooKeyMac/InputController/azooKeyMacInputController.swift#L192-L221)
は別経路。3操作後の azooKey の画面は未確認。

### 製品接続の前提

**(g) `368810600` のソースで確認**　[通常起動](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/main.cc)は
IMKServer を作らず `EX_UNAVAILABLE` で終了する。
[Controller](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/Controller.mm) の通常の初期化でも編集先を結び付けない。

[MakeProductPort](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/ProductPort.mm) と
[Client::OpenPreparedEdit](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/client/client.cc) はシステム由来の接続相手を要求する。
[MacPeerAdmission::IsSystem](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/MacPeerAdmission.h) は既に渡された相手の由来を調べる。
この版には [AdmittedPeer](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/client/admitted_peer.h) を `kSystem` として発行して渡す経路がない。
仮に相手を受け取っても、`PreparedProductPort::Open` は初回の試行で所有権を移し、
成功・失敗を問わず同じオブジェクトでの次の `Open` は 0 を返す。

このため旧試作 `368810600` では初回接続から実行できず、切断後の再接続も未検証。
統合後の Swift 版は[既存の Client と Mac IPC](titiq_swift_design.md#変換側との契約)を使う。
[署名済みヘルパーの XPC 試作](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/README.md#separate-signed-helper-experiment)は
固定操作用で、製品用の相手を発行しない。試験用の接続や別プロセスの起動成功は (g) の合格には数えない。

### イベントの返答期限

**記録で確認済み**　[InputMethodKit](https://developer.apple.com/documentation/inputmethodkit/imkserverinput)
の SDK ヘッダー `IMKInputController.h` では、`handleEvent:client:` は処理済みなら YES、
未処理なら NO を呼び出し元に返す。返却後にこの判定は変更できない。
[Controller](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/Controller.mm) → [ControllerPort](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/ControllerPort.mm)
→ [Swift の drive](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/lifecycle_trial/Port.swift) → [ProductPort](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/ProductPort.mm)
→ [Client](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/client/client.cc) のコードではイベント内で応答を受けて判定する。
ただし [Prepared 経路の検査](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/client/prepared_reply_validation.h) は通常の英小文字と Enter に限られ、
候補や補正を伴う応答などは受け付けない。同期的な形のコードだけで7キーの処理が成立するとは言えない。

**実験前に定めた確認条件 (a2)**　下の (a) と同じ優先度。専用欄・実際の接続を使い、キー受付、送信、
応答、`handleEvent` の返却、アプリ側の実行順と回数を照合する。呼び出し前の中止、失敗、処理済み、明示未処理、
応答遅延、入力先変更、2打目の再入を区別する。実際の送達は試験相手で観測し、一次応答と後続の補正通知も区別する。
未処理の場合は返却前に判定でき、元の操作がアプリで一度だけ行われることが必要。
非同期応答しか得られない、返却が長時間止まる、再入で順序が逆転する場合は検査を不合格とし、
返却前に確実に決められる範囲を見直す。合成イベントによる再入力で補わない。

### 実験前に整理した問いと判定条件

**机上で決める**　実験で利用者の意図を推定しない。F・RC の追加入力、
半角英数への遷移は個別に確認する。操作の失効、モード切替拒否、復元失敗時の次打は既存の応答形式と表から単体テストに落とせる。
Client の内部で送られた回数は、Swift が受け取る失敗だけから推定しない。

**当初の実験計画**　下表の時期は事前に決めた当時の記録。実施結果は[今回確認](#今回確認)と[未確認](#未確認)に分ける。
同じ VM 内でも使用した経路を区別する。実データの本文・キーや保護欄の入力内容は記録しない。

| 当初の予定 | 問い | 必要な観測と判定 |
| --- | --- | --- |
| 実装前・最初 | (a) 実際の IMK から Swift に通知が届くか | 専用の空欄と対象ウィンドウを確認し、実際に選んだ入力ソース、生成・有効化・打鍵・無効化・終了を区別する。Swift の入口まで記録できなければ未確認。Objective-C の観測だけでは代用しない |
| 実装前・最初 | (a2) 元のイベントを返せる間に Mozc の一次応答が得られるか | [イベントの返答期限](#イベントの返答期限)を独立に判定する。(a) の成功で代用しない |
| 実装前・同じ環境 | (b)(c) A→B→A、アプリ先行の下線終了・確定中の選択変更 | 同じ窓の別欄と別窓で、確定要求・有効化・無効化・選択変更・下線終了の順を双方で照合。通知省略や同じコントローラの再利用を許容する。意図的な再現と自然発生を分ける |
| 実装前・不足分のみ | (d) Chrome の下線本文と、下線を残して戻る場合 | [次の一打の終了条件](titiq_swift_input.md#復旧中の次の一打)を先に確認。未取得・空・別内容、アプリ側の先行確定・同じ長さの本文変更を区別する。次の i、欄の往復、続く入力まで本文・下線・選択・イベントを照合する。古い「日本」の復活、重複、消失、継続不能はいずれも不合格 |
| 実装前・同じ環境 | (f) 保護欄への出入り | 空の試験欄で、保護の切替と入力先変更の通知順を調べる。保護中の本文照会・持ち越し・学習は0件が条件。合成の[保護試験](https://github.com/nissy/Titiq/issues/139#issuecomment-7723944231)と分ける |
| 実装前・同じ環境 | 英数・かな | OS のモード通知とキーの重複・順序を確認する |
| 実装前・別に判定 | (g) 製品用の接続を再作成できるか | [製品接続の前提](#製品接続の前提)が整った後、署名済みの相手で初回接続・切断・新規接続と旧応答の排除を分けて確認する。`d8ed249c7` の XPC 試作の実行成功記録は今回見つからず |
| 対象拡張前 | (e) Tab・矢印・Command の配列・アプリ差 | PR #8 と重ならない条件で、下線の有無とイベントの到達を確認。OS・アプリが先に処理した操作と IME の未処理を区別 |
| 実機で独立 | (h) 右 Command 2回 | [#58](https://github.com/nissy/Titiq/issues/58) の実機条件で確認。7キーの初回実装の前提にしない |

### 進め方

当時は初回の5項目を一括で実装し、単体テストと全体レビューを経て仮想 Mac でまとめて確かめる計画だった。
初回実装は [#222](https://github.com/nissy/Titiq/pull/222) で統合済み。以後は[操作ごとの照合手順](titiq_swift_design.md#基本の仕上げから配布切替まで)に従う。

## 今回確認

2026-12-16、使い捨ての仮想 Mac 1台（macOS 27.2、26B123）で確認した。
実験専用の Swift の `IMKInputController` を入力ソースとして登録し、TextEdit、試験用の
AppKit の欄、Chrome のローカルページに限定した。入力は合成キーと固定の試験文字のみ。
実験には個別の一時プロファイルを使い、終了後に VM と実験用コードを削除した。
**Swift 製品版の受入実績は増やさない。** 以下は OS の通知と試験経路で観測できたこと。

### 打鍵への一次応答

**(a)** TextEdit で入力ソースを選ぶと Swift に生成、有効化、打鍵、確定要求、無効化の通知が届いた。
登録情報を列挙できても、設定画面で入力ソースを追加する前は選択が `-50` で失敗した。

**(a2)** 試験用の Swift から同じ VM の `session_handler_main` に標準入出力で
`SEND_KEY` と `SHOW_OUTPUT` を送り、`consumed` の有無と値を確認してからイベントを返した。
この経路では変換結果をアプリに書かず、下線の実験とは分離した。使用した既存バイナリの SHA-256 は
`28757fdc9c66b5598890af4ae1b83b6e85a729ebd284c070b108f49ad08aaac7`。対象コミットとの同一性は未確認。

| 入力と条件 | 返却の直前までに観測したこと |
| --- | --- |
| TextEdit で日本語と英字を両方登録し、a → Space → Return → a → Delete → a → Esc → Return → 英数 → かな | 7種類10打で毎回、送信 → 一次応答 → 返却の順。下線なしの2回目の Return だけが明示未処理。最初の Return には確定結果あり |
| 英数・かな（合成の102・104） | 両方登録時は英字モードの通知 → 打鍵を OFF として送信、日本語モードの通知 → ON の順。日本語だけを追加した条件では英数で確定要求 → 無効化 → ABC となり、OFF の送信なし。英字モードを定義しても設定画面で追加するまでは同じだった |
| AppKit の下線なしの欄で Return | 明示未処理を受けて false を返し、アプリ側で改行が1回だけ入った |
| 試験用の応答を遅らせて a → Return | 約269 ms 後に最初の応答。今回の次の打鍵はアプリが最初の処理を終えた後に届いた。常に再入しないとは言えない |
| 試験用の応答を停止して a | 約1秒の試験上限で結果不明。試験側は true を返して打ち切り、再送しなかった。未処理とは区別できたが、利用者の入力復旧は未検証 |

7種類で確認したのは一次応答が間に合う例。モード通知と打鍵を二重に適用しないこと、
ステータスの確認、補正の完了、製品接続の時間制限は別に判定する。特に ON が処理済みでも
有効化を示す値を確認できない例があった。試験の1秒を製品の待ち時間に採用しない。

### 入力欄と保護欄

| 条件 | アプリと IME を突き合わせた結果 |
| --- | --- |
| (b) A に `L日本M`、日本だけ下線。同じ窓の B または別窓の C を経て A に戻る | AppKit で A の無効化 → 移動先の有効化 → 移動先の無効化 → 元の A の再有効化。A のコントローラを再利用。両方とも確定要求はなく A の本文と下線が残った |
| (c) A を離れた間に試験アプリ自身が意図的に `unmarkText()` を呼び、末尾の M を選択 | A に戻るとアプリは下線なしで本文を保持。IME に独立した確定要求はなく、選択は新しい `{3,1}`、下線は古い `{1,2}` が返った。次の入力で M を置換する操作は行っていない |
| (f) A → 空の保護欄 → A | A が無効化され、別のコントローラが一度有効化されてすぐ無効化。移動完了時は保護オンで ABC。戻る際は保護オフの後に A が再有効化され、元の下線が残った。保護欄に入力せず、試験 IME は保護欄の本文を照会していない |

通知だけから下線の終了や保護の有無を推測しない。入力先と編集の有効性、保護を読み書きの直前にも確認する。

### Chrome での下線終了

**(d)** Chrome 159.0.8154.107 の通常の `input` で、A の `LM` の間に「日本」を未確定で置いた。
ページ側で本文、選択、変換開始・終了を記録し、IME 側の範囲・本文と画面を比較した。
9試行で各2回、未確定の範囲 `{1,2}` の本文をまとめて取得した結果は18回とも `nil`。範囲自体の取得失敗を数えたものではない。空文字とは区別した。
1文字ずつの照会でも元の2文字を復元できず、IME が受け取った相手は `unmarkText` に応答しなかった。

| 操作 | 最終本文・下線など |
| --- | --- |
| 終了を確認せず、そのまま次の「い」を未確定で送る | `LいM`。「日本」を上書き |
| 下線が実際に残っている実験条件で同じ「日本」を確定し、次に「い」 | `L日本いM`。「い」だけが未確定。IME からこの前提を判定できたわけではない |
| A の「日本」の直後をクリック（2回の独立試行）、または B を経てそこに戻り「い」 | 試験 IME は確定要求を記録するだけ。ページでは `compositionend` になり、本文は `L日本M` のまま。続けて `L日本いM`。欄の往復後は新しい「い」の開始位置をページが3、IME が1と報告した例もある |
| B から戻り、下線終了後に「日本」を再挿入する反例 | IME の下線は元の `{1,2}`、カーソルは `{3,0}`、範囲の文字も「日本」と一致。それでも結果は `L日本日本M` |
| ページが終了時に同じ長さの「東京」に変更 | 本文の不一致を検出。「日本」を書き戻さず「い」を置くと `L東京いM` |
| 英数で ABC へ移り、かなで戻って次の入力 | ABC になった直後には下線が残っていた。その後「日本」が失われ、L と M の間に空白状の文字と「い」が残った。失われた瞬間は特定できない |

**結論**　クリックで下線だけが終わる例はある。一方で、同じ文字と範囲が読めても、
アプリがその編集をまだ続けているとは限らない。再挿入、次の未確定文字による暗黙の置換、
入力ソースの切替のどれも、一律の自動復旧には使えない。特定のアプリ名で処理を分けない。

### 接続を作り直す試験の範囲

**(g) の対照試験**　同じ一時プロファイルで試験 CLI を「あ」が未確定のまま終了し、
別プロセスを起動した。セッション ID は変わり、ON 後の Return は未処理で確定結果なし。
続く i → Return で「い」が確定した。プロセスを新しく起動できても、旧編集の復元や製品接続の再作成は証明できない。

## 挿入位置の指定

**2026-12-16 追試の結論**　元の下線が残っていると、3アプリとも「日本」の直後に長さ0で
「い」を置くよう指定しても「日本」が消えた。[判断不能時の復旧](titiq_swift_input.md#復旧中の次の一打)に
位置指定だけを使う案は不合格。以前の文字を書き戻さないことと、新しい文字を書いてよいことは別々に判定する。

### 手順と比較条件

使い捨ての仮想 Mac（macOS 27.2、26B123）で実験専用の Objective-C の IME を使った。
変換処理を介さず、アプリの確定要求は記録だけにした。接続の失敗や製品版の挙動は再現していない。
Chrome 159.0.8154.107 と Safari 27.2 はローカルの単一の入力欄で本文・選択・変換イベントを記録し、
TextEdit 1.21 は標準テキストの保存内容を照合した。全例で画面と IME の報告を分けて確認した。

1. `LM` の間に「日本」を未確定で置く。直後の位置は UTF-16 で3。初期状態を確認できた28試行を採用。
   Chrome の準備時に再読み込みで初期状態が整わなかった例は除き、欄を初期化して再実施した。
2. 下表の条件を作り、`setMarkedText` で「い」を相対選択 `{1,0}`、置換範囲 `{3,0}` で送る。
   次に範囲を指定せず「いう」に更新して確定する。3アプリ各5条件と Safari の追加1条件で計16試行。
3. 別の12試行では `insertText` で「い」を置換範囲 `{3,0}` で直接確定し、続けて範囲を指定せず X を入れる。
   2回クリックの条件を除く各4条件。2と3のどちらも元の文字を実験用 IME が自動で再挿入することはない。

位置3は試験データから既知の位置。実際にアプリから得た選択位置と異なる場合にもあえて指定した。
すべてのアプリで文書アクセス対応の照会は真だった。これだけで指定の効果は保証されない。
この28試行は[配布版の復旧処理](#配布版と統合ブランチの復旧処理)の前段の照合を通さず、直接書き込んだ。
位置指定だけでは本文を守れないことを示す。配布版で同じ操作が成立するか、回帰があるかは判定していない。

### 未確定のまま追記した結果

「保持」は `L日本いM` → `L日本いうM`、「消失」は `LいM` → `LいうM`。各セル1試行。

| 「い」を送る直前の操作 | Chrome | Safari | TextEdit |
| --- | --- | --- | --- |
| 「日本」に下線を置いたまま | 消失 | 消失 | 消失 |
| 「日本」の直後を1回クリック | 保持 | 消失 | 消失 |
| M の右側をクリックしてから「日本」の直後をクリック | 保持 | 保持 | 保持 |
| 対照として IME で「日本」を先に確定 | 保持 | 保持 | 保持 |
| 先に確定し、カーソルを M の後ろの位置4に移動 | 保持 | 保持 | 保持 |

- **TextEdit**　2種類のクリックの後で、どちらも本文は `L日本M`、下線は `{1,2}`、選択は `{3,0}` と
  報告された。1回のときは確定要求がなく、画面では下線が残り、保存結果は `LいうM`。
  M の右側を経由したときは確定要求があり、下線が消え、保存結果は `L日本いうM`。
- **Chrome**　直後の1回で確定要求とページの `compositionend` が記録された。
  その後も元の下線 `{1,2}` が報告された。「い」の表示位置は3でも、下線開始が1と返った。
- **Safari**　直後の1回で確定要求が届き、下線範囲を取得できなくなったが、選択は `{1,2}` で
  ページは変換中だった。追加の欄外クリック → 直後クリックの試行は、2回目の後に変換が終了し「日本」を保持。
  この試行にページの `blur` はなく、入力欄が切り替わったとは扱わない。確定時の途中の `input` では
  「いう」が一度消えた。各アプリで2回クリックすれば安全に終了できるという保証はない。
- **位置をずらした対照**　3アプリとも M の前に「い」が入った。位置指定が常に無視されるわけではない。
  一方、IME に返った新しい下線の開始は4、実際は3だった。

### 直接確定した結果

| 「い」を送る直前の操作 | Chrome | Safari | TextEdit |
| --- | --- | --- | --- |
| 下線を置いたまま | `LいXM` | `LいXM` | `LいXM` |
| 「日本」の直後を1回クリック | `L日本いXM` | `LいXM` | `LいXM` |
| 「日本」を先に確定 | `L日本いXM` | `L日本いXM` | `L日本いXM` |
| 先に確定し、カーソルを位置4に移動 | `L日本いMX` | `L日本いXM` | `L日本いMX` |

最後の行では3アプリとも「い」は指定した位置3に入った。Chrome と TextEdit では挿入後のカーソルが
M の後ろにあり、次の X が意図した場所に入らなかった。最初の1文字が残っても後続入力まで確認する。
実験後に仮想 Mac と一時コードを削除した。

## 未確認

以下は初回実装前の調査で確認できず、当時の検証計画に残した項目。

- **(a)(a2)(g)** [製品接続の前提](#製品接続の前提)は試作 `368810600` の記録。合意した [既存 Mozc IPC の経路](titiq_swift_design.md#変換側との契約)では、
  初回接続、7キーの同期判定、切断後の再接続、遅れた応答の排除、失敗後の打鍵の実行回数は未確認。
  [既存の同期処理を使う5条件](titiq_swift_design.md#待機と送達の境界)で打鍵の返答までの時間を測り、初回準備・再接続による欠落、重複、英字混入、結果不明時の再送がないか調べる。
- **(b)(c)(d)** 旧編集の継続、終了、新規入力先の照合を通して本文と次の打鍵を確認する。確定書き込みの途中で
  アプリが選択を動かす場合、製品版での各アプリの通知順や通信復旧後の連続打鍵も含める。
  クリックで成功した例だけでは[復旧の終了条件](titiq_swift_input.md#復旧中の次の一打)を満たさない。
- **(f)** 保護欄の出入りだけを確認した。製品版で[開始時から保護中の明示的な選択再変換](titiq_swift_design.md#保護中の読み取り)だけが選択部分を取得し、
  周辺文の取得、無許可の書き込み、学習を避けられるかを確認する。[既存 Client のメモリ上の再生履歴](https://github.com/nissy/Titiq/blob/1c4a350f6/src/client/client_test.cc#L1840-L1882)は保護打鍵も含み得る。診断ログ、永続学習とは分けて調べる。
- 実際の送達と打ち直しの要否は障害を発生させた試験で確認する。追加の表示や音は決めていない。(e)(h) は今回の対象外。
