// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

private let modes = [
    "DirectInput", "Precomposition", "Composition", "Conversion", "LiveConversion",
    "ZenzConversion", "ZeroQuerySuggestion", "Suggestion", "Prediction"
]
private let hiddenCommands: Set<String> = ["IMEOn", "IMEOff", "InsertCharacter", "EditInsert", "ReportBug"]

struct KeymapTableDraft {
    private var source: RuleDocument
    private let originalData: Data
    var rows: [RuleRow]

    private init(data: Data, format: RuleDocument.Format, hideBinding: ([String]) -> Bool = { _ in false }) {
        originalData = data
        source = RuleDocument(data: data, format: format, hideBinding: hideBinding)
        rows = source.rows
    }

    init(_ text: String) {
        self.init(data: Data(text.utf8), format: .keymap)
    }

    init(store: SettingsStore) {
        let commands = Set(store.client.commands()).union(hiddenCommands)
        self.init(data: store.keymapData(), format: .storedKeymap) { cells in
            let mode = cells[0] == "Direct" ? "DirectInput" : cells[0]
            let sequence = store.client.parseCommandSequence(cells[2]).map(store.client.canonicalCommand)
            return !modes.contains(mode) || !store.client.validKey(cells[1]) ||
                sequenceError(sequence, mode: mode, available: commands, client: store.client) != nil
        }
    }

    mutating func insert(_ row: RuleRow, at position: RuleInsertion = .end) {
        source.insert(row, into: &rows, at: position)
    }

    var bindingCount: Int { rows.count + source.hiddenBindings }
    var document: String { source.render(rows) }
    var exportData: Data? {
        if bindingCount == 0 { return originalData.isEmpty ? nil : originalData }
        return source.renderData(rows)
    }

    fileprivate func stageValidated(in store: SettingsStore) {
        let data = source.renderData(rows)
        guard data != store.keymapData() else { return }
        store.set("custom_keymap_table", data.base64EncodedString())
        store.set("session_keymap", 0)
    }
}

struct KeymapPage: View {
    @ObservedObject var store: SettingsStore
    @State private var table: KeymapTableDraft
    @State private var selection: Set<UUID> = []
    @State private var query = ""
    @State private var editing: RuleRow?
    @State private var distinguish: Bool
    @State private var insertion = RuleInsertion.end
    @State private var sortColumn: Int?
    @State private var ascending = true
    private let commands: [String]
    private let chooseImportFile: () -> URL?
    private let chooseExportFile: (String) -> URL?
    private let maxEntrySize: Int
    private var canInsert: Bool { table.bindingCount < maxEntrySize }
    private var limitMessage: String { "登録できる割り当ては\(maxEntrySize.formatted())件までです。" }

