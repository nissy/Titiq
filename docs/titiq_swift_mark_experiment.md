<!--
Copyright 2026 Titiq contributors.
SPDX-License-Identifier: BSD-3-Clause
-->

# 未確定文字を残して下線を終える実験

> **実験記録（2026-12-16）**　この記録だけで現行の復旧動作を決めない。実装時は[失敗と復旧](titiq_swift_input.md#失敗と復旧)と[対象版の試験](titiq_swift_port.md)を参照する。

2026-12-16、使い捨ての仮想 Mac（macOS 27.2、26B123）で各アプリ1例。
[Swift 版の復旧規則](titiq_swift_input.md#失敗と復旧)の前提を調べた。
独立した実験用の入力ソースを使い、Titiq 本体、変換、学習、通信失敗は試していない。

**4例とも、入力メソッドから直接 `unmarkText` を呼べることは確認できなかった。**
[AppKit の unmarkText](https://developer.apple.com/documentation/appkit/nstextinputclient/unmarktext%28%29?language=objc)
はアプリ側の API。SDK の `HIToolbox/IMKInputSession.h` の `IMKTextInput` には宣言がなく、
4例とも IMK から渡された相手の `respondsToSelector:` は偽。直接呼び出しは行っていない。
アプリ内部の実装の有無は判定できない。

## 手順

1. TextEdit の標準テキストと、Safari・Chrome のローカル HTML の単一の `input type=text` に
   `LM` を置き、L と M の間にカーソルを置く。ブラウザは `compositionstart`、`input`、
   `compositionend` ごとに値と選択位置をページ内に記録する。ターミナルは専用の
   `cat` の標準入力をファイルに保存する。
2. `IMKInputController` の別々のキーイベントで、まず `setMarkedText` で「日本」を置く
   （相対選択範囲 `{2,0}`）。次のイベントで上記の応答可否、`markedRange`、
   `selectedRange`、`attributedSubstringFromRange:` と「日本」の一致を調べる。
3. 別のイベントで再照会し、実験用に既知の「日本」を `insertText` で一度だけ確定する。
   手順2・3とも置換範囲は `{NSNotFound,NSNotFound}` で明示範囲なし。
   **照合できない場合も試したのは、内容と操作を管理した使い捨ての入力欄に限る。**
4. 範囲と画面を確認し、`insertText` で X を1回追加して再確認する。TextEdit は保存内容、
   ブラウザは値とイベント列、ターミナルは最後に改行して受信したバイト列を確認する。

## 観測

位置と長さは UTF-16。照合は手順2と3で同じ結果。選択範囲はアプリの報告値。

| アプリ | 下線範囲 | 選択範囲 | 本文一致 | 同じ文字を確定後 → X の後の選択範囲 | 最終結果 |
| --- | --- | --- | --- | --- | --- |
| TextEdit 1.21 | {1,2} | {1,2} | はい | {3,0} → {4,0} | 保存した内容が `L日本XM` と一致 |
| Safari 27.2 | {1,2} | {1,2} | はい | {3,0} → {4,0} | `L日本XM`、途中で一度 `LM` |
| Chrome 159.0.8154.107 | {1,2} | {1,2} | 確認できず | {3,0} → {4,0} | `L日本XM` |
| ターミナル 2.15 | {266,2} | {268,0} | はい | {268,0} → {269,0} | `日本X` と直後の LF が一致 |

Safari の `input` の値は `L日本M → LM → L日本M → L日本XM`、
Chrome は `L日本M → L日本M → L日本XM`。どちらも X の前に `compositionend` が1回発生した。
Safari では、入力のたびに検索するページが一瞬の `LM` で再検索し、候補や結果を入れ替えるおそれがある。
検索の発生や画面上のちらつきは未確認。同じ文字を確定する方法を採るかは、最終本文に加え、
途中のイベントに反応したページが本文や選択を変えても上書きが起きないかで判断する。
この初回の Chrome の記録では読み取り不能・空・別の文字列を区別できない。
[追試](titiq_swift_input_evidence.md#chrome-での下線終了)では未確定中に範囲全体の取得が
`nil` となり、先に下線が終わると本文と範囲が一致しても同じ文字の確定で二重になった。

4例とも同じ文字の確定後と X の後は `markedRange` の位置・長さがともに `NSNotFound`。
この値だけから下線の終了は判定できない（[既存の範囲照会](https://github.com/nissy/Titiq/blob/1750b5873/src/mac/mozc_imk_input_controller.mm)
の `QueryClientRange` 参照）。今回は画面、次の挿入位置、最終本文を合わせて評価した。

## 設計に使える範囲

同じ文字の確定は、本文を確認できた編集で試す候補。下線だけが変わる保証はない。
Chrome のように範囲だけが合うとき、古い文字を書き戻す根拠には使えない。
製品への採用前に、本文取得不能時に同じ編集と判定できる条件、アプリ側が先に確定したとき、
欄の移動、同じ長さの書き替え、イベント中の新規入力を区別できることを確認する。
アプリ名による分岐は作らない。
