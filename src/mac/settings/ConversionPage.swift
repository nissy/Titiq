// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// What is converted and offered while typing.
struct ConversionPage: View {
    @ObservedObject var store: SettingsStore
    /// Asks before running a named action.
    let confirm: (String) -> Void
    private var rows: InputRows { InputRows(store: store) }
    private var live: Bool { store.bool("use_live_conversion") }
    private let special = [
        ("use_single_kanji_conversion", "単漢字変換"), ("use_emoji_conversion", "絵文字変換"),
        ("use_symbol_conversion", "記号変換"), ("use_date_conversion", "日付変換"),
        ("use_emoticon_conversion", "顔文字変換"), ("use_number_conversion", "特殊数字変換"),
        ("use_t13n_conversion", "カタカナ英語変換"), ("use_calculator", "計算機機能"),
        ("use_zip_code_conversion", "郵便番号変換")
    ]

    var body: some View {
        Card("ライブ変換") {
            rows.toggle("ライブ変換を有効にする", "use_live_conversion")
            Note("入力しながら変換し、文字の下の入力パネルに読みを出します。")
            // Without live conversion the reading alone never opens the panel:
            // the box shows off, and the stored choice is kept for live conversion.
            Toggle("読みだけでも入力パネルを出す", isOn: live ? store.toggle("show_reading_only_panel") : .constant(false))
                .accessibilityIdentifier("show_reading_only_panel")
                .disabled(!live)
            Note(live ? "オフにすると、サジェストや「もしかして」が出るときだけ読みを出します。"
                      : "ライブ変換がオフの間は使いません。")
            rows.toggle("初回の変換操作で候補を開く", "show_candidate_window_on_initial_conversion").disabled(live)
            if live { Note("ライブ変換がオンの間は使いません。") }
            Details("live") {
                rows.number("ライブ変換開始の最小文字数", "live_conversion_min_key_length", 1...20, "文字")
                    .disabled(!live)
            }
        }
        Card("サジェスト") {
            rows.toggle("入力履歴からのサジェスト自動表示を有効にする", "use_history_suggest")
            HStack {
                Button("未使用の履歴を削除…") { confirm("clearUnused") }
                Button("全入力履歴を削除…") { confirm("clearPrediction") }
            }
            rows.toggle("システム辞書からのサジェスト自動表示を有効にする", "use_dictionary_suggest")
            rows.toggle("変換結果をサジェストに含める", "use_realtime_conversion")
            Note("入力中のサジェストには、「システム辞書からのサジェスト」がオンのときに加わります。本文と同じ内容の 1 件だけなら出しません。")
            SettingsNumberRow(label: "サジェストの最大候補数",
                              value: store.boundedInteger("suggestions_size", in: 1...9), range: 1...9)
        }
        Card("訂正") {
            rows.toggle("「もしかして」変換", "use_spelling_correction")
            rows.toggle("「打ち間違え」変換", "learn_typing_corrections")
            Note("ライブ変換で直したときは、入力パネルの読みの直した文字に色を付け、その下に訂正内容を出します。")
        }
        Card("特殊変換") {
            let columns = Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(special, id: \.0) { key, label in Toggle(label, isOn: store.toggle(key)) }
            }
        }
        Card("候補の選択") {
            ChoiceRow("番号キーで選ぶ", ["なし", "1 – 9", "A – L"], store.integer("selection_shortcut"))
            Note("候補の右にキーを出し、そのキーで候補を選べるようにします。")
        }
    }
}
