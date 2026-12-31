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
        ("use_single_kanji_conversion", "単漢字"), ("use_emoji_conversion", "絵文字"),
        ("use_symbol_conversion", "記号"), ("use_date_conversion", "日付"),
        ("use_emoticon_conversion", "顔文字"), ("use_number_conversion", "数字の特殊表記"),
        ("use_t13n_conversion", "カタカナ語の英字表記"), ("use_calculator", "計算結果"),
        ("use_zip_code_conversion", "郵便番号から住所")
    ]

    @ViewBuilder private var suggestions: some View {
        let presenting = store.bool("presentation_mode")
        let secret = store.bool("incognito_mode")
        Card("予測候補の自動表示", spacing: 7) {
            Toggle("入力履歴から表示する",
                   isOn: store.historyAvailable ? store.toggle("use_history_suggest") : .constant(false))
                .accessibilityIdentifier("use_history_suggest")
                .disabled(!store.historyAvailable)
            if store.historyAvailable {
                Note("以前入力した言葉や文が候補に出ます。\n例　おせわ → お世話になっております")
            } else {
                Note("学習が無効のため、入力履歴を記録・利用しません。")
            }
            rows.toggle("辞書から表示する", "use_dictionary_suggest")
            Note("""
                システム辞書の言葉やユーザー辞書の登録語に加え、今入力した部分だけを変換した結果も候補にします。
                例　おせわ → お世話係
                　　かいじょうのふんいき → 会場の雰囲気
                """)
            if secret { Note("シークレットモード中は、入力履歴とユーザー辞書を使いません。") }
            Note("入力中の文字全体と同じ表記の候補は、自動表示では省きます。")
            rows.number("自動で表示する候補の最大数", "suggestions_size", 1...9, "件")
            Divider()
            if presenting {
                Note("プレゼンテーションモード中は、自動表示とキーによる予測を停止します。")
            } else {
                Note("初期設定では、予測候補が出ていないときは Tab で呼び出し、自動表示中は Tab で先頭を選びます。")
                Note("手動で予測候補を開くと、入力中の文字と同じ表記も表示されることがあります。")
                Note(store.historyAvailable && !secret
                     ? "自動表示をオフにしても、手動の予測には変換結果や利用を許可した入力履歴が含まれます。"
                     : "自動表示をオフにしても、手動の予測には変換結果が含まれます。")
            }
            Note("入力履歴の記録と手動予測への利用は「辞書と学習」で設定します。")
        }
    }

    private var punctuation: some View {
        Card("句読点・記号を入力したとき") {
            Note("入力中の文字を、選んだ記号と一緒にどう扱うかを選びます。")
            Picker("句読点・記号を入力したとき", selection: $store.punctuationAction) {
                Text("何もしない").tag(SettingsStore.PunctuationAction.none)
                Text("変換する").tag(SettingsStore.PunctuationAction.convert)
                Text("確定する").tag(SettingsStore.PunctuationAction.commit)
            }.labelsHidden().pickerStyle(.radioGroup).accessibilityIdentifier("punctuation_action")
            switch store.punctuationAction {
            case .none: EmptyView()
            case .convert: rows.marks("auto_conversion_key", labels: ["。", "、", "？", "！"])
            case .commit: rows.marks("direct_commit_key", labels: ["。", "、", "？", "！", "（", "）", "「", "」", "・"])
            }
        }
    }

    private var context: some View {
        Card("文脈に応じた補正") {
            Note(live ? "入力中に、文脈に合わせて変換結果を補正します。"
                      : "変換するときに、文脈に合わせて変換結果を補正します。")
            Note("Ctrl＋Delete で補正を元に戻せます。学習が有効なときは、元に戻して確定した補正を覚え、次回から同じ補正を控えます。")
            Details("zenz") {
                rows.number("補正を開始する文字数", "zenz_live_correction_min_key_length", 2...20, "文字")
                Note("読みがこの文字数以上になると、文脈に応じた補正の対象になります。ライブ変換と通常の変換の両方に適用されます。")
                Divider()
                ProfilePicker(store: store).id(store.generation)
            }
        }
    }

    var body: some View {
        Card("ライブ変換") {
            Note("句読点・記号で「変換する」を選ぶとライブ変換がオフになります。ライブ変換をオンにすると「変換する」は「何もしない」に戻ります。「確定する」は併用できます。")
            rows.toggle("ライブ変換", "use_live_conversion")
            Note("入力中にひらがなを漢字などに自動で変換します。")
            Details("live") {
                rows.number("ライブ変換を開始する文字数", "live_conversion_min_key_length", 1...20, "文字")
                    .disabled(!live)
            }
        }
        punctuation
        suggestions
        context
        Card("入力の訂正") {
            rows.toggle("「もしかして」変換", "use_spelling_correction")
            rows.toggle("打ち間違いを直す", "learn_typing_corrections")
            Note("ライブ変換で打ち間違いを直すと、読みがなの該当箇所に色を付け、訂正内容を表示します。")
        }
        Card("特殊変換") {
            let columns = Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(special, id: \.0) { key, label in Toggle(label, isOn: store.toggle(key)) }
            }
        }
    }
}

/// Keep the field open while typing, including when it becomes empty or matches a preset.
private struct ProfilePicker: View {
    @ObservedObject var store: SettingsStore
    @State private var editing = false
    @State private var previous: String?
    private let presets = ["", "IT・プログラミング", "医療・看護", "法律・行政", "金融・会計",
                           "建築・不動産", "教育・研究", "デザイン・制作", "製造・工業"]
    private var profile: String { store.string(SettingsStore.profileKey) }
    private var custom: Bool { editing || !presets.contains(profile) }
    private var draft: Binding<String> {
        Binding(get: { profile }, set: {
            editing = true
            store.set(SettingsStore.profileKey, $0)
        })
    }
    private var choice: Binding<String?> {
        Binding(get: { custom ? nil : profile }, set: { selected in
            leaveInput(in: NSApp.keyWindow)
            if custom { previous = profile }
            editing = selected == nil
            store.set(SettingsStore.profileKey, selected ?? previous ?? "")
        })
    }

    var body: some View {
        SettingRow("よく使う分野") {
            Picker("よく使う分野", selection: choice) {
                ForEach(presets, id: \.self) { name in
                    Text(name.isEmpty ? "指定なし" : name).tag(Optional(name))
                }
                Text("自分で入力…").tag(String?.none)
            }.labelsHidden().fixedSize().accessibilityIdentifier(SettingsStore.profileKey)
        }
        if custom {
            SettingRow("分野を入力") {
                InputField(owner: store, label: "分野を入力", text: draft,
                           problem: store.profileProblem).frame(maxWidth: 240)
            }
            if let problem = store.profileProblem(profile) {
                Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                Note("例　自動車整備　　空欄は指定なし。入力は\(SettingsStore.profileLimit)文字（Unicode コードポイント）までです。")
            }
        }
        Note("仕事や趣味でよく使う分野を変換の参考にします。ほかの分野の文章では、意図しない変換が増えることがあります。")
    }
}
