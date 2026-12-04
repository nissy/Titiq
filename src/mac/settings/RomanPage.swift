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
    return store.client.romanTable(["custom","default"].contains(id) ? "" : id)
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
    store.set("roman_table_preset_id", ["custom","default"].contains(id) ? "" : id)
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
            row.cells[0].unicodeScalars.contains { (65...90).contains($0.value) || (0xff21...0xff3a).contains($0.value) }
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
        insertion = position; editing = RuleRow(cells: ["","","",""])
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
            guard let i = existing, let storedID = proposed[i]["id"] as? String else { return }
            guard checkPersonal(text, store) else { return }
            proposed[i]["table"] = encodeTable(text)
            guard withinLimits(proposed, adding: false), confirmChange("個人プリセットを上書きしますか？", "上書き") else { return }
            id = storedID
        } else {
            guard let entered = requestText("個人プリセット名"), checkPersonal(text, store) else { return }
            let name: String
            do { name = try normalizedPresetName(entered, rows: draft.personal) }
            catch { editorError(error.localizedDescription); return }
            id = UUID().uuidString.lowercased()
            proposed.append(["name": name, "id": id, "table": encodeTable(text)])
            guard withinLimits(proposed) else { return }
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
                    do { notices = try PresetNotices(directory: Bundle.main.resourceURL) }
                    catch { editorError("プリセットのライセンス情報を開けませんでした。") }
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
                        Text(index.map { "\($0 + 1) / \(results.count)件" } ?? "\(results.count)件").foregroundStyle(.secondary)
                    }
                }
                .onChange(of: query) { _ in selectFirstMatch(proxy) }
                .onChange(of: scope) { _ in selectFirstMatch(proxy) }
                RuleList(titles: ["入力","出力","次の入力","途中一致表示"], rows: draft.rows, selection: $selection, display: {
                    [$0.cells[0],$0.cells[1],$0.cells[2],$0.cells[3].split(separator: " ").contains("DisplayAmbiguousResult") ? "オン" : "オフ"]
                }, highlighted: index.map { results[$0] }, insert: add, canInsert: draft.canInsert,
                         remove: remove) { editing = $0 }
            }
            HStack {
                Menu("追加") {
                    Button("末尾に追加") { add(at: .end) }
                    Button("選択行の前に挿入") { if let id = selection.first { add(at: .before(id)) } }.disabled(selection.count != 1)
                    Button("選択行の後に挿入") { if let id = selection.first { add(at: .after(id)) } }.disabled(selection.count != 1)
                }.fixedSize().disabled(!draft.canInsert)
                Button("編集…") { if let i = selectedIndex { editing = draft.rows[i] } }.disabled(selection.count != 1)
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
                if let i = draft.rows.firstIndex(where: { $0.id == updated.id }) {
                    guard !draft.rows[i].hasSameCells(as: updated) else { return }
                    draft.rows[i] = updated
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
            ForEach(Array(["入力","出力","次の入力"].enumerated()), id: \.offset) { i, label in
                SettingRow(label) { TextField(label, text: $row.cells[i]).frame(width: 250) }
            }
            Toggle("途中一致表示", isOn: Binding(get: { row.cells[3].split(separator: " ").contains("DisplayAmbiguousResult") }, set: { enabled in
                var fields = row.cells[3].components(separatedBy: " ").filter { !$0.isEmpty && $0 != "DisplayAmbiguousResult" }
                if enabled { fields.append("DisplayAmbiguousResult") }; row.cells[3] = fields.joined(separator: " ")
            }))
            EditorFooter {
                guard !row.cells[0].isEmpty, !row.cells[1].isEmpty || !row.cells[2].isEmpty,
                      !row.cells.contains(where: { $0.utf8.contains(where: { [0, 9, 10, 13].contains($0) }) }) else { return editorError("入力と、出力または次の入力を指定してください。タブ・改行・NUL文字は使用できません。") }
                save(row); return true
            }
        }.padding(18).frame(width: 400)
    }
}

func normalizedPresetName(_ text: String, rows: [[String: Any]]) throws -> String {
    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // QString compares NFC names with one-to-one case folding. A full-string
    // Foundation comparison would also equate "ß" with the two letters "ss".
    let proposed = name.precomposedStringWithCanonicalMapping.unicodeScalars
    func matches(_ row: [String: Any]) -> Bool {
        guard let old = row["name"] as? String else { return false }
        let existing = old.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.unicodeScalars
        return existing.elementsEqual(proposed) { String($0).caseInsensitiveCompare(String($1)) == .orderedSame }
    }
    guard !name.isEmpty, name.utf16.count <= 64, !rows.contains(where: matches) else {
        throw EditorInputError("重複しない64文字以内の名前を指定してください。")
    }
    return name
}

private func requestPresetName(_ title: String, initial: String = "", rows: [[String: Any]]) -> String? {
    guard let text = requestText(title, initial: initial) else { return nil }
    do { return try normalizedPresetName(text, rows: rows) }
    catch { editorError(error.localizedDescription); return nil }
}
private func checkPersonal(_ text: String, _ store: SettingsStore) -> Bool {
    if let error = store.client.romanError(text, personal: true) { return editorError(error) }
    return !store.client.romanConflicts(text) || confirmChange("同じ入力に異なる規則があります。保存しますか？","保存")
}
private func withinLimits(_ rows: [[String: Any]], adding: Bool = true) -> Bool {
    let bytes = rows.reduce(0) { $0 + (Data(base64Encoded: $1["table"] as? String ?? "")?.count ?? 0) }
    return ((!adding || rows.count <= 16) && bytes <= 262144) || editorError("個人プリセットは16件、合計256 KBまで登録できます。")
}

