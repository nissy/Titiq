<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# Swift 版の入力設計と移行の完了条件

**2026-12-17 時点の第2-C**　[① 基本の仕上げ](#基本の仕上げから配布切替まで)を終え、④のコード統合を先に実施した。
次は[② 既存機能の照合 #223](https://github.com/nissy/Titiq/issues/223)。[③ 製品全体の検証 #139](https://github.com/nissy/Titiq/issues/139)と既定版の配布可否の判定は残っている。
既定は旧受け口（Objective-C++ 版）、公開版は [v2.1.0](https://github.com/nissy/Titiq/releases/tag/v2.1.0)。任意の先行確認と⑤の本人による最終確認、⑥の配布切替は別に扱う。

**読み方**　[一打の流れ](#構成と一打の流れ)と[編集の所有者](#編集の所有者)は `main` のコードを追うための案内。
[設計相談の合意](#合意した10項目と出典)と各回のレビュー記録には、当時の型案や後のレビューで更新した判断も含む。
通常時のキーの意味は[状態とキーの表](titiq_swift_input.md#状態とキー)、実装と試験の対応は[移植一覧](titiq_swift_port.md)で確認する。
[事前確認](titiq_swift_input_evidence.md)の実験や設計上の目標だけで現行版を合格としない。

**基本方針**　Swift が判断するのは「今どの入力欄の、どの編集に、この結果を書けるか」。
変換の判断は既存の C++ に残す。特に「変換側で処理した」「アプリが書き換えた」「利用者に表示した」を別々に記録する。
例えば「今日は」を確定して「い」を続ける1打には、受け口からの通常の打鍵要求が1回、書き込みの許可が2回必要になる。

## 範囲と基準版

- **作業起点**　[開発計画 #124](https://github.com/nissy/Titiq/issues/124) に従い、以後は `main` から作業する。
  本書の対象は [#222](https://github.com/nissy/Titiq/pull/222) を取り込んだ [`c759ed183`](https://github.com/nissy/Titiq/commit/c759ed183297c976ca06240ffdcfc05e6e98f5c1)。先行確認版 `7a405ebd3` とファイルの内容が一致する。
- **経緯**　第4回の再構築（Swift 刷新の2回目）では、[統合版 `1c4a350f6`](https://github.com/nissy/Titiq/tree/1c4a350f674c69c24507f8bfa02efb18592bdbdf)から分岐した `codex/swift-input-v2` で基本入力を書き直した。
  [試作 `368810600`](https://github.com/nissy/Titiq/tree/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac) は比較用。以下の「第○回レビュー」はこの書き直し中のレビューを数える。
- **移植の比較基準**　本書の「統合版」は、版の指定がない限り `1c4a350f6` の[旧受け口](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm)と[回帰試験166本](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm)を指す。操作順と当時の確認値はここからたどる。
- **比較後に変わった条件**　対象の操作について後から合意した修正を優先し、[現在の旧受け口](../src/mac/mozc_imk_input_controller.mm)と [Swift 版](../src/mac/swift_input)の両方で確認する。
  例えば [#211](https://github.com/nissy/Titiq/issues/211) で[部分確定と追加入力の条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)が変わった。旧版の「下線長ゼロが必須」に戻すと TextEdit で後半が消える。
  クリック後に変更された「東京」を守る [Swift の試験と統合版の返却差](titiq_swift_input.md#復旧中の次の一打)は、引き続き次打まで要再確認。
- **判断が分かれたとき**　要約と動作が違えば、同じ版・条件の試験と実装、合意の履歴に戻る。記載の省略を変更許可としない。根拠が矛盾する場合や、ユーザー決定・[確定仕様](titiq_input.md)・[設計原則](titiq_design_principles.md)に反する場合は、[文書の運用](titiq_quality.md#ドキュメントの運用)に従って該当する期待値だけを要再確認とする。
  [統合版から引き継ぐ既知の弱点](#統合版から引き継ぐ既知の弱点)は互換性と安全性を別に採点し、旧版の失敗を正解にしない。統合版に根拠がない細部は[配布版](https://github.com/nissy/Titiq/tree/bcd0e7451)と照合し、未確認事項は一括検証に残す。
- **初回の実装範囲**　[基本の5項目](titiq_swift_input_evidence.md#一度に書く範囲)をまとめて扱った。「あ」の入力と一度の確定、英数・かな、
  両ライブ設定の変換・削除・取消、欄の往復と保護、切断からの再開。必要な一覧表示と操作、補正の照会、
  予測選択と選択再変換への実際の入口も含める。テストの都合で状態を直接作る入口は置かない。
- [初回と次段階の分担](#作業の順序と完了条件)に従う。順位・学習方式の変更と
  [Space の改善 #210](https://github.com/nissy/Titiq/issues/210) は分ける。旧受け口が配布の既定である間も新経路から旧経路へ自動退避しない。

## 設計の合意方法

2026-12-16 の初期設計では、Codex と Claude が独立に案を作り、過去の失敗を仕組みで防げるか、一括実装やレビューがしやすいかを基準に比較した。
両者の合意で決める範囲は当時の相談で承認された設計に限る。既存の機能・表示やその条件の変更、実装着手、配布切替の承認を兼ねない。

## 合意した10項目と出典

2026-12-16 の設計相談で、ユーザーの「Codexとあなたのおすすめが同意した場合はそれで進めてください」に従い両案を統合した。
右端は比較した実装の該当箇所。Titiq 固有の制約と数値は、既存の反例と今回の合意に基づく。外部製品の採用実績とは区別する。

| 番号 | 合意と発案 | 参考にした実例と Titiq での判断 |
| --- | --- | --- |
| 1 | 編集の状態機械を一つにし、一打は一度だけ返答する（12月17日、両者） | [macSKK の関連値付き状態](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/State.swift#L6-L42)を参考に、Swift が編集の進行を一元管理する。変換は Session が所有する |
| 2 | 純粋な遷移を同期で完了まで進める（両者）。一度に外部操作一つ（Codex） | [azooKey の操作と遷移の決定](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/Core/Sources/Core/InputUtils/InputState.swift#L4-L24)と[実行後の遷移](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/azooKeyMac/InputController/azooKeyMacInputController.swift#L546-L573)を参考に、外部の結果を次の判断に戻す |
| 3 | 本文の書き手を一つに絞り、許可は一回限り（Codex） | [macSKK の本文操作](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/InputController.swift#L90-L128)に対し、Titiq では [#174](https://github.com/nissy/Titiq/issues/174) の反例から挿入と次の下線で許可を分ける |
| 4 | 保護専用の編集型（Claude）と許可する操作の型・再照合（Codex） | [macSKK の操作の型](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/StateMachine.swift#L9-L24)が参考。保護中の読み取りを実行時に制限する判断は [Titiq の保護規則](titiq_input.md#when-protection-interrupts-recovery-on-mac)に由来する |
| 5 | 古さの照合を集約（Claude）。適用と後始末を分離（Codex） | [azooKey の遅い応答の検査](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/azooKeyMac/InputController/azooKeyMacInputController.swift#L992-L1005)と [CodeMirror の終了後の変更確認](https://github.com/codemirror/view/blob/fbff59ba004d80d8c914f64c42586387b08706ac/src/input.ts#L826-L847)を参考に、実行済みの事実を残す |
| 6 | 状態から表示を作り、プレビューと判定を共有（Codex） | [macSKK の表示生成](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/State.swift#L750-L773)と [Titiq の表示判定の統合](https://github.com/nissy/Titiq/commit/e903ac72c)に従う |
| 7 | MainActor から既存 Client を同期で呼び、必要な準備・復元を含めて返答する（Claude 提案、両者合意） | [macSKK の同期入口](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/InputController.swift#L253-L281)と[統合版の要求処理](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L514-L565)を参照。初回の打鍵を接続準備中という理由で英字として返さない |
| 8 | 既存 Client の待ち時間・内部再試行・履歴を維持し、受け口は戻り値と Output で判断する（両者） | [azooKey の同期返却](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/azooKeyMac/InputController/azooKeyMacInputController.swift#L546-L573)は返却の境界の参考。補正の採否は [Session の期限](#待機と送達の境界)に従う |
| 9 | 状態と出来事の列挙・模擬本文・模擬セッション（Claude）、到達順・履歴照合・模擬条件（Codex） | [macSKK の一打ごとの観測](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKKTests/StateMachineTests.swift#L3613-L3685)と [Zed の参照文字列との比較](https://github.com/zed-industries/zed/blob/617112c2a4a9a00037640d758179c4c8f223012e/crates/text/src/tests.rs#L170-L224)を組み合わせる |
| 10 | 外部操作を一つに限定、実行事実を保持、型の効く範囲と実行時の照合を分離（Codex） | [macSKK の操作の区別](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/StateMachine.swift#L9-L24)と [CodeMirror の未反映変更](https://github.com/codemirror/view/blob/fbff59ba004d80d8c914f64c42586387b08706ac/src/input.ts#L826-L847)を踏まえ、下記の原則を定める |

### この受け口に適用する設計原則

1. **一度の遷移で許可する外部操作は一つまで。** 次の書き込みは、直前の結果を受けてから判断する。
2. **許可が失効しても実行した事実は捨てない。** Swift 側で結果不明の操作を独自に再実行せず、後始末から新しい編集を変えない。
3. **同じ許可の再使用は Swift の型で防ぎ、対象と操作の正しさは実行時に確かめる。** 保護や選択は読み取りの途中にも変わる。
4. **受け口の要求、Client 内部の実行、本文の結果を分ける。** 受け口で一度の呼び出しでも内部再試行はあり得る。復旧は通常の入力段階へ戻れるかを判定し、キーの意味は通常行から引く。

## 構成と一打の流れ

Swift 版の入口は [IMKController.mm](../src/mac/swift_input/IMKController.mm)。[InputDriver.swift](../src/mac/swift_input/InputDriver.swift) が IMK の有効化と入力先の所有を受け持ち、[Executor.swift](../src/mac/swift_input/Executor.swift) の `run` が [Core.reduce](../src/mac/swift_input/InputState.swift) と外部操作の実行を交互に進める。変換・表示・時計・タイマー・道具の起動は `ExecutorHost` で、製品は InputDriver が受け持つ（[#316](https://github.com/nissy/Titiq/issues/316)）。

```mermaid
flowchart LR
  App["macOS と入力欄"] -->|"通知・元のイベント"| IMK["IMK 受け口"]
  IMK -->|"Event"| Flow["MainActor の進行役"]
  Flow <-->|"現在の受け口・有効化番号"| Owner["IME 共通の入力先管理"]
  Flow -->|"事実・処理結果"| State["編集の状態機械 Core.reduce"]
  State -->|"Step 一つ"| Flow
  Flow -->|"照会・直前に発行した許可"| Host["本文の照合と SDK 操作"]
  Host <-->|"範囲・本文・反映"| App
  Host -->|"Observation / WriteOutcome"| Flow
  Flow -->|"同期要求"| Link["既存 Client を呼ぶ窓口"]
  Link <-->|"Mozc IPC で要求と一次応答"| Service["変換サービス"]
  Service <-->|"Input / Output"| Mozc["C++ SessionHandler と Session"]
  Link -->|"Bool と Output"| Flow
  Flow -->|"表示内容・一覧番号"| View["候補窓とモード表示"]
  View -->|"候補操作"| Flow
  Flow -->|"照会予約"| Timer["補正の照会時刻"]
  Timer -->|"期限付き通知"| Flow
  Flow -->|"処理済みかを一度返す"| IMK
```

1. IMK の受け口が通知元と元イベントを束ねる。`@MainActor` の進行役は、打鍵を受け付けてから返答するまで、
   `await` を挟まず同期で一打を最後まで進める（run-to-completion）。別のイベントループは回さない。
2. `Core.reduce` は時刻を含む [Event](../src/mac/swift_input/Contracts.swift) を受け、`Core` 内の編集状態を更新し、次に行う操作か終了を `Step` で返す。
   出来事は送り手で 4 系統に分かれる（欄の有効化と離脱、欄への入力、操作宛ての候補と補正、呼び出しへの答え）。入力を始めてよいかは、入力ごとの [Admission](../src/mac/swift_input/Inputs.swift) を `Core.admits` の 1 か所で判断し、断るときの返し方は `Core.refusal` が決める（[#362](https://github.com/nissy/Titiq/issues/362)）。受け付けの流れ（begin、admits、refusal、accept、submit、click、key、操作宛ての受け取り）は [Admission.swift](../src/mac/swift_input/Admission.swift) にあり、段は読むだけ（`Core.stage`）。状態を変えるのは Core に残した名前付きの遷移（`start`、`beginReplacement`、`anchorClick`、`cancelTap`、`takeCallback` など）だけで、Core の記録は private のまま（[#360](https://github.com/nissy/Titiq/issues/360)）。
   初期案の「純粋な遷移」から変わった点は、`reduce` 自身が状態を更新すること。外部操作の実行は引き続き分離している。
3. `Executor.execute` は一つの `Effect` を実行する。本文の照合と書き込みは [HostAdapter](../src/mac/swift_input/HostAdapter.swift)、変換の要求と表示は [MozcLink](../src/mac/swift_input/MozcLink.swift) に渡す。結果を同じ操作番号の出来事にして次の遷移に渡す。
   SDK が呼び出し中に新しい編集を始める場合もあるため、同期実行中も再入後は必ず所有者を照合する。
4. 終了時の `Disposition` で `handleEvent` に一度だけ返す。返却後に元の打鍵を処理しない。
   アプリからの確定要求、モード通知、候補操作、補正照会は独立した出来事で、元キーの返却権を持たない。

## 部品ごとの設計

2026-12-16 の初期合意と12月17日のレビューでの変更を記す。発案は設計相談での提案者を示す。
編集の進行は[第4回の状態表](#書き込みの段階と残す情報)、部分確定と入力先の準備は[第6〜8回の合意](#第6回レビューの合意2026-12-17両モード)を参照する。
[各版の検査記録](titiq_swift_port.md#同一操作列の比較)では模型・仮想 Mac・実機待ちを区別する。

### 状態機械と実行器

**状態の表現（両者）**　[編集の各段階](#書き込みの段階と残す情報)を関連値付きの列挙型で表す。状態ごとの遷移関数を分け、状態を決定する場所は一つにする。
出来事の種類と、それを受けられる段階を網羅的な `switch` で絞る。例えば送信段階には要求番号を必須とする。
閉じた内部の列挙型では、追加ケースを隠す `default` や包括的なパターンをレビューで禁止する。外部 SDK の未知値は境界で安全に拒否する。
コンパイラが検出するのは分岐の不足や必要な値の欠落まで。実際の到着順と対象は実行時に検査する。
辞書による遷移表は状態ごとの必須値を追いにくく、全段階を別々の型で連結する方式は外部通知のたびに動的な分岐へ戻る。
保護状態を型で区別し、読み取りの可否は操作の都度確認する。直前の失敗や補正待ちで次の Delete の行き先を変えない。
[Swift の網羅性](https://github.com/swiftlang/swift-book/blob/16a2a4caa408c86fc85bde1e1dfff4745b6e454c/TSPL.docc/LanguageGuide/Enumerations.md#L206-L214)・[macSKK の状態別分岐](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/StateMachine.swift#L91-L113)

**遷移と副作用（両方。単数の Step は Claude、打鍵の終了条件は Codex）**　判断と外部操作の実行を分離する。
時刻は入力として渡す。`reduce` の戻り値 `Step` は次のいずれか一つ。外部操作を表す `Effect` は対象の識別子と値だけを持つ。

| Step | 実行器の責任 |
| --- | --- |
| `perform` | 状態更新を終え、外部操作を一つ実行。操作番号・段階・期待した結果の種類まで照合し、対応する結果だけを次の出来事にする |
| `finish` | 打鍵は委譲・拒否・失敗も含め必ずここで一度だけ最終判定を返す |
| `idle` | 返却対象のない通知に限り、追加操作なしで終了。欄の「編集なし」とは別の値 |
| `openEmptyWordRegister` | どの操作も受け付けられない単語登録の要求（入れ子、離席、別の持ち主）。欄を読まず状態も変えずに、単語登録を空で1回開いて終了。進行中の操作が単語登録を開く途中なら、同じ1回の起動にまとめて `idle` を返す（2回目の起動は動作中の単語登録を前に出すだけで選択を渡せないため）（[#269](https://github.com/nissy/Titiq/issues/269)）。持ち主の欄がないときの実行器の入口も同じ起動を使う |

各受け口は `@MainActor` 上の一つの参照型 `Core` に、遷移の結果と実行中の記録を外部呼び出し前に格納する。
呼び出しをまたいで `inout` やロックを保持しない。復帰時は現在値を読み直して結果の出来事だけを渡す。外側の古いコピーを書き戻さない。

**同期再入の単位**　各呼び出しの `InputContext` は操作の識別子、きっかけ、時刻、返答を持つ。元の `NSEvent` は `InputDriver` で扱う。内側の打鍵に先に返答し、外側の返答を上書きしない。編集の進行、未解決の要求、確定の記録は呼び出しの終了から独立して管理する。返答を済ませた元キーは再実行しない。
[再入の条件](#反映中の再入)に該当して旧編集を打ち切るときは、旧編集を識別してリセットを独立した要求として一度記録する。実行中の確定と同一視してリセットまで拒否しない。
配列・任意のクロージャー・一斉配信では、前段の失敗を見ずに後段を実行できてしまう。英数後に打鍵の返答が失われる問題と、古い確定処理が新しい編集を消す [#110](https://github.com/nissy/Titiq/issues/110) を防ぐ。
[azooKey の操作決定](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/Core/Sources/Core/InputUtils/InputState.swift#L4-L24)・[Swift の排他的アクセス](https://github.com/swiftlang/swift-evolution/blob/6c79a014a1607417f05f8cfea566d5c952b28847/proposals/0176-enforce-exclusive-access-to-memory.md#L261-L280)

### 実行記録と古い結果

**実行記録（Claude が提案、Codex が記録単位と所有者を修正）**　状態機械の中心 `Core` で、操作番号と対応する次の段階を管理する。現在の操作は `EditState` が持つ。別の編集に移った時点で完了を受け取っていないものだけを `ExecutionLedger` に引き渡す。
[編集の段階](#書き込みの段階と残す情報)が書き込みの進捗を所有する。開始済みの要求や書き込みは編集番号と順序で照合し、返答先に複製しない。外部の可変な記録を判断中に参照しない。記録する境界は[受け口からの呼び出し](#待機と送達の境界)まで。内部の起動、復元、送達の回数は通信相手を観測する試験で調べる。

| 識別単位 | 記録する段階と結果 |
| --- | --- |
| 要求番号 | 未開始 → 呼び出し前中止、または実行中 → 戻り値と出力の判定結果。事前照会、本送信、復旧後の明示的な再入力は別の番号 |
| 書き込み順 | 未開始 → 実行中 → 未実行確定・反映確認・対象変更・反映不明。呼び出し開始の有無も区別 |
| 確定 ID | 対応する書き込みの結果と、取り消しの対象。学習成功を本文反映から推定しない |

呼び出す前に中止した要求と、呼び出して失敗が返った要求を区別する。失敗から「一度も届いていない」と推定しない。
同じ操作番号・要求番号または同じ操作番号・書き込み順の再実行は製品では実行せず、試験では失敗として検出する。異常終了する前提条件だけに頼らない。
受け口による確定の二重要求と、復元時に未確定分を失う [#93](https://github.com/nissy/Titiq/issues/93) を検査する。[統合版 Client の要求と履歴](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L279-L563)

**結果の照合（両方。3分類は Claude、既知の旧操作の扱いは Codex）**　Mac 内の各番号は用途別の型で持つ単調増加の `UInt64`。
有効化など番号を発行する出来事は通知元を確認する。結果については対応する操作を特定してから、欄・有効化・編集・変更・受け口の識別子や一覧番号のうち、その操作に必要なものを一か所で照合する。

下表は設計上の分類。実装では [Core.complete](../src/mac/swift_input/InputState.swift) が `ExecutionLedger.settle` で旧操作の完了を先に照合し、次に現在の操作と結果の種類を確認する。どの答えがどの呼び出しへの答えかは [Outcome.answers](../src/mac/swift_input/Outcome.swift) の 1 か所で決め、旧操作と現在の操作が同じ規則を使う。段階と答えの組が合わないときは、状態を変えずに捨てる（[#362](https://github.com/nissy/Titiq/issues/362)）。

| 分類 | 取り扱い |
| --- | --- |
| `current` | 対応する操作が現在も有効。対象の再照合を経て適用できる |
| `staleCleanupOnly` | 開始済みの旧操作。元の編集に結び付いた実行結果の記録と資源の後始末だけ行い、新しい編集・接続・他の打鍵の最終判定を変えない。元の打鍵の返答義務は残る。唯一の例外として、選択の読み取り中に引退した単語登録の選択は、初期値なしの起動を1回だけ残す（[#261](https://github.com/nissy/Titiq/issues/261)。根拠は旧版の動きとユーザーの決定。範囲は `ExternalAction.registerWord` の空起動だけで、ほかのツールとリンクは今の欄が要る） |
| `foreign` | 対応する開始済み操作を特定できない。操作記録も更新せず破棄 |

表記だけの照合では A→B→A で古いクリックが通り、失効時の一律破棄では実行済みの事実を失う。
[#119](https://github.com/nissy/Titiq/issues/119)・[#121](https://github.com/nissy/Titiq/issues/121) の回帰を往復で検査する。[azooKey の遅着結果の照合例](https://github.com/azooKey/azooKey-Desktop/blob/dbadddf651565ed8389f9eec5e550352e7fa06a2/azooKeyMac/InputController/azooKeyMacInputController.swift#L992-L1005)

### 本文の照合と書き込み

**書き込み許可（両方。発行の一回性は Codex）**　権限を使い切る仕組みを Swift 内の `Permit` に限定する。
`Effect` に入れるのは対象と書き込み順などの材料だけ。実行器は最後の SDK 照合を終え、現在の所有者と段階を Core に照会する。
Core は対象が一致し未開始なら、実行中への更新と非公開の許可発行を一度に行う。実行器は待機や別の外部呼び出しを挟まず、
`HostAdapter` の唯一の書き込み口に渡す。ここで `~Copyable` の許可を `consuming` で消費し、対応する SDK 操作を一つだけ呼ぶ。
許可は `Effect` の関連値に含めず、Objective-C++ 側や履歴にも渡さない。[非コピー型を格納する型への制約](https://github.com/swiftlang/swift-evolution/blob/6c79a014a1607417f05f8cfea566d5c952b28847/proposals/0390-noncopyable-structs-and-enums.md#L97-L99)を許可の外に広げない。
[Swift の所有権消費](https://github.com/swiftlang/swift-evolution/blob/6c79a014a1607417f05f8cfea566d5c952b28847/proposals/0390-noncopyable-structs-and-enums.md#L343-L350)で同じ値の再使用を防ぎ、実行時には発行前の記録で同じ段への二重発行を拒否する。
型だけでは Objective-C++ から SDK を直接呼ぶ経路を閉じられない。製品の書き込み箇所をレビューし、試験ではアプリ側が受けた全操作と許可を突き合わせる。
編集がない場合も、直入力の円キーは現在の欄・操作と「下線なし」、保護中の空挿入は中断した欄・下線の記録と許される範囲を対象にする。それぞれ実行直前の照合と一度の許可を必須とし、架空の編集を作らない。

**対応環境と利用範囲**　[最低対応版は macOS 12.0](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/config.bzl#L49)。
2026-12-16 の Claude の確認報告によると、Xcode 27.2（27B52）・Swift 6.4.2 で `-target arm64-apple-macos12.0` を指定し、
`~Copyable` の許可、`consuming` 引数、`Optional<Permit>` を含む単独の試料をビルドし、手元の Mac で実行できた。
同じ許可を二度消費する試料はコンパイル時に `'p' consumed more than once` で拒否された。この試料では製品ビルドや macOS 12 実機での動作を確認していない。先行確認版の検証範囲は [#139](https://github.com/nissy/Titiq/issues/139) に記録している。

[Swift 6.4.2 の Optional](https://github.com/swiftlang/swift/blob/83eb12448e4323abbf81b0153dced2faff02d22f/stdlib/public/core/Optional.swift#L121-L135)は非コピー型を受け取れる。
製品では、ジェネリクスの使い方による実行環境への追加要件を避け、許可の寿命を発行直後の書き込みに限るため、
`Core.issuePermit` は [WriteAuthorization](../src/mac/swift_input/HostAdapter.swift) で拒否または `Permit` を返す。`Optional`（`Permit?`）を含むジェネリクスの型引数に使わない。拒否は発行前に判定し、操作結果として返す。

#### 第6回レビューの合意（2026-12-17、両モード）

[入力仕様](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac) と [#174](https://github.com/nissy/Titiq/issues/174) に従い、同じ応答の中でも二つの編集の関係を区別する。アプリ名で書き方を決めず、[共通判定](../src/mac/split_mark.h)に要求時の欄の能力・保護状態を渡す。追加入力かどうかは変換側の応答だけで決め、位置の確認方法から推定しない。

| 操作 | 前半の直後に許されること |
| --- | --- |
| 「今日は」変換中に i（`replay_key_after_commit`） | 「い」は次の入力の先頭。キーを再送せず、確定した位置で新しい編集を始める。旧文節の復元ではない |
| Ctrl+N（同フラグなし） | 残る文節は元の変換の続き。読める欄では元の位置・前半本文と必要な長さの確認を保つ |
| 最初から選択位置を照会しない欄（Office、保護中） | 両操作とも同じ入力先・編集・保護のまま前半の挿入が戻り、旧下線が残る等の反証がなければ、配布版と同じ暗黙の位置を直後の一度だけ使う。保護中は本文と選択を読まない |
| 選択は読めるが周辺文を読まない欄（Evernote） | 両操作とも読める選択を確認。元の位置から算出した空の挿入位置と違えば書かない |
| 途中で取得不能、位置・選択・入力先・保護の変化、旧下線の残存 | 制限された欄向けの許可に切り替えない。後続キーに暗黙の許可は持ち越さない |

MS-IME と ATOK の標準キー表（[ms-ime.tsv](../src/data/keymap/ms-ime.tsv)・[atok.tsv](../src/data/keymap/atok.tsv) の `CommitOnlyFirstSegment`）では、変換中の Ctrl+N は先頭文節の確定になる。既定のことえりと macOS の標準キー表では、次の候補への移動（`ConvertNext`）になる。この節の Ctrl+N の例は MS-IME のキー表を前提にする（#317）。

**第7回レビューの合意（2026-12-17、[#211](https://github.com/nissy/Titiq/issues/211)）**

- 入力先の準備でアプリ情報の照会が例外になった場合、能力は未判定。準備を成功にせず、照会を禁止している欄と区別する。準備済みの能力は同じ入力先に限って使い、書くたびにアプリ名を取り直さない。辞書ツール3種でライブ変換を抑止する条件も両版で共用する。
- 両版とも送信前の能力と保護を一組で使う。保護は呼び出しの前後に確認する。途中で保護が変われば、その応答の後半を即時に書く権限はなく、変化後の能力で書き先を作り直さない。前半だけの通常確定とは分ける。
- 開始位置が分かる通常欄と選択だけ読める欄では、暗黙に置換する下線の長さが変わった、または開始・末尾以外に移ったと観測できたら前半も止める。選択だけ読める欄で後半を書くには元の開始位置と長さの一致が必要。末尾報告だけからは開始位置を推定しない。明示して確認した置換位置と、暗黙の下線の報告は区別する。
- 下線の報告を「終了」「両値 NSNotFound」「残存または不正」に共通分類する。両値 NSNotFound は終了の証明ではない。照会制限のある欄での直後一回は反証がないときの許可、読める欄での直後一回は元範囲の検証を伴う許可。復旧や次打の再試行に流用しない。
- 実機待ちの確認は Word で確定直後に古い正の長さが続くかと、追加入力・文節の残りを含む最終本文。模型と実アプリの結果を分けて記録する。

Swift は追加入力に新しい編集番号を発行し、変換に残った文節は同じ編集番号のまま更新する。統合版は追加入力に限り今回のキーを引き継ぐ。どちらもキー自体の再送は行わない。

中断した下線を終える際、Swift が挿入直後に正の長さを受け取ったら、同じ欄・同じ保護の間に一度だけ下線を再照会する。終了を確認できれば最初の文字を処理する。残存・再照会不能・保護切替では暗黙置換に進まない。

**下線を終える書き込みの直後の判定（Codex・Claude、2026-12-19 合意、[#312](https://github.com/nissy/Titiq/issues/312)）**　中断した下線を確定で終える `.finish`（明示置換と暗黙の置換）と、保護中の空挿入で終える `.endProtected` は、同じ判定 [`EditProof.recoveryEnd`](../src/mac/swift_input/EditProof.swift) を使う。下線の報告の分類は split_mark.h と共通にする。ただし、分割直後の許可（`TitiqSplitAllowsImmediate`）は流用しない。照会のたびに保護と入力先を確かめ、変わっていれば「対象の変化」とする。

| 最初の答え | 再照会の答え | `.finish` | `.endProtected` |
|---|---|---|---|
| 終了（長さ 0） | （しない） | 終了 | 終了 |
| 正の長さ | 終了 | 終了 | 終了 |
| 正の長さ | それ以外 | 未確認 | 未確認 |
| 両値 NSNotFound | 終了 | 終了 | 終了 |
| 両値 NSNotFound | 両値 NSNotFound | 終了 | 未確認 |
| 両値 NSNotFound | 残存・失敗・不正 | 未確認 | 未確認 |
| 照会の失敗（例外）・範囲として不正な値 | （しない） | 未確認 | 未確認 |

`.finish` が両値 NSNotFound を 2 回受け取ったときの扱いは、従来どおり。TextEdit が正しい確定のあとにも同じ答えを返し、確定を無視した欄と区別できないため（上の「限界」）。無視した欄の実測は [#297](https://github.com/nissy/Titiq/issues/297) で行う。未確認のとき、`.finish` はその打鍵の文字を書かず（利用者から見ると 1 打鍵が消える）、中断した下線として次の打鍵で確かめ直す。`.endProtected` はキーをアプリに渡す（[#239](https://github.com/nissy/Titiq/issues/239) の既知の制約）。

**第8回レビューの合意（2026-12-17）**　入力先を有効にする際の初回準備と、同じ入力先へのモード通知に伴う設定更新を分ける。前者でのみアプリ情報と能力を取得する。後者ではその入力先の準備済みの値を渡し、アプリ情報や能力は再照会しない。設定の更新失敗で準備済みの編集を未準備に戻さない。別の欄や準備失敗時には前の能力を使わない。書き込み直前の保護・所有者・明示置換の可否など、実行時に変わる条件の確認は維持する。

**限界**　通知なしに位置が動き、本文も選択も読めない場合と、書き込み拒否後も成功と同じ観測値を返す場合は、配布版でも区別できない。反例試験は成功に数えない。TextEdit の属性は確認に使えず、次の打鍵でも両値 NSNotFound の実測がある。この報告単独では下線終了を判定しない。

**本文の読み取りで答えた範囲（Codex・Claude、2026-12-18 合意、[#282](https://github.com/nissy/Titiq/issues/282)）**　通常欄の本文は `stringFromRange:actualRange:` で読み、実際の範囲を無効値で初期化して、答えを [`TitiqReadText`](../src/mac/swift_input/HostCalls.mm) で四つに分ける。
- 答えなし: 従来どおり、長さだけで照合する。
- 要求の内側で、文字列の長さもその範囲と合う短い答え: 上限や文書末での切り詰めとみなす。従来の短い取得と同じく「読めない」に扱い、分割読み取りに進む。
- 要求の外に出る範囲、または答えた範囲と長さの合わない文字列: 「範囲が違う」とする。その読み取りを照合・復旧・Undo の根拠に使わず、古い表示の書き戻しも行わない。直後の照会が不安定でも、「範囲が違う」を優先する。
- 前文の読み取り: 要求の内側で終わりが同じなら一致とする。

記録には位置と長さだけを残し、本文は残さない。範囲を常に {0,0} と答えるアプリでは、要求が 0 から始まらない読み取りは要求の外として「範囲が違う」になる。そのようなアプリがあるかは、次のまとめた実測で確かめる。

**位置と本文を読める欄の部分確定（Codex・Claude、2026-12-17 合意）**　「今日は」を確定して「い」に下線を付ける場合、二つの許可をまとめて渡すと移動先の選択を上書きし得る。
一律に残りを捨てると「い」が消える。[#174 の既存規則](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)に従い、
前半の反映を確認してから後半の許可を取り直す。未実行の後半と、実行後に反映を確認できない後半は別に扱う。
[PR #191](https://github.com/nissy/Titiq/pull/191) から下線長ゼロを必須としたため、TextEdit の部分確定と追加入力で後半が欠落した。統合版の既存166試験はこの報告値を含んでいなかった。
配布版の最終本文を基準にし、[前半確定直後の範囲の変化を認める条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)を両受け口で共有する。
直前の下線の一致はこの確定に続く最初の書き込みにだけ渡し、保留中の後半には保存しない。汎用の下線判定、取り消しには広げない。
[共通の観測表](../src/mac/textedit_trace_fixture.h)で部分確定・追加入力・取り消し後・欄の往復を両受け口で比較する。従来の下線長ゼロの対照も残す。

#### 第5回レビュー後の判断と根拠（2026-12-17）

`4efc74a3b` の仮想 Mac で「日本」確定 → かな2回 → h は、元の範囲 {0,2} に対し報告 {2,2}・選択 {0,2}。明示置換後は下線の両値が NSNotFound、選択 {2,0}。未確定1文字を送れず、a → Return 後の保存は「日本a」と改行。別文書との往復は元の報告 {0,2}・明示置換 {0,2} で「日本い」を保存した。後者は離席からの復帰で、中断した確定の成否は測れていない。

| 判断 | 根拠を作る所と使える範囲 |
|---|---|
| 後半を書く | [両版共通の判定](../src/mac/split_mark.h)に補正前の下線、元の範囲、置換方法を渡す。末尾報告を使えるのは、元位置の本文と選択を独立に再照合して同じ範囲を明示置換した場合だけ。前半への許可と後半の挿入位置の確認は別。後半の最初の試行だけで根拠を消費する |
| 復旧を終える | 中断中の下線が終了した観測、またはその編集での復旧の書き込み結果を使う。元の下線が明確に残る間は初打の暗黙置換へ戻らない。反映不明は再照合を要する中断として保持し、保護中に位置と長さだけで古い文字を再挿入しない |
| 編集を破棄する | 欄の交代時は元の欄に未解決分を退避する。未実行の後半はその状態に限って既存の放棄条件で破棄する。通常確定は対応する書き込み結果、アプリ側の終了はその下線の観測が必要 |
| 変換側の編集を終える | 初期化要求と結果を対にし、履歴の失効と失敗時の後続処理を判定する。成功を理由にアプリの下線を消さず、アプリ側の終了だけで変換側の成功を推定しない |

同じ長さの確定をアプリが無視し、選択位置だけを動かし、下線の報告まで成功時と同じ値にした場合には、これらの観測だけで結果を区別できない。観測が異なる拒否と同一になる拒否は別々に試験する。通常の連続入力に復旧用の読み返しを追加しない。

[統合版の挿入先の再照合](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2132-L2166)

**位置と下線（両方。位置の型は Codex、更新の集約は Claude）**　文書内の絶対 UTF-16 位置、下線内の相対 UTF-16 位置、Mozc のコードポイント位置を別の型で持つ。
同じ原文を使って境界で一度変換し、範囲の加減算と両端のスカラー境界を検査する。
[UTF-16 のインデックス生成](https://github.com/swiftlang/swift/blob/5e1532947aa3b5dc35c8b92f7e3bfd108b4d32d9/stdlib/public/core/StringIndex.swift#L140-L154)だけではサロゲートの途中を除外できない。
通常欄で原文を確認するときは開始位置・長さと UTF-16 列を比較する。[正規化で等価になる文字列](https://github.com/swiftlang/swift-book/blob/16a2a4caa408c86fc85bde1e1dfff4745b6e454c/TSPL.docc/LanguageGuide/StringsAndCharacters.md#L1291-L1332)や前後の文字だけでは位置の証明にならない。
「日本日本」の隣の語を誤置換しないよう、[差分から候補位置を調整する方式](https://github.com/codemirror/view/blob/fbff59ba004d80d8c914f64c42586387b08706ac/src/domchange.ts#L298-L321)は使わない。
通常の下線更新は一打の最終状態を全体で一度だけ反映する。対象・文字・属性・選択が反映済みと確認できれば省略する。
確定、取り消し、復旧など途中の結果を確かめる操作は独立させる。[macSKK が記録した Chromium の連続更新の制約](https://github.com/mtgto/macSKK/blob/d3f70254c822cce27bec6f06becb5dd3cbc25e52/macSKK/InputController.swift#L118-L126)

**入力先と保護（両方）**　`HostAdapter` が入力先の対応機能と[観測結果の4区分](#境界で渡す値)を扱う。位置指定への対応宣言だけでは置換先を保証できない。
保護中は通常の本文・周辺文の取得を実行時に拒否する。Swift 側の保護の判定は `HostAdapter` のインスタンスの読み取り一つに限り、送信直前の要求の文脈も `HostAdapter.requestContext` 一つで作る。模型も文脈づくりは同じ関数を通し、文脈を置き換える道は持たない。送る時点で保護が始まる場面は、送信の直前（文脈を読む前）に偽の欄の保護を変えて作る（[#255](https://github.com/nissy/Titiq/pull/255)、[#316](https://github.com/nissy/Titiq/issues/316)）。送る直前の [MozcBridge](../src/mac/swift_input/MozcBridge.mm) の保護の照合（前の文を消してパスワード扱いにする）と、候補表示・記録の抑止は、独立した最後の守りとして残す（安全のための再照合）。模型も、選択の読み取り・照合・書き込み・復旧・外部ツール・返答で、偽の欄の保護を同じ `HostAdapter` の判定に通し、模型は保護を自分で比べない。模型は製品の Executor を通し、差し込みは、Core が送信・書き込みを決めた直後（外部操作の前）、変換の呼び出しの中、欄の編集の呼び出しの中、観測と選択の読み取りの最後の問い合わせの後に起こす。予定の問い合わせが来なかった差し込みは試験の誤りとして記録し、次の段階で走らせる。EditProofTests のシステムの保護の読み取りは [#275](https://github.com/nissy/Titiq/issues/275)。書く前の書き込み先の確かめの途中で保護だけが変われば、製品と同じく `.protectionChanged` になる（[#268](https://github.com/nissy/Titiq/issues/268)）。開始時から保護中の明示的な選択再変換にだけ独立した許可を使い、[保護切替時の再照合](#書き込みと復旧)で [#114](https://github.com/nissy/Titiq/issues/114) の追加読み取りを防ぐ。
アプリ名でキーの意味を変えると判断が分散する。[Office・Evernote の既存制限](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L198-L249)はこの境界で機能を制限する方向だけに使う。
新規の個別制限はクラッシュ・停止・本文消失・プライバシー侵害を防ぐ場合に限り、根拠・範囲・担当・解除条件・反例を記録し独立レビューを受ける。

### 変換接続と表示

**Mozc との窓口（両方。具体型と試験用の分離は Claude）**　Swift の `MozcLink` は具体型を一つ置き、Objective-C++ の薄い窓口で C++ の protobuf を要求別の値に変換する。
[既存 Client](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L279-L563)の処理を共有し、[応答の省略・拒否・消費](#送信と応答)を保存する。
成功・失敗だけで英数切替を判定すると、試作のようにモードを失い得る。製品に差し替え用の任意メソッド群を追加せず、試験専用ターゲットで最外部の通信相手だけを交換する。

**同期処理を選んだ理由（第1回敵対レビュー、両方）**　一打を500 msで打ち切る案は撤回した。
起動や履歴復元だけで期限を超えると、例えば「kyou」の最初の一打だけが結果不明、残りが未送信となり、読みが欠けて英字も混ざり得る。
呼び出し側が待機をやめても [実行中の処理は取消だけでは止まらない](https://github.com/apple-oss-distributions/libdispatch/blob/2361ffb78a76f7ee488cd052eb0bc5c767118bf9/dispatch/block.h#L385-L403)。
専用の直列処理と通信枠の排他も外し、[既存の同期呼び出しの結果を判定](#待機と送達の境界)する。長く待つ場合の影響は一括検証に残る。
[統合版の事前照会から本送信まで](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3212-L3235)

**表示（Codex）**　確認済みの編集と設定から候補・選択行・ページ・位置・モードを含む表示値を作り、前回と異なる部分だけを描画する。
表示側に状態変更、選択、確定、学習を許すと再描画で同じ操作を繰り返し得る。クリックは一覧番号付きの出来事として戻す。
設定とプレビューのずれを防ぐため、[表示条件の共通化](https://github.com/nissy/Titiq/commit/e903ac72c84a8fad15632b38bf85f18eff8bd70e)を維持する。

**窓の高さ（Claude と Codex、#282 追加C）**　入力側は、保護されていないときだけ入力先の `windowLevel` を聞き（`TitiqClientWindowLevel`）、その事実を描画の命令（`client_window_level`）で渡す。高さの決まりは描画側の [mac_window_levels](../src/renderer/mac/mac_window_levels.h) の 1 か所だけに置く。
- 普段（入力先が答えない、例外を投げる、影の高さ NSPopUpMenuWindowLevel-2 より低い）は、候補を NSPopUpMenuWindowLevel に置き、メニューバーや Dock の下にならないようにする。
- 入力先が影の高さ以上（99 以上）のときは、影を含む全部の窓を入力先のすぐ上に上げる。
- 画面保護（min(CGShieldingWindowLevel, kCGScreenSaverWindowLevel)）には届かせない。届くときは普段の高さに戻す。
- 高さが変わるときは、前の表示を先に隠してから変える。
- 計算を Swift に置かないのは、命令を送る `:bridge` が Swift の入力の下にあり、依存が輪になるためである（13 と同じ）。入力側と描画側で計算を重複させない。

### 試験と失敗例の縮小

**表と遷移の検査（両方。引数付きテストは Claude）**　[表から生成した119件](#1-表の全マス)を前提付きの一列にして
[Swift Testing の引数付きテスト](https://github.com/swiftlang/swift-testing/blob/1a8095842fd07de0fcf85cb8ccc1d1b53d5eb8e2/Tests/TestingTests/Test.CaseTests.swift#L58-L65)へ渡す。
別途、編集の各段階と出来事を[直積で検査](#2-編集状態と出来事の全組み合わせ)する。主要経路だけでは英数後の停止や、異なる手順で同じ状態に入ったときの Space のずれを見逃す。
既存 Bazel 環境での検出と、未検出時の代替は[表の全マス](#1-表の全マス)で定める。

**本文モデルと生成列（両方。SplitMix64 と ddmin は Claude、短縮順は Codex）**　[Zed の参照文字列との比較](https://github.com/zed-industries/zed/blob/617112c2a4a9a00037640d758179c4c8f223012e/crates/text/src/tests.rs#L170-L224)を参考に、
[模擬本文](#4-操作の履歴と本文モデル)と製品の判定を独立させる。照合処理を共有すると、本文消失や二重挿入の誤りまで正解になる。
外部ライブラリの依存を増やさず、小さな SplitMix64 生成器と [ddmin による縮小](https://github.com/uds-se/fuzzingbook/blob/ba366ece058f1841e1b8d0fb52a42113ece4668a/docs/code/Reducer.py#L258-L290)を試験側に限定する。
失敗した列から操作のまとまり、個々の操作の順に削り、本文を短くし、時刻を期限の直前・直後に寄せる。
前提と同じ不変条件の違反を再現した変更だけを採用する。因果関係を壊した別の失敗や、前提未成立を採用しない。最短性は保証しない。

## 所有者と寿命

### 第3回コードレビューの合意と変更理由

2026-12-17 の Codex と Claude の独立案の突き合わせ後、ユーザーが「議論してお互い同意したら決定でいいです」と了承した設計。検証結果は[比較試験の記録](titiq_swift_port.md)で版ごとに扱う。
第2回の置き換えで書き込みの途中経過を編集側に移したが、割り込みで操作を終了するたびに未解決の編集を通常状態に戻せた。第3回の模型では、下線がまだ反映されていない間の再有効化で「あい」が「い」になるなど、編集と変換側の状態がずれた。

**置き換えで廃止したもの**　編集と一打の二軸、操作を破棄して編集を終了する `interruptOperation`、取り消し記録を別に持つ `Core.committed`、任意の段階へ移せる汎用 `phase` 書き換え、送信後の `configure`。これらと同じ権限を別名で残さない。
維持したのは[遷移と外部操作の分離](#構成と一打の流れ)、単数の `Step`、一回限りの許可、本文を扱う一つの書き込み口、状態からの表示生成と既存の Client。

**第3回当時の比較基準と変更の条件**　その後の合意は[範囲と基準版](#範囲と基準版)を参照する。

1. 既定の振る舞いは統合版 `1c4a350f6`。関数を同じ形に写す制約を外し、操作順と確認値を対応させる。相違を許す検討に進めるのは、同じ操作列で統合版の本文消失、重複、別欄への書き込み、打鍵の取りこぼしを示せたときに限る。静的な疑い、試験未移植、観測できなかった結果を根拠に変更しない。
2. [試験対応表](titiq_swift_port.md)に両側の試験名、条件、差、理由、承認状況を残す。統合版にもある P0 を正しい期待値として固定しない。Return・Space・Esc の返却先、再変換失敗時の復旧など利用者に見える変更はまとめてユーザーに確認し、承認までは現行の仕様と区別する。
3. **当時未承認だった3場面**（[2026-12-17 に決定](titiq_swift_port.md#未決だった3場面の決定2026-12-17)）　再変換の下線が拒否された直後の Space、部分確定で挿入先が取れないときの Return、後半の下線が残る間に割り込んだ打鍵の暗黙置換。ユーザーの判断までは両モードで統合版の動作を変更せず、安全性の試験を合格扱いにしない。

### 第4回で確認した入り得る順番

2026-12-17、Swift 版 `1535a855e` と統合版 `1c4a350f6` を比較した設計判断。番号は第4回の指摘に限る。
「通常順」は再入なしでも呼べる順序、「条件付き」は SDK 呼び出し中に通知が届けば成立する順序。「未確認」は個々の事象しか裏付けがない。
いずれも製品の検査に含める。操作の入口や模型の失敗だけで実アプリでの発生を確定しない。③だけは製品で起きるという指摘を撤回し、耐性試験に分ける。

| 境界と順番 | 区分と根拠 | 下線・変換・割り込み・打鍵への返答を決める条件 |
| --- | --- | --- |
| 同じ欄で入力中 → 離れず再度有効化 → 次打。② 位置が取れない場合も含む | 通常順、重大候補。[欄の往復と重複通知](titiq_input.md#editing-across-input-fields-on-mac)、[Office 等の照会制限](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L198-L249) | 再通知だけで離席扱いにしない。位置不明だけで下線・読み・候補を破棄せず、次打は継続中の編集で一度扱う。すでに必要な照合は省かない |
| 有効化 → 欄の能力・設定を準備 → ⑤ 途中に確定要求または左クリック → 準備の返事 | 条件付き。[有効化中の再通知と設定順](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L967-L1025) | 旧設定で確定せず、クリックはアプリへ通す。どちらも準備を終わらせない。同じ有効化への `prepared` 成功時だけ通常へ進む。失敗・交代では旧設定を使わない |
| 打鍵 → 最初の `observe` 中に④ `commitComposition:` → 照会が戻る | 条件付き。[確定要求の対象](#確定部分確定取り消し)、[照会中の入力](titiq_input.md#reading-text-before-the-cursor-on-mac) | 確定できる元の下線がなければ要求だけを終える。通常の確定要求では、照会や応答を待つ間も、下線なしで文脈の世代を更新し、確定済みの語の取り消し対象を失効させる（確定の書き込み中を除く）。成立したら古い照会を使わず対象を再確認する。送信前の打鍵を通知で消費せず、同じ欄での処理または委譲を一度決める |
| 下線・選択・本文・長さの照会前後、前文の短い再取得中 → 保護変更、クリック、欄の交代 | 条件付き。[前文の読み取り](titiq_input.md#reading-text-before-the-cursor-on-mac) | 各 SDK 呼び出しの前後で欄・編集・保護を再確認。旧照会からの続行を止め、通常キーと選択再変換は[保護規則](#保護中の読み取り)で分ける。初期化や照会の成功は元の打鍵の処理を示さない |
| 別位置への打鍵 → 送信直前と送信直後に `typingTarget` を照合 → 書き込み | 通常順。照合中の割り込みは条件付き。[統合版の送信前後](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L3220-L3262) | 明示置換の可否・元の下線・選択位置と文字・保護を再確認。送信前の不一致は未送信、送信後は返信を記録し、対象が変われば書かず旧変換だけを切り離す。再送しない |
| 書き込み前の照合 → 許可 → ① `setMarkedText` 中に左クリック → 呼び出しが戻る | 条件付き。[左クリックの処理](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L3023-L3032)、[Chrome の重複例](titiq_swift_input_evidence.md#chrome-での下線終了)は同時発生を示さない | 許可以前の中止と区別し、クリックをアプリに渡す。依頼済みの下線とその結果を保持し、次の操作前に対象を照合。重複挿入・変換の重複実行を防ぎ、返信済みの変換結果を元の打鍵にだけ対応させる |
| `insertText` または部分確定の照合・後半反映中 → 別の打鍵、再有効化、離席 | 条件付き。[確定中の入力](titiq_input.md#finishing-a-composition-on-mac) | [反映中の順序](#反映中の再入)に従う。開始した書き込みの結果を元の編集に残し、未実行分だけを再照合する。前半を再送せず、内外の打鍵に個別に返す |
| 左クリック → 保護開始 → 次の打鍵で旧変換を初期化 → ⑥ `RESET_CONTEXT` 失敗 | 通常順、重大候補。[従来の比較試験](https://github.com/nissy/Titiq/blob/1535a855e/src/mac/mozc_imk_input_controller_test.mm#L7994-L8030)では保護開始と初期化失敗を別々に検査 | 下線の照合義務を残し、初期化失敗を記録する。選択・本文を読まずに下線を安全に終えられれば、最初の「い」を保護付きで一度処理する。照合できなければ[復旧時の返却条件](titiq_swift_input.md#復旧中の次の一打)に従う。初期化の失敗だけで飲み込まない |
| ⑦ 保護の切替・接続復元失敗・アプリによる同じ長さの変更が重なる → 次打 | 組み合わせは未確認。[保護中の限界](titiq_input.md#when-protection-interrupts-recovery-on-mac)、[Chrome の「東京」](titiq_swift_input_evidence.md#chrome-での下線終了) | 同じ長さは同じ本文の証拠にならない。変更が判明した本文に元の表記を書き戻さない。保護中に識別できない場合も検査に含め、[既知の弱点](#統合版から引き継ぐ既知の弱点)として次打の結果を別に判定する |
| 表示位置の照会・表示の送信中 → 欄交代、下線終了、一覧更新 → 旧クリックや補正通知 | 条件付き。[表示と入力先](titiq_input.md#candidate-windows-when-switching-input-fields-on-mac) | 再描画前後に欄・編集・一覧番号を照合する。失効した表示と予約だけを終了し、新しい一覧・手選択・学習に触れない。通知に打鍵の返答権はない |
| A を離れて B → A に復帰、または A → 保護欄 → A | 通常順。[AppKit の実験](titiq_swift_input_evidence.md#入力欄と保護欄)で確定要求なしに元の下線が残る例と、アプリが終了した後も古い範囲を返す例を観測 | 有効化だけで確定・再挿入しない。元の欄の下線と現在の選択を保護の範囲内で照合し、[欄の交代と再開](#欄の交代と再開)に従う。移動先へ旧変換を渡さない |
| ③ 同期の `UNDO` 送信そのものの途中に別の打鍵を注入 | 耐性試験のみ。[応答を遅らせた実験](titiq_swift_input_evidence.md#打鍵への一次応答)では通常キーの次打は処理終了後。同期通信中の打鍵再入を示す記録はない | 仮表示の承認を二重送信せず、別の打鍵の返答を書き換えない。変換対象外のショートカットは承認を中止しない。同じ欄の後続要求と所有者交代を区別し、前の応答から新しい編集を復元しない。送信の前後にある SDK 照会や下線更新への割り込みは製品の検査に残す |

両モードで、割り込みなしと比較して次打後の本文・下線、要求と学習の回数、各打鍵の返却先を調べる。製品回帰と耐性試験は件数・結果を分ける。条件付き・未確認の順序を模型で作れても製品で観測した件数には含めない。

### 書き込みの段階と残す情報

**第4回の合意**　`1535a855e` の `cross` は割り込みの種類だけで、結果待ちの操作からも通常状態へ戻せた。この汎用の入口を廃止する。
一つの編集状態機械で、**出る元の状態と、終了を認める証拠**を対にして遷移を限定する。割り込みごとに、①アプリの下線と未反映分、②変換側で進んだ範囲と必要な初期化、③割り込んだ操作の可否、④元の打鍵の返答を一緒に決める。
入力先が有効か、保護中かは外部事実であり、編集の完了条件にはならない。変換の意味は Session と[キー表](titiq_swift_input.md)に従う。

| 状態 | 編集に属する情報 | この状態を抜ける条件 |
| --- | --- | --- |
| 入力欄の準備中 | 欄・有効化番号、準備の要求、引き継ぐ編集 | 対応する `prepared` の成功時だけ新しい設定と能力を使える。失敗なら未準備のまま。別欄への交代後は旧結果を採用しない。打鍵・クリック・確定要求で準備済みにしない |
| 入力なし | 取り消し不可、または直前の確認済み確定記録 | 新規入力、選択再変換、取り消しなどの要求開始。取り消し可否の変更だけでは本文に触れない |
| 編集中 | 下線、表記、開始位置、編集番号と変更番号 | 次の要求・書き込みの開始、終了の確認、または照合が必要になった場合の立て直し |
| アプリの照会・表示などの結果待ち | 元の編集、照会や表示の対象と種類、完了後の操作 | 対応する番号と種類の結果を受けて対象を再確認。対象失効時は旧操作の後始末に限る。表示結果を下線の反映や確定の証拠にしない |
| 変換側の応答待ち | 要求番号、種類、送信前の対象と未解決の内容 | 対応する応答の受理、呼び出し前の中止確認、または結果不明として立て直しへ。承認待ちは下記の専用状態を使う |
| 書き込み準備中 | 変換結果、照合根拠、対象、書き込み順、未実行の後半 | 対象が変わっていなければ許可発行と同時に実行中へ。未実行のまま中止した場合も変換側が進んでいれば整合を取り直す |
| 書き込み実行中 | 変更前と依頼した変更、書き込み順、消費した許可の識別子 | 対応する SDK 呼び出しが戻り、対象別の受理条件に従って反映後の段階へ。反映不明なら立て直しへ。再通知中の下線なしや未実行の通知で終了しない |
| 部分確定の残りあり | 確定済みの範囲、未反映部分、元の挿入先と必要な文書長 | 挿入先を再照合して後半だけを別の許可で書くか、[放棄条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)を確認。復帰後の次の分割では最新の文書長を使う |
| 取り消し承認待ち | 元の確定記録、受理した仮表示、取り消し番号、要求番号 | 承認結果とアプリ側の状態を照合。失敗時は変更後の本文を保護し、照合できないときは立て直しへ。再有効化だけで仮表示を確定しない |
| 立て直し中 | 元の欄の未解決の編集、変換側との不一致、必要な初期化。反映不明なら元の範囲、必要な表記、開始した変更と順番も保持 | 反映・未反映・編集終了を照合し、アプリと変換側が一致するか、安全に切り離したことを確認する。結果不明の変更を再送しない。通常行に戻った打鍵は一度だけ処理する |

未解決の段階から通常状態を生成する入口を閉じ、状態別に終了の根拠を引数に取る遷移に限定する。例えば書き込み中には、対応する書き込み結果の照合が要る。値の再利用は型で制限できるが、破棄やアプリの実際の反映は型だけで保証できない。所有者・番号・結果の種類の照合と、未解決の義務が消えないことを調べる試験を併用する。

**置き換えの条件**　[InputState.swift](../src/mac/swift_input/InputState.swift) の `Core.state` が唯一の進行状態。段階は [EditState.swift](../src/mac/swift_input/EditState.swift) の名前付きの遷移だけが変える（[#360](https://github.com/nissy/Titiq/issues/360)）。表の行は判断単位を示す。別の状態から導ける段階を重ねて管理しない。

- **打鍵と編集**　返答の初期値に `consumed` を置かない。本送信前に準備・照会・初期化が終わっても、元の打鍵は未処理。安全に続けられるなら通常の行へ進み、委譲・処理済み・本文保護のための中止はそれぞれ[返答の根拠](titiq_swift_input.md#復旧中の次の一打)を明示する。送信後の結果不明を未送信扱いしない。
- **欄の事実**　保護とその変化、選択・文書長、別の挿入先、モード変更の途中経過、要求の応答と再開先は、必要な段階の編集状態に置く。返答用の `InputContext` から編集を復元しない。
- **離席と照合**　離席は入力先の変更、要照合は下線の継続を確かめる必要性を表す。同じ欄のクリックや取り消しの後にも照合が要る。同じ欄の重複有効化だけで要照合にはしない。再有効化だけで既存の要照合も解除しない。
- **未解決の変更**　`uncertain` は `recovering` に統合し、反映不明の理由と表の情報を失わない。許可発行前の離席で変換側だけが進めば初期化の義務を残す。移動先の初期化と重ねない。開始済みの操作は[旧結果の照合](#実行記録と古い結果)まで残す。
- **取り消し**　同じ確定への重複した要求を一つにまとめ、元の記録・仮表示・承認結果を一か所で引き継ぐ。承認前の仮表示を通常の下線として扱わない。準備と承認は別の要求としてそれぞれ一度だけ実行する。

### 出来事と更新責任

| 出来事 | 対象と処理 |
| --- | --- |
| キー押下・修飾キーの変化・モード切替・アプリからの確定要求 | 通知の種類を保って渡す。打鍵は受理またはアプリへの返却を一度だけ記録する。初期化の終了だけで元の打鍵を処理済みにしない |
| クリック・カーソル更新・照会結果 | 位置変更で古くなった根拠から許可を出さない。照会結果を適用する前にも現在の対象を照合する |
| 有効化・再通知・無効化・別欄への交代・復帰 | 同一欄への再通知と離席を区別。旧許可と表示を失効させても開始済みの結果は元の編集に結び付ける。別欄へ書かない |
| 保護の開始・解除 | 読み取り権限を再確認し周辺文を破棄。アプリが変更したと判明した表記を保護開始後に古い表記で上書きしない |
| 設定変更・通信の応答・失敗・復元失敗 | 送信済みの結果は受信してから適用可否を判断する。設定の反映は応答受理の途中に挟まない |
| 書き込みの許可・結果・取り消しの承認 | 編集番号と要求番号または書き込み順を照合。実行済みの事実と次の適用権限を分ける |
| 候補操作・再描画・補正予約・期限通知・ツール結果 | 表示番号と編集を照合。未送信の補正照会は同じ編集に限り元の期限で再開し、開始済みなら繰り返さない |

### 第3回の追加判断 A〜E

- **A　応答と設定**　要求の結果を必ず状態機械に届け、古い結果は元の編集の後始末に限る。送信から応答受理までに設定・キーボードの再設定を呼ばない。設定取得は有効化の準備と統合版の設定変更通知に対応する処理で行う。
- **B　修飾キー**　単なる修飾キー変化では取り消し対象や連打記録を消さない。単独キーに割り当てられた操作は既存のキーマップに従う。
- **C　取り消し対象**　下表で管理し、複数の処理が独立して消せる記録を置かない。
- **D　表示**　表示すべき候補がなくなったら、直前の一覧番号を指定して非表示を要求する。旧一覧の後始末で新しい一覧を閉じない。再描画だけで本文・選択・学習を変えない。
  表示と非表示の指示、変換側への要求は、属する編集の番号（なければ nil）を持つ。描画の橋渡しは、アプリが知らせた縦書き・横書きをその編集の間だけ保ち、違う編集や nil では引き継がない（[#259](https://github.com/nissy/Titiq/issues/259)）。位置の照会に一時的に失敗したときは、表示中に限り直前の行の位置で出し続け、語の範囲・ルビ・補正の位置は持ち越さない（[#260](https://github.com/nissy/Titiq/issues/260)）。判断は [RendererLayout](../src/mac/swift_input/RendererLayout.h) の純粋な関数に置き、IMK への照会だけを橋渡しに残す。
- **E　試験**　[模擬本文と模擬セッション](#4-操作の履歴と本文モデル)を独立させてから製品側を置き換える。

| 取り消しに関わる出来事 | 記録の扱い |
| --- | --- |
| 取り消し可能な確定の反映を確認 | 入力なしの関連値として確定番号・本文・範囲を保持 |
| 取り消しの要求・仮表示・承認 | 元の記録を要求とともに引き渡す。仮表示の受理から承認まで同じ記録を一つだけ持つ |
| クリック、欄の離脱・交代、保護開始、新しい編集、アプリに返した通常のキー押下、文脈の初期化 | 旧対象を新たな取り消しに使えなくする。開始済みの処理で必要な情報は照合と後始末に限る |
| 修飾キー変化だけ、表示更新だけ | 取り消し可否を変えない |

### 編集の所有者

| 持ち主 | 持つもの | 作成・更新・失効 |
| --- | --- | --- |
| [Executor](../src/mac/swift_input/Executor.swift) の `client` と、[InputDriver](../src/mac/swift_input/InputDriver.swift) の `fields` | 現在の相手への弱い参照（InputDriver が有効化で設定）と、入力先ごとの `FieldID` | 有効化時に入力先を識別し、解放された欄の記録を整理。同じ相手だけでは同じ編集と認めない |
| [Ownership](../src/mac/swift_input/Ownership.swift) の `active` と `serial` | 受け口間で共有する現在の進行役への弱い参照と採番用の値 | MainActor 上で管理。交代時は旧表示を止め、途中で別の有効化が成立したらそちらを優先。遅れた無効化で別の受け口を解除しない |
| [FieldSession](../src/mac/swift_input/FieldSession.swift) の `hold`（`Core.owner` と `active` はここから導く） | 受け口に結び付く欄と、現在有効かどうか。未所有・離脱済み・有効の 3 状態で、所有者のない有効は表せない（#360） | 操作の種類に応じて元の入力先と有効化番号を再照合する |
| `ExecutionLedger` | [旧操作の完了待ち](#実行記録と古い結果)。結果の種類と照合に必要な番号、元の打鍵への返答、開始と再入制限の情報、単語登録の選択の有無（#261）。本文は持たない | 失効後も開始済みの操作の後始末まで残す。終了後に届く重複結果から操作を再生成しない |
| [Core](../src/mac/swift_input/InputState.swift) の `state` と FieldSession の `interrupted` | 現在の欄の編集段階と、欄別に退避した下線 | [引き渡しの条件](#swift-内で置き換えた処理)に従う。離席で旧許可と実行中のタイマーは失効する |
| `Mark` | 編集・変更番号、表示した文字と照合情報。保護中は周辺文を取得しない | 中断時に必要な IME 自身の表示文字と照合情報は[復旧用の記録](#復旧時の下線と新規入力)に限り、解消・置換・対象消滅で破棄。履歴や診断には転用しない |
| [Token](../src/mac/swift_input/Contracts.swift) | 受け口・欄・有効化・操作番号、対象があれば編集と版。通信の要求番号は `Request.id` | 操作ごとに返答と後始末を分け、返答後の打鍵は破棄。開始済みの処理は完了まで識別を維持 |
| `Permit` | 操作の Token、照合した対象範囲・保護区分・書き込み順 | 本文を書く唯一の部品 `HostAdapter` が呼び出しの直前に一度で消費。呼び出しが戻ったことを Core に知らせる。新編集や保護変更で旧許可は無効 |
| `Core.mode` と [MozcBridge.mm](../src/mac/swift_input/MozcBridge.mm) の `client_` | モードは編集側、既存の `Client` は `MozcLink` の橋渡し側。セッション ID と再生履歴は Client 内部に一組 | 受け口と同じ寿命。欄ごとに接続を保存しない。通信失敗ごとに作り直さない |
| C++ の `Session` と変換器 | 読み、文節、手選択、変換、補正の期限・採否、確定と学習の対応 | [既存の責任分担](titiq_architecture.md#現行の入口と変更目標)を維持。Swift は反映に必要な出力だけを受ける |

**欄の往復**　[欄の交代と再開](#欄の交代と再開)を参照。別の受け口に切り替わるときは旧表示を止め、Client を受け渡さない。
同じ受け口を使い回す場合も、離れるだけで確定要求を作らない。以前のクリックや書き込み許可を復活させず、アプリから来た確定要求を独立して扱う。
[入力欄の往復](titiq_input.md#editing-across-input-fields-on-mac)と [#139 の再入例](https://github.com/nissy/Titiq/issues/139#issuecomment-7765016530)を参照。

## 表と実装の対応

行 ID は試験の開始条件。実行時に Swift が同じ変換状態を持つと、補正が進んだ瞬間に両者がずれる。
試験では操作列でその状態に入り、操作前の出力と必要に応じ C++ 試験側の観測で前提を確認する。

| 行 | 入るきっかけ | 実際に判断する場所と次の変化 |
| --- | --- | --- |
| DIRECT | 編集なしでオフを確認 | [Core.route](../src/mac/swift_input/KeyRouting.swift) が直入力時の委譲を判断。かなで有効化して A |
| A | 日本語で編集なし、最後の下線を終了 | Session の入力前。文字で B または C。確定と新しい下線が同居したら A を挟まない |
| A の派生 | `HALF_ASCII` で下線なし | OFF を要求。受け口の切替処理と変換側の成否を別に照合し、[モードの照合](#モードの照合)に従って次打を確認。日本語 A と同じ出力を仮定しない |
| B / C | オフ／オンで読みを入力 | Composer と Session。C から自動変換が表示されれば D。明示変換で E |
| D | 自動変換を表示 | Session のライブ表示。Space で現在の候補から E。保留表示と補正待ちを同一視しない |
| E | 通常の変換候補に入る | `CanContinueConversion` が入力継続を判断。[#55 の例外](titiq_swift_input.md#候補を選んでから文字を打つ場合)は E の文字だけ。候補を載せただけでは手選択にしない |
| F | 予測を実際に選ぶ | 予測を所有する変換器。Esc で選択前の入力へ。単に一覧が出た段階は B/C/D のまま |
| R / R_READY / RC | 選択再変換の原文、読み準備後、候補選択中 | Session が原文と読みを所有し、現在の段階で Space を解釈。RC → Esc は R_READY。再編集終了で通常設定へ |

復旧・失敗・再入は各行の実行中にも起こる。[回帰試験との対応](titiq_swift_input.md#復旧中の次の一打)で別に判定する。

| 列 | 入口からの受け渡し | 意味を決める場所 |
| --- | --- | --- |
| 文字 | 配列と修飾を含む `KeyEvent`。代表 a | Session の入力・継続と確定範囲。E/F/RC の差を Swift で推測しない |
| Space | `SPACE` | Session が変換、初回一覧、次候補を区別 |
| Return | `ENTER` | Session が返す未処理または確定。欄外の `SUBMIT` と起点を区別 |
| Delete | `BACKSPACE` | Session が読み・入力の削除、アプリへの返却を決める |
| Esc | `ESCAPE` | Session が取消、読み、予測前の入力、原文のどこへ戻るかを決める |
| 英数 | 直入力または編集中の半角英数要求 | `Core.route` が通常の英数押下で下線の有無を確認し、`switchMode` へ。連打成立時の原文確定とは区別する |
| かな | ひらがな要求 | [Core.switchMode](../src/mac/swift_input/Mode.swift) が必要なら ON、続いて入力種別を確認・変更 |

[委譲の境界](titiq_swift_input.md#キーを渡す境界)で OS 操作・Command・通知・表現不能を分ける。
それ以外は [KeyCodeMap](../src/mac/KeyCodeMap.mm) で表現し、同じ打鍵を複数の入口で処理しない。Tab、矢印、数字、修飾付きも同じ入口。
Mac 側が DIRECT のときは[統合版の直入力判定](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3167-L3184)を使う。
通常キーで変換側に送るのは `IsDirectModeCommand` に該当するものだけ。割り当てのない無修飾 JIS 円キーで設定が `BACKSLASH` なら、一度だけバックスラッシュを挿入して消費する。その他の通常キーはアプリへ返す。
Command 自体で事前確定しない。変換器の欠落をアプリ委譲の証拠にしない。

### モードの照合

- [統合版の切替](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L1378-L1432)と[キー表のモード規則](titiq_swift_input.md#下線をどう扱うか)を使う。入力種別の変更と変換を伴う打鍵は[補正中の操作表](titiq_swift_input.md#補正の確かめ中)で区別する。
  英数で OS が ABC に移るときは届いた確定要求・無効化を処理し、届かなかった打鍵を合成しない。[登録別の観測](titiq_swift_input_evidence.md#打鍵への一次応答)と下線中の製品試験を区別する。
- Mac の入力種別は `Core.mode`、進行中の要求先は `facts.modeTarget`、変換側の応答に含まれるモードは [Reply.currentMode](../src/mac/swift_input/Mode.swift) で区別する。更新条件は [Core.received と apply](../src/mac/swift_input/KeyRouting.swift) にある。OS 通知と打鍵が同じ切替を要求しても二重実行しない。打鍵の途中で確認のための `GET_STATUS` を追加しない。
  同じ編集で切替処理を完了した場合、通信失敗でも Mac の入力種別を更新し得る。次の打鍵の振り分けは統合版に合わせて Mac 側の値を使う。結果不明を変換側の成功と記録しない。
- [Session の OutputMode と GetStatus](../src/session/session.cc) では `status.activated=false` が直入力。有効なら `status.mode` を使い、`comeback_mode` は一時入力の戻り先とする。
  [下線なしで HALF_ASCII を受けた場合](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L2269-L2284)は DIRECT への切替を求める。統合版の `switchMode` が失敗を返した場合はその出力処理を打ち切る。Swift 版の `switchMode` は `Step` を返す。切替の中止と、通信が失敗しても手元の切替が完了した場合を区別する。

## 変換側との契約

[統合版の IMK 受け口](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L904-L946)ごとに一つの [C++ Client](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L495-L564) を持つ。
Client と [Mac IPC](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/ipc/mach_ipc.cc) は変更しない。Swift は公開操作を同期で呼び、変換要求の戻り値 `Bool` と `Output` を受け取る。
接続・再試行・履歴は Client が管理し、キーの意味と変換結果は [Session](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/session/session.cc) が決める。

[試作](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/swift_input_candidate/README.md#replacement-decision)で除外した接続と履歴再生を引き継ぐ。
[事前確認 (g)](titiq_swift_input_evidence.md#製品接続の前提)の XPC 実験は製品の接続先を発行する経路を持たない。
新規 XPC や二方式の自動切替は採用せず、従来 IPC で試作の署名確認まで実証したとは扱わない。

### 境界で渡す値

表は設計上必要な区別を示す。実際の値と型は [Contracts.swift](../src/mac/swift_input/Contracts.swift) と [Reply.swift](../src/mac/swift_input/Reply.swift) を参照する。Swift と Objective-C++ の間は不変の値と不透明な参照を使う。
SDK オブジェクト、C++ ポインタ、可変の protobuf は所有側から外へ貸し出さない。

| 値 | 必須の区別と契約 |
| --- | --- |
| `Event` | 有効化・無効化、打鍵、モード要求、アプリの確定要求、候補操作、原文の再編集、補正照会、各操作の結果。入力先と発生元を保持 |
| `Step` と `Effect` | [遷移結果](#状態機械と実行器)は単数。外部操作は照会、接続準備、変換要求、1回の書き込み、表示更新、予約のいずれか。結果は同じ操作番号の Event として戻す |
| `Observation` | 通常欄は値あり・範囲なし・取得不能・禁止を区別し、長さ0の選択を消さない。保護欄は下線範囲と保護・所有の事実だけを扱う。[明示的な再変換](#書き込みと復旧)に限った選択の受け渡しを通常の観測値に混ぜない |
| `Request` | 操作番号、要求番号、要求種別と内容、現在の設定・入力欄の能力・許された文脈。番号は Mac が各呼び出しを照合するために使う。Client 内部の試行には採番しない |
| `Reply` | 呼び出した場合の `Bool` と `Output`。エラーコード、セッション ID、消費の有無と値、モード、確定文字と ID、下線・文節・カーソル、削除範囲、候補の種類・行・選択、補正予約、私的入力、確定後の新規入力の区別。省略と空を保存。呼び出し前の中止には応答を作らない |
| `WritePlan` と `WriteOutcome` | 元の対象と期待した変化、次の1操作。結果は未実行・反映確認・対象変更・反映不明。呼び出し前後を区別し、確定済み部分と未実行の残りを分離 |
| `Disposition` | 元キーを返す `passThrough` と処理を終える `consumed` の2種類。返却対象のない通知には発行しない。呼び出し結果・本文への反映は別に扱う。本文、選択文字、打鍵列を診断へ出さない |

### 送信と応答

[既存のプロトコル](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/protocol/commands.proto)を使う。受け口は呼び出し前の中止と呼び出し後の失敗を区別し、
成功時もキーの消費、確定、アプリでの反映を別々に確認する。打鍵の処理中に `GET_STATUS` を追加しない。[モードの照合](#モードの照合)を参照。

**通常キーの事前照会**　[統合版の入口](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L3204-L3217)に合わせ、[表の前提](titiq_swift_input.md#接続と応答)を全て満たすときだけ `TEST_SEND_KEY` を呼ぶ。特に受け口に編集中の文字があるときは呼ばない。ライブ設定から照会の有無を推測しない。

[照会が失敗した場合や補正が無効の場合](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L7157-L7200)も、取得が許される通常の前文は使える。
[保護中](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L7202-L7224)は照会も前文取得も行わない。事前照会の消費値で打鍵の委譲を決めず、
[本送信](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3219-L3280)の前にも対象と保護を確かめる。選択再変換にはこの照会を使わない。

**応答の扱い**　[操作別の判断](titiq_swift_input.md#接続と応答)に従う。
候補操作は一覧番号・入力先・版・候補種別・ID・表記を照合し、選択の成否は Session が決める。
補正照会は[最初の Space の変換を進める](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/session/session.cc#L5643-L5683)ことがある。
[古い照会への応答](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/session/session.cc#L5401-L5407)で現在の編集や待ちを消さない。
候補操作や補正照会の結果から元の打鍵をアプリに返さない。

### 待機と送達の境界

**一打の中で同期呼び出しが戻るまで待ち、対象と応答を確認して返す。** Swift 独自の通信期限や待ち行列は設けない。
[Client の既定値](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L82-L96)は通常30秒、`DEBUG` 定義時100秒。
[Mac IPC](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/ipc/mach_ipc.cc#L261-L355)では検索後の送受信ごとに適用され、[起動待ち](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/server_launcher.cc#L96-L158)や復元もあり、一打全体は30秒を超え得る。
[補正の期限](titiq_swift_input.md#補正の確かめ中)は Session が管理する。通信の待ち時間とは分けて測る。
[実装後の確認](titiq_swift_input_evidence.md#未確認)では起動直後・通常・辞書読み込み直後・補正中・通信停止の5条件で、元キーの返答までの時間と次打を記録する。

[Client 内部の再試行](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L514-L564)を Swift は個別に観測できない。
`true` は最終応答の ID と成功コードの確認を表す。`false` から元の要求が未実行だったとは判断できない。
呼び出し回数から通信回数や実行回数を推定しない。

### 復元するもの

**Client は変換側の未確定入力を再構築し、Swift はアプリに残る下線と編集の所有者を確認する。**
[履歴の更新と再生](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L279-L414)はアプリへの反映確認を待たない。Swift に再生用の打鍵履歴を持たせない。
[再接続の比較条件](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/docs/titiq_input.md#reconnecting-during-input)と[既知の弱点](#統合版から引き継ぐ既知の弱点)を区別する。
[入力先が替わる場合](#欄の交代と再開)と、接続だけを失った場合を区別する。

[`RestoreFailed`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L310-L327) は、変換側の未確定分を見込んでいれば `RESTORE_FAILED`、なければ `SESSION_FAILURE` を出力に設定し、`false` を返す。
その際に[履歴と未確定分の記録を初期化](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client.cc#L416-L432)するため、同じ編集の失敗が次の呼び出しでも通知されるとは限らない。
**失敗した要求の種類に応じて、対象の編集が残っている場合の処理を決める。** 次の打鍵で同じ失敗を検出できることを前提にしない。

| 失敗を受けた呼び出し | 統合版での分岐と参照先 |
| --- | --- |
| 事前照会と通常キー | [事前照会](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3207-L3217)の失敗時は補正用の前文長を0として進む。通常キーの[最初の本送信](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3237-L3255)での `RESTORE_FAILED` は[復旧中の次の一打](titiq_swift_input.md#復旧中の次の一打)に従う |
| 編集中のコマンド | [候補操作やタイマーからの補正照会](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1962-L1990)の `RESTORE_FAILED` は元の下線の復旧を試みる。[再有効化時の補正照会](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2333-L2352)は失敗時に同じ編集が残っていれば中断する |
| 確定・モード切替 | [`SUBMIT`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2527-L2577)・[`OFF` と入力種別の変更](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1394-L1431)では編集中の文字があるときに `RESTORE_FAILED` を扱う。直入力からの `ON` の戻り値は使わない |
| 再変換・取り消し | [選択再変換](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1743-L1755)と[取り消しの準備](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2018-L2024)は失敗時に書き込まない。下線を付けた後の `UNDO` は[取り消し時の再照合](#確定部分確定取り消し)に従う |

## 書き込みと復旧

### コードレビュー後の移植契約

2026-12-16 の基本実装 `d37e791f9` の移植契約を[第3回の合意](#第3回コードレビューの合意と変更理由)と[第4回の終了条件](#書き込みの段階と残す情報)で更新。
[統合版の関数](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm)から呼び出し順、状態の寿命、中断後の振る舞いを調べ、[後から合意した変更](#範囲と基準版)を反映して照合する。
以下は移植要件。実装の到達点は[試験対応表](titiq_swift_port.md)で区別する。

- `composedString_` と `anchoredMark_` は編集中の下線の値に、`unwrittenPreedit_` は未反映の残りに、`interrupted` は元の欄の中断記録に対応する。同じ下線の状態を独立したフラグと段階に二重に持たない。`checkingMark_` は編集が待っている照会と対象から判定する。
- `activateServer` は所有者変更通知とリセットをアプリ照会より先に行う。`deactivateServer` は未送信の補正と送信後の中断を区別する。`detachCompositionFrom`、`requireCompositionAnchor`、`abandonInFlightSplit` は、許可を消費してアプリに渡した最新の下線を対象にする。反映済みとは決めつけず、再入で失効した外側から上書きしない。
- `interruptRecovery`、`finishInterruptedMark`、`ResolveComposition`、`ResolveProtectedMark`、`endProtectedMark`、`newTypingTarget` は、現在の本文・別位置・保護・未承認の取り消しを区別する。下線の取得不能を一律に「下線なし」に置換しない。送信中の保護変更だけで同じ編集の通常応答を捨てない。選択再変換の途中で保護が変わった場合は中止する。
- 部分確定と追加入力は [#211 後の条件](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)に従う。確定済みの先頭、未送信の残り、呼び出し済みで反映不明の書き込みを区別する。[前半直後の一度だけ使える根拠](../src/mac/swift_input/WritePlan.swift)（`Core.afterPrefix`）を次打に持ち越さない。再試行では元の位置・確定した文字・必要な文書長を[再照合](../src/mac/swift_input/EditProof.swift)（`verifyCommit`）し、先頭は再送しない。再変換・取り消しに部分確定用の制約を広げない。
- 編集が唯一の遷移先を決め、返答先は編集を進めない。

`Core` が「今の操作を続けられるか」を決め、`HostAdapter` が許された照合と一回ごとの書き込みを担う。
既存 Client の戻り値と出力、アプリでの反映は別々に判定する。

### Swift 内で置き換えた処理

**第2回の実装記録**　[変更前の Swift 版](https://github.com/nissy/Titiq/tree/d37e791f9/src/mac/swift_input)からの変更を記す。
第3回の変更では[編集の状態機械](#書き込みの段階と残す情報)が進行も保持する。以下の処理名は比較の手がかりであり、関数の構造をそのまま写す制約はない。

| 統合版の役割 | Swift で消した処理、または追加しなかった状態 | 残す処理と更新場所 |
| --- | --- | --- |
| `composedString_` | 割り込み時の `adoptInFlightMark` と、書き込みから戻った後に `written` が同じ下線を作り直す処理を削除 | [Core.issuePermit](../src/mac/swift_input/InputState.swift) が許可発行と同時に元の下線と依頼した変更を [`EditState.stage`](../src/mac/swift_input/EditState.swift) の `EditStage.writing` に保持（`EditState.issue`）。アプリへの反映結果と割り込みの有無から引き継ぐ内容を決める |
| `anchoredMark_`、`requireCompositionAnchor` | 開始位置や照合要否を持つ第2の記録を追加しない。[旧 EditProof](https://github.com/nissy/Titiq/blob/d37e791f9d57ec3da73ac72b77101af226d8ff68/src/mac/swift_input/EditProof.swift) の独自の `matches` と一律の `confirm` を削除 | `Mark.range`、`anchored` と必要な読み取り長を残す。[verify](../src/mac/swift_input/EditProof.swift) は通常欄の照合を [checkAnchoredMark](../src/mac/swift_input/Interrupted.swift) に委ねる。保護時は本文を読まない |
| `interrupted`、`detachCompositionFrom` | 現在の欄専用の中断フラグや表示文字列を別に追加しない | 元の欄に照合が必要な下線を結び付ける。復帰時に元の編集を識別し、保護と現在位置を再確認する |
| `finishInterruptedMark`、`ResolveComposition`、保護時の終了、別の挿入先の確認 | [旧 Recovery](https://github.com/nissy/Titiq/blob/d37e791f9d57ec3da73ac72b77101af226d8ff68/src/mac/swift_input/Recovery.swift) の `finishInterrupted`、`CheckPurpose.interrupted` と完全一致だけで確定・委譲を選ぶ分岐を削除 | [Core.finishInterruptedMark](../src/mac/swift_input/Recovery.swift) は照会を組み立てる。[HostAdapter.recover](../src/mac/swift_input/Interrupted.swift) 内の同名関数は通常欄の観測を解釈する。次の処理を選ぶのは `Core.recovered` だけ |
| `unwrittenPreedit_`、部分確定中の中断 | `Operation.split`、`PendingSplit`、`beforeRemainder` を削除 | 書き込み計画に後半を結び、前半を依頼するときに元の挿入先を記録。前半は再送しない |
| 取り消しの承認 | 確定履歴の写しを削除 | 下線受理後は取り消し承認待ちとして、同欄の再有効化後も結果を受け取る |
| `checkingMark_` | 照合中フラグを追加しない | 編集が待つ照会の種類と対象から再入時の扱いを判定する |

編集は打鍵への返答後も未解決の事実を保持する。`Step` が外部操作を一つ返し、[HostAdapter.apply](../src/mac/swift_input/HostAdapter.swift) が書き込み直前に許可を受け、[write](../src/mac/swift_input/HostAdapter.swift) で一度だけ消費する。
照合に使う要求時点の値は、その操作だけの比較材料とする。戻ったときに古い編集全体を復元しない。表示から本文の確定・学習を呼び出さない。

**要再確認**　上の表は置き換えた箇所を示す。割り込み時の同等性を証明するものではない。特に、欄を離れる時の照合要否、取り消しを変換側が受理する前の下線、部分確定の途中での再有効化は[統合版の試験](titiq_swift_port.md)と対照する。候補の識別番号は表示要求・実際の表示・クリック受信の三者で失効順を確認する。

### 欄の交代と再開

- **通常の離席**　[候補を隠してタイマーを止める](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1051-L1089)。旧欄への追加の書き込みを止める。離席だけで `RESET_CONTEXT` は送らず、元の下線に属する未送信の補正照会は残せる。
- **未完了の処理がある離席**　[開始済みの要求と未反映分](../src/mac/swift_input/InputState.swift)（`EditStage.needsResetOnDeparture`）から、変換側を切り離す必要を判断する。切り離しが必要で、分割を伴わない書き込みの許可がまだ出ていない場合は `awaitingReset` に移り、[次回の有効化時に準備より先に初期化する](../src/mac/swift_input/InputState.swift)（`Core.activate`）。[許可前の中断と反映後の離席](../src/mac/swift_input/tests/WriteBoundaryTests.swift)（`activationRestoresOnlyThePageForTheVisibleMark`）で、復帰後の候補、次打、確定した本文を比較する。
- **同じ欄に戻る**　[元の下線・選択・本文を照合してから予約を引き取る](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2333-L2352)。照合中の再有効化で失わず、送信後の中断では繰り返さない。復帰時に保護中なら[本文を読まず旧変換と照会を打ち切り](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1186-L1220)、下線は[復旧](#復旧時の下線と新規入力)に回す。
- **同じコントローラーで欄を交代**　[統合版の交代処理](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L967-L1025)に従い、旧下線を切り離す。`NotifyInputOwnerChanged` の後に所有者を再確認して `RESET_CONTEXT` を要求する。新しい入力先の設定を初打前に反映する。A→B→A でも A の旧補正は再開しない。[両モードの照会回数と次打](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L2095-L2187)で同じ欄への復帰と区別する。
  [リセット](https://github.com/nissy/Titiq/blob/1c4a350f6/src/client/client.cc#L495-L518)では Client が接続準備より先に復元用の履歴を初期化する。[リセット失敗後の次打](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4574-L4619)も照合する。

### 保護中の読み取り

[前文の照会中と送信直前](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3192-L3262)に保護を確かめる。途中で保護を検出した通常キーは前文を捨て、同じ編集なら再試行も含めて `PASSWORD` で送る。送信後の保護開始では同じ編集への応答を残す。
[開始時から保護中の明示的な選択再変換](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1693-L1755)だけは選択部分の取得と反映前の再照合を許す。周辺文は付けず、読み取り中の保護変更は[両方向とも中止](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L4742-L4753)する。

Swift は保護中も復旧に必要な[中断記録](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1757-L1767)に限り、入力先に結び付けて開始位置・IME が表示した文字・元の範囲の照合情報を残す。
この記録のためにアプリの本文や選択を取得しない。[Client の打鍵の保持・再送](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/client/client_test.cc#L1840-L1868)と[学習の保存制限](titiq_input.md#when-an-input-source-says-not-to-save)は別に検査する。

### 反映中の再入

`Core` は外側と内側の操作を区別し、[キーの入口](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3000-L3064)と同じ順で判定する。無効な入力先からの打鍵はアプリへ返す。有効な欄では次の順に扱う。

1. **挿入中・部分確定中**　同じ編集の `insertText` 中、または部分確定の対象照合から[後半の下線更新](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2121-L2175)まで、別の変換要求を重ねない。新しいキー押下は旧編集への追加の書き込みを止め、`RESET_CONTEXT` を呼んでアプリへ返す。部分確定中はこの判定が下線照合中の判定に優先する。旧編集を打ち切ったあとも、外側の呼び出しが戻るまでは新しい操作を始めない（`ExecutionLedger.blocks`、[#371](https://github.com/nissy/Titiq/issues/371)）。封鎖は同じ controller と field で判断し、同じ欄を有効にし直しても続く。封鎖中の入力は `Core.begin` が状態を変える前に答える。キーとクリックは文脈を進め、キーはアプリへ返す。確定は取り消しの失効だけを行う。モード・再変換・辞書ツールの結果・候補の操作・補正の時刻は何もしない。単語登録は入力先を読まずに空の画面を開く。封鎖を作る退避は補正の予約を失効させ、立て直しの下線を残すときは候補も失効させる。操作の途中のクリックで失効した一覧は、次の操作を待たずにそのクリックで閉じる（封鎖の有無によらない）。
2. **未反映分があり、同じ編集の下線を照合中**　1 に当たらず、モード切替キー・変換側で表現できるキー・キー押下のいずれかなら、[`checkingMark_ == editRevision_`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3059-L3063)で処理済みを返す。下線照合全般に広げない。
3. **通常の下線更新**　[`setMarkedText` 中](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2508-L2522)という理由で打鍵を一律に止めない。新しい編集が始まれば、[外側の復帰時の照合](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2255-L2263)で古い続きだけを止める。

内側の委譲・消費で外側の返答を変えない。例えば[変換側で消費済みの外側の打鍵](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3264-L3280)は、反映中の再入後も処理済みとして一度返す。[部分確定の再入試験](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L4107-L4223)も参照。

### 確定・部分確定・取り消し

選択再変換は統合版 `invokeReconvert` に従い、確定文字と未確定文字が両方空の応答で選択を消さない。選択を移動した後の最初の入力まで確認する。

**アプリからの確定要求**　無効化で以前の操作の許可は失効する。その後の [`commitComposition:`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2549-L2577) は独立した要求として、[元の入力先との結び付き](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1309-L1327)が続く場合にその編集の確定だけを新たに許可できる。
通常の打鍵や補正のための有効化は復活しない。挿入の呼び出し中・部分確定中・未反映分ありなら受けず、中断した下線の復旧には再有効化が要る。確定の書き込みの呼び出しの前と戻った後なら、確定は続け、世代を進めて取り消しの対象から外す。
通知に発生時の編集番号はない。同じ送信元で編集が入れ替わった後に届いた古い通知は、受信時に発行する番号だけでは識別できない。
表示文字を使う条件は [`SUBMIT`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2527-L2577) と [`OFF`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1394-L1405) で異なる。後者の成功時に確定結果がなければ取消を許す。

**部分確定**　[#174 の表](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)に従い、後半は元の挿入先を再照合して別の許可で書く。
[最初から保護中](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L4225-L4271)で挿入先を記録できなければ残りの文字を持ち越さない。[前半の直後に保護開始](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller_test.mm#L3670-L3765)なら本文と選択の照会、後半の書き込みを止める。対象が既知なら同じ編集で未実行分だけを保ち、保護解除後も元の位置で照合できたときだけ再開する。

**確定取り消し**　[同じ確定 ID で準備と実行を分ける](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2002-L2084)。`PREPARE_UNDO` の範囲と確定語を再照合し、下線を付けて[受理を判定](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L662-L724)した場合だけ `UNDO` を呼ぶ。失敗時にその場で処理できない下線は入力先別の中断記録に移す。
`UNDO` の応答は、削除範囲が確定語と一致し、復元した読みが仮表示の下線と同じ場合だけ受け入れる。承認の材料は仮表示の下線が持つ原文だけにする。読みが違えば書き込みを増やさず、下線を復旧に残して `RESET_CONTEXT` を呼ぶ。見えていない語を Enter で確定させない（[#339](https://github.com/nissy/Titiq/issues/339)、[undoReplyMustReadAsTheShownMark](../src/mac/swift_input/tests/UndoSafetyTests.swift)）。

### 復旧時の下線と新規入力

**既存の本文保護試験との境界**　クリック後などに元の下線の照合が失敗し、同じ打鍵の処理中に現在の本文も別の挿入先も確認できない場合は、その打鍵による置換を止める。変更後の「東京」が Return によって消える反例を [rejectedProofOfChangedMarkStopsTheOldRequest](../src/mac/swift_input/tests/CoreTests.swift) で保持する。統合版の同一欄への返却と差があるため、実アプリで次の打鍵まで要確認。すでに中断中の新しい打鍵と区別する。

`Recovery` は[復元失敗の直後](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1931-L1959)と[中断後の再照合](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1879-L1926)を区別する。前者では[本文を読めなくても表示文字を使う場合](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L566-L632)があり、後者の通常欄では本文の照合が必要になる。
保護中は下線範囲だけを調べ、[表示文字で終える処理](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L500-L506)と、中断記録に `AnchoredMark` がある場合の[末尾に空文字を挿入する処理](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1820-L1844)を分ける。

[手元で下線を終える操作](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1804-L1818)自体は追加の通信を伴わない。[残りの破棄](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1686-L1691)や[旧編集の打ち切り](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1769-L1793)では `RESET_CONTEXT` を呼ぶ。
[別位置への入力](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L1846-L1875)や[文字の再試行](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3237-L3255)を含む打鍵の扱いは[復旧の回帰試験](titiq_swift_input.md#復旧中の次の一打)、保証できない点は[既知の弱点](#統合版から引き継ぐ既知の弱点)を参照。

## 移すものと書き直すもの

下表の試作ファイルは [比較用の版](https://github.com/nissy/Titiq/tree/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac)にある。
初回実装時の移植方針を記録した表。「残す」は判断と検査例の継承を指す。試作のソース一式を移す手順は採用しなかった。

| 出典 | 引き継ぐ | 書き直す、または製品に入れない |
| --- | --- | --- |
| 統合版 `main.mm`、`mozc_imk_input_controller.mm`、`mozc_imk_input_controller_test.mm` | IMKServer の寿命、欄の往復、範囲照合、下線終了、部分確定、取り消しの成立条件と反例 | 初期化、通知、状態管理、反映を分割。旧クラスを Swift から呼び出さない |
| `KeyCodeMap.h/mm`、`Session`、`client.cc/h`、`mach_ipc.cc` | キー変換、操作の解釈、既存 IPC、未確定分の復元とプライバシー規則 | 統合版の Client・IPC は変更せず、Swift 境界の要求と返答だけを変換する。試作の通信方式は使わない |
| [直入力・円キー](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3167-L3184)と[下線なしの半角英数](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2274-L2280) | 初回。既存の直接入力用の割り当てと円キー設定、空の半角英数からの復帰 | キー変換とモード確認を分け、同じ文字を二度渡さない |
| [英数・かな連打](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L3124-L3149) | 初回に入口を接続。英数2回の `COMMIT_RAW_TEXT`、かな2回の再編集・取り消し・文字種変更 | 物理キーの単打と連打を分け、成立した組の2打目を再利用しない |
| [`output.url`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2109-L2113) と [`launch_tool_mode`](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2287-L2303) | 初回。リンク、設定、辞書、単語登録の起動 | 既存の起動条件・選択の保護を維持。再描画や古い応答で再起動しない（例外は引退した単語登録の空起動1回だけ、#261）。単語登録の要求はいつでも開き、今の欄を読めないときは空で開く（#269）。初回の未接続分も配布切替前に照合する |
| `Lifecycle.swift`、`Port.swift` | 一か所で状態を進め、操作番号付きで結果を戻す | 前回失敗後の英字限定や待機中の委譲、巨大な任意メソッド群と試験入口を廃止 |
| `EditProof.swift`、`SelectionStart.swift`、`SelectionEdit.swift` | 読み取り許可、元の範囲と原文、操作の前後照合 | 不一致時に記録を捨てる処理を復旧に置き換える |
| `CandidatePresentation.swift`、`ModeTransition.swift` | 一覧の識別と更新、切替の要求と確認を区別 | 一覧の有無によるキー判断、切替前のモード消去を持ち込まない |
| `ControllerSDK.h`、`Info.plist`、`Controller.h/mm`、`ControllerSDKInternal.h`、`ControllerPort.mm`、`main.cc` | 通知型と登録情報の対応、生成・有効化の順序 | 製品起動から Swift へ結ぶ入口を新設。確定要求も必須にする |
| `WireFacts.h/mm`、`PreparedSessionEval.*`、`prepared_reply_validation.h` | 省略と値、呼び出し前の中止と呼び出し失敗の区別 | 英小文字と Enter の限定検査を持ち込まず、要求ごとの応答検査を共通化 |
| `ProductPort.*`、`MacPeer*`、`admitted_peer.*`、`closed_xpc/`、`SingleWire.*`、`Unix*` | 失敗の試験条件だけを参照 | 製品にリンクせず、別の起動・IPC・固定操作を増やさない |
| `Trial.mm`、`IMKProbe.mm`、`OffscreenSdkHost.inc`、`MachPeerPreflight.cc`、`CocoaBindingMain.mm`、`LiveEditor.mm`、`extract.py` | 再入・無効化などのシナリオ | 試験ターゲット内に限定し製品にはリンクしない。製品にテスト用選択・通信先の注入を公開しない |

## テストの組み立て

以下は検査の設計。実施範囲と結果は[移植一覧](titiq_swift_port.md)で確認する。[統合版の試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm)の操作順と期待値を比較元にし、本文の保護は別に判定する。共有できる模型を共用し、旧受け口固有の注入やサブクラスに依存する試験は名前と条件を対応させて移す。製品の入口には試験機能を足さない。キーの意味は状態表で網羅する。模擬応答を使う MatrixReplay だけで製品経路の合格としない。
模型は実際の本文、報告値、書き込み結果、割り込みの時点と種類、入力先 A/B を独立に指定できるようにし、次打・Return 後の結果を含めて集計する。模型は製品の Executor と HostAdapter を通し、書き込み結果は偽の欄の答え方（反映しない、編集の呼び出しが例外を出す、呼び出し中に欄が替わる）で作る。結果の値を直接差し替える道は持たない（[#316](https://github.com/nissy/Titiq/issues/316)）。
[実アプリで再検証する4操作](titiq_swift_input.md#再検証が必要な実アプリの操作)と[第7回に TextEdit で保存まで確認した4操作](titiq_swift_port.md#第7回レビュー後の検査211)は一部が異なる。実測した操作順・設定・アプリの範囲で判定する。

キーの期待値、内部の遷移、過去の反例、生成した操作列を別々に集計する。
全検査で操作順と発生回数を照合し、単体で試した範囲と実アプリで確認した範囲を区別する。

### 1 表の全マス

1. 試験ターゲットの生成処理が[状態表](titiq_swift_input.md#状態とキー)の列名と順序を検査し、全11行のうち「両方」の6行をオンとオフに展開する。
   17条件 × 7列 = **119件**。`(行ID, ライブ設定, 列名)` を一意のキーとして JSON に出力する。
   生成物はビルド出力だけに置く。製品に表を読ませず、同じ期待値を別ファイルで再管理しない。
2. 1件に `id / live / key / expectedAction / setup / variants / evidenceStatus` を持たせる。
   表の語ごとに検査する差分を定義し、準備データには疑似本文、選択、設定、事前操作、必要な候補と時刻を置く。
   入力列の最後に前提が成立したことを確かめる。製品が実際に返した値を正解に転記しない。
3. 119件は通常時の意味だけを検査する。従来の復旧行の14件を[独立の回帰検査](titiq_swift_input.md#復旧中の次の一打)へ移し、読み準備後の R_READY の14件を独立させた。旧 ID を新 ID の合格実績に流用しない。
   故障を起こす検査では通常行の ID に試験名・割り込みの時点・条件を追加し、正常時とは別に集計する。事前照会が起動しない条件で架空の照会失敗を注入しない。
   B の最初の一覧設定、補正の有無・進行中・期限到達・遅着、起動直後、部分確定の残り、本文取得不能を区別する。
   英数は日本語のみ登録／英字も登録、IME に届く／ABC へ移る、下線あり／なし、空の半角英数からの OFF 成否を区別する。登録だけから通知順を推定しない。
   R は原文からの Space、R_READY は RC → Esc 後の Space・Esc・追加入力を両設定で比較し、元の選択範囲と前文が保たれることを検査する。
   DIRECT は割り当て・修飾・円キー設定を変え、空の半角英数、一時英数と復帰、切り替え拒否の次打も区別する。
4. 例として `E / オフ / 文字` は「きょうは」→ Space → 候補を選択 → i。前半を一度確定し後半だけ下線。
   オンは確定0回で選択と文節を維持する。本文、下線の開始・長さ、選択、モード、候補の行とページ、
   送信・委譲・確定・学習回数、次の打鍵を照合する。文字列だけ一致しても合格にしない。
5. 欠落、重複、未知語、準備失敗、実行0件は失敗。F・RC の文字と半角英数切替後の次打も初回に含め、統合版の同条件での振る舞いを比較基準にする。
   表の案と比較結果が異なれば理由を確かめて表に戻す。未実行・確認待ち・回数の観測不能を合格に数えない。

**初期設計時の調査（2026-12-16）**　[既存の Swift 試験](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/mac/WordRegisterInitialTest.swift#L1-L9)は XCTest を使用し、この受け口で初めて Swift Testing を使う計画。
[rules_swift 3.5.0](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/src/MODULE.bazel#L100) の `swift_test` には、
[ライブラリを読み込み XCTest と Swift Testing を実行する経路](https://github.com/bazelbuild/rules_swift/blob/d23fdf08525f28fadeec51ac1fe1691ea9c3cdc4/tools/test_discoverer/TestDiscoverer.swift#L120-L148)がある。
[tools/check.zsh の bazel test 段](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/tools/check.zsh#L449-L453)は
[`manual`・`nomac` を除く対象](https://github.com/nissy/Titiq/blob/368810600223eadb7c37a27c0c71702b3cc9f6cc/tools/check.zsh#L163-L195)から通常は変更の影響を受けるものを選び、`--all` で全対象を選ぶ。

**現行の試験**　[試験ターゲット](../src/mac/swift_input/BUILD.bazel)では `generate_matrix` が表を読み、`input_contract_test` が Swift Testing で[表の検査](../src/mac/swift_input/tests/MatrixCases.swift)と[模擬応答による再生](../src/mac/swift_input/tests/MatrixReplayTests.swift)を行う。両方で同じ119通りを使う。

**一括検証で確認すること**　[SwiftTestingRunner](https://github.com/bazelbuild/rules_swift/blob/d23fdf08525f28fadeec51ac1fe1691ea9c3cdc4/tools/test_observer/SwiftTestingRunner.swift#L51-L59)は実行入口が見つからない場合にそのまま戻る。
ほかの試験だけが成功した場合を見逃さないよう、対象の選択、検出、実行結果を分け、表の119件の識別子と一件ずつ照合する。
対象が選ばれても Swift Testing の試験が検出されない場合は、その結果を未検出として残し、同じ生成データと検査処理を XCTest の一つのテスト内で順に実行する。
最初の不一致で打ち切らず、失敗した行 ID・ライブ設定・キーを全件報告する。XCTest の「1件成功」だけでは表の合格にしない。通常の検査失敗は代替に切り替える理由にしない。

### 2 編集状態と出来事の全組み合わせ

[編集の各段階](#書き込みの段階と残す情報) × 出来事の種類を代表値で列挙する。遷移先、発行した操作と終了理由を検査する。
到達不能な組み合わせは除外理由を個別に記す。拒否可能な入力は除外せず、無作用や後始末を確かめる。
別欄に移った既知の完了と、対応する操作のない完了を対にする。重複要求の発行、打鍵の `idle` 終了、種類の違う結果の採用は失敗とする。
関連値には一致・不一致、古い世代、別の欄、保護の切替、書き込み前後、期限の前後を含める。
同じ状態へ異なる操作順で到達し、同じ条件で次打の役割を比較する。全組み合わせの列挙だけで任意の値や実行順まで検査したとは扱わない。

### 3 統合版の再発防止

- [統合版の Mac 回帰試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm)と[再接続試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/session/client_reconnect_test.cc)を元の試験名でたどれるように移す。入力列、途中の変更、アプリの処理、確認値をひと組にする。未移植・対象外とその理由も残す。
  [前半挿入中の試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4107-L4150)では内側の i をアプリへ返し、リセットは1回。外側は出力を直接与えている。Swift では実際の打鍵から入る対の試験で、外側は処理済み、内側は委譲と各1回の返答も検査する。
  後半の下線反映中、通常の下線更新中、照合中にも割り込ませ、既存の確認値と再入前後の実行記録を照合する。
  `FailedReplayFinishesTheMarkOnceBeforeOtherActions` では中断後の新しい英数による OFF が一度だけ届くことを確認する。
  `ReconvertDoesNotReadTextUnderSecureInput` で一度の取得を確認するのは再変換結果がない条件。成功時は選択文字の再照合、途中での保護変更時は旧操作の中止を調べる。
  `KeyContextKeepsTheReplyWhenProtectionChangesDuringSend` で送信後の応答の扱いも検査する。
  `TestSendKeyCancelKeyIsReadOnlyUntilSendKey`、`ZenzCheckStateByOperationTable`、`ZenzCheckWaitEndsAtItsLimit` は
  [Session 試験](../src/session/session_test.cc)の比較基準に残す。
- 単体では AppKit に依存しない遷移を試す。同じケースを製品の進行役・キー変換・応答判定・SDK 操作と組み、
  外側の IMK クライアント、時計、IPC の相手だけを交換する。正常系は実際の `SessionHandler` に通し、失敗は境界で起こす。
  モード、選択、候補、確定の実装は必須。テストだけで成功する省略可能なメソッドを作らない。
- 本文や学習の検査には疑似データと一時プロファイルを使う。学習は試験側の記録先と同じ確定 ID で観測する。
  試験用のホスト・時刻・通信障害・学習観測は `testonly` ターゲットに限定する。配布対象の依存関係に試験用の起動口や固定応答が入れば不合格。
- C++ 側で実際の Client と起動・再試行の判断を通す。起動待ち、履歴再生途中の失敗、解釈前の拒否、送信後の切断を分け、初回送達、受理回数、内部再送、破棄時の追加要求を検査する。
  通常欄で「kyou」の先頭だけ600 ms遅れる条件を含め、打鍵の欠落・英字混入・重複、待ち時間、復帰後の次打を確認する。
  保護中の未確定入力と通常欄での非公開指定を分け、Swift の記録、Client の再生、永続学習、診断出力を別に数える。
- 起動前、事前照会中、送信後の故障を試験相手で作る。Swift が見る戻り値が同じでも、相手側の受理と再実行の有無を別に照合する。
  打鍵なしの補正照会中の停止・再生、A→B→A、RESET_CONTEXT 失敗の直後の次打も含める。旧変換の復活や補正失敗だけで起きる確定を検出する。
  アプリの確定要求は呼び出し失敗・確定結果なし・書き込み開始後の再入を分け、下線の終了、追加学習と再送の有無を調べる。

### 4 操作の履歴と本文モデル

試験用の `FakeDocument` は欄ごとの本文を UTF-16 列として保持し、下線・選択とともに実際の内容と IME への報告を別にする。製品の照合関数を流用しない。
`FakeSession` はモード・読み・確定履歴・取り消し・初期化・要求の実行順を独立に記録する。モードは初期条件と受け取った要求・実行結果から更新し、`Core.mode` を参照しない。切替失敗で両者が食い違う例も調べる。変換アルゴリズムを複製しない。台本で外部応答を指定した場合はその仮定を残す。変換側の更新、本文への反映、実際の返答を別々に数え、片側だけが進んだ場合を検出する。
生成列では外部呼び出しの前・中・後、同じ欄の再有効化と別欄往復、取り消しの準備・承認・失敗、保護変更、修飾キー、候補・補正の遅延、通信と初期化の失敗を組み合わせる。
[CodeMirror の編集試験](https://github.com/codemirror/view/blob/fbff59ba004d80d8c914f64c42586387b08706ac/test/webtest-composition.ts#L6-L53)も参考に、
次の性質をアプリ名に依存せず切り替え、組み合わせる。

- 置換範囲を無視する、一打の最後の下線更新だけを反映する、下線の開始を末尾として報告する。
- 本文や範囲を取得できない、同じ長さの別の語に変える、終了後も古い下線範囲を返す。
- 書き込み直後に選択を移す、通知中に欄を移る、読み取り中に保護を有効にする。

必須の組み合わせは、①同じ長さの「東京」に変更後、本文のみ取得不能、②位置指定への対応を表明しながら実際は無視、
③範囲と文字が一致したまま実際の下線だけ終了、の三つ。試験側だけが知る実態を製品の許可判定に渡さない。
アプリが委譲されたキーを処理するところまで模擬し、次の打鍵を含めて本文と下線を確かめる。

試験用の通信相手には遅延、返信欠落、切断を発生させる。独立した簡単な参照モデルに、許可された変更とアプリ自身が加えた変更を適用する。
変換の正解は入力表と既存の試験を使い、参照モデルに変換処理を複製しない。各操作でセッションや予約を作り直さず、
送信・照会・許可・書き込み・委譲・表示・学習・終了の順序と回数を同じ時系列で確認する。

| 検査する性質 | 検査内容 |
| --- | --- |
| 操作の終了 | 一打の最終返答は必ず1回。安全にアプリへ返すべき打鍵は必ず返す。Swift の呼び出し、相手の受理、本文の作用、アプリへの委譲を個別に数える |
| 入力の再開 | 通信と対象欄の照合が回復したら、復旧判定が有限回で終わる。試験では回復後の最初の有効な入力と続く入力まで通常行の本文・選択・下線・返却先を照合する。再開せず終了だけを返し続けた場合は失敗 |
| 確定と反映 | 同じ確定の反映は高々1回、成功すべき確定は1回。確定後の新しい下線には別の許可が必要 |
| 本文の保護 | 許可なし、別の欄、失効後の追加書き込みは0回。許可範囲外の本文は保ち、アプリの変更を古い表記に戻さない |
| 保護中の操作 | 開始時からの保護と明示選択が揃う再変換だけ選択部分の取得・再照合を許す。周辺文取得、Swift の打鍵履歴、永続学習は0件。送信中の保護切替と Client の再生を別集計し、未達を隠さない |

統合版と同じ動きか、上記の性質を満たすかを二つの結果として残す。統合版でも失敗する例を期待値の緩和や除外で合格にしない。

通常は乱数の種を固定して両モードで短い操作列を試す。**長時間の生成試験はユーザーの依頼時だけ**行う。
失敗時は生成器の版、種、疑似イベント列を残し、前提と失敗を保ったまま短くして固定の回帰試験に加える。実入力や保護欄の内容は記録しない。

### 検査の順序

①の基本実装では、置き換え途中の検査を単体試験に限り、[組み立て順](#ファイルと組み立て順)に沿って一括検証と独立レビューに進める計画だった。
②③では[操作ごとの手順](#基本の仕上げから配布切替まで)に従う。開発用・最適化ビルド、実接続、仮想 Mac と実アプリ、両設定の再発防止試験で初回失敗・再実行・中断を分ける。
失敗は表の前提か設計のどこに反したかを先に特定し、必要な訂正と反例を加えてから実装を直す。

## 過去の失敗と、この設計でどう防ぐか

「試作」は2026-12-16 に共有した [`eeaede294` の6点の静的評価](https://github.com/nissy/Titiq/tree/eeaede294f7d8a799adcaef559fa7308782852f0/src/mac)。
実機で起きたと認定するものではない。「相談」は同日のユーザー・Claude・Codex のやり取り。右端は今後の検査で、合格実績ではない。

| 過去の問題・出典 | 防ぐ部品・約束 | 再発を見つける検査 |
| --- | --- | --- |
| 補正待ちが入口に散り両設定で規則が逆転 [12/10](https://github.com/nissy/Titiq/commit/c220d3f36) | 待機は Session に集約 | 同じ補正中に Return・欄外確定・削除・モード変更を比較 |
| 最初の一覧の判断が3か所に分散 [12/12](https://github.com/nissy/Titiq/commit/f907019bd) | [後続の仕様変更](https://github.com/nissy/Titiq/commit/053bdeb62)を含め Session に従う。Swift に先頭ページ指定を足さない | 表示中の語、最初の一覧、次候補、ページ位置を操作順別に比較 |
| 英数の失敗でモード消失、直入力の通常キーを消費（試作1） | 最後の確認値と要求先を分離 | 切替拒否・通知重複・応答欠落の次に文字、空白、改行、削除 |
| 表現できるキーまでアプリに渡す（試作2） | KeyCodeMap の共通入口 | 数字、記号、Tab、矢印、修飾、F7 も変換可否と送信回数を検査 |
| 失敗直後・補正中・一覧の有無で行き先が変わる（試作3） | 編集の進行を一つの状態機械に集め、キーの役割は Session が決める | 状態と出来事を列挙し、別順序で到達した同じ条件から Delete・Space・↓を比較 |
| 下線を残して状態だけ破棄し後続入力が止まる（試作4） | 欄別の中断と反映記録を維持。統合版の返却条件を使う。対象が不明なままの再開は保証できない | 次の2打で本文、入力の進行、委譲先と下線を確認 |
| 確定要求が空、接続は最初の一度だけ（試作4） | 確定通知と既存 Client の再接続を使用。致命的な接続エラーからの復帰は未解決 | 通常切断と時間切れを分け、無入力時の停止と後続入力も確認 |
| 主な操作だけを試し状態表がない（試作5） | 119件を生成し開始条件も照合。`FakeDocument` で入力先の挙動も変える | ID 集合、操作履歴全体、生成列の各段階を照合。未確認を分離 |
| テストだけ切替が成功し実物の欠落を見逃す（試作5） | 同じ進行役・モード・接続窓口を使う | 同じ入力列で単体と製品のモード、委譲、反映を比較 |
| 試験用の選択開始が製品契約に混入（試作6） | 試験用の相手を製品から分離 | 製品の依存関係と公開入口を確認 |
| 開発用だけの失敗を未実行で見逃す [4233ee2da](https://github.com/nissy/Titiq/commit/4233ee2da) | ビルド種別ごとに必須試験を指定 | `also_fastbuild` 対象を含め双方の実行記録を確認 |
| 確定取り消し後に本文を失う [#133](https://github.com/nissy/Titiq/issues/133)・[#134](https://github.com/nissy/Titiq/issues/134) | `HostAdapter` で置換後も元の位置・読み取り幅を使って実際の下線と本文を確認し、次打前に再照合 | 末尾報告、2文字ずつの照合、隣の同じ語、欄の往復後の次打 |
| 古い候補を別の欄に適用 [#119](https://github.com/nissy/Titiq/issues/119) | 一覧番号と欄・編集の照合 | 同じ ID・同じ表記の別一覧へ遅延クリック |
| 移動先で前の文字を確定 [#121](https://github.com/nissy/Titiq/issues/121) | Token 照合で適用と後始末を分離 | B の最初の出力前に確定要求。A→B→A で旧操作の追加読取・書込0回、実行済みの確定を繰り返さない |
| 手で変えた区切りを全体候補が越える [#171](https://github.com/nissy/Titiq/issues/171) | 掲載・自動選択・明示選択と範囲の判断を C++ に残す | 表示・確定・学習範囲を手選択の前後で比較 |
| 同じ欄で下線が先に終わる [#173](https://github.com/nissy/Titiq/issues/173) | 送信前・反映前後の実際の下線と所有者を照合。終了を認めたら旧操作を失効 | 終了を挟み古い確定・書き戻し0回。識別不能の例も別に記録 |
| 確定後の残りを移動先へ書く [#174](https://github.com/nissy/Titiq/issues/174) | 前半の反映後に確定部分・長さの変化・下線終了・カーソルを確認できた場合だけ後半を許可 | 1回目の直後に長さ0のカーソルを移動し後半を止める。元の位置に戻ったときも確認 |
| 本文の照会中に保護が始まる [#114](https://github.com/nissy/Titiq/issues/114) | 外部呼び出しの前後で保護を再照合し、読み取りを止めて取得済みの前文を破棄 | 選択照会・本文取得・短い範囲での再試行に保護開始を挟み、追加取得と前文利用が0回 |
| 入力元が保存を禁止しても補正拒否の追加・解除が残る [#175](https://github.com/nissy/Titiq/issues/175) | 確定時の保存制限を Session が適用 | 外部禁止時は追加・解除とも0回。[#167](https://github.com/nissy/Titiq/issues/167) の通常離席では明示判断を維持 |
| 非公開の確定語が次の学習につながる [#192](https://github.com/nissy/Titiq/pull/192) | 宣言の継承と前文の遮断を別に管理 | 同じ欄での再接続、別の欄、明示解除後の新しい語に対する履歴のつながりを検査 |
| 別の欄での補正拒否まで取り消す [#176](https://github.com/nissy/Titiq/issues/176) | 共有記録の順序は C++ に残し、本文の取り消しが成立した確定 ID だけを渡す | 同じ語を2欄で拒否・解除し、取り消す順序を入れ替える |
| 作りかけに例外を追加し続けた（試作履歴・相談） | 基準版から書き直し、責任別に分担 | 変更理由を表と反例に結び、同じ判断の複製を独立レビュー |
| 解決済みの下線処理を再発明（相談） | 過去の修正・試験・実験の順で参照 | [既存の復旧](titiq_swift_input_evidence.md#配布版と統合ブランチの復旧処理)と位置指定だけの実験を区別 |
| 出典のない Return の決定（相談） | 合意・観察・提案を別に管理 | [12/16 の決定 C](titiq_swift_input.md#return)、既存試験、表の照合 |
| まれな復旧条件で本筋が停止（相談） | 既存の記録と反例を照合し、合意済みで独立した作業を先に進める | 未確認事項に確認時期を付ける。本文消失の既知の反例は合格にしない |
| 設定とプレビューが不一致 [e903ac72c](https://github.com/nissy/Titiq/commit/e903ac72c) | 状態から表示を生成し、`ShowsPanelWhileTyping` 等の既存判定を共有 | 設定変更直後にプレビュー、実表示、関連する表示条件を照合 |
| 道具が停止・異常・初回失敗を見逃す [c5c1f0da1](https://github.com/nissy/Titiq/commit/c5c1f0da1)・[#61](https://github.com/nissy/Titiq/issues/61)・[#101](https://github.com/nissy/Titiq/issues/101) | 終了値・件数・完了記録をすべて要求 | 停止、途中終了、0件、初回失敗後の再成功を意図的に混ぜて集計を検査 |

### 設計で保証しきれない点

型で許可の複製を防いでも、アプリが実際に置換した位置や下線の存続は証明できない。Swift の発行回数からサーバーの実行回数も推定できない。
継ぎ足しや出典の誤りは独立レビューで確認する。Space の関連修正をすべて同一不具合の再発として数えない。

### 統合版から引き継ぐ既知の弱点

第4回までの照合対象は [統合版](https://github.com/nissy/Titiq/tree/1c4a350f6)。以下は既存の制約、または同じ方式で残る検証課題。
実験用 IME の結果やコード上の可能性を製品の再現事実と区別する。移植時に当該現象を正しい動作として固定しない。

| 場面 | 根拠と限界 | まとめての確かめで見る結果 |
| --- | --- | --- |
| Chrome と下線の終了 | [試験 IME](titiq_swift_input_evidence.md#chrome-での下線終了)で未確定範囲の**本文**が18回とも取得不能。終了後に範囲・本文が一致しても再挿入で「L日本日本M」、存続中の新規入力で「LいM」になった | クリック、欄の往復、英数、アプリへの返却の後に、消失・重複・入力停止を検出する |
| 確定取り消し・部分確定中の再入 | [置換範囲の試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L5212-L5246)と[再入試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4178-L4223)だけでは位置指定を無視する相手を保証できない | 範囲対応の申告と実動作を独立に変え、隣接する同じ語、再挿入、次打による上書きを確認 |
| 手元の終了と変換状態のずれ | [リセットの返答を使わない](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L1678-L1691)。[失敗時も次打へ進む試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L4574-L4619)は旧状態の消去を証明しない | 欄交代、手元だけの確定、残り破棄で旧入力が戻らないか調べる |
| 保護中の再変換・送信中の保護変更 | [選択の再照合](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L1693-L1754)が必要。送信後の保護開始では[返答を残す](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm#L7351-L7382)。すでに起きた学習を止めた証拠はない | 読む範囲、保護が変わる時点、本文と学習を別々に確認 |
| 保護打鍵の一時保持 | [Client の試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/client/client_test.cc#L1840-L1882)は PASSWORD の打鍵もメモリに残し、新しいセッションへ再送する例を含む。診断ログから内容を除くことと保持ゼロは別 | 模擬入力で復元・ログ・学習を区別する。保持・再送ゼロの要件は既存 Client では未達 |
| 打鍵が本文に現れない | [復旧や照合中の終了](titiq_swift_input.md#復旧中の次の一打)では、処理済みの返答だけで次打や文字の反映を保証できない | 割り込みの位置、元の打鍵と次打、実際の本文を照合し、打ち直しが必要な条件を記録 |
| 部分確定中の保護開始 | [元の挿入先の照合](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L2132-L2156)ができず、[次の操作](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L3059-L3088)で後半が失われ得る | 「今日は」と未反映の「い」で、保護の継続・解除と次打、禁止された読み取りの有無を確認 |
| 同じ欄に遅れて届く確定要求 | [確定通知](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L2549-L2577)が同じ入力先の新しい編集開始後に届く場合、受信時に付ける番号だけでは元の編集を特定できない。発生順自体が未確認 | A→B→A の後、新しい下線の前後で確定要求を受けた場合を分ける |
| 再試行と履歴 | [内部の条件付き再試行と履歴更新](https://github.com/nissy/Titiq/blob/1c4a350f6/src/client/client.cc#L495-L564)はアプリ反映より前。処理済みの補正要求も[再生対象になり得る](https://github.com/nissy/Titiq/blob/1c4a350f6/src/client/client.cc#L312-L413)。実際の重複や復元失敗は未確認 | 応答消失、反映途中の交代、補正の再生で確定・学習・表示の回数を照合 |
| 通信停止とその後の入力 | [時間切れ後の接続確認](https://github.com/nissy/Titiq/blob/1c4a350f6/src/client/client.cc#L194-L215)で SERVER_FATAL になると同じ Client は自動復帰しない。補正照会でも主スレッドが止まり得る | 時間切れ前後の待ち、英字混入、通常行への復帰を測る。再開不能は合格にしない |

本文消失・誤挿入・保護の未達は配布切替の判断に残す。共有部品の修正が要る場合は両受け口を対象にする。第4回レビュー当時は新規 Issue を登録する前にユーザーに確認する手順だった。現在の確認先は [#223](https://github.com/nissy/Titiq/issues/223) と [#139](https://github.com/nissy/Titiq/issues/139)。

## ファイルと組み立て順

**①の作業履歴**　下表は第4回コードレビュー後に [Swift 版の入力処理](../src/mac/swift_input/) を置き換えるために決めた順序と当時の完了条件。
第5回の独立レビュー前に実アプリの再現と模型の想定を照合する計画だった。結果は[検査記録](titiq_swift_port.md#同一操作列の比較)、以後の作業は[②③の手順](#基本の仕上げから配布切替まで)を参照する。
受け口の選択は[併存と撤去](#旧受け口と-swift-版の併存と撤去)を参照する。
表は Bazel のルート外にあるため、試験入力だけを相対シンボリックリンクで参照する。試験用の JSON と Swift 定数は同じ生成処理でビルド出力に置く。

| 順 | 担当するファイルと作業 | 完了条件 |
| --- | --- | --- |
| 1 | 本書・[キー表](titiq_swift_input.md)・[試験対応表](titiq_swift_port.md) | [入り得る順番](#第4回で確認した入り得る順番)の根拠、段階ごとの終了条件、廃止箇所、従来の比較結果と未承認の動きを区別する |
| 2 | `tests/FakeSession.swift`、`tests/FakeDocument.swift`、比較・回帰・生成試験 | 変換側のモード・読み・確定とアプリの本文・報告を独立に進め、従来の比較例と第4回の順番を両モードで調べる。製品回帰、耐性試験、119件のキー表は別に集計する |
| 3 | `InputState.swift` と状態別の遷移、`InputDriver.swift`、`HostAdapter.swift`、`Presentation.swift` など | 編集の状態機械を一括で置き換える。書き込みは `HostCalls.mm` への一経路に絞り、入れ子の返答義務と編集状態を混ぜない。送信後の設定処理や旧状態の更新口を残さない |
| 4 | Swift 単体試験と統合版の受け口の試験 | 同じ操作の結果と回数を両モードで照合。未承認の条件は件数を分け、失敗を隠さず記録する |
| 5 | 一括検証 | [client_reconnect_test](../src/session/client_reconnect_test.cc)・[Mac 回帰試験](../src/mac/mozc_imk_input_controller_test.mm)・[session_test](../src/session/session_test.cc) の既存の確認値と Swift を照合。仮想 Mac で[実アプリの4操作](titiq_swift_input.md#再検証が必要な実アプリの操作)を再検証する。配布版でも部分確定と選択再変換を照合し、画面から判別できない内部条件は未確認とする |
| 6 | 全差分の独立レビュー | 双方で独立に確認する。模型・実アプリ・コードの結果を照合し、重大な指摘があれば修正前に原因と設計を議論する。修正後は再レビューする |

全工程で統合版の Client と IPC は維持する。製品の起動口から IMK、Swift、既存 Client、本文反映、同期返答までの経路を試験用の入口で代替しない。

### 基本実装から引き継ぐ条件

普通の一回の書き込みと、先に確定してから次の下線を置く応答を `ReplyWrites` で区別する。
後者は [#174](https://github.com/nissy/Titiq/issues/174) の照合と復帰を備えた処理に限って実行する。
[統合版の区別](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2181-L2185)に従い、確定文字と残りの文節にそれぞれ文字がある場合だけを部分確定とする。項目の有無と文字の有無は区別する。
本文の SDK 呼び出しは `HostCalls.mm` に閉じ、呼び出しが戻ったことと本文への反映を分ける。`HostCalls.mm` は入力先を 1 回呼んで例外を受け、結果を返す。入力の判断・下線の見た目・C++ と共有する決まり（`SharedRules.mm`）は置かない。例外として、`TitiqReadText` は答えた範囲の分類を、Swift への橋渡しで分かれたサロゲートが直される前の本文で行う。Swift への移動は [#302](https://github.com/nissy/Titiq/issues/302) の保留分とする。
表の件数を実際の変換動作の合格件数に含めない。

### 基本実装での境界の確認

- 同じ欄の準備中と下線の照合中は重複する有効化で処理を置き換えない。準備中の打鍵はアプリへ返す。別の欄や無効化を挟む復帰は別の操作とする（統合版の `FirstKeyWaitsForTheNewClientsCapabilities`、`RepeatedActivationDuringReturnKeepsTheCommit`）。
- 保護中も下線長ゼロによる終了は判定できる。通常の初打の送信中に保護が変わったときは受理済みの返答を尊重し、選択・本文の追加取得や取り消し用の記録はしない（`SameFieldEndedMarkDoesNotReplaceCurrentSelection`、`KeyContextKeepsTheReplyWhenProtectionChangesDuringSend`）。
- 保護の事実は2つに分ける（[#257](https://github.com/nissy/Titiq/issues/257)）。`EditEvidence.privacy` は読み取り・送信・学習の可否で、操作の中で一度保護に出会ったら保護のまま。`EditEvidence.protection` は最後に見た欄の状態で、書き込みはこれと一致しなければならない。どちらも `adopt` だけで更新する。証拠（[EditEvidence](../src/mac/swift_input/EditEvidence.swift)）を作れるのは `EvidenceSlot` だけで、作り直しでは毎回新しくする（`renewEvidence`）。EditState が持つのは、自分の初期化子で作った slot だけ。作り直すのは、操作の開始と終了、退役、準備の失敗のときだけで、退役した操作の証拠は次の操作が始まらなくても残らない。保存した古い証拠を戻す道はない（[#360](https://github.com/nissy/Titiq/issues/360)）。部分確定の根拠 `EditEvidence.access` は未観測・有効・失効の3つで、失効したら操作の中で戻らない。失効後の書き込みも書いた位置は記録するが、失効前に見た本文とカーソルは照合にも位置にも使わず、取り消しの対象も作らない。書き込みの直前に保護が変わると `WriteOutcome.protectionChanged` が返り、Core は計画を一度だけ作り直す（`WritePlan.plannedAgain`）（[保護の変化と書き込み](titiq_input.md#protection-that-changes-around-a-write)）。

- [委譲するキー](titiq_swift_input.md#command-と下線)は通常の打鍵の入口でアプリへ返す。アプリにしか扱えない操作を理由に、本文を照合して復旧・確定を始めない。部分確定中と残りの保留中は統合版の中断条件を先に扱う。
- 有効化では相手の交代と同一の相手への復帰を区別する。設定と表示先を結び付けてから再表示する。再表示は送信済みの補正照会を予約し直さない。
- どの入力が有効か（`active`）と、IMK が有効化を始めた入力と欄（claim）は、[Ownership](../src/mac/swift_input/Ownership.swift) だけが更新する（#346、#353）。2 つは寿命が違うので別の値として持つ。claim は IMK の有効化の開始から要り、表示が参照する。`active` は Core が欄を受け入れた入力を表す。`Core.owner`（[FieldSession](../src/mac/swift_input/FieldSession.swift) の `hold` から導く。離脱後の確定通知に要る）と `executor.client`（入力先への弱い参照）も別に残す。
  - 有効化が最新かどうかは、Ownership が入力の `switching` と claim から判定する。driver と試験で判定を写して持たない。
  - 持ち主を終えるときは、Ownership が先に `active` を外してから後始末をする。後始末の入口は `Executor.deactivate`（欄が残っている。タイマーと候補の宛先を止め、Core に離脱を伝える）と `Executor.release`（欄が離脱の通知なしに消えた。止めてから `Core.releaseField`）の 2 つだけ。製品の `InputDriver` と試験の `CoreRig` はどちらも Ownership からこの入口を通る。どちらの入口も、候補の宛先を消してからタイマーを止め、止める前の持ち主だけを終える。止める途中に入れ子で持ち主を取り直していれば（同じ欄でも別の欄でも）終えず、新しい持ち主とその候補には触れない。
  - `Core.releaseField` は欄の読み書きをしない。消えた欄の下線・予約・候補の応答を捨て、別の欄の復旧情報は残す。持ち主を残さないので、次の有効化は欄の変更として変換側を初期化し、一時的なモードを戻して表示する。
  - 有効化は、その入力でまだ残っている欄の集まり（`.focus(owner, .activate(live:))`、`FieldBook` が弱い参照のキーから数える）を運ぶ。Core は、同じ欄の重複した有効化で早く終える前に、消えた欄の中断記録を捨てる。離脱のあとに消えた前の欄の記録も登録しない。

  | 今の状態 | 出来事 | Ownership | 後始末 |
  |---|---|---|---|
  | 有効な入力なし | H が F を有効化 | H を有効にする | なし |
  | H が F を持つ | H が F を再び有効化 | 変えない | なし（Core は重複した有効化として扱う） |
  | G が欄を持ち、欄は残っている | H が F を有効化 | G を外す。H の有効化がまだ最新で、外す途中に別の入力が有効になっていなければ H を有効にする。そうでなければ H は退く | G は `Executor.deactivate`。G が入れ子で有効になり直していなければ表示を外す |
  | G が持っていた欄が消えた | H が F を有効化 | 同上 | G は `Executor.release` |
  | 上の後始末の途中で C が有効化（すぐ離れる場合も） | － | C を優先する。H は退き、C が離れても戻らない | － |
  | H が F を持つ | IMK が F を無効化 | H を外す | `Executor.deactivate`。後始末の途中で H が F を有効にし直したら、表示を外さない |
  | H が F の有効化を始めた後 | IMK が前の欄 E を無効化 | claim と `switching` は F のまま。H が E を持っていれば外す | `Executor.deactivate` |
  | 有効化の途中で、同じ欄の新しい有効化が始まった | － | 古い方は `switching` の比較で退く | － |
  | 別の入力が claim する、または H が別の欄を claim する | － | 古い claim の表示だけを外し、新しい claim を保つ | － |

  試験は `OwnershipTests`（`CoreRig` を持ち主にして、本番の Ownership と Core を通す）。
- [統合版の部分確定](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2216-L2232)のとおり、後半の開始位置が得られなくても前半の確定と打鍵の処理済み判定は維持する。文書長は確定前の本文だけで反映前後を取り違える場合の補助に限る。
- **普段の打鍵の照合は[統合版と同じ条件](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L1186-L1261)にする。** 途切れていない下線では、長さゼロの報告で終了を検出する。選択位置、報告長の完全一致、本文の読み返しを継続条件にしない。中断記録のない初打も含めてアプリの暗黙の置換を使う。通常の下線更新後は呼び出しの成否と所有者・保護の変化だけを調べ、直後の読み返しで反映を判定しない。新たな照合を加える場合は統合版との差と必要な理由を記す。
- クリック、離席、取り消しなどで元の範囲の検証が必要になった下線を通常の継続と区別する。照合できない中断中の下線を新規入力として上書きしない。再変換では選択文字と保護状態を前文取得の前後と反映前に照合する。部分確定後は[前半の反映・選択位置・下線終了の根拠](titiq_input.md#inserting-the-rest-of-a-combined-commit-on-mac)を照合する。直後の試行に限る根拠は再試行に使わない。残りを書いている最中に別の打鍵が来た場合は統合版に従い打鍵を返す。開始済みの反映は結果を受け取り、同じ文字を再送しない。応答後の暗黙置換の扱いは[未承認](#第3回コードレビューの合意と変更理由)。
- かな連打の組はモード処理から再編集に進む時点で一度だけ使う。成立後の3打目は新しい組の先頭、不成立なら2打目から再試行する（統合版の `DoubleTapKanaStartsANewPairAfterRestoringText`、`TripleTapKanaUndo`）。
- 設定と入力先の能力は有効化の準備で Core が受け取る。設定変更通知の内容は次の要求から使い、送信から応答の受理までに設定のためのアプリ呼び出しを挟まない。前文取得の要否と照合材料は要求・照合の値に含める。
- [応答の後処理](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller.mm#L2266-L2326)ではモード表示・ツール・コールバックの順序を守る。遅延なしは即時実行、予約は入力先と操作を照合する。取り消しと再変換は専用経路を共有する。下線は文節の強調とライブ変換時の選択指定を引き継ぎ、カーソル通知で本文を確定しない。
- コールバックの命令とツールの種類は、[境界](../src/mac/swift_input/MozcBridge.mm)が proto の名前から Swift の種類（`Reply.CallbackAction`、`Reply.Tool`）に変換する。Swift は proto の番号を比べない。専用の分岐がない命令（`RESUME_COMMAND_SEQUENCE` など）は `other` として命令の中身ごと転送し、命令のないコールバックと区別する（#317）。
- 入力モード、候補の種類、返事の誤りも、proto の番号のまま境界を越えない（#356）。[境界](../src/mac/swift_input/BridgeNames.h)が proto の名前から境界自身の列挙（`TitiqInputMode`、`TitiqCandidateCategory`、`TitiqReplyError`）に 1 か所で写し、Swift はそれを名前で自分の種類に写す。候補への操作（`TitiqRowAction`）も同じく名前で受ける。境界の列挙はすべて閉じた列挙（`NS_CLOSED_ENUM`）で、場合を足すと、Swift の switch も境界の C++ の switch（`-Werror=switch`）もビルドの誤りになる。proto の列挙への switch も、予備の分岐を持たずに全部の場合を並べるので、proto 側に場合が足されてもビルドの誤りになる。名前のない値は、モードなら変えない、候補なら操作を拒む、誤りなら `other`（失敗）にする。誤りがないことと、知らない誤りは区別する。proto2 では、知らない番号は解析で未知の項目に入り、`has_error_code()` は偽になる。境界は未知の項目に誤りの番号があれば `other` にし、誤りがないことと取り違えない。文節の強調も、境界が名前（`HIGHLIGHT`）で判定して真偽で渡す。使っていなかった確定の種類と読みの補正の種類は渡さない。起動する道具（`LaunchTool`）は設定と辞書だけで、単語登録は選択を読む経路（`registerWord`）だけが開く。
- 設定の取得失敗を表示先の所有権と混同しない。表示先は有効化時に結び付ける。取得失敗時に再度設定を取得できるのは次の有効化や設定変更通知のときだけとする。
- [下線更新中の再入](https://github.com/nissy/Titiq/blob/1c4a350f674c69c24507f8bfa02efb18592bdbdf/src/mac/mozc_imk_input_controller.mm#L2508-L2522)では、書き込み開始済みの通常の下線を内側が照合できるようにする。開始した事実だけで反映成功を記録しない。
- 保護中に離席先から戻った場合は、位置だけで旧編集を復活させない。`ProtectedReturnCannotReplaceAnUnverifiableMark` と同様に旧要求・補正を止め、元の文字を書き戻さず、選択や本文を読まない。

- ②の照合では、部分確定の再入と中断、保護の切替、欄の往復、復旧の結果を統合版の回帰試験に照らす。本文の消失・別欄への反映・打鍵の欠落は優先して扱う。
- 表の通常入力に加え、予測と再変換後の追加入力、半角英数にした次の一打、一覧の初期設定による違いを統合版と比べる。
- 開発用ビルドで保護中の打鍵をログに残さないこと、製品の起動・入力ソースの登録条件・アプリごとの下線の扱いは③でまとめて確かめる。
一つの入力で役割が重なった場合は、判断の置き場を先に訂正してから実装する。

## 後から変えにくい五つの判断

| 選ぶ構成 | 理由 | 見送る案と理由 |
| --- | --- | --- |
| 編集の状態機械を一つにし、キーの意味は Session に残す | 返答しても未解決の反映や承認を失わない | 一打側にも編集の進行を持たせると、割り込まれるたびに未完了の記録を移し忘れる |
| 遷移と実行の分離、外部操作一つ、本文の書き手一つ | 書き込みごとに許可を消費し結果を再照合。表示は状態から生成 | 複数操作の一括許可は途中の選択移動に弱く、表示からの確定は二重反映を招く |
| 保護を実行時に再照合し、古さの判定を一元化 | 旧結果の適用を止めても実行済みの事実を保つ | フラグの確認だけでは読み忘れが起き、失効した通知の一律破棄では既に書いた事実を失う |
| MainActor で既存 Client の同期処理を完了させる | 起動・復元の途中で打鍵を打ち切らず、要求の戻り値とキーの返却を区別 | 一打全体の短い期限で別処理の完了前に返すと、欠落や英字混入を招く。同期時の停止は一括検証で測る |
| 製品と同じ部品で表・遷移・回帰・生成列を照合 | 操作ごとの作用の順序と回数、実アプリの反例までたどれる | 主要経路と最終本文だけの比較では、余計な操作と途中の失敗を見逃す |

## 作業の順序と完了条件

| 作業の区切り | 対象範囲 |
| --- | --- |
| 初回の一括実装 | [基本の5項目](titiq_swift_input_evidence.md#一度に書く範囲)に必要な候補窓の表示・選択、入力モード表示、設定の読み込み、補正の照会、確定の取り消し、予測・再変換の入口と7キーの操作、直入力・円キーと半角英数からの復帰 |
| 全体レビューで初回に含めた操作 | 通常の入力に必要なコールバック、入力メニュー、URL とツール起動、クリックとカーソル更新、かなの再試行 |
| ②で照合する操作 | 初回に含めた操作に加え、残る候補操作、予測・再変換の全操作、連打とショートカット、ルビと関連表示を既存の設定で照合し、未接続の箇所を仕上げる |

### 基本の仕上げから配布切替まで

①〜⑧は[開発計画 #124](https://github.com/nissy/Titiq/issues/124) の段階番号とは別に、2026-12-17 の移行合意で付けた番号。
④のコード統合だけを先に実施したため、表は実際に進める順に並べた。②③は任意の先行確認と並行して進める。

| 作業 | 完了条件と次に進める作業 |
| --- | --- |
| ① 基本の仕上げ（完了） | 基本の5項目を両モードで検査し、未解決の失敗を実アプリでの再現、模型だけの再現、前提未確認に分ける。本文の消失・誤挿入・保護違反・入力不能につながる新たな重大な後退を残さない。[公開版での3場面](https://github.com/nissy/Titiq/issues/211#issuecomment-7784961396)は通常操作で症状が出なかったが、特殊な条件は未確認のまま追う。これだけで仕様を変えたり試験を合格にしたりしない。 |
| ④ コード統合（完了） | [#222](https://github.com/nissy/Titiq/pull/222) で `main` に取り込み、先行確認版と内容が一致することを確認した。既定の受け口は維持した。 |
| ② [既存機能の照合 #223](https://github.com/nissy/Titiq/issues/223) | 普段の入力から下記の手順で照合し、旧試験166本の対応、差分の採否と根拠、実機待ちをたどれるようにする。重大な後退がないことを確認し、結果・残件・関連 PR を③へ引き継ぐ。修正は `main` 反映まで追う。 |
| ③ [製品全体の検証 #139](https://github.com/nissy/Titiq/issues/139) | 本文・保護、長時間入力、複数アプリ・欄の往復、設定変更、再接続、候補・確定・学習・取り消しと次打、精度・性能を[品質基準](titiq_quality.md)に沿って検証する。[設計資料 #159](https://github.com/nissy/Titiq/issues/159) と実装・試験の対応、保守性5題、独立レビューと未確認事項を照合し、既定の旧受け口で配布可能かを判定する。第2-C の完了判断は #124 に残す。 |
| ⑤ [切替候補の最終確認 #225](https://github.com/nissy/Titiq/issues/225) | ③の品質判定後、先行確認の指摘と未確認の環境を照合する。計測なしの署名・公証済み配布物を特定し、機能・表示の同等性、重大な後退がないこと、入れ替えと戻し方を確かめる。本人が普段のアプリと打ち方で最終確認する。未確認や重大な問題が残れば判断を保留する。 |
| ⑥ [配布切替 #225](https://github.com/nissy/Titiq/issues/225) | 本人の明示的な了承後に Swift 版へ切り替える。関連する実装の `main` 反映、公開した配布物、切替日と戻し方を #124 に記録し、⑦へ引き継ぐ。 |
| ⑦ [旧受け口の撤去 #226](https://github.com/nissy/Titiq/issues/226) | [併存と撤去の条件](#旧受け口と-swift-版の併存と撤去)を満たしてから撤去する。実装・手順・設計資料の更新、回帰検査、関連 PR の `main` 反映を確認し、結果を #124 に残す。 |
| ⑧ 次の改善 | [第3段階 #140](https://github.com/nissy/Titiq/issues/140) で変換精度と学習、[第4段階 #141](https://github.com/nissy/Titiq/issues/141) で速さと使い心地を扱う。 |

**任意の先行確認**　署名・公証した計測なしの確認版について、使い捨て仮想 Mac で公開版 → 確認版 → 公開版の入れ替えと、日本語入力、設定・辞書・学習の継続例を検証用データで確認した（[#139](https://github.com/nissy/Titiq/issues/139)）。公開版を入れ直しても確認版での学習は残る。本人の実データや長期利用は未確認。
戻し方、未接続の機能、既知の制約を伝え、ユーザーが希望した場合だけ本人が切り替える。既存の機能・表示を失う条件は事前に確認する。重大な問題が出たら使用を中止し、確認済みの手順で戻す。日常入力の記録は収集しない。

**②③での作業単位と判定**

1. 利用者の一連の操作を単位にする。[旧試験と Swift の対応表](titiq_swift_port.md)で残作業を管理し、旧試験名ごとに操作順・期待値・移植先、部分移植なら未対応の条件、移せない場合は理由と代替検査を記す。[対応未確認の試験](titiq_swift_port.md#旧試験でのみ照合した項目)の本数を機能欠落の数に換算しない。未対応を表すためだけにキー表の行を増やさない。
2. 既存の実測記録を先に照合する。新しい場面でアプリの応答が不明なら、実装前に[仮想 Mac 専用の計測](titiq_vm.md#trace-a-combined-commit-in-textedit)で再現用の入力を使い、通知順、実際の本文とアプリの報告の差を模型に写す。未観測の順序は耐性試験として区別する。
3. [比較元とその後の合意](#範囲と基準版)を照合する。変更のない操作は旧試験の期待値を維持し、合意した修正がある操作はその根拠と修正後の回帰試験をたどる。失敗を再現する試験を先に置き、操作単位でまとめて実装する。独立レビューで根に関わる問題を確認する。問題を個別に直す前に原因と解消方法を協議する。重大な問題には直ちに対応し、細部は一覧に残す。同じ原因が2回出たら設計に戻る。
4. 移した試験の合格と、仮想 Mac の実アプリで両モードの該当操作が通ることの両方を確認してから次の操作群へ進む。観察は次打・確定・保存まで行い、移せない条件や実機待ちは未確認として区別する。模型の合格や入力元の準備失敗は実アプリの合格に数えない。

### 基本実装の単体試験と一括検証への申し送り

以下は[初回実装 `d37e791f9`](https://github.com/nissy/Titiq/tree/d37e791f9/src/mac/swift_input) での記録。比較基準は `1c4a350f6`。
現行の合否は[①の失敗条件の分類](titiq_swift_port.md)と [#139](https://github.com/nissy/Titiq/issues/139) の対象版・条件ごとに読む。

- `//mac/swift_input:input_contract_test` は 10 組 90 件が合格。通常入力の同じ 119 通りを、表の検査と、変換側の応答を指定して実際の Swift の状態遷移を通す検査の両方で使用した。短い操作列は両モードで各 3 列、各 64 操作。入力欄を模した SDK 境界の試験を含む。状態と出来事の検査は到達する代表経路を対象とした。
- `//mac/swift_input:tool_actions_test` は 3 件が合格。アクティブな欄への通知、メニューの接続先、ツールとリンクの起動条件を検査した。起動先を模擬し、実際のアプリは開いていない。
- `//mac/swift_input:generate_matrix_test` は表からの生成と不正な表の拒否の 2 件が合格。
- 一括検証では実際の Session の応答・候補順位・学習と取り消し、接続断、製品の起動と IMK 通知、補正と候補窓を確認する。同じ相手が別の欄に再利用される状況、本文取得不能、部分確定後に下線の終了を確認できず残りを反映できない場合を重点的に比べる。模擬応答の合格をこの検証の合格に含めない。

[品質基準](titiq_quality.md)に従い、変換・実表示・学習・取り消しと次打まで記録する。最初の5項目の通過と第2-C全体の完了は分ける。

#### 旧受け口と Swift 版の併存と撤去

**現在の構成**　製品のビルド時に [Bazel の選択](../src/mac/BUILD.bazel)（`swift_input_enabled` と `mozc_macos_main_lib`）と [起動口](../src/mac/main.mm)（`TITIQ_SWIFT_INPUT` の分岐）で一方だけを選ぶ。`--define=TITIQ_SWIFT_INPUT=1` は Swift、既定は旧受け口。同じ打鍵を両方に送らず、失敗時も他方へ再送しない。Swift 側の [Objective-C++ の橋渡し](../src/mac/swift_input/BUILD.bazel)は IMK・描画・既存 Client と接続するために残す。

**移行中の運用**　開発統括が [#124](https://github.com/nissy/Titiq/issues/124) の移行範囲と撤去条件を管理し、独立監査が確認する。

1. 旧受け口固有の機能追加・改善を凍結する。受け口固有の新規開発は Swift 側だけで行う。配布中の版で発生した P0 の修正に限り旧受け口を変更し、同名・同じ操作順・同じ期待値の回帰試験を両方で通す。再発防止の根拠と結果を該当 Issue に残す。
2. Client・Session が原因なら共有部品で一度だけ直し、両方の受け口から同じ結果になることを確認する。受け口ごとに同じ修正を持たない。
3. 起算日は⑥で Swift 版に配布を切り替えた日。先行確認期間や #222 のマージ日は含めない。本文・保護・入力継続の重大な回帰が連続2週間以上なく、同等機能、旧配布物への切り戻し、既定では旧受け口を使う [LiveEditor](../src/mac/BUILD.bazel)（`live_editor_qa`） の [Swift 版での検証](titiq_verification.md) と[旧試験](../src/mac/BUILD.bazel)（`mozc_imk_input_controller_test`）の移行先を実際に確認する。独立レビュー後に対象と影響を示し、本人の事前了承を得て旧受け口と切替用の分岐を撤去する。重大な回帰があれば修正版の配布から数え直す。2週間の経過だけで削除しない。

#### 全体レビュー後の回帰確認

初回実装 `d37e791f9` の記録。修正前に [EditProofTests.swift](https://github.com/nissy/Titiq/blob/d37e791f9/src/mac/swift_input/tests/EditProofTests.swift) で次の 12 条件の失敗を確認し、修正後は同じ条件で合格した。IMK の問い合わせ先を模擬し、実装の Core と HostAdapter を通した結果。実アプリでの発生頻度は未確認。

| 模擬した場面 | 両モードでの確認値 |
| --- | --- |
| 読み返しが古い、下線長の報告も遅れる場合を含む（4 条件） | 「き」→「きょ」→「きょう」の下線を継続し、途中の確定・リセットなし |
| 中断の記録がなく、アプリにだけ下線がある（2 条件） | 初打と次打が「あ」→「あい」と反映される |
| Word・Excel・PowerPoint 相当の欄に戻り、元の下線を特定できない（6 条件） | 選択と本文の取得なし。元の下線に書き込まず、打鍵をアプリへ返す |

[統合版の回帰試験](https://github.com/nissy/Titiq/blob/1c4a350f6/src/mac/mozc_imk_input_controller_test.mm)から、同じ欄の再有効化、部分確定中の再入、保護状態の変更、再変換、かな連打などの確認値を移した。
[RecoveryTests.swift](https://github.com/nissy/Titiq/blob/d37e791f9/src/mac/swift_input/tests/RecoveryTests.swift) と [ReplyTests.swift](https://github.com/nissy/Titiq/blob/d37e791f9/src/mac/swift_input/tests/ReplyTests.swift) は模擬した入力先や応答を使う。統合版の全試験の移植や、両方の実装を同じ実アプリで比較する検証は完了していない。
一括検証で、部分確定の後半を保留してから書く途中に別の打鍵が入る順序、入力先が同じ情報を返したまま編集を終える場合、メニューの実表示、ツールからの結果の戻り先を確認する。

## 判断の根拠

- [第2-A #137](https://github.com/nissy/Titiq/issues/137) の A1〜A7 は[分担図](https://github.com/nissy/Titiq/issues/137#issuecomment-7688139883)、
  [状態遷移](https://github.com/nissy/Titiq/issues/137#issuecomment-7688151206)、[問題一覧](https://github.com/nissy/Titiq/issues/149#issuecomment-7688165313)、
  [資料の反証](https://github.com/nissy/Titiq/issues/149#issuecomment-7688201080)、[保守性5題](https://github.com/nissy/Titiq/issues/149#issuecomment-7688182778)、
  [独立確認](https://github.com/nissy/Titiq/issues/149#issuecomment-7688223651)を参照。固定5題は変更しない。
- A8 は [#150 の採用記録](https://github.com/nissy/Titiq/issues/150#issuecomment-7699109160)と
  [変換・学習・復旧の分担](https://github.com/nissy/Titiq/issues/150#issuecomment-7698951735)。
  A9 [潜在不具合](https://github.com/nissy/Titiq/issues/172#issuecomment-7699715376)、A10 [原因分類](https://github.com/nissy/Titiq/issues/177#issuecomment-7701229066)、
  A11 [上流との比較](https://github.com/nissy/Titiq/issues/178#issuecomment-7701571052)と[再レビュー](https://github.com/nissy/Titiq/issues/150#issuecomment-7701712867)を反例に使用。
- [統合した変更 #138](https://github.com/nissy/Titiq/issues/138)、[同じ欄の終了 #190](https://github.com/nissy/Titiq/pull/190)、
  [部分確定 #191](https://github.com/nissy/Titiq/pull/191)、[継続判定 #201](https://github.com/nissy/Titiq/pull/201)、
  [補助出力の対象 #203](https://github.com/nissy/Titiq/pull/203)を基準にする。出典に疑義が出たら[資料の運用](titiq_quality.md#ドキュメントの運用)に戻る。
