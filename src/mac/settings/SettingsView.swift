// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

enum Category: Int, CaseIterable {
    // In the order of the sidebar. The numbers are those of the pages these
    // took over (Config.SettingsDialogCategory), so a page that was open before
    // an update opens as its successor.
    case general = 0, appearance = 3, conversion = 4, dictionary = 1, privacy = 5
    /// The page for a stored number; the former "Zenz 補正" (2) is part of 変換,
    /// and the former "その他" (6) is part of 一般.
    init(stored: Int) { self = stored == 2 ? .conversion : Category(rawValue: stored) ?? .general }
    var label: (title: String, symbol: String) {
        switch self {
        case .general: return ("一般", "gearshape")
        case .appearance: return ("入力外観", "textformat")
        case .conversion: return ("変換", "arrow.triangle.2.circlepath")
        case .dictionary: return ("辞書と学習", "book")
        case .privacy: return ("プライバシー", "hand.raised")
        }
    }
}

enum Editor: String, Identifiable {
    case keys = "キー設定", roman = "ローマ字テーブル", english = "英字表記辞書"
    case external = "外部辞書"
    var id: Self { self }
}

struct SettingsView: View {
    @ObservedObject var store: SettingsStore
    weak var window: NSWindow?
    let close: () -> Void
    private var page: Category {
        get { Category(stored: store.number("settings_dialog_category")) }
        nonmutating set {
            leaveInput(in: parentWindow)
            store.set("settings_dialog_category", newValue.rawValue)
        }
    }
    @FocusState private var focusedCategory: Category?
    @State var editor: Editor?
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
        guard let failure = store.action(name) else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = failure.title
        alert.informativeText = failure.message
        alert.addButton(withTitle: "閉じる")
        if let parentWindow { alert.beginSheetModal(for: parentWindow) }
    }
    private let confirmations: [String: (title: String, message: String?)] = [
        "reset": ("設定を初期値に戻しますか？ 個人辞書・学習データは保持されます。", """
            シークレットモードが解除され、学習機能と入力履歴の記録・参照・自動表示が有効になります。
            以前の設定で入力履歴の予測を停止していた場合は、停止を維持します。
            """),
        "recover": ("読み込めない設定を初期値で上書きしますか？", """
            直ちに保存します。シークレットモードが解除され、変換の学習が有効になります。
            以前の設定は失われます。入力履歴の予測と新規記録は引き続き停止します。
            """),
        "clearHistory": ("変換学習を削除しますか？", """
            入力履歴は保持されます。

            入力履歴を削除するには、「全入力履歴を削除…」を選んでください。
            """),
        "clearPrediction": ("すべての入力履歴を削除しますか？", nil),
        "clearUnused": ("未使用の入力履歴を削除しますか？", nil)
    ]
    private var unifyMessage: String {
        let change = store.number("history_learning_level") == 0
            ? "以前の入力履歴を予測に使い、今後確定する文を記録します。"
            : "以前の入力履歴を予測に使います。学習機能を「有効」にすると、新たな記録も始まります。"
        return """
            \(change)
            入力履歴の自動表示はオフで始まります。旧版に戻すと、自動で表示されることがあります。

            直ちに保存します。統一後は、入力履歴だけの記録と参照を停止する設定には戻せません。
            """
    }
    func confirm(_ action: String) {
        let generation = store.generation
        let info: (title: String, message: String?)?
        if action == "unify" {
            guard store.canUnifyHistory else { return }
            info = ("入力履歴の予測を学習機能に統一しますか？", unifyMessage)
        } else {
            info = confirmations[action]
        }
        guard let info, let parentWindow else { return }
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
            guard response == .alertSecondButtonReturn, store.generation == generation else { return }
            switch action {
            case "reset": store.reset()
            case "unify": store.unifyHistory()
            case "recover": store.recoverConfig()
            default: runAction(action)
            }
        }
        cancel.keyEquivalent = "\r"
    }

    @discardableResult private func save() -> Bool { finishInput(in: parentWindow) && store.save() }

    @ViewBuilder var body: some View {
        Group {
            if store.loaded && store.needsRecovery {
                recovery
            } else {
                pages
            }
        }
        .alert("Titiq 環境設定", isPresented: Binding(get: { store.error != nil }, set: {
            if !$0 { store.error = nil }
        })) {
            Button("再読み込み") { store.reload() }
            Button("閉じる", role: .cancel) {}
        } message: { Text(store.error ?? "") }
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("設定を読み込めませんでした").font(.headline)
            Text("学習と履歴の利用を停止しています。設定を復旧してから再読み込みするか、初期値に戻してください。")
            HStack {
                Button("再読み込み") { store.reload() }
                Button("初期値に戻す…") { confirm("recover") }
                Button("キャンセル", action: close).keyboardShortcut(.cancelAction)
            }
            Divider()
            historyActions
        }.padding(25)
    }

    private var pages: some View {
        let selected = page
        return HStack(spacing: 0) {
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
                .disabled(!store.loaded)
                .onMoveCommand { direction in
                    guard store.loaded, focusedCategory != nil, let index = Category.allCases.firstIndex(of: selected),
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
                        case .appearance: AppearancePage(store: store)
                        case .conversion: ConversionPage(store: store)
                        case .dictionary: dictionary
                        case .privacy: privacy
                        }
                    }.padding(.horizontal, 25).padding(.vertical, 20).frame(maxWidth: .infinity, alignment: .leading)
                }.id(selected).background(Color(nsColor: .textBackgroundColor)).disabled(!store.loaded)
                Divider()
                HStack {
                    if store.loaded {
                        Button("初期値に戻す") { confirm("reset") }
                    } else {
                        Button("再読み込み") { store.reload() }
                    }
                    Spacer()
                    Button("キャンセル", action: close).keyboardShortcut(.cancelAction)
                    Button("適用") { save() }
                        .disabled(!store.loaded || !(store.dirty || store.hasUnfinishedInput))
                    Button("OK") { if save() { close() } }
                        .keyboardShortcut(.defaultAction).disabled(!store.loaded)
                }.padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
        .sheet(item: $editor) { destination in EditorSheet(editor: destination, store: store) }
    }
}

