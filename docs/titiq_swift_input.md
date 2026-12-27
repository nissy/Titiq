<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# Swift 版の入力と復旧

[#222](https://github.com/nissy/Titiq/pull/222) で統合した Swift 版の操作と検査条件を示す。
比較元は[統合版 `1c4a350f6`](https://github.com/nissy/Titiq/tree/1c4a350f674c69c24507f8bfa02efb18592bdbdf)。[比較後に合意した修正](titiq_swift_design.md#範囲と基準版)がある操作は修正後の条件を使う。
実装の入口は[責任分担](titiq_architecture.md)、確認済みの範囲と未確認の操作は[試験対応表](titiq_swift_port.md)で確認する。

## 確認用の要約

**考え方**　打つ直前の状態に合わせてキーの役割を決める。補正待ちや直前の失敗だけで、
同じキーが突然アプリの操作に変わらないようにする。確定は一度だけ行い、入力欄を移った後に前の文字を書き込まない。

**主なキー**

- 文字を打つと入力を開始・継続する。Space で変換し、候補を選んでいるときは次の候補へ進む。
- Return は進行中の補正を期限まで待ち、未確定の範囲全体を一度に確定する。下線がなければアプリで改行する。
- Delete は入力中の文字を一つ削る。Esc は変換中なら読みに、予測を選択中なら打った内容に戻す。通常の読みを編集中なら取り消す。
- 英数・かなで入力の種類を切り替える。下線中の英数を Titiq が受ければ、編集中の文字を保って半角英数に切り替える。OS が ABC に切り替える場合もある。

**ライブ変換の違い**　「きょうは」で候補を選び、続けて「いい」と打った場合を例にする。
オンでは選んだ表記と文節の区切りを保ち、前の部分も直せる。オフでは選んだ部分を確定し、「いい」だけが未確定になる。
選択した文字列の再変換は、どちらの設定でも原文から始まり、Space を押すまで自動変換しない。

**接続が切れたとき**　統合版と同じ手順で未確定の入力を復元する。「k」の後に接続が切れても、復元できれば次の「a」で「か」になる。
復元できないときは、入力欄の下線をその場で終えるか、次の操作で改めて調べる。
失敗した Return で下線を終えても改行は足さない。次に届いた Return は中断を解消できれば通常どおり扱う。
通信の失敗で打った文字が英字のままアプリに渡る場合や、[復旧を待つ間に入力が長く止まる場合](titiq_swift_design.md#待機と送達の境界)もある。

**何を引き継ぐか**　基本操作に加え、接続、キーをアプリに返す条件、復旧も統合版を基準にする。
補正待ちだけで Delete の扱いを変えない。テストでも製品と同じ入力処理を使う。変換順位や学習方式は変更しない。
下線の報告が古いアプリでの文字の消失・重複や、保護中の打鍵が再接続時に使われることは、
[統合版から引き継ぐ既知の弱点](titiq_swift_design.md#統合版から引き継ぐ既知の弱点)として扱う。

**第2-C で確認する操作**　製品版の接続と再接続、下線や入力位置の報告が遅れるアプリでの追加入力、
入力欄の往復と保護、予測・再変換の候補選択後と半角英数への切り替え後の入力を両設定で照合する。

[全119通りの表](#状態とキー) · [補正中の扱い](#補正の確かめ中) · [失敗と復旧](#失敗と復旧) · [確認の記録](titiq_swift_input_evidence.md)

## 設計と確認の範囲

**Swift は今の入力欄に安全に反映できるかを判断し、Mozc はキーの意味と変換結果を決める。**
アプリが本文・選択・下線を所有する。Swift はキーごとの許可リストや候補の順位を持たない。
[一つの編集状態機械](titiq_swift_design.md#書き込みの段階と残す情報)で打鍵、割り込み、応答、反映結果を扱う。一打の呼び出しは返答の義務だけを持つ。
候補や下線は現在の編集に合わせて表示する。再表示だけで選択・確定・学習は起こさない。[Swift 版の設計](titiq_swift_design.md)を参照。

- **合意済み**　12月16日に共有した振り分けと復旧の方針。既存の [入力仕様](titiq_input.md) の Keep も維持する。
- **表の範囲**　以下の表は7キーの意味を定める。接続・復旧・欄の交代・保護は[統合版との比較](#失敗と復旧)で別に確かめる。意見が分かれた箇所は[設計の合意方法](titiq_swift_design.md#設計の合意方法)に従って検討する。
  Swift 版の実装済み範囲や合格記録を表すものではない。
- **確認方法**　[設計原則](titiq_design_principles.md)と[資料の扱い](titiq_quality.md#ドキュメントの運用)に従う。
  実アプリの確認範囲は[下線を終える小実験](titiq_swift_mark_experiment.md)と
  [実験記録](titiq_swift_input_evidence.md)を参照。実験用 IME の結果と製品版の動作を区別する。

## 状態とキー

日本語ローマ字入力、標準の macOS 配列、横書き、通常の編集欄での単打。
「文字」の代表は小文字 a、Delete は左を消す ⌫、Return は修飾なし。
英数・かなは入力メソッドに届いた JIS のキー。OS が ABC へ切り替え、打鍵が届かない場合は[モードと接続](#下線をどう扱うか)を参照。物理的な右 Command との対応や
[連打](titiq_input.md#consecutive-kana-presses-on-mac)は別に扱う。

押す**直前**の状態を使う。予測が並んだだけなら B/C/D、予測を選んだら F。
通常変換の候補を選択中なら一覧の開閉にかかわらず E。選択範囲の再変換中は R / R_READY / RC を使う。既に確定した文字が手前にあっても、
下線が残るならその下線を対象にする。補正中や直前の失敗を独立したキー配列にしない。
操作の意味は次の表で、処理する時点は[補正の確かめ中の表](#補正の確かめ中)で引く。

| ID | ライブ | 操作前 | 文字 | Space | Return | Delete | Esc | 英数 | かな |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| DIRECT | 両方 | 英字直入力・下線なし | アプリ | アプリ | アプリ | アプリ | アプリ | 直入力 | ひらがな |
| A | 両方 | 日本語・空または確定直後（下線なしの HALF_ASCII は別検査） | 開始 | 空白 | アプリ | アプリ | アプリ | 直入力 | ひらがな |
| B | オフ | 読みを編集中 | 追加 | 変換 | 全体確定 | 一字削除 | 取消 | 半角英数 | ひらがな |
| C | オン | 読みを編集中 | 追加 | 変換一覧 | 全体確定 | 一字削除 | 取消 | 半角英数 | ひらがな |
| D | オン | 自動変換の表記を表示中 | 継続 | 一覧 | 全体確定 | 読み削除 | 読みへ | 半角英数 | ひらがな |
| E | オフ | 変換候補を選択中（文字は合意済みの例外） | 確定後開始 | 次候補 | 全体確定 | 読み削除 | 読みへ | 半角英数 | ひらがな |
| E | オン | 変換候補を選択中（文字は合意済みの例外） | 継続 | 次候補 | 全体確定 | 読み削除 | 読みへ | 半角英数 | ひらがな |
| F | 両方 | 予測を選択中 | 確定後開始 | 次予測 | 全体確定 | 入力削除 | 入力へ | 半角英数 | ひらがな |
| R | 両方 | 選択した表記を編集中（読み準備前） | 追加 | 再変換 | 全体確定 | 一字削除 | 原文へ | 半角英数 | ひらがな |
| R_READY | 両方 | 原文を保持して読みを編集中（読み準備後） | 追加 | 変換 | 全体確定 | 一字削除 | 原文へ | 半角英数 | ひらがな |
| RC | 両方 | 再変換の候補を選択中 | 確定後開始 | 次候補 | 全体確定 | 読み削除 | 読みへ | 半角英数 | ひらがな |

### 表の読み方

- **Ctrl+Z（やり直し変換）**は変換側に渡す通常のキーで、入力層に専用の処理はない。 119通りの表には含めず、同じ状態の名前で[入力表](titiq_input.md#another-text-of-the-same-reading)に載せる。 DIRECT・A はアプリ、B・C・R_READY は通常の第一案を一覧なしで示して一巡の起点にし、D・E・RC・R は一覧を開かず別の案（D・E では打ち間違いと助詞を直した案も）、F と英数で入力中（B〜E）は何もしない。再変換（R・R_READY・RC）は英数でも働く。
  - 巡回中は未確定部分だけを一続きの下線で示す。別案がないとき、再描画時、元の変換に戻ったときも一覧・文節強調・読みの区切り線を出さない。変換側が強調を外し、読みの表示には `retry_whole_text` を渡す。ライブ変換の状態や選択位置の指定方法は変えない。
  - 変換中に Space を押すと、元の文節位置（新しく変換したときは先頭）で表示中の語を選んだまま一覧を開く。候補として表せないライブ補正だけは従来どおり、1回目で表示を保ち、2回目で通常の一覧を開く。R の編集状態に戻った後は選択文を読み直す。
- **アプリ**は最終的に元のイベントをアプリが1回処理する期待値。Swift がキー名で先回りして渡す指示ではない。
  A の Delete は通常の本文削除。Mozc の `Revert` による学習の扱いとアプリの削除を混同しない。
  **空白**は設定した幅の空白を1個入れる。
- **開始／追加**は未確定の入力を始める／カーソル位置に足す。C で条件を満たすと D に進める。
  **継続**は前の語も未確定のまま、変更していない手選択と文節境界を保つ。
  **確定後開始**は選択分だけを一度確定し、新しい文字だけを未確定にする。確定と下線は同じ応答に共存できる。
- **変換／変換一覧**は先頭の変換を選ぶ。B と R_READY の初回一覧は設定に従い、C では一覧を開く。
  **一覧**は今の表記の位置で開き、まだ次へ進めない。**次候補／次予測**は同じ種類の次の行に進む。
  **再変換**は下記の R の条件に従い、編集中の範囲を変換する。
- **全体確定**は[進行中の補正を待って](#return)未確定の範囲全体を一度だけ確定する。候補欄に出ただけの語は含めない。
- **一字削除**は入力のカーソル直前を編集する。**読み削除**は変換中の読みの末尾を一つ削る。
  ライブ有効時は影響しない表記を保ち、無効時は短くなった読みを出す。
  **入力削除**は予測を抜けて打った入力を一つ削る。いずれも下線外の本文を削らない。
- **取消**は通常の未確定入力を取り消す。**読みへ**は変換を抜けて読みへ、
  **入力へ**は予測を抜けて予測前の入力へ、**原文へ**は再変換前の表記と幅を戻して編集を終える。
- **直入力／半角英数／ひらがな**はそれぞれ `DIRECT`、`HALF_ASCII`、`HIRAGANA` を要求する。
  同じモードなら維持する。下線がある間の英数は編集を保った入力種別変更で、下線なしの直入力と区別する。
  次の文字は変更後の入力種別で処理する。[モードと接続](#下線をどう扱うか)を参照。
- **A の派生検査**　下線なしで `HALF_ASCII` が返る場合は[直入力への切替と次打](#下線をどう扱うか)を別に検査する。自動で A の期待値を当てはめない。

[選択範囲の再変換](titiq_input.md#editing-a-selection-on-mac)では設定がオンでもこの編集だけライブ無効。
[Space の違い](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/session/session.cc#L3715-L3748)は現在の入力段階で決まる（比較元）。現行の判断の場所は[入力表の First list](titiq_input.md#where-to-change-behaviour)、D の補正表示中と削除後の保留の違いは[入力表の D 行](titiq_input.md#titiq-input-states-and-keys)を参照する。R と R_READY はともに追加入力・削除だけで自動変換せず、Esc で原文を戻す。編集終了後の通常入力で元の設定に戻る。

- **R（読み準備前）**　原文の表記から始める。Space でその時点の編集内容の読みを調べ、候補一覧を開く。読みの取得や変換に失敗したら編集とカーソルを保つ。
- **R_READY（読み準備後）**　RC で Esc を押すか、Ctrl+K・F7 などで読みを準備した場合。Space は B と同じ変換と初回一覧設定を使う。

どちらも変換が成立すれば RC に移り、原文と取得を許された選択直前の文脈を保持する。直前の確定語で補わず、現在の下線だけを置換する。
[保護中の明示的な選択再変換](titiq_swift_design.md#保護中の読み取り)は選択部分だけを対象にし、反映する応答があれば置換前に再照合する。
選択なしの確定取り消しは、復元した読み・変換の状態に対応する行を使う。

### 候補を選んでから文字を打つ場合

| 行 | 両設定の差と根拠 | 初版での扱い |
| --- | --- | --- |
| E 通常変換 | [PR #55](https://github.com/nissy/Titiq/pull/55) でオンは選択・境界を保って継続、オフは確定後開始と明記して取り込み済み。[既存の Keep](titiq_input.md) と `TypingAfterConversionByState` に対応 | **例外として維持**。[Mac 標準の実測](titiq_swift_input_evidence.md#mac-標準での操作)と同じ差がある。azooKey は両方で確定後開始 |
| F 予測 | [変換継続の判定](../src/engine/engine_converter.cc)の `CanResumeLiveEditing` は通常変換を要求する | 両方で確定後開始を想定。同じ予測を明示選択し、入力済み部分と予測を含む確定範囲、新しい下線、Delete を照合 |
| RC 選択再変換 | [ImeContext](../src/session/ime_context.h) は元の選択を編集中は両設定ともライブ変換を無効にする | 両方で確定後開始を想定。再編集中の下線だけが置換され、後続の新しい編集に元の設定が戻るか照合 |

**E と比較ルールの関係**　2026-12-16、Codex と Claude の推奨が一致したため、既存の手選択を残せるよう
2製品共通の差に限る原則の例外として、通常変換で候補を選んだ後の文字入力に限り #55 を引き継ぐ。
[統合版の検査](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/session/session_test.cc#L27989-L28030)では Space 1回の「今日は」と2回の「きょうは」の両方で、続けて i を2回打ち、前の語の確定範囲と残る読みを比べる。
Mac 標準で確認できたのは未確定範囲の差。手動で変えた文節境界を保つ根拠は #55。F・RC に差を広げない。

**現行の分岐**　Swift 版が[英数の単打を受ける](../src/mac/swift_input/Mode.swift)（`Core.routeModeKey`）と、下線があれば半角英数、なければ直入力への[切り替え](../src/mac/swift_input/Mode.swift)（`Core.switchMode`）を求める。
「下線なし」を切り替えの前提にしたのは[旧試作の `requestMode`](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/lifecycle_trial/ModeTransition.swift)。

**実動は要再確認**　F・RC の追加入力と下線中の英数切替後の次打は、[#223](https://github.com/nissy/Titiq/issues/223) で統合版の同じ操作と比較する。
表の想定だけで期待値を確定しない。半角英数では a を「あ」と仮定しない。

## キーを渡す境界

通常の入力欄での順序を示す。下線の有無、候補窓の有無、補正中かどうかには依存させない。
OS が先に処理した操作を IME がアプリに再送することはない。

| 判別できる操作 | 扱い | 理由 |
| --- | --- | --- |
| OS に予約された音量上下・消音、輝度上下、再生／停止、前後の曲、キーボード照明など | システム操作として任せる | 音声や機器を操作する |
| Mission Control、Spotlight、検索、集中モード、絵文字、音声入力、Fn／地球儀、Caps Lock、入力ソース切替のショートカットがシステム機能として実行された場合 | OS が処理。入力ソース変更通知は別に受ける | 設定により OS が実行し、未確定文字への打鍵が届かない |
| Command を含む全組み合わせ。割り当てのない Command 単独も含む | 下線を残したままアプリに委ねる。[操作後の扱い](#command-と下線)を参照 | メニューやアプリのショートカットを妨げない。かなに割り当て済みでかなとして届く場合は別のイベント |
| キーを離しただけ、修飾キーの途中経過、マウス・位置照会など | 文字キーとして送らない。修飾キーの変化だけで取り消し対象や連打記録を消さない。必要な通知は本来の経路で扱う | 一打の重複や、移動通知を文字にする誤りを防ぐ |
| 文字確定前のデッドキーなど、文字・特殊キー・単独修飾操作のどれにも変換できないと確定したイベント | 元のイベントをアプリ側に任せる | 欠けた情報から文字やキーを捏造しない |
| 英数・かな、OS からの入力モード変更要求 | モードの要求として扱う | 文字の代用ではなく、入力種別を確かめる必要がある |
| DIRECT のキー | [直入力中の割り当て](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L651-L653)があれば次の行へ。なければ下記の円キーを除き変換に送らずアプリへ | 直入力を保ち、IME を有効にする割り当ても守る |
| その他の表現できるキー。Tab、矢印、数字、記号、Shift／Control／Option 付き、F6〜F10 も含む | 通常のキー処理を Mozc に依頼し、[応答と復旧の結果](#失敗と復旧)に従って返す | Control+A/E などの割り当てを Mozc と一か所で決める |

[直入力の円キー](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3167-L3184)は、
割り当てなし・JIS 円キー・修飾なし・設定 `BACKSLASH` が揃った場合だけ、IME が `\` を一度挿入して元キーを返さない。

Fn+Delete、Fn+矢印、Fn+Fキーは、届いたイベントが前方削除・移動・ファンクションキーなら通常の変換対象。
修飾キー単独の割り当てが表現できるときも同様。**未決**は配列依存のデッドキーの途中段階、
複数文字を返すキー、未登録の特殊キーと独自機器。機種ごとの全キーは列挙できないため、実際に届くイベントと
[変換器](../src/mac/KeyCodeMap.mm)の出力で分類する。試作版の未対応や変換器の不具合を割り当ての根拠にしない。通信失敗で返す場合と変換側が未処理を返した場合は別に記録する。
[Apple の機能キー](https://support.apple.com/ja-jp/102439)・[ショートカット](https://support.apple.com/ja-jp/102650)、
[macOS キー設定](../src/data/keymap/macos.tsv)を参照。

### Command と下線

両設定で Command 操作を理由に先に確定・取消・学習をしない。アプリが先に処理した場合も同じ。
以下は共通規則の検査例であり、キーごとの実装分岐にはしない。

| 操作 | Mac 標準と TextEdit（両設定） | azooKey の通常経路（ソース確認） | Titiq で期待する結果 |
| --- | --- | --- | --- |
| ⌘C コピー | 下線が残る | アプリへ渡す | 同じ編集なら続行。コピー対象はアプリが決める |
| ⌘S 保存 | 下線の文字を含めて保存。下線は残る | アプリへ渡す | 保存しただけで下線を終えず、次のキーで同じ編集か確かめる |
| ⌘W 閉じる | 窓が閉じ、ファイルに下線中の文字も残った | アプリへ渡す | 閉じる操作自体で先に挿入しない。元の欄が失効したら別の窓で確定しない |

アプリが別途、元の編集に確定を要求したら[欄外クリックと同じ規則](#補正の確かめ中)に従う。
すでに確定済みなら重ねない。閉じるのを取り消した場合や選択が変わった場合も再照合する。
アプリ固有の保存結果やコールバック順を保証しない。[比較の条件と出典](titiq_swift_input_evidence.md#mac-標準での操作)

## ライブ変換で自動補正を始める条件

[Chromeでの本文変更](https://github.com/nissy/Titiq/issues/548)のように、
ページが消した本文を補正で書き戻さないよう、読みを編集するたびに次を判定する。

| その操作で欄から得た文書の長さ | ライブ変換 |
| --- | --- |
| 正の有効な長さ | 設定に従って自動補正を使う |
| 0、取得不能、照会不可 | 通常の変換結果をそのまま表示し、その読みを後から自動補正しない |

空の欄の初打も後者に含む。次の編集では改めて判定し、書き込みから予測した長さは使わない。
保護中は長さを照会しない。削除で表示を保った場合も、その読みで補正を始めてよいかを保つ。
自動補正がなければ待っても変換は改善しない。Return は表示中の語を確定する。
Space による候補操作、ライブ変換オフの変換、再変換の待ちにはこの制限を設けない。
ページの変更自体を検出する仕組みではなく、変更後の次の打鍵で元の語が戻る場合は残る。

## 補正の確かめ中

**両モード共通**　Return を含む確定や変換結果を使う操作は進行中の補正を期限まで待つ。
読みを変える、変換を離れる、表示済みの行を直接選ぶ操作は見えている内容を使う。
確定は要求の起点を区別する。候補の選択や移動は操作の対象で区別する。
以下は [12月10日の整理](https://github.com/nissy/Titiq/commit/c220d3f36)と
[モード切替などの補足](https://github.com/nissy/Titiq/commit/8d0730901)を
[`368810600` の Session](../src/session/session.cc)と照合した。

| 操作 | 確かめ中 | 操作の対象と結果 |
| --- | --- | --- |
| Return（Enter） | 待つ | [採用した変換結果](#return)を一度だけ確定する。間に合わなくても通常の変換を失わない |
| 欄外のマウスクリック、別の入力欄やアプリへの切替で確定要求が来る | 待つ | 元の編集への確定要求（`SUBMIT`）。移動先に元の文字を書かない。クリックだけで確定要求を作らない |
| Shift＋英字で今の変換を確定してから英字を入力する設定 | 待つ | 先に変換を確定し、続く英字を一度入力する。確定を伴わない文字入力は下の読みの編集に従う |
| 先頭文節の確定、変換を確定して空白を挿入 | 待つ | 対象の範囲だけを確定する |
| IME オフ（キー、メニュー、無効化を伴うキー） | 待つ | 変換を終えてオフにする。通知だけを新たな確定要求にしない |
| Space による変換、↑↓の候補移動、←→の文節移動、文節の伸縮、候補ページ移動 | 待つ | 変換結果の文節・候補を使う。最初の一覧表示と次候補への移動を区別する |
| Ctrl+Z（やり直し変換） | 待つ | 待つ間に見ていない文が出たら、その押し方では表示だけにする。次に押すと別の案に替える。R だけは1回目から替える |
| 入力モード切替キーでライブ表示を通常の変換へ移す | 待つ | 変換結果を使って切り替える |
| 入力モードだけを切り替える要求（`SWITCH_COMPOSITION_MODE`） | 待たず維持 | 表示中の変換を使い直さず、進行中の補正も取り消さない。英数・かなの物理キー名だけで上の行に決めない |
| 通常の追加入力、Delete（⌫）で読みを変更 | 表示を使う | 古い補正を取り消して編集する。新しい読みへの補正とは分ける |
| Esc で変換を離れる、Tab で予測に入る | 表示を使う | 変換を戻す、または予測を求める。Tab が候補移動に割り当たる状態は移動の行に従う |
| マウスで表示済みの候補を選択・強調・確定 | 表示を使う | 実際に指した有効な行を優先する。古い一覧からの通知や拒否された操作は現在の表示・待ち・期限を変えない |

**最初の Space がまだ変換を返していないとき**は、表示中の読みと要求済みの変換が異なる。
ライブ変換オフでは、**Return を含む物理キー**の割り当てを調べる前に
Space の変換を成立させる。文字・Delete・Esc もこの順を通る。成立後の入力段階で通常行を引く。例えば通常変換に入れば E のオフで文字は確定後開始となる。
表示中の行を指すクリックやモード変更コマンドには、この物理キーの順序を当てはめない。

**待ち時間**　オフの Space・再変換の補正は最長80 ms。ライブ表示の補正は最長300 msで、
表示保留と実際の要求のうち早く来る期限を使う。オンで進行中の補正に Space を押しても、
一律80 msにはならない。どちらも後続キーのたびに待ち時間を足さない。
補正がなければ確定のために新しく開始しない。[期限の根拠](titiq_input.md#following-one-operation)

## Return

**2026-12-16、A／B／C を比べて C に決定（Codex と Claude のおすすめが一致、ユーザーが一致した案で進めると指示）。**
両モードで[12月10日の規則](#補正の確かめ中)と[入力仕様の Enter 行](titiq_input.md#commands-visible-text-and-late-corrections)を維持する。

- 進行中の補正があれば既存の期限まで待つ。例えば「きょう」→ Space → Return で、まだ読みが見えていても、
  変換結果が「今日」なら「今日」を一度だけ確定する。期限切れで補正を採用できなくても Space の変換は残す。
- 補正を新しく始めない。削除で表示を保っている場合は、見えている文字を確定する。
  確定後の遅い応答で本文・次の入力・学習・取り消しを変えない。
- 下線なしの通常の改行はアプリ側で1回。別の編集に古い確定を適用しない。復元失敗時は[下線の扱い](#下線をどう扱うか)に従う。

### 比較した選択肢

手選択のない「橋」を表示中に、期限内に有効な「箸」への補正が届く場合。
欄外クリックはアプリが確定を要求した場合に限る。

| 選び方 | Return | 欄外クリック・Shift＋英字による確定 | 矢印・文節移動など | 打つ人への影響 |
| --- | --- | --- | --- | --- |
| A 一律に待たない（見送り） | すぐ「橋」 | すぐ「橋」 | 今の表示を基準に動かす | 遅い補正は使えず、Space 直後は移動先の文節がまだない場合がある |
| B Return だけ待たない（見送り） | すぐ「橋」 | 待って「箸」 | 補正後の変換を使う | 確定の仕方で表記が変わる。オフでは Space 直後の Return で読みのまま確定し得る |
| **C 確定・変換操作は待つ（採用）** | 待って「箸」 | 待って「箸」 | 補正後の変換を使う | 確定まで少し待つ場合がある。確定の仕方によらず同じ結果になり、直前の Space の変換も保てる |

### Return の検査

[Session の既存テスト](../src/session/session_test.cc)と [LiveEditor のシナリオ](../tools/titiq_verify/scenarios/editor.json)の
期待値は変更しない。以下は `368810600` のコードを照合した記録で、今回の実行結果ではない。

| 対象 | 保つ期待値 |
| --- | --- |
| `ZenzCheckStateByOperationTable` | `kLive`・`kLiveNoPath`・`kSpace` で `kEnter` はほかの確定と同様に待ち、採用された「愛うえお」を確定する |
| `ZenzCheckWaitEndsAtItsLimit` | Enter で無応答を待ち続けず「あいうえお」を確定し、待機を終える。テストの1秒は検査上の上限で、補正の期限とは異なる |
| `ZenzVerifyOnSpaceKeyWhileWaitingActsOnConversion`・`ZenzVerifyOnSpaceSubmitWhileWaitingCommitsTheConversion` | オフで Space 直後に Enter でも欄外の確定でも「藍上尾」。遅い通知で確定が増えない |
| `StaleCandidateWhileSpaceCheckIsPending` | 古い候補通知が届いても「会議」を確定・学習し、取り消しでその学習が戻る |
| `zenz_enter_while_checking_commits_the_checked_text`・`zenz_shift_letter_while_checking_commits_the_checked_text` | どちらも「肩が痛い」を確定する。Enter 後の「今日」だけが未確定。Shift＋英字では「T」が続く |

## 失敗と復旧

[移植契約](titiq_swift_design.md#コードレビュー後の移植契約)に従い、通常のキーの役割を維持する。復旧中は打鍵を返した先の本文も確認する。
部分確定と追加入力には [欄ごとの条件と旧受け口との差](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)を適用する。

[同一操作列の比較](titiq_swift_port.md#同一操作列の比較)で、両版とも再変換の下線拒否後の Space と、部分確定後に選択位置が取得できないときの Return で本文が失われた。これは[決定前の模型の記録](titiq_swift_port.md#未決だった3場面の決定2026-12-17)。現行の Swift 版は[後半の位置とキーごとの表](titiq_swift_port.md#後半を書くか待つか捨てるか)を参照する。

### 再検証が必要な実アプリの操作

下表は初回実装 `d37e791f9` の仮想 Mac で問題が出た4操作と、[#223](https://github.com/nissy/Titiq/issues/223) で再検証する期待結果。右端の関連試験だけで実アプリの合格にはしない。

- [第5回レビュー前](titiq_swift_port.md#第5回レビュー前の-textedit-での再検査)の仮想 Mac の TextEdit で部分確定と追加入力の欠落を再確認した。選択再変換と Ctrl+Backspace → Ctrl+K による取り消し後の変換はライブオフで保存まで確認した。
- 修正後の[第7回](titiq_swift_port.md#第7回レビュー後の検査211)で下表に対応するのはオンの Ctrl+N とオフの i の例。ほかの2件は取り消し後の ha と入力欄の往復で、下表の選択再変換と Ctrl+Backspace → Ctrl+K の確認は含まない。両モードでの照合には未確認の条件が残る。

| 入力条件 | 最後に確認する結果 | 関連試験（#211 で追加した試験を含む） |
| --- | --- | --- |
| MS-IME、両モード、kyouhaiitenki → Space → Ctrl+N → Return | 今日はいい天気、残りの欠落・重複・改行なし | TextEditTraceReplay（オン）、SplitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey |
| ことえり、ライブオフ、kyouha → Space → i を1打または2打 → Return | 今日はい／今日はいい、オンも比較 | TextEditTraceReplay（オフ1打）、TypingAfterConversionByState、SplitCommitNeverUsesTheMovedSelectionForItsPreedit |
| 両モード、前後の間の nihon または日本を選択 → 再変換 → Space → Return | キー・かな2回・メニューから開始でき、選択を空白で上書きしない | ReplacementRangeIsUsedOnceForTheMarkedText |
| 両モード、nihon → Space → Return → Ctrl+Backspace → Ctrl+K → Return | ニホン、重複・改行なし。かな2回も比較 | UndoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter |

**復旧では、どの編集に戻れるか、元のイベントをアプリへ返したかを調べる。** 編集を続けられれば、その段階の[キー表](#状態とキー)を使う。
以下は[統合版 `1c4a350f6`](https://github.com/nissy/Titiq/tree/1c4a350f6)との比較用の要約。追加・修正された試験は対象版を区別して参照する。
ユーザーの決定、既存の Keep、本文・プライバシーの保護は別に照合する。統合版との一致だけで[既知の弱点](titiq_swift_design.md#統合版から引き継ぐ既知の弱点)を合格にしない。

### 接続と応答

[通常キーの事前照会](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3204-L3217)は、未確定文字がなく、同じ編集でその一打に保護を検出せず、選択位置と周辺文の取得が許され、補正用の前文取得が有効な場合に限る。
`TEST_SEND_KEY` で必要な前文の長さを調べる。打鍵中の追加の `GET_STATUS` は行わない。
[通常キーの最初の本送信](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3237-L3280)が `RESTORE_FAILED` なら[復旧処理](#復旧中の次の一打)を先に行う。対象の照合を通って最終判定まで進み、呼び出し失敗または消費値が偽（省略を含む）ならアプリへ返す。
変換側の作用とアプリでの結果は分けて照合する。確定要求や補正照会など[打鍵以外の呼び出し](titiq_swift_design.md#復元するもの)は元の打鍵を返せない。

| 比較する場面 | 統合版の試験と確認点 |
| --- | --- |
| 前文の事前照会 | [KeyReadsTheTextOnceForMozcAndZenz](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L7121-L7155) と [KeyWhoseZenzRequestFailsReadsForMozcOnly](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L7179-L7200)。照会失敗時も通常の前文だけで本送信へ進む。無効設定と保護中は照会しない |
| 接続失敗・再生中の切断 | [ConnectionError](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client_test.cc#L371-L389) と [LostSessionDuringPlaybackStopsBeforeRetry](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/session/client_reconnect_test.cc#L554-L578)。接続準備の失敗と再生途中の失敗を区別し、[内部の再試行](titiq_swift_design.md#待機と送達の境界)と次打まで記録する |
| 保護と再接続 | [FailedRetryLogsDiagnosticsWithoutInputHistory](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client_test.cc#L1808-L1882)。保護中の打鍵も接続復元用のメモリに残り再送され得る。[保護中の読み取り](titiq_swift_design.md#保護中の読み取り)、学習、診断ログを分けて検査する |

### 下線をどう扱うか

**英数と下線**　[IME に届いた英数](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3132-L3148)は未確定文字があれば半角英数、なければ直入力を要求する。
[表示更新](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2269-L2285)で `mode` が `HALF_ASCII` かつ下線の出力がないか文節数0なら、直入力への切替を求める。
A の派生として、両設定で OFF の成功・失敗と切替自体の中止を分け、[Mac 側の入力種別と変換側の確認値](titiq_swift_design.md#モードの照合)、次打を比べる。
[英数・かなの実験](titiq_swift_input_evidence.md#打鍵への一次応答)で OFF／ON の順を観測したのは下線なしで日本語と英字を登録した場合。日本語だけでは確定要求・無効化を経て ABC へ移った。

| 比較する場面 | 統合版の試験と確認点 |
| --- | --- |
| 下線の中をアプリが書き換えた | [FailedReplayKeepsTextChangedInsideTheApplicationsMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L6380-L6430) と [FailedReplayKeepsTextWhenTheApplicationCannotReportItsMark](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7057-L7116)。変更後の本文を読める場合、取得不能の場合、両者が重なる場合を比べる |
| 欄の交代・補正の予約 | [CorrectionResumesOnlyForTheSameUnfinishedMark](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L2041-L2191)。[同じ欄への復帰とコントローラの再利用](titiq_swift_design.md#欄の交代と再開)で照会回数と次の「い」の下線を比べる |
| 無効化前後の確定・直入力への変更 | [CommitOnlyFinishesTheEditThatRequestedIt](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L4273-L4381) と [SwitchToDirectDistinguishesCancelFromMissingResponse](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L4622-L4640)。[元の入力先への確定要求](titiq_swift_design.md#確定部分確定取り消し)、取消、応答なし、新しい編集を区別する |
| 確定と次の入力、または残る文節が同時に返る | [欄の能力ごとの扱い](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)。両モードで [CombinedCommitTests](../src/mac/swift_input/tests/CombinedCommitTests.swift) と #211 後の旧受け口の [SplitCommitRespectsOriginalFieldCapabilities](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller_test.mm) を照合する。最初から選択位置を照会しない欄では、両版が同じ変換の前半と残りを一緒に下線に残す（[#214](https://github.com/nissy/Titiq/issues/214)）。選択位置だけ照会できる欄では、Swift 版が同じ変換の残りも新しい入力も前の語と一緒に下線に残す（[#348](https://github.com/nissy/Titiq/issues/348)）。[次の打鍵と確定](../src/mac/swift_input/tests/SplitCommitTests.swift)まで照合する |
| 部分確定中に別の打鍵が届く | [SplitCommitBlocksReentrantServerRequestsDuringFirstWrite](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L4107-L4152) と [SplitCommitBlocksReentrantRequestsWhileMarkingItsRemainder](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L4178-L4223)。[反映中の再入](titiq_swift_design.md#反映中の再入)で、下線終了後だけ文字をアプリに渡す。下線が残る場合は [#174](https://github.com/nissy/Titiq/issues/174) の本文保護と一度だけの入力を検査する |
| 部分確定後にカーソルを移動 | [SplitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L3723-L3800)。[移動・取消・追加入力](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)で未実行の残りと確定済みの部分を別々に確認する |
| 部分確定の残りを次打で扱う | [SplitNextKeyChoosesTheCurrentRecoveryRecordOnce](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L3801-L3909) と [UnwrittenNextKeyRechecksTheOldEditAtEachBoundary](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L3910-L4000)。残りの反映前後で選択・下線や入力先が替わる場合を比べる |

[未反映分があり同じ編集の下線を照合中の判定](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3035-L3061)は、先に挿入・部分確定中の判定で返されなかった場合に限る。
[残りの書き込みに伴う照合](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2121-L2155)は部分確定中に当たる。単に照合中という理由で打鍵を止めない。

### 復旧中の次の一打

**当時未承認だった3場面**　扱いは[2026-12-17 の決定](titiq_swift_port.md#未決だった3場面の決定2026-12-17)による。以下は統合版の比較記録。再変換で下線が拒否された後の Space、部分確定で挿入先が取れないときの Return、残りの下線に打鍵が割り込む場合は、[変更条件](titiq_swift_design.md#第3回コードレビューの合意と変更理由)に従う。統合版の返却先は維持するが、[両版で失敗した試験](titiq_swift_port.md#同一操作列の比較)を合格扱いにしない。

**既存の本文保護試験との境界**　クリック後などに元の下線の照合が失敗し、同じ打鍵の処理中に現在の本文も別の挿入先も確認できない場合は、その打鍵による置換を止める。変更後の「東京」が Return によって消える反例を [rejectedProofOfChangedMarkStopsTheOldRequest](../src/mac/swift_input/tests/CoreTests.swift) で保持する。統合版の同一欄への返却と差があるため、実アプリで次の打鍵まで要確認。すでに中断中の新しい打鍵と区別する。

**失敗した一打と中断後の新しい一打を分ける。** [下線を終える条件と別位置への入力](titiq_swift_design.md#復旧時の下線と新規入力)は設計書を参照。
旧表の5場面は、各場面で7キー（文字・Space・Return・Delete・Esc・英数・かな）を両設定で検討する。下表の試験名は比較の起点で、全条件の実行実績を示さない。

| 場面 | 統合版の試験 | 検査の適用範囲 |
| --- | --- | --- |
| 同じ編集を復元 | [PendingRomanJoinsTheNextVowel](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/session/client_reconnect_test.cc#L521-L530) | 全7キー。接続が続いた場合と同じ編集から比較。英数・かなの再接続は実際にモード変更要求が出る条件で調べる |
| 当の要求で復元に失敗し下線を処理 | [FailedReplayRetriesOnlyTheNewCharacter](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L6469-L6482)・[FailedReplayDuringModeSwitchPreservesTheDisplayedText](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L6484-L6511) | [文字の再試行](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3237-L3255)は文字だけ。特殊キー4種では編集操作の再実行がないか、英数・かなは切替処理の結果を確認。下線を終えられない場合も比較 |
| 新しい打鍵の前に中断を解消 | [FailedReplayFinishesTheMarkOnceBeforeOtherActions](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L6961-L7035) | 全7キー。アプリですでに終了した場合と IME が終えた場合を比べ、改めて現在の入力種別から通常行を引く |
| 中断が残り同じ編集を所有 | [FailedReplayKeepsOrphanedMarkThroughTheNextKey](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L6754-L6867) | 全7キーで返却先を確認。別位置の指定は保護されていない直入力以外の文字だけ。成立・不成立・送信後の失効を比較 |
| 照合・送信中に対象が交代 | [FailedReplayLeavesANewerEditDuringMarkLookupAlone](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L6938-L6959) | 全7キーで新しい編集への旧操作の影響を確認。送信中の交代は実際に要求を出した場合だけ。最初から非アクティブな欄と再入は別に扱う |

35通り × 両設定の70条件について、対応する試験と結果を残す。前提が成立しない経路は理由を記し、対象外と未実行を区別する。
通信と入力先の照合が回復したら、最初の有効な一打と続く一打で通常の入力に戻れることも確かめる。
例えば同じモードへの切替では送信失敗を起こせない。送信なしを確かめ、英数はひらがなから、かなは半角英数から始める条件でも調べる。
[Chrome の終了後の報告](titiq_swift_input_evidence.md#chrome-での下線終了)や[位置指定を無視する例](titiq_swift_input_evidence.md#挿入位置の指定)は、アプリへ渡した後の本文と次打まで照合する。

## Mac 標準・azooKey との比較

Mac 標準は Apple の macOS 26 向け[入力](https://support.apple.com/ja-jp/guide/japanese-input-method/jpim10265/6.3/mac/26)、
[変換キー](https://support.apple.com/ja-jp/guide/japanese-input-method/jpim10263/6.3/mac/26)、
[候補](https://support.apple.com/ja-jp/guide/japanese-input-method/jpim10262/6.3/mac/26)、
[入力ソース](https://support.apple.com/ja-jp/guide/japanese-input-method/jpimf6ffb247/6.3/mac/26)を参照。
[azooKey Mac 版](https://azookey.com/macOS)は `dbadddf6` の
[入力状態](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/Core/Sources/Core/InputUtils/InputState.swift#L58-L335)と
[モード切替](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/azooKeyMac/InputController/azooKeyMacInputController.swift#L223-L244)を読んだ。
Mac 標準の候補選択後は[TextEdit での実測](titiq_swift_input_evidence.md#mac-標準での操作)を併記する。

| キーと段階 | Mac 標準 | azooKey | Titiq の判断 |
| --- | --- | --- | --- |
| 文字・入力中 | オフは読み、オンは自動変換 | 両設定で追加入力。オンでライブ変換 | B/C/D。選択後の E は既存の手選択保持を維持 |
| 文字・変換候補を選択後 | TextEdit でオンは全体、オフは追記だけが未確定。手動の文節伸縮は未確認 | 両設定で通常文字は確定して次へ | [E の既存決定と F・RC の範囲](#候補を選んでから文字を打つ場合)を参照 |
| Space・オフ | 変換し、さらに押すと候補 | 読みから変換のプレビュー、次に選択 | B の初回一覧設定を尊重 |
| Space・オン | 自動変換後にほかの候補を表示 | 入力中から候補選択へ | C と D を区別し、D で最初の候補を飛ばさない |
| Return・両方 | 選んだ表記を確定 | 入力中は確定、選択中は対象文節を確定して残りを再表示し得る | 進行中の補正を待って全体を確定。[C の決定](#return)を参照 |
| Delete・両方 | 後方の一文字を削除 | 入力末尾を削る | 読みを削る。残る手選択を保つ |
| Esc・両方 | 変換からかなへ、入力取消 | 選択からオンは入力、オフはプレビューへ | D/E は読み、F は入力、RC は R_READY、R と R_READY は原文へ |
| 英数・両方 | 英字入力に切替 | 英字へ。候補選択中は確定を伴う | 下線中の半角英数と空の直入力を区別 |
| かな・両方 | ひらがな入力に切替 | 日本語に切替 | 単打はひらがなへ。連打は別契約 |

再変換、モード変更時の下線の残り方、候補の範囲、通信失敗は同じ条件の比較が不足している。
他製品との類似だけでライブ設定間の差を増やさない。

## 状態表と検査の対応

冒頭の10列表をキー別のテストデータとし、「両方」をオン・オフに展開して `ID / ライブ / キー` で1件を識別する。
各セルの語を期待結果に対応させる。欠落、重複、未定義の語、未決、要再確認を成功とみなさない。
通常のキーの意味は11行を展開した17条件 × 7キーの119件。R と R_READY は各14件で、同じキーでも前提を別々に作る。
下線なしの半角英数と[復旧中の次の一打](#復旧中の次の一打)は別集計。故障・再入の検査は通常行の ID に比較元の試験名、割り込みの時点、条件を添える。
[確かめ中の表](#補正の確かめ中)を重ね、通常のライブ表示と最初の Space の応答前を区別する。
同じ表示から Return・欄外の確定・Shift＋英字・IME オフを比較し、候補クリックと欄外クリック、
モード変更キーと変更コマンドも対にする。[既存試験](../src/session/session_test.cc)の
`ZenzCheckStateByOperationTable` と `ZenzCheckWaitEndsAtItsLimit` は現行との比較に使う。
キーを押すまでの操作列と、操作後の本文・下線・選択・一覧・モード、送信・委譲・確定・学習の順序と回数を照合する。
119通りとは別に、編集状態とイベントの全組み合わせを調べる。短い操作列は乱数の種を固定して再現できるようにし、
[長時間の生成試験](titiq_swift_design.md#4-操作の履歴と本文モデル)と[第2-C の品質検証](titiq_quality.md)で行う長時間入力を区別する。

| 代表例 | 確認すること |
| --- | --- |
| A → a → Return | 「あ」が未確定 → 「あ」が1回だけ確定。下線なし、カーソルは直後、改行なし |
| A → 英数 → a → Space → Delete → かな → a | 英字と空白は各1回、削除後に日本語入力が続く。切替拒否と通信失敗後の次打も比較 |
| DIRECT → JIS 円キー | 直入力中の割り当て、円キー設定、修飾の有無で送信・挿入・返却を比較 |
| 下線中の英数 → a → Return → a | 日本語だけの登録と英字も登録した場合を比較。IME が受けたキー、OS の ABC への切替、下線終了後の OFF 成否、Shift の一時英数を区別 |
| DIRECT と A でそれぞれ Return | 標準テキスト欄で改行は各1回。IME の本文挿入・変換開始・学習は0回 |
| 「か」未確定 → ⌘C／⌘S／⌘W | ショートカットだけを理由とする IME の確定0回。別の確定要求、閉じるの取消、入力欄変更も分ける |
| 「きょうは」→ Space → 選択 → i、または Delete／Esc | E の両設定。単なる候補表示、手選択、補正待ちと遅着を区別 |
| 複数文節で Ctrl+Z → 一巡 → Space | 全体表示から表示語を飛ばさず一覧へ。LiveEditor の `retry_key_whole`（ライブ変換オン・オフ） |
| 「きかい」→ Ctrl+Z を一巡 → Return。D・E・R で開始 | 一覧なしで別の案、最後に元の文。見えている文を1回だけ確定。LiveEditor の `retry_key_round`・`retry_key_reconversion` |
| 「前nihon後」の nihon を再変換 → Space → Esc → Esc | R → RC → R_READY → 原文。R_READY から Space・追加入力も試す。前後の本文は不変 |

初回実装は [#222](https://github.com/nissy/Titiq/pull/222) で統合済み。現在の作業順と実アプリでの判定は[第2-C の②③の手順](titiq_swift_design.md#基本の仕上げから配布切替まで)に従う。
