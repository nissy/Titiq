// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

struct RomanOption { let id: String, name: String }
private let builtins = [
    RomanOption(id: "default", name: "標準"), RomanOption(id: "simplified_azik", name: "Simplified-AZIK"),
    RomanOption(id: "shingetsu", name: "新月配列"), RomanOption(id: "seoto", name: "せおと配列"),
    RomanOption(id: "seoto_plus", name: "せおと配列 Plus"), RomanOption(id: "custom", name: "カスタム")
]
private func options(_ personal: [[String: Any]]) -> [RomanOption] {
    builtins + personal.compactMap { row in
        guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
        return RomanOption(id: "user:" + id, name: name)
    }
}
func romanOptions(_ store: SettingsStore) -> [RomanOption] { options(store.rows("user_roman_table_presets")) }
func romanSelection(_ store: SettingsStore) -> String {
    let id = store.string("roman_table_preset_id")
    return id.isEmpty ? (store.string("custom_roman_table").isEmpty ? "default" : "custom") : id
}
private func storedRomanTable(_ id: String, _ store: SettingsStore, _ personal: [[String: Any]]) -> String? {
    if id == "custom", !store.string("custom_roman_table").isEmpty { return store.string("custom_roman_table") }
    if id.hasPrefix("user:") {
        let row = personal.first { $0["id"] as? String == String(id.dropFirst(5)) }
        return row?["table"] as? String
    }
    return nil
}
private func romanContents(_ id: String, _ store: SettingsStore, _ personal: [[String: Any]]) -> String {
    if let encoded = storedRomanTable(id, store, personal) { return decodeTable(encoded) }
    if id.hasPrefix("user:") { return "" }
    return store.client.romanTable(["custom", "default"].contains(id) ? "" : id)
}
private func presetError(_ id: String, text: String, store: SettingsStore) -> String? {
    if text.isEmpty { return "このローマ字プリセットのテーブルを読み込めませんでした。" }
    return store.client.romanError(text, personal: id.hasPrefix("user:"))
}

func romanEditorError(_ store: SettingsStore) -> String? {
    let encoded = store.string("custom_roman_table")
    if encoded.isEmpty { return presetError("default", text: store.client.romanTable(""), store: store) }
    guard let bytes = Data(base64Encoded: encoded), let text = decodeTableBytes(bytes) else {
        return "ローマ字テーブルの文字コードが正しくありません。"
    }
    return store.client.romanError(text, personal: false)
}

@discardableResult func applyRomanPreset(_ id: String, _ store: SettingsStore) -> Bool {
    if id == "custom", !store.string("custom_roman_table").isEmpty {
        store.set("roman_table_preset_id", "")
        return true
    }
    let text = romanContents(id, store, store.rows("user_roman_table_presets"))
    if let error = presetError(id, text: text, store: store) { store.error = error; return false }
    store.set("custom_roman_table", id == "default" ? "" : encodeTable(text))
    store.set("roman_table_preset_id", ["custom", "default"].contains(id) ? "" : id)
    return true
}

struct RomanTableDraft {
    var preset: String
    var personal: [[String: Any]]
    var rows: [RuleRow]
    var modified = false
    private var source: String
    private var unreadableSource: Data?
    private var template: RuleDocument

    init(store: SettingsStore) {
        personal = store.rows("user_roman_table_presets")
        let encoded = store.string("custom_roman_table")
        preset = encoded.isEmpty ? "default" : romanSelection(store)
        source = encoded.isEmpty ? store.client.romanTable("") : decodeTable(encoded)
        if !encoded.isEmpty, source.isEmpty { unreadableSource = Data(base64Encoded: encoded) }
        template = RuleDocument(source, format: .roman)
        rows = template.rows
    }

    mutating func insert(_ row: RuleRow, at position: RuleInsertion = .end) {
        template.insert(row, into: &rows, at: position)
        modified = true
    }

