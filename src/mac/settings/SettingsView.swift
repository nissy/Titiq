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
        case .appearance: return ("表示と外観", "textformat")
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
    private static let resetEffects = """
        シークレットモードとプレゼンテーションモードが解除され、学習、入力履歴の記録・利用、キーによる予測が有効になります。
        読みがなだけの表示と予測候補の自動表示はオフになります。
        """
    private static let deletionEffects = """
        「削除」を押すとすぐに削除されます。環境設定でキャンセルしても元に戻せません。
        """
    private struct Confirmation {
        let title: String
        let message: String
        let button: String
        init(_ title: String, _ message: String, _ button: String) {
            self.title = title
            self.message = message
            self.button = button
        }
    }
    private static let confirmations: [String: Confirmation] = [
        "reset": Confirmation("設定を初期値に戻しますか？", """
            カスタムキー設定、使用中のローマ字テーブル、英字表記辞書、外部辞書の登録設定も初期化されます。
            ユーザー辞書、保存したローマ字の個人プリセット、学習データと入力履歴は残ります。

            \(resetEffects)

            「適用」または「OK」を押すと初期値が保存されます。
            """, "初期値に戻す"),
        "recover": Confirmation("読み込めない設定を初期値で上書きしますか？", """
            以前の設定は失われます。上書きするとすぐに保存されます。

            \(resetEffects)
            """, "初期値で上書き"),
        "clearHistory": Confirmation("変換の学習データを削除しますか？", """
            選んだ候補の学習、打ち間違いの訂正、元に戻した補正の記録を削除します。
            読み込める入力履歴とユーザー辞書は残ります。破損して読めない入力履歴は削除されることがあります。

            \(deletionEffects)
            """, "削除"),
        "clearPrediction": Confirmation("すべての入力履歴を削除しますか？", """
            すべての入力履歴と、打ち間違いの訂正を学習した記録を削除します。

            \(deletionEffects)
            """, "削除"),
        "clearUnused": Confirmation("未使用の入力履歴を削除しますか？", """
            使用回数が0回と記録されている入力履歴が対象です。最近の履歴も含まれます。

            \(deletionEffects)
            """, "削除")
    ]
    func confirm(_ action: String) {
        let generation = store.generation
        guard let info = Self.confirmations[action], let parentWindow else { return }
        let alert = NSAlert()
        alert.messageText = info.title
        alert.informativeText = info.message
        let cancel = alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: info.button)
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
        SettingRow("変換の学習") {
            Button("変換の学習データを削除…") { confirm("clearHistory") }
        }
        Note("変換で選んだ候補を覚えた記録です。次の変換で先に出すのに使います。")
        SettingRow("入力履歴") {
            Button("未使用の入力履歴を削除…") { confirm("clearUnused") }
            Button("すべての入力履歴を削除…") { confirm("clearPrediction") }
        }
        Note("確定した文の記録です。予測候補の自動表示や、手動で呼び出す予測に使います。")
    }

    var dictionary: some View { dictionary(openEditor: { editor = $0 }) }

    @ViewBuilder func dictionary(openEditor: @escaping (Editor) -> Void) -> some View {
        Card("ユーザー辞書") {
            Button("ユーザー辞書を編集…") { runAction("dictionary_tool") }
        }
        Card("英字表記辞書") {
            Toggle("英字表記辞書を有効にする", isOn: store.toggle("enable_english_input_exceptions"))
            Button("表記辞書を管理…") { openEditor(.english) }
        }
        Card("外部辞書") {
            HStack {
                Toggle("外部 TSV 辞書を使用する", isOn: store.toggle("enable_external_dictionary"))
                Spacer(); Button("外部辞書の設定…") { openEditor(.external) }
            }
            Text("登録済み：\(store.rows("external_dictionary_source_options").count) ファイル")
                .font(.caption).foregroundStyle(.secondary)
        }
        Card("学習") {
            Picker("変換の学習と入力履歴", selection: store.integer("history_learning_level")) {
                Text("学習する").tag(0)
                Text("これまでの学習結果だけを使う").tag(1)
                Text("学習結果を使わず、新たに記録しない").tag(2)
            }.pickerStyle(.radioGroup)
            Note("「これまでの学習結果だけを使う」では、以前の入力履歴を手動の予測にも使います。")
            Toggle("確定直後に取り消した変換は学習しない", isOn: store.toggle("preserve_learning_on_commit_undo", inverted: true))
        }
        Card("履歴の管理") {
            historyActions
            Divider()
            Note("非表示にした候補は、ユーザー辞書の「非表示候補」に登録されます。再表示するには、その辞書から該当する単語を削除してください。")
        }
    }
    @ViewBuilder private var privacy: some View {
        Card("シークレットモード") {
            Toggle("シークレットモードを有効にする", isOn: store.toggle("incognito_mode"))
            Text("学習と入力履歴の記録・利用を一時停止し、ユーザー辞書を使わないようにします。").foregroundStyle(.secondary)
        }
        Card("プレゼンテーションモード") {
            Toggle("予測候補の表示を一時停止する", isOn: store.toggle("presentation_mode"))
            Note("入力中の予測候補と、Tab キーなどで呼び出す予測を一時停止します。学習と入力履歴の記録は「辞書と学習」の設定に従います。シークレットモード中は記録しません。")
        }
    }
}
