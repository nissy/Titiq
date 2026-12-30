// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// What is converted and offered while typing, and how it is corrected.
/// Live conversion only decides when the correction by the context checks:
/// while typing, or on Space.
struct ConversionPage: View {
    @ObservedObject var store: SettingsStore
    private var rows: InputRows { InputRows(store: store) }
    private var live: Bool { store.bool("use_live_conversion") }
    private let special = [
        ("use_single_kanji_conversion", "単漢字変換"), ("use_emoji_conversion", "絵文字変換"),
        ("use_symbol_conversion", "記号変換"), ("use_date_conversion", "日付変換"),
        ("use_emoticon_conversion", "顔文字変換"), ("use_number_conversion", "特殊数字変換"),
        ("use_t13n_conversion", "カタカナ英語変換"), ("use_calculator", "計算機機能"),
        ("use_zip_code_conversion", "郵便番号変換")
    ]

    @ViewBuilder private var historySuggestion: some View {
        Toggle("入力履歴からのサジェスト自動表示を有効にする",
               isOn: store.historyAvailable ? store.toggle("auto_history_suggest") : .constant(false))
            .accessibilityIdentifier("auto_history_suggest")
            .disabled(!store.historyAvailable)
        if store.historyPending {
            Note("以前の設定で入力履歴の予測を停止中です。「辞書と学習」で確認できます。")
        } else if !store.historyAvailable {
            Note("「辞書と学習」で学習機能が無効になっています。")
        } else {
            Note("オフでも、入力履歴の記録と予測への利用は「辞書と学習」の設定に従います。予測の標準キーは Tab です。")
        }
    }

    var body: some View {
        Card("ライブ変換") {
            rows.toggle("ライブ変換を有効にする", "use_live_conversion")
            Note("入力しながら変換し、文字の下の入力パネルにルビを出します。")
            // Without live conversion the reading alone never opens the panel:
            // the box shows off, and the stored choice is kept for live conversion.
            Toggle("ルビだけでも入力パネルを出す", isOn: live ? store.toggle("show_reading_only_panel") : .constant(false))
                .accessibilityIdentifier("show_reading_only_panel")
                .disabled(!live)
            Note(live ? "オフにすると、サジェストや「もしかして」が出るときだけルビを出します。"
                      : "ライブ変換がオフの間は使いません。")
            rows.toggle("初回の変換操作で候補を開く", "show_candidate_window_on_initial_conversion").disabled(live)
            if live { Note("ライブ変換がオンの間は使いません。") }
            Details("live") {
                rows.number("ライブ変換開始の最小文字数", "live_conversion_min_key_length", 1...20, "文字")
                    .disabled(!live)
            }
        }
        Card("サジェスト") {
            historySuggestion
            rows.toggle("システム辞書からのサジェスト自動表示を有効にする", "use_dictionary_suggest")
            rows.toggle("変換結果をサジェストに含める", "use_realtime_conversion")
            Note("入力中のサジェストには、「システム辞書からのサジェスト」がオンのときに加わります。本文と同じ内容の 1 件だけなら出しません。")
            rows.number("サジェストの最大候補数", "suggestions_size", 1...9)
        }
        Card("訂正") {
            rows.toggle("「もしかして」変換", "use_spelling_correction")
            rows.toggle("打ち間違いを直す", "learn_typing_corrections")
            Note("ライブ変換で直したときは、入力パネルのルビの直した文字に色を付け、その下に訂正内容を出します。")
        }
        Card("文脈での直し") {
            if live {
                Note("入力しながら文脈に合わせて確かめ、確かなところだけ直します。直した変換は Ctrl+Delete で元に戻せます。戻した直しは、次からしません。")
            } else {
                Note("スペースで変換すると、文脈に合わせて確かめてから出します。直した変換は Ctrl+Delete で元に戻せます。戻した直しは、次からしません。")
            }
            Details("zenz") { contextTuning }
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

    /// The correction by the context (Zenz): when it starts, and the
    /// conditions it is given.
    @ViewBuilder private var contextTuning: some View {
        rows.number("文脈で直し始める文字数", "zenz_live_correction_min_key_length", 2...20, "文字")
        Divider(); Text("条件フィールド").font(.headline)
        ForEach([("プロファイル", "profile"), ("トピック", "topic"), ("スタイル", "style"), ("設定", "settings")],
                id: \.1) { label, field in
            SettingRow(label) {
                ConditionField(store: store, label: label, key: "zenz_live_correction_" + field)
                    .frame(maxWidth: 240)
            }
        }
        Note("入力する文に合わない内容を書くと、変換の精度が下がります。")
    }
}