func exportPersonalPreset(_ row: [String: Any], to file: URL) throws {
    guard let encoded = row["table"] as? String, let data = Data(base64Encoded: encoded) else {
        throw EditorInputError("個人プリセットの保存データを読み取れませんでした。")
    }
    try data.write(to: file, options: .atomic)
}

struct PersonalPresetLibrary {
    var rows: [[String: Any]]
    var selected: String?
    init(_ rows: [[String: Any]]) {
        self.rows = rows
        selected = rows.first?["id"] as? String
    }
    var index: Int? { rows.firstIndex { $0["id"] as? String == selected } }
    var canAdd: Bool { rows.count < 16 }

    mutating func add(name: String, text: String) -> Bool {
        let id = UUID().uuidString.lowercased()
        let entry = ["id": id, "name": name, "table": encodeTable(text)]
        guard withinLimits(rows + [entry]) else { return false }
        rows.append(entry)
        selected = id
        return true
    }

    mutating func removeSelected() {
        guard let index else { return }
        rows.remove(at: index)
        selected = rows.first?["id"] as? String
    }
}

struct PersonalPresets: View {
    @State private var library: PersonalPresetLibrary
    let active: String
    let store: SettingsStore
    let save: ([[String: Any]]) -> Void

    init(rows: [[String: Any]], active: String, store: SettingsStore, save: @escaping ([[String: Any]]) -> Void) {
        _library = State(initialValue: PersonalPresetLibrary(rows))
        self.active = active
        self.store = store
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text("個人プリセットの管理").font(.title2.bold())
            List(selection: $library.selected) {
                ForEach(library.rows.indices, id: \.self) { i in
                    let id = library.rows[i]["id"] as? String ?? ""
                    let name = library.rows[i]["name"] as? String ?? ""
                    Text("user:" + id == active ? name + "（使用中）" : name).tag(id)
                }
            }
            if let i = library.index {
                let row = library.rows[i]
                let bytes = Data(base64Encoded: row["table"] as? String ?? "") ?? Data()
                Text("\(row["name"] as? String ?? "")　\(store.client.personalRuleCount(bytes))件の規則")
            } else {
                Text("保存済みプリセット　\(library.rows.count) / 16")
            }
            HStack {
                Button("読み込み…") {
                    guard let file = openFiles(filters: [.roman, .all]).first else { return }
                    do {
                        let text = try EditorImport.personalPreset.readTable(file)
                        guard checkPersonal(text, store),
                              let name = requestPresetName("個人プリセット名", rows: library.rows) else { return }
                        _ = library.add(name: name, text: text)
                    } catch { editorError(error.localizedDescription) }
                }.disabled(!library.canAdd)
                Button("名前を変更…") {
                    if let i = library.index, let name = requestPresetName("個人プリセット名", initial: library.rows[i]["name"] as? String ?? "",
                        rows: library.rows.enumerated().filter { $0.offset != i }.map(\.element)) { library.rows[i]["name"] = name }
                }.disabled(library.index == nil)
                Button("書き出し…") {
                    guard let i = library.index, let file = saveFile((library.rows[i]["name"] as? String ?? "プリセット") + ".txt", filters: [.roman, .all], fromHome: false) else { return }
                    do { try exportPersonalPreset(library.rows[i], to: file) }
                    catch { editorError(error.localizedDescription) }
                }.disabled(library.index == nil)
                Button("削除…") {
                    if confirmChange("個人プリセットを削除しますか？","削除") { library.removeSelected() }
                }.disabled(library.index == nil)
            }
            EditorFooter { save(library.rows); return true }
        }.padding(18).frame(width: 500, height: 340)
    }
}

struct PresetNotices: Identifiable {
    let id = UUID()
    let text: String

    init(directory: URL?) throws {
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        let notices = [
            ("Simplified-AZIK", "simplified_azik.LICENSE", "https://github.com/yuru7/Simplified-AZIK"),
            ("新月配列", "shingetsu.LICENSE", "https://github.com/nagamine-git/shingetsu-layout"),
            ("せおと配列 / せおと配列 Plus", "seoto.LICENSE", "https://github.com/koyasi777/seoto-romaji-table"),
            ("せおと配列 / せおと配列 Plus (Mozc-derived rules)", "seoto.BSD-LICENSE", "https://koyasi777.com/seoto/")
        ]
        text = try notices.map { name, filename, url in
            let license = try String(contentsOf: directory.appendingPathComponent(filename), encoding: .utf8)
            return name + "\n" + url + "\n\n" + license
        }.joined(separator: "\n\n")
    }
}

struct PresetLicenses: View {
    let notices: PresetNotices
    @Environment(\.dismiss) private var dismiss
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("プリセットの出典とライセンス").font(.title2.bold())
            Text("各プリセットの出典とライセンスを確認できます。プリセットを編集しない限り、Mozcotの更新に合わせて定義も更新されます。")
            if expanded {
                ScrollView {
                    Text(verbatim: notices.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(expanded ? "詳細を隠す" : "詳細を表示") { expanded.toggle() }
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(18).frame(width: expanded ? 700 : 530, height: expanded ? 480 : 160)
    }
}