    init(store: SettingsStore, maxEntrySize: Int = 10_000,
         chooseImportFile: @escaping () -> URL? = { openFiles().first },
         chooseExportFile: @escaping (String) -> URL? = { saveFile($0) }) {
        self.chooseExportFile = chooseExportFile
        self.chooseImportFile = chooseImportFile
        self.maxEntrySize = maxEntrySize
        self.store = store
        _distinguish = State(initialValue: store.bool("key_editor_distinguish_modifier_sides"))
        commands = store.client.commands().filter { !hiddenCommands.contains($0) }
        _table = State(initialValue: KeymapTableDraft(store: store))
    }
    private func visible(_ row: RuleRow) -> Bool {
        let cells = row.cells
        return cells.count == 3 && store.client.visibleKey(cells[1]) &&
            !store.client.parseCommandSequence(cells[2]).contains(where: hiddenCommands.contains)
    }
    private func display(_ row: RuleRow) -> [String] {
        let sequence = store.client.parseCommandSequence(row.cells[2]).map(keymapLabel)
        return [keymapLabel(row.cells[0]), row.cells[1], sequence.joined(separator: " → ")]
    }
    func validationError(_ entries: [RuleRow]) -> String? {
        guard entries.count <= maxEntrySize else { return limitMessage }
        struct ExistingBinding {
            let key: String
            let commands: [String]
            let editable: Bool
        }
        var previous: [String: [ExistingBinding]] = [:]
        let valid = Set(commands).union(hiddenCommands.subtracting(["EditInsert"]))
        for row in entries {
            let cells = row.cells
            guard cells.count == 3, store.client.validKey(cells[1]) else { return "キー設定の形式を確認してください。" }
            let mode = cells[0] == "Direct" ? "DirectInput" : cells[0]
            guard modes.contains(mode) else { return "キー設定のモードを確認してください。" }
            let sequence = store.client.parseCommandSequence(cells[2]).map(store.client.canonicalCommand)
            // Keep the retired single-command binding and the release engine's
            // ignored ReportBug sequences when resaving an older keymap.
            if sequence == ["EditInsert"]
                || (sequence.contains("ReportBug") && !store.client.mode("Conversion", accepts: "ReportBug")) {
                continue
            }
            if let error = sequenceError(sequence, mode: mode, available: valid, client: store.client) { return error }
            guard store.client.visibleKey(cells[1]) else { continue }
            let editable = !sequence.contains(where: hiddenCommands.contains)
            if let conflict = previous[mode]?.first(where: {
                (editable || $0.editable) && $0.commands != sequence && store.client.key(cells[1], overlaps: $0.key)
            }) {
                return "\(keymapLabel(mode))で「\(cells[1])」と「\(conflict.key)」の割り当てが重なっています。"
            }
            previous[mode, default: []].append(ExistingBinding(key: cells[1], commands: sequence, editable: editable))
        }
        return nil
    }
    func importedTable(_ text: String) throws -> KeymapTableDraft {
        let parsed = KeymapTableDraft(text)
        if let error = validationError(parsed) { throw EditorInputError(error) }
        return parsed
    }
    private func replace(with text: String) {
        do {
            table = try importedTable(text)
            selection = []
        } catch { editorError(error.localizedDescription) }
    }
    private func confirmImport() -> Bool {
        !table.rows.contains(where: visible) || confirmChange("現在のキー設定を上書きしますか？", "上書き")
    }
    func validationError(_ table: KeymapTableDraft) -> String? {
        guard table.bindingCount > 0 else { return "割り当てがありません。" }
        guard table.bindingCount <= maxEntrySize else { return limitMessage }
        return validationError(table.rows)
    }
    func stageEdits(_ table: KeymapTableDraft) -> String? {
        if let error = validationError(table) { return error }
        table.stageValidated(in: store)
        return nil
    }
    private func add(_ action: String = "", at position: RuleInsertion = .end) {
        guard canInsert else { editorError(limitMessage); return }
        insertion = position
        editing = RuleRow(cells: ["Composition", "", action])
    }
    func displayedRows(_ rows: [RuleRow], matching query: String = "", column: Int?, ascending: Bool) -> [RuleRow] {
        let filtered = rows.filter { row in
            guard visible(row) else { return false }
            if query.isEmpty { return true }
            let alias = row.cells[2] == hiraganaCommit ? "ひらがなで確定" : ""
            return (display(row) + row.cells + [alias]).joined(separator: " ").localizedCaseInsensitiveContains(query)
        }
        guard let column else { return filtered }
        return filtered.sorted { lhs, rhs in
            let result = display(lhs)[column].compare(display(rhs)[column], options: .literal)
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }
    private func sort(_ column: Int) {
        ascending = sortColumn == column ? !ascending : true
        sortColumn = column
    }
    private func remove(_ ids: Set<UUID>) {
        table.rows.removeAll { ids.contains($0.id) }
        selection = []
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("キー設定").font(.title2.bold())
            TextField("操作・キー・モードを検索", text: $query).textFieldStyle(.roundedBorder)
            let filtered = displayedRows(table.rows, matching: query, column: sortColumn, ascending: ascending)
            let selected = visibleSelection(selection, in: filtered)
            RuleList(
                titles: ["モード", "入力キー", "コマンド"], rows: filtered, selection: $selection,
                display: display, sort: sort, insert: { add(at: $0) }, canInsert: canInsert,
                remove: remove, edit: { editing = $0 }
            )
            if !query.isEmpty, "ひらがなで確定".contains(query), !filtered.contains(where: { $0.cells[2] == hiraganaCommit }) {
                Button("「ひらがなで確定」を割り当てる…") { add(hiraganaCommit) }.disabled(!canInsert)
            }
            HStack {
                Button("追加…") { add() }.disabled(!canInsert)
                Menu("挿入") {
                    Button("選択行の前") { if let id = selected.first { add(at: .before(id)) } }
                    Button("選択行の後") { if let id = selected.first { add(at: .after(id)) } }
                }.fixedSize().disabled(!canInsert || selected.count != 1)
                Button("編集…") { editing = table.rows.first { selected.contains($0.id) } }.disabled(selected.count != 1)
                Button("削除") { remove(selected) }.disabled(selected.isEmpty)
                Spacer()
                Menu("並べ替え") {
                    Button("元の順序") { sortColumn = nil }
                    ForEach(Array(["モード", "入力キー", "コマンド"].enumerated()), id: \.offset) { index, label in
                        Button(label) { sort(index) }
                    }
                }.fixedSize()
                Menu("読み込み") {
                    ForEach(Array(["ATOK", "MS-IME", "ことえり"].enumerated()), id: \.offset) { index, name in
                        Button(name) { if confirmImport() { replace(with: store.client.keymap(index + 1)) } }
                    }
                    Divider()
                    Button("ファイルから…") {
                        guard confirmImport(), let url = chooseImportFile() else { return }
                        do {
                            replace(with: try EditorImport.table.readTable(url))
                        } catch {
                            editorError(error.localizedDescription)
                        }
                    }
                }.fixedSize()
                Button("書き出し…") {
                    if let error = validationError(table) { editorError(error); return }
                    writeDocument(table.exportData, as: "keymap.txt", chooseFile: chooseExportFile)
                }.disabled(table.bindingCount == 0)
            }
            EditorFooter(canSave: table.bindingCount > 0) {
                if let error = stageEdits(table) { return editorError(error) }
                store.set("key_editor_distinguish_modifier_sides", distinguish)
                return true
            }
        }.sheet(item: $editing) { row in
            KeyAssignment(
                row: row, commands: commands, client: store.client, distinguish: distinguish
            ) { updated, sides in
                distinguish = sides
                if let index = table.rows.firstIndex(where: { $0.id == updated.id }) {
                    if !table.rows[index].hasSameCells(as: updated) { table.rows[index] = updated }
                } else {
                    table.insert(updated, at: insertion)
                }
                selection = [updated.id]
            }
        }
    }
}

