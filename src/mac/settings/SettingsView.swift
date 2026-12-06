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
    case external = "外部辞書", feedback = "フィードバック学習データ"
    var id: Self { self }
}

struct SettingsView: View {
    @ObservedObject var store: SettingsStore
    weak var window: NSWindow?
    let close: () -> Void
    private var page: Category {
        get { Category(rawValue: store.number("settings_dialog_category")) ?? .general }
        nonmutating set { store.set("settings_dialog_category", newValue.rawValue) }
    }
    @FocusState private var focusedCategory: Category?
    @State private var editor: Editor?
    func romanEditor() -> Editor? {
        if let error = romanEditorError(store) {
            store.error = error
            return nil
        }
        return .roman
    }
    private var parentWindow: NSWindow? {
        window ?? NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow ?? NSApp.mainWindow ??
            NSApp.orderedWindows.first { $0.isVisible && $0.canBecomeMain }
    }

    private func runAction(_ name: String) {
        guard let message = store.action(name) else { return }
        let alert = NSAlert()
        alert.alertStyle = name == "dictionary_cost_inspector" ? .warning : .critical
        alert.messageText = message
        alert.addButton(withTitle: "閉じる")
        if let parentWindow { alert.beginSheetModal(for: parentWindow) }
    }
    private let confirmations: [String: (title: String, message: String?)] = [
        "reset": ("設定を初期値に戻しますか？ 個人辞書・学習データは保持されます。", nil),
        "clearHistory": ("Mozc の変換学習を削除しますか？", """
            Zenz の結果から Mozc に反映された変換学習も削除します。入力履歴と Zenz の学習データは保持されます。

            入力履歴を削除するには、「サジェスト」の「全入力履歴を削除…」を選んでください。
            Zenz の学習データは、「入力補助」の「フィードバック学習データ」にある「管理…」で確認できます。
            """),
        "clearPrediction": ("すべての入力履歴を削除しますか？", nil),
        "clearUnused": ("未使用の入力履歴を削除しますか？", nil)
    ]
    private func confirm(_ action: String) {
        guard let info = confirmations[action], let parentWindow else { return }
        let alert = NSAlert()
        alert.messageText = info.title
        alert.informativeText = info.message ?? ""
        let cancel = alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "実行")
        // An AppKit button has one key equivalent. Escape also cancels this sheet.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === alert.window, event.charactersIgnoringModifiers == "\u{1b}",
                  event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return event }
            cancel.performClick(nil)
            return nil
        }
        alert.beginSheetModal(for: parentWindow) { response in
            if let monitor { NSEvent.removeMonitor(monitor) }
            guard response == .alertSecondButtonReturn else { return }
            if action == "reset" { store.reset() } else { runAction(action) }
        }
        cancel.keyEquivalent = "\r"
    }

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
                            .background(selected == category ? Color.accentColor : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).focused($focusedCategory, equals: category)
                        .accessibilityAddTraits(category == selected ? .isSelected : [])
                }
                Spacer()
            }.padding(.horizontal, 10).padding(.top, 14).frame(width: 200)
                .background(Color(nsColor: .windowBackgroundColor))
                .onMoveCommand { direction in
                    guard focusedCategory != nil, let index = Category.allCases.firstIndex(of: selected),
                          direction == .up || direction == .down else { return }
                    let offset = direction == .up ? -1 : 1
                    let next = Category.allCases[min(Category.allCases.count - 1, max(0, index + offset))]
                    page = next; focusedCategory = next
                }
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        Label(selected.label.title, systemImage: selected.label.symbol)
                            .font(.system(size: 19, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        switch selected {
                        case .general: general
                        case .dictionary: dictionary
                        case .input: InputPage(store: store) { editor = .feedback }
                        case .appearance: AppearancePage(store: store)
                        case .suggestions: suggestions
                        case .privacy: privacy
                        case .other:
                            startup
                            #if MOZCOT_DEBUG_SETTINGS
                            Card("ログ") { ChoiceRow("ログレベル（デバッグ）", ["0", "1", "2"], store.integer("verbose_level")) }
                            #endif
                        }
                    }.padding(.horizontal, 25).padding(.vertical, 20).frame(maxWidth: .infinity, alignment: .leading)
                }.id(selected).background(Color(nsColor: .textBackgroundColor)).disabled(!store.loaded)
                Divider()
                HStack {
                    Button("初期値に戻す") { confirm("reset") }.disabled(!store.loaded)
                    Spacer()
                    Button("キャンセル", action: close).keyboardShortcut(.cancelAction)
                    Button("適用") { store.save() }.disabled(!store.loaded || !store.dirty)
                    Button("OK") { if store.save() { close() } }
                        .keyboardShortcut(.defaultAction).disabled(!store.loaded)
                }.padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .sheet(item: $editor) { destination in EditorSheet(editor: destination, store: store) }
        .alert("Mozcot 環境設定", isPresented: Binding(get: { store.error != nil }, set: {
            if !$0 { store.error = nil }
        })) {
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
                    let preset = store.number("session_keymap")
                    return preset < 0 ? 3 : preset
                }, set: store.selectKeymap)) {
                    let presets = ["カスタム", "ATOK", "MS-IME", "ことえり", "モバイル", "ChromeOS", "macOS"]
                    ForEach(Array(presets.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                }.labelsHidden().fixedSize()
                Button("編集…") { editor = .keys }.accessibilityLabel("キー設定を編集")
            }
            Divider()
            SettingRow("ローマ字テーブル") {
                Picker("ローマ字テーブル", selection: Binding(get: { romanSelection(store) }, set: { id in
                    if id == "custom" { applyRomanPreset(id, store); return }
                    if romanSelection(store) == "custom" && !confirmChange("カスタムのローマ字テーブルを切り替えますか？", "切り替える") { return }
                    applyRomanPreset(id, store)
                })) {
                    ForEach(romanOptions(store), id: \.id) { Text($0.name).tag($0.id) }
                }.labelsHidden().fixedSize()
                Button("編集…") { editor = romanEditor() }.accessibilityLabel("ローマ字テーブルを編集")
            }.disabled(!store.usesRomanInput)
        }
    }
    var dictionary: some View { dictionary(openEditor: { editor = $0 }) }

    @ViewBuilder func dictionary(openEditor: @escaping (Editor) -> Void) -> some View {
        Card("学習") {
            ChoiceRow("学習機能", ["有効", "有効（新規学習はしない）", "無効"], store.integer("history_learning_level"))
            Button("学習履歴のクリア…") { confirm("clearHistory") }
            Toggle("変換確定直後の取り消しによる学習削除", isOn: store.toggle("preserve_learning_on_commit_undo", inverted: true))
            Text("Zenzの学習は「入力補助」の「Zenz 学習」で設定・管理できます。").font(.caption)
            Text("非表示にした候補は、ユーザー辞書の「非表示候補」に登録されます。再表示するには、その辞書から該当する単語を削除してください。").font(.caption)
        }
        Card("ユーザー辞書") { Button("ユーザー辞書を編集…") { runAction("dictionary_tool") } }
        Card("外部辞書") {
            HStack {
                Toggle("外部 TSV 辞書を使用する", isOn: store.toggle("enable_external_dictionary"))
                Spacer(); Button("外部辞書の設定…") { openEditor(.external) }
            }
            Text("登録済み：\(store.rows("external_dictionary_source_options").count) ファイル")
                .font(.caption).foregroundStyle(.secondary)
        }
        Card("英字表記辞書") {
            Toggle("英字表記辞書を有効にする", isOn: store.toggle("enable_english_input_exceptions"))
            Button("表記辞書を管理…") { openEditor(.english) }
        }
        Card("用例辞書") { Toggle("同音異義語辞書", isOn: store.toggle("information_list_config.use_local_usage_dictionary")) }
        Card("特殊変換") {
            let columns = Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(special, id: \.0) { key, label in Toggle(label, isOn: store.toggle(key)) }
            }
        }
        Card("辞書の解析") {
            Text("単語コストや文脈IDを調べます").foregroundStyle(.secondary)
            Button("辞書コスト検索（読み取り専用）…") { runAction("dictionary_cost_inspector") }
        }
    }
    private let special = [("use_single_kanji_conversion", "単漢字変換"), ("use_emoji_conversion", "絵文字変換"),
        ("use_symbol_conversion", "記号変換"), ("use_date_conversion", "日付変換"),
        ("use_emoticon_conversion", "顔文字変換"), ("use_number_conversion", "特殊数字変換"),
        ("use_t13n_conversion", "カタカナ英語変換"), ("use_calculator", "計算機機能"),
        ("use_zip_code_conversion", "郵便番号変換"), ("use_spelling_correction", "「もしかして」変換"),
        ("learn_typing_corrections", "「打ち間違え」変換")]
    var startup: some View {
        Card("スタートアップ") { Toggle("ログイン時に変換エンジンプログラムを起動する", isOn: store.toggle("startup")) }
    }
    @ViewBuilder var suggestions: some View {
        Card("サジェストの種類") {
            Toggle("入力履歴からのサジェスト自動表示を有効にする", isOn: store.toggle("use_history_suggest"))
            HStack {
                Button("未使用の履歴を削除…") { confirm("clearUnused") }
                Button("全入力履歴を削除…") { confirm("clearPrediction") }
            }
            Toggle("システム辞書からのサジェスト自動表示を有効にする", isOn: store.toggle("use_dictionary_suggest"))
            Toggle("リアルタイム変換を有効にする", isOn: store.toggle("use_realtime_conversion"))
        }
        Card("その他の設定") {
            SettingsNumberRow(label: "サジェストの最大候補数",
                              value: store.boundedInteger("suggestions_size", in: 1...9), range: 1...9)
        }
    }
    @ViewBuilder private var privacy: some View {
        Card("シークレットモード") {
            Toggle("シークレットモードを有効にする", isOn: store.toggle("incognito_mode"))
            Text("一時的に学習機能（Zenz学習を含む）、入力履歴からのサジェスト機能、ユーザー辞書機能を無効にします。").foregroundStyle(.secondary)
        }
        Card("プレゼンテーションモード") {
            let suggestionKeys = ["use_history_suggest", "use_dictionary_suggest", "use_realtime_conversion"]
            Toggle("一時的にすべてのサジェスト機能を無効にする", isOn: store.toggle("presentation_mode"))
                .disabled(!suggestionKeys.contains(where: store.bool))
        }
    }
}