    var document: String { modified ? template.render(rows) : source }
    var hasRuleEdits: Bool { preset != "custom" && modified && !document.utf8.elementsEqual(source.utf8) }
    var displayedPreset: String { hasRuleEdits && !preset.hasPrefix("user:") ? "custom" : preset }
    var canOverwritePreset: Bool { preset.hasPrefix("user:") && hasRuleEdits }
    var canInsert: Bool { rows.count < 10000 }
    var canCreatePreset: Bool { !rows.isEmpty && personal.count < 16 }
    var usesCapitalInput: Bool {
        rows.contains { row in
            row.cells[0].unicodeScalars.contains {
                (65...90).contains($0.value) || (0xff21...0xff3a).contains($0.value)
            }
        }
    }
    var exportData: Data? {
        if source.isEmpty && rows.isEmpty { return unreadableSource }
        return Data(document.utf8)
    }

    mutating func load(_ text: String, preset id: String) {
        unreadableSource = nil
        source = text
        template = RuleDocument(text, format: .roman)
        rows = template.rows
        preset = id
        modified = id == "custom"
    }

    mutating func importTable(_ text: String, store: SettingsStore) throws {
        if let error = store.client.romanError(text, personal: false) { throw EditorInputError(error) }
        load(text, preset: "custom")
    }

    mutating func savedPreset(_ id: String, text: String) {
        unreadableSource = nil
        source = text
        template = RuleDocument(text, format: .roman, rowIDs: rows.map(\.id))
        rows = template.rows
        preset = "user:" + id
        modified = false
    }

    mutating func updatePersonalPresets(_ updated: [[String: Any]]) {
        personal = updated
        guard preset.hasPrefix("user:") else { return }
        let id = String(preset.dropFirst(5))
        if !updated.contains(where: { $0["id"] as? String == id }) {
            selectCustom()
        }
    }

    mutating func selectCustom() {
        preset = "custom"
        modified = true
    }

    func stage(in store: SettingsStore, reportError: (String) -> Void = { editorError($0) }) -> Bool {
        let text = document
        let active = text.utf8.elementsEqual(source.utf8) ? preset : "custom"
        if let error = store.client.romanError(text, personal: false) {
            reportError(error)
            return false
        }
        store.set("user_roman_table_presets", personal)
        store.set("custom_roman_table", active == "default" ? "" : encodeTable(text))
        store.set("roman_table_preset_id", ["custom", "default"].contains(active) ? "" : active)
        return true
    }

}