extension SettingsView {
    @ViewBuilder private var historyActions: some View {
        SettingRow("変換学習") {
            Button("学習履歴のクリア…") { confirm("clearHistory") }
        }
        Note("変換で選んだ候補を覚えた記録です。次の変換で先に出すのに使います。")
        SettingRow("入力履歴") {
            Button("未使用の履歴を削除…") { confirm("clearUnused") }
            Button("全入力履歴を削除…") { confirm("clearPrediction") }
        }
        Note("確定した文の記録です。入力履歴からのサジェストに使います。")
    }

    @ViewBuilder private var historyMigration: some View {
        Note("以前の設定で入力履歴の記録と予測を停止中です。変換の学習は「学習機能」に従います。")
        Note("「打ち間違いを直す」が有効なら、選んだ訂正の読み・表記や前の語との関連を覚えることがあります。履歴予測を再び有効にすると、その語が出る場合があります。")
        Button("学習機能に統一…") { confirm("unify") }.disabled(!store.canUnifyHistory)
        if store.number("history_learning_level") == 2 {
            Note("学習機能が無効の間は統一できません。")
        } else if store.dirty || store.hasUnfinishedInput {
            Note("変更を適用するか、キャンセルしてから改めて統一してください。")
        }
    }

    var dictionary: some View { dictionary(openEditor: { editor = $0 }) }

    @ViewBuilder func dictionary(openEditor: @escaping (Editor) -> Void) -> some View {
        Card("学習") {
            ChoiceRow("学習機能", ["有効", "有効（新規学習はしない）", "無効"], store.integer("history_learning_level"))
            if store.historyPending { historyMigration }
            Toggle("確定してすぐ取り消した変換は覚えない", isOn: store.toggle("preserve_learning_on_commit_undo", inverted: true))
            Divider()
            historyActions
            Divider()
            Note("非表示にした候補は、ユーザー辞書の「非表示候補」に登録されます。再表示するには、その辞書から該当する単語を削除してください。")
        }
        Card("ユーザー辞書") {
            Button("ユーザー辞書を編集…") { runAction("dictionary_tool") }
        }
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
    }
    @ViewBuilder private var privacy: some View {
        Card("シークレットモード") {
            Toggle("シークレットモードを有効にする", isOn: store.toggle("incognito_mode"))
            Text("一時的に学習機能（文脈での直しの学習を含む）、入力履歴からのサジェスト機能、ユーザー辞書機能を無効にします。").foregroundStyle(.secondary)
        }
        Card("プレゼンテーションモード") {
            Toggle("一時的にすべてのサジェスト機能を無効にする", isOn: store.toggle("presentation_mode"))
            Note("Tab で呼び出す予測も停止します。学習の設定は変わりません。")
        }
    }
}
