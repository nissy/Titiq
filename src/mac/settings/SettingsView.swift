// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

enum Category: Int, CaseIterable {
    case general = 0, dictionary = 1, input = 2, appearance = 3
    case suggestions = 4, privacy = 5, other = 6
    var label: (title: String, symbol: String) {
        switch self {
        case .general: return ("一般", "gearshape")
        case .dictionary: return ("辞書", "book")
        case .input: return ("入力補助", "square.and.pencil")
        case .appearance: return ("入力外観", "textformat")
        case .suggestions: return ("サジェスト", "sparkles")
        case .privacy: return ("プライバシー", "hand.raised")
        case .other: return ("その他", "ellipsis.circle")
        }
    }
}

enum Editor: String, Identifiable {
    case keys = "キー設定", roman = "ローマ字テーブル", english = "英字表記辞書"
    case customRoman = "カスタムローマ字テーブル"
    case external = "外部辞書", feedback = "フィードバック学習データ"
    var id: Self { self }
}

struct SettingsView: View {
    @ObservedObject var store: SettingsStore
    let close: () -> Void
    private var page: Category {
        get { Category(rawValue: store.number("settings_dialog_category")) ?? .general }
        nonmutating set { store.set("settings_dialog_category", newValue.rawValue) }
    }
    @FocusState private var focusedCategory: Category?
    @State private var editor: Editor?
    @State private var confirm: String?
    private func openRequestedEditor() {
        guard store.requestsExternalDictionary, editor == nil || editor == .external else { return }
        page = .dictionary
        editor = .external
        store.requestsExternalDictionary = false
    }
    private let confirmations = [
        "reset": "設定を初期値に戻しますか？ 個人辞書・学習データは保持されます。",
        "clearHistory": "Mozcの変換学習を削除しますか？ Zenzの結果から反映した変換学習も削除されます。",
        "clearPrediction": "すべての入力履歴を削除しますか？", "clearUnused": "未使用の入力履歴を削除しますか？"]
    var body: some View {
        let selected = page
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Category.allCases, id: \.self) { category in
                    Button {
                        page = category; focusedCategory = category
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: category.label.symbol).frame(width: 18)
                            Text(category.label.title)
                        }.padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                            .foregroundColor(selected == category ? .white : .primary)
                            .background(selected == category ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).focused($focusedCategory, equals: category)
                        .accessibilityAddTraits(category == selected ? .isSelected : [])
                }
                Spacer()
            }.padding(.horizontal, 10).padding(.top, 14).frame(width: 200)
                .background(Color(nsColor: .windowBackgroundColor))
                .onMoveCommand { direction in
                    guard focusedCategory != nil, let i = Category.allCases.firstIndex(of: selected),
                          direction == .up || direction == .down else { return }
                    let next = Category.allCases[min(Category.allCases.count-1, max(0,i + (direction == .up ? -1 : 1)))]
                    page = next; focusedCategory = next
                }
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        Label(selected.label.title, systemImage: selected.label.symbol).font(.system(size: 19, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        switch selected {
                        case .general: general
                        case .dictionary: dictionary
                        case .input: InputPage(store: store) { editor = .feedback }
                        case .appearance: AppearancePage(store: store)
                        case .suggestions: suggestions
                        case .privacy: privacy
                        case .other:
                            Card("スタートアップ") { Toggle("ログイン時に変換エンジンプログラムを起動する", isOn: store.toggle("startup")) }
                            #if MOZCOT_DEBUG_SETTINGS
                            Card("ログ") { ChoiceRow("ログレベル（デバッグ）", ["0","1","2"], store.integer("verbose_level")) }
                            #endif
                        }
                    }.padding(.horizontal, 25).padding(.vertical, 20).frame(maxWidth: .infinity, alignment: .leading)
                }.id(selected).background(Color(nsColor: .textBackgroundColor)).disabled(!store.loaded)
                Divider()
                HStack {
                    Button("初期値に戻す") { confirm = "reset" }.disabled(!store.loaded)
                    Spacer()
                    Button("キャンセル", action: close).keyboardShortcut(.cancelAction)
                    Button("適用") { store.save() }.disabled(!store.loaded || !store.dirty)
                    Button("OK") { if store.save() { close() } }.keyboardShortcut(.defaultAction).disabled(!store.loaded)
                }.padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .onAppear(perform: openRequestedEditor)
        .onChange(of: store.requestsExternalDictionary) { _ in openRequestedEditor() }
        .onChange(of: editor) { _ in openRequestedEditor() }
        .sheet(item: $editor) { destination in EditorSheet(editor: destination, store: store) }
        .alert(confirm.flatMap { confirmations[$0] } ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { action in
            Button("キャンセル", role: .cancel) {}
            Button("実行") { if action == "reset" { store.reset() } else { store.action(action) } }
        }
        .alert("Mozcot 環境設定", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("再読み込み") { store.reload() }
            Button("閉じる", role: .cancel) {}
        } message: { Text(store.error ?? "") }
    }

    @ViewBuilder private var general: some View {
        Card("基本設定", spacing: 5) {
            ChoiceRow("ローマ字入力・かな入力", ["ローマ字入力", "かな入力"], store.integer("preedit_method"))
            Divider()
            ChoiceRow("句読点", ["、。", "，．", "、．", "，。"], store.integer("punctuation_method"))
            Divider()
            ChoiceRow("記号", ["「」・", "[]／", "「」／", "[]・"], store.integer("symbol_method"))
            Divider()
            ChoiceRow("¥キーで入力する文字", ["円記号 (¥)", "バックスラッシュ"], store.integer("yen_sign_character"))
            Divider()
            ChoiceRow("スペースの入力", ["入力モードに従う", "全角", "半角"], store.integer("space_character_form"))
            Divider()
            ChoiceRow("候補選択ショートカット", ["なし", "1 – 9", "A – L"], store.integer("selection_shortcut"))
            Divider()
            ChoiceRow("テンキーからの入力", ["入力モードに従う", "全角", "半角", "直接入力"], store.integer("numpad_character_form"))
        }
        Card("キー設定", spacing: 5) {
            SettingRow("キー設定の選択") {
                Picker("キー設定の選択", selection: Binding<Int>(get: {
                    let n = store.number("session_keymap"); return n < 0 ? 3 : n
                }, set: store.selectKeymap)) {
                    ForEach(Array(["カスタム","ATOK","MS-IME","ことえり"].enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                    if store.number("session_keymap") == 4 { Text("モバイル").tag(4) }
                    if store.number("session_keymap") == 5 { Text("ChromeOS").tag(5) }
                }.labelsHidden().fixedSize()
                Button("編集…") { editor = .keys }.accessibilityLabel("キー設定を編集")
            }
            Divider()
            SettingRow("ローマ字テーブル") {
                Picker("ローマ字テーブル", selection: Binding(get: { romanSelection(store) }, set: { id in
                    if id == "custom" { editor = .customRoman; return }
                    if romanSelection(store) == "custom" && !confirmChange("カスタムのローマ字テーブルを切り替えますか？","切り替える") { return }
                    applyRomanPreset(id, store)
                })) {
                    ForEach(romanOptions(store), id: \.id) { Text($0.name).tag($0.id) }
                }.labelsHidden().fixedSize()
                Button("編集…") { editor = .roman }.accessibilityLabel("ローマ字テーブルを編集")
            }.disabled(!store.usesRomanInput)
        }
    }
    @ViewBuilder private var dictionary: some View {
        Card("学習") {
            ChoiceRow("学習機能", ["有効", "有効（新規学習はしない）", "無効"], store.integer("history_learning_level"))
            Button("学習履歴のクリア…") { confirm = "clearHistory" }
            Toggle("変換確定直後の取り消しによる学習削除", isOn: store.toggle("preserve_learning_on_commit_undo", inverted: true))
            Text("Zenzの学習は「入力補助」の「Zenz 学習」で設定・管理できます。").font(.caption)
            Text("非表示にした候補は、ユーザー辞書の「非表示候補」に登録されます。再表示するには、その辞書から該当する単語を削除してください。").font(.caption)
        }
        Card("ユーザー辞書") { Button("ユーザー辞書を編集…") { store.action("dictionary_tool") } }
        Card("外部辞書") {
            HStack {
                Toggle("外部 TSV 辞書を使用する", isOn: store.toggle("enable_external_dictionary"))
                Spacer(); Button("外部辞書の設定…") { editor = .external }
            }
            Text("登録済み：\(store.rows("external_dictionary_source_options").count) ファイル").font(.caption).foregroundStyle(.secondary)
        }
        Card("英字表記辞書") {
            Toggle("英字表記辞書を有効にする", isOn: store.toggle("enable_english_input_exceptions"))
            Button("表記辞書を管理…") { editor = .english }
        }
        Card("用例辞書") { Toggle("同音異義語辞書", isOn: store.toggle("information_list_config.use_local_usage_dictionary")) }
        Card("特殊変換") {
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(special, id: \.0) { key, label in Toggle(label, isOn: store.toggle(key)) }
            }
        }
        Card("辞書の解析") { Text("単語コストや文脈IDを調べます").foregroundStyle(.secondary); Button("辞書コスト検索（読み取り専用）…") { store.action("dictionary_cost_inspector") } }
    }
    private let special = [("use_single_kanji_conversion","単漢字変換"),("use_emoji_conversion","絵文字変換"),
        ("use_symbol_conversion","記号変換"),("use_date_conversion","日付変換"),
        ("use_emoticon_conversion","顔文字変換"),("use_number_conversion","特殊数字変換"),
        ("use_t13n_conversion","カタカナ英語変換"),("use_calculator","計算機機能"),
        ("use_zip_code_conversion","郵便番号変換"),("use_spelling_correction","「もしかして」変換"),
        ("learn_typing_corrections","「打ち間違え」変換")]
    @ViewBuilder private var suggestions: some View {
        Card("サジェストの種類") {
            Toggle("入力履歴からのサジェスト自動表示を有効にする", isOn: store.toggle("use_history_suggest"))
            HStack {
                Button("未使用の履歴を削除…") { confirm = "clearUnused" }
                Button("全入力履歴を削除…") { confirm = "clearPrediction" }
            }
            Toggle("システム辞書からのサジェスト自動表示を有効にする", isOn: store.toggle("use_dictionary_suggest"))
            Toggle("リアルタイム変換を有効にする", isOn: store.toggle("use_realtime_conversion"))
        }
        Card("その他の設定") { NumberRow("サジェストの最大候補数", store.integer("suggestions_size"), 1...9)
     }
    }
    @ViewBuilder private var privacy: some View {
        Card("シークレットモード") {
            Toggle("シークレットモードを有効にする", isOn: store.toggle("incognito_mode"))
            Text("一時的に学習機能（Zenz学習を含む）、入力履歴からのサジェスト機能、ユーザー辞書機能を無効にします。").foregroundStyle(.secondary)
        }
        Card("プレゼンテーションモード") {
            Toggle("一時的にすべてのサジェスト機能を無効にする", isOn: store.toggle("presentation_mode"))
                .disabled(!["use_history_suggest","use_dictionary_suggest","use_realtime_conversion"].contains(where: store.bool))
        }
    }
}