struct RomanPage: View {
    @ObservedObject var store: SettingsStore
    @State private var draft: RomanTableDraft
    @State private var selection: Set<UUID> = []
    @State private var query = ""
    @State private var scope: Int
    @State private var editing: RuleRow?
    @State private var insertion = RuleInsertion.end
    @State private var managing = false
    @State private var notices: PresetNotices?
    init(store: SettingsStore) {
        self.store = store
        _scope = State(initialValue: store.number("roman_editor_search_scope"))
        _draft = State(initialValue: RomanTableDraft(store: store))
    }
    private var selectedIndex: Int? { draft.rows.firstIndex { selection.contains($0.id) } }
    private var matches: [UUID] {
        guard !query.isEmpty else { return [] }
        return draft.rows.filter { row in
            (scope != 2 && row.cells[0].localizedCaseInsensitiveContains(query)) ||
            (scope != 1 && row.cells[1].localizedCaseInsensitiveContains(query))
        }.map(\.id)
    }
    private func selectFirstMatch(_ proxy: ScrollViewProxy) {
        guard let id = matches.first else { return }
        selection = [id]
        proxy.scrollTo(id, anchor: .center)
    }
    private func jump(_ step: Int, proxy: ScrollViewProxy) {
        let ids = matches
        guard !ids.isEmpty else { return }
        let current = ids.firstIndex { selection.contains($0) } ?? (step > 0 ? -1 : 0)
        let id = ids[(current + step + ids.count) % ids.count]
        selection = [id]; proxy.scrollTo(id, anchor: .center)
    }
    private func select(_ id: String) {
        guard id != draft.displayedPreset else { return }
        if id == "custom" {
            guard validateRules() else { return }
            draft.selectCustom()
            return
        }
        guard confirmReplacement() else { return }
        loadPreset(id)
    }
    private func confirmReplacement() -> Bool {
        draft.rows.isEmpty || confirmChange("現在のローマ字テーブルを置き換えますか？", "置き換える")
    }
    private func showCapitalInputNotice() {
        guard draft.usesCapitalInput else { return }
        let notice = NSAlert()
        notice.messageText = "入力欄に大文字が含まれています。このテーブルでは、Shiftキーによる入力モードの切り替えが無効になります。"
        notice.addButton(withTitle: "閉じる")
        notice.runModal()
    }
    private func validateRules() -> Bool {
        if let error = store.client.romanError(draft.document, personal: false) { return editorError(error) }
        showCapitalInputNotice()
        return true
    }
    private func loadPreset(_ id: String) {
        let text = romanContents(id, store, draft.personal)
        if let error = presetError(id, text: text, store: store) { editorError(error); return }
        draft.load(text, preset: id)
        if id != "default" { showCapitalInputNotice() }
        query = ""
        selection = []
    }
    private func add(at position: RuleInsertion) {
        guard draft.canInsert else { editorError("登録できる規則は10,000件までです。"); return }
        insertion = position; editing = RuleRow(cells: ["", "", "", ""])
    }
    private func remove(_ ids: Set<UUID>) {
        draft.rows.removeAll { ids.contains($0.id) }
        selection = []
        query = ""
        draft.modified = true
    }
    private func storePreset(overwrite: Bool) {
        guard validateRules() else { return }
        let text = draft.document
        let existing = draft.personal.firstIndex { "user:" + ($0["id"] as? String ?? "") == draft.preset }
        var proposed = draft.personal
        let id: String
        if overwrite {
            guard let index = existing, let storedID = proposed[index]["id"] as? String else { return }
            guard checkPersonalPreset(text, store) else { return }
            proposed[index]["table"] = encodeTable(text)
            guard withinPresetLimits(proposed, adding: false), confirmChange("個人プリセットを上書きしますか？", "上書き") else { return }
            id = storedID
        } else {
            guard let entered = requestText("個人プリセット名"), checkPersonalPreset(text, store) else { return }
            let name: String
            do {
                name = try normalizedPresetName(entered, rows: draft.personal)
            } catch {
                editorError(error.localizedDescription)
                return
            }
            id = UUID().uuidString.lowercased()
            proposed.append(["name": name, "id": id, "table": encodeTable(text)])
            guard withinPresetLimits(proposed) else { return }
        }
        draft.personal = proposed
        draft.savedPreset(id, text: text)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ローマ字テーブル").font(.title2.bold())
            HStack {
                Picker("プリセット", selection: Binding(get: { draft.displayedPreset }, set: select)) {
                    ForEach(options(draft.personal), id: \.id) { Text($0.name).tag($0.id) }
                }.fixedSize()
                if draft.canOverwritePreset { Text("変更は未保存").foregroundStyle(.secondary) }
                Spacer()
                Button("出典とライセンス…") {
                    do {
                        notices = try PresetNotices(directory: Bundle.main.resourceURL)
                    } catch {
                        editorError("プリセットのライセンス情報を開けませんでした。")
                    }
                }
                Menu("個人プリセット") {
                    Button("名前を付けて保存…") { storePreset(overwrite: false) }.disabled(!draft.canCreatePreset)
                    Button("上書き保存…") { storePreset(overwrite: true) }.disabled(!draft.canOverwritePreset)
                    Button("管理…") { managing = true }
                }.fixedSize()
            }
            ScrollViewReader { proxy in
                let results = matches
                let index = results.firstIndex { selection.contains($0) }
                HStack {
                    TextField("入力・出力を検索", text: $query).onSubmit { jump(1, proxy: proxy) }
                    Picker("検索対象", selection: $scope) {
                        Text("入力と出力").tag(0); Text("入力のみ").tag(1); Text("出力のみ").tag(2)
                    }.labelsHidden().accessibilityLabel("検索対象").fixedSize()
                    Button("前へ") { jump(-1, proxy: proxy) }.disabled(results.isEmpty)
                    Button("次へ") { jump(1, proxy: proxy) }.disabled(results.isEmpty)
                    if !query.isEmpty {
                        Text(index.map { "\($0 + 1) / \(results.count)件" } ?? "\(results.count)件")
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: query) { _ in selectFirstMatch(proxy) }
                .onChange(of: scope) { _ in selectFirstMatch(proxy) }
                RuleList(
                    titles: ["入力", "出力", "次の入力", "途中一致表示"],
                    rows: draft.rows, selection: $selection,
                    display: { row in
                        let ambiguous = row.cells[3].split(separator: " ").contains("DisplayAmbiguousResult")
                        return [row.cells[0], row.cells[1], row.cells[2], ambiguous ? "オン" : "オフ"]
                    },
                    highlighted: index.map { results[$0] }, insert: add, canInsert: draft.canInsert,
                    remove: remove, edit: { editing = $0 }
                )
            }
            HStack {
                Menu("追加") {
                    Button("末尾に追加") { add(at: .end) }
                    Button("選択行の前に挿入") {
                        if let id = selection.first { add(at: .before(id)) }
                    }.disabled(selection.count != 1)
                    Button("選択行の後に挿入") {
                        if let id = selection.first { add(at: .after(id)) }
                    }.disabled(selection.count != 1)
                }.fixedSize().disabled(!draft.canInsert)
                Button("編集…") {
                    if let index = selectedIndex { editing = draft.rows[index] }
                }.disabled(selection.count != 1)
                Button("削除") { remove(selection) }.disabled(selection.isEmpty)
                Spacer()
                Button("初期値に戻す") { if confirmReplacement() { loadPreset("default") } }.disabled(draft.rows.isEmpty)
                Button("読み込み…") {
                    guard confirmReplacement(), let url = openFiles().first else { return }
                    do {
                        let text = try EditorImport.table.readTable(url)
                        try draft.importTable(text, store: store)
                        query = ""
                        selection = []
                    } catch { editorError(error.localizedDescription) }
                }
                Button("書き出し…") {
                    if validateRules() { writeDocument(draft.exportData, as: "romantable.txt") }
                }
            }
            EditorFooter(canSave: !draft.rows.isEmpty) {
                guard draft.stage(in: store) else { return false }
                showCapitalInputNotice()
                store.set("roman_editor_search_scope", scope)
                return true
            }
        }.sheet(item: $editing) { row in
            RomanEdit(row: row) { updated in
                if let index = draft.rows.firstIndex(where: { $0.id == updated.id }) {
                    guard !draft.rows[index].hasSameCells(as: updated) else { return }
                    draft.rows[index] = updated
                } else { draft.insert(updated, at: insertion); query = "" }
                draft.modified = true; selection = [updated.id]
            }
        }.sheet(item: $notices) { PresetLicenses(notices: $0) }
        .sheet(isPresented: $managing) {
            PersonalPresets(rows: draft.personal, active: draft.preset, store: store) { updated in
                draft.updatePersonalPresets(updated)
            }
        }
    }
}

private struct RomanEdit: View {
    @State var row: RuleRow
    let save: (RuleRow) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ローマ字の規則").font(.headline)
            ForEach(Array(["入力", "出力", "次の入力"].enumerated()), id: \.offset) { index, label in
                SettingRow(label) { TextField(label, text: $row.cells[index]).frame(width: 250) }
            }
            Toggle("途中一致表示", isOn: Binding(
                get: { row.cells[3].split(separator: " ").contains("DisplayAmbiguousResult") },
                set: { enabled in
                    var fields = row.cells[3].components(separatedBy: " ").filter {
                        !$0.isEmpty && $0 != "DisplayAmbiguousResult"
                    }
                    if enabled { fields.append("DisplayAmbiguousResult") }
                    row.cells[3] = fields.joined(separator: " ")
                }
            ))
            EditorFooter {
                guard !row.cells[0].isEmpty, !row.cells[1].isEmpty || !row.cells[2].isEmpty,
                      !row.cells.contains(where: { $0.utf8.contains(where: { [0, 9, 10, 13].contains($0) }) }) else {
                    return editorError("入力と、出力または次の入力を指定してください。タブ・改行・NUL文字は使用できません。")
                }
                save(row); return true
            }
        }.padding(18).frame(width: 400)
    }
}