private struct KeyAssignment: View {
    @State var row: RuleRow
    let commands: [String]
    let client: MKSettingsClient
    let commit: (RuleRow, Bool) -> Void
    @State private var recording = false
    @State private var editingSequence = false
    @State private var distinguish: Bool
    init(row: RuleRow, commands: [String], client: MKSettingsClient, distinguish: Bool,
         commit: @escaping (RuleRow, Bool) -> Void) {
        _row = State(initialValue: row); self.commands = commands; self.client = client; self.commit = commit
        _distinguish = State(initialValue: distinguish)
    }
    private func modifierSide(_ modifier: String) -> some View {
        let binding = ModifierSideBinding(row.cells[1], modifier: modifier)
        return Picker(modifier, selection: Binding(get: { binding.side ?? .either }, set: { value in
            if let updated = binding.setting(value) { row.cells[1] = updated }
        })) {
            Text("左右共通").tag(ModifierSideBinding.Side.either)
            Text("左のみ").tag(ModifierSideBinding.Side.left)
            Text("右のみ").tag(ModifierSideBinding.Side.right)
            if binding.side == .both { Text("左右両方").tag(ModifierSideBinding.Side.both) }
        }.fixedSize().disabled(binding.side == nil || binding.side == .both)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("キーの割り当て").font(.title2.bold())
            Picker("モード", selection: Binding(get: { row.cells[0] == "Direct" ? "DirectInput" : row.cells[0] },
                                             set: { row.cells[0] = $0 })) {
                ForEach(modes, id: \.self) { Text(keymapLabel($0)).tag($0) }
            }.fixedSize()
            HStack {
                Text("入力キー")
                TextField("例：Ctrl j", text: $row.cells[1])
                Button("キーを記録…") { recording = true }
                Toggle("左右を区別", isOn: $distinguish)
            }
            HStack { modifierSide("Ctrl"); modifierSide("Shift") }
            let sequence = client.parseCommandSequence(row.cells[2])
            HStack {
                Text("実行する順序")
                Text(sequence.map(keymapLabel).joined(separator: " → ")).textSelection(.enabled)
                Button("コマンド列を編集…") { editingSequence = true }
            }
            EditorFooter {
                guard client.visibleKey(row.cells[1]) else { return editorError("割り当てるキーを確認してください。") }
                if let error = sequenceError(sequence, mode: row.cells[0], available: Set(commands), client: client) {
                    return editorError(error)
                }
                commit(row, distinguish)
                return true
            }
        }.padding(18).frame(width: 620)
        .sheet(isPresented: $recording) {
            KeyCapture(initial: row.cells[1], distinguish: distinguish) { row.cells[1] = $0 }
        }
        .sheet(isPresented: $editingSequence) {
            CommandSequenceEditor(commands: commands, initial: client.parseCommandSequence(row.cells[2])) { updated in
                if updated != client.parseCommandSequence(row.cells[2]) {
                    row.cells[2] = updated.joined(separator: "|")
                }
            }
        }
    }
}
