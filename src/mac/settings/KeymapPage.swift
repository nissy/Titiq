// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

private let modes = ["DirectInput","Precomposition","Composition","Conversion","LiveConversion","ZenzConversion","ZeroQuerySuggestion","Suggestion","Prediction"]
private let hiddenCommands: Set<String> = ["IMEOn","IMEOff","InsertCharacter","EditInsert","ReportBug"]
private let labels = Bundle.main.url(forResource: "KeymapLabels", withExtension: "plist")
    .flatMap { NSDictionary(contentsOf: $0) as? [String: String] } ?? [:]
private func localized(_ raw: String) -> String {
    if raw.hasPrefix("Delay(") { return "待機 " + raw.dropFirst(6).dropLast() + " ms" }
    return labels[raw] ?? raw
}
private let hiraganaCommit = "ConvertToHiragana|Commit"
func sequenceError(_ commands: [String], mode: String, available: Set<String>, client: MKSettingsClient) -> String? {
    if commands.isEmpty { return "操作を追加してください。" }
    if let error = sequenceOrderError(commands) { return error }
    for (index, command) in commands.enumerated() {
        if command.hasPrefix("Delay("), command.hasSuffix(")") {
            let digits = command.dropFirst(6).dropLast()
            guard (1...4).contains(digits.utf8.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let ms = Int(digits), ms <= 5000 else { return "待機時間は0〜5000 msの整数で指定してください。" }
            continue
        }
        guard available.contains(client.canonicalCommand(command)), command != "Delay" else { return "操作を確認してください：" + command }
        if index == 0 && !client.mode(mode, accepts: command) {
            return "このモードでは最初の操作に「" + localized(command) + "」を指定できません。"
        }
    }
    return nil
}

private func sequenceOrderError(_ commands: [String]) -> String? {
    if commands.first?.hasPrefix("Delay(") == true { return "待機は2番目以降に指定してください。" }
    for (index, command) in commands.enumerated() {
        if ["RevertZenzToMozc","BlockVisibleZenzCorrection"].contains(command) && commands.count != 1 {
            return "この操作は単独で割り当ててください。"
        }
        if ["ForceZenzLiveCorrection","ForceZenzLiveCorrectionWithoutFeedback"].contains(command) && index != commands.count - 1 {
            return "手動のZenz補正は最後に指定してください。"
        }
    }
    return nil
}

// Preserve imported bindings that require both physical sides of a modifier.
struct ModifierSideBinding {
    enum Side: Int { case either, left, right, both }
    private let names: [String]
    private let tokens: [String]
    private let indices: [Int]
    let side: Side?

    init(_ key: String, modifier: String) {
        names = [modifier, "Left" + modifier, "Right" + modifier]
        tokens = key.split(separator: " ").map(String.init)
        let spellings = names.map { $0.lowercased() }
        let matches = tokens.enumerated().compactMap { index, token -> (Int, Int)? in
            let name = token.lowercased()
            if let side = spellings.firstIndex(of: name) { return (index, side) }
            return modifier == "Ctrl" && name == "control" ? (index, 0) : nil
        }
        indices = matches.map { $0.0 }
        let sides = Set(matches.map { $0.1 })
        side = sides.contains(Side.left.rawValue) && sides.contains(Side.right.rawValue)
            ? .both : sides.max().flatMap(Side.init(rawValue:))
    }

    func setting(_ value: Side) -> String? {
        guard let first = indices.first, side != .both, value != .both else { return nil }
        var updated = tokens
        for index in indices.dropFirst().reversed() { updated.remove(at: index) }
        updated[first] = names[value.rawValue]
        return updated.joined(separator: " ")
    }
}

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
        let c = row.cells
        return c.count == 3 && store.client.visibleKey(c[1]) &&
            !store.client.parseCommandSequence(c[2]).contains(where: hiddenCommands.contains)
    }
    private func display(_ row: RuleRow) -> [String] {
        [localized(row.cells[0]), row.cells[1], store.client.parseCommandSequence(row.cells[2]).map(localized).joined(separator: " → ")]
    }
    func validationError(_ entries: [RuleRow]) -> String? {
        guard entries.count <= maxEntrySize else { return limitMessage }
        var previous: [String: [(key: String, commands: [String], editable: Bool)]] = [:]
        let valid = Set(commands).union(hiddenCommands.subtracting(["EditInsert"]))
        for row in entries {
            let c = row.cells
            guard c.count == 3, store.client.validKey(c[1]) else { return "キー設定の形式を確認してください。" }
            let mode = c[0] == "Direct" ? "DirectInput" : c[0]
            guard modes.contains(mode) else { return "キー設定のモードを確認してください。" }
            let sequence = store.client.parseCommandSequence(c[2]).map(store.client.canonicalCommand)
            // Keep the retired single-command binding and the release engine's
            // ignored ReportBug sequences when resaving an older keymap.
            if sequence == ["EditInsert"] || (sequence.contains("ReportBug") && !store.client.mode("Conversion", accepts: "ReportBug")) {
                continue
            }
            if let error = sequenceError(sequence, mode: mode, available: valid, client: store.client) { return error }
            guard store.client.visibleKey(c[1]) else { continue }
            let editable = !sequence.contains(where: hiddenCommands.contains)
            if let conflict = previous[mode]?.first(where: {
                (editable || $0.editable) && $0.commands != sequence && store.client.key(c[1], overlaps: $0.key)
            }) {
                return "\(localized(mode))で「\(c[1])」と「\(conflict.key)」の割り当てが重なっています。"
            }
            previous[mode, default: []].append((c[1], sequence, editable))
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
        editing = RuleRow(cells: ["Composition","",action])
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
            RuleList(titles: ["モード","入力キー","コマンド"], rows: filtered, selection: $selection, display: display,
                     sort: sort, insert: { add(at: $0) }, canInsert: canInsert, remove: remove) { editing = $0 }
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
                    ForEach(Array(["モード","入力キー","コマンド"].enumerated()), id: \.offset) { i,label in
                        Button(label) { sort(i) }
                    }
                }.fixedSize()
                Menu("読み込み") {
                    ForEach(Array(["ATOK","MS-IME","ことえり"].enumerated()), id: \.offset) { i, name in
                        Button(name) { if confirmImport() { replace(with: store.client.keymap(i + 1)) } }
                    }
                    Divider()
                    Button("ファイルから…") {
                        guard confirmImport(), let url = chooseImportFile() else { return }
                        do { replace(with: try EditorImport.table.readTable(url)) } catch { editorError(error.localizedDescription) }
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
            KeyAssignment(row: row, commands: commands, client: store.client, distinguish: distinguish) { updated, sides in
                distinguish = sides
                if let i = table.rows.firstIndex(where: { $0.id == updated.id }) {
                    if !table.rows[i].hasSameCells(as: updated) { table.rows[i] = updated }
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
                ForEach(modes, id: \.self) { Text(localized($0)).tag($0) }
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
                Text(sequence.map(localized).joined(separator: " → ")).textSelection(.enabled)
                Button("コマンド列を編集…") { editingSequence = true }
            }
            EditorFooter {
                guard client.visibleKey(row.cells[1]) else { return editorError("割り当てるキーを確認してください。") }
                if let error = sequenceError(sequence, mode: row.cells[0], available: Set(commands), client: client) { return editorError(error) }
                commit(row, distinguish)
                return true
            }
        }.padding(18).frame(width: 620)
        .sheet(isPresented: $recording) {
            KeyCapture(initial: row.cells[1], distinguish: distinguish) { row.cells[1] = $0 }
        }
        .sheet(isPresented: $editingSequence) {
            CommandSequenceEditor(commands: commands, initial: client.parseCommandSequence(row.cells[2])) { updated in
                if updated != client.parseCommandSequence(row.cells[2]) { row.cells[2] = updated.joined(separator: "|") }
            }
        }
    }
}

struct CommandDelayEdit: Identifiable {
    let id = UUID()
    let index: Int?
    let initial: Int
}

struct CommandSequenceDraft {
    var commands: [String]
    var selection: Int?
    var error: String? { sequenceOrderError(commands) }

    mutating func add(_ action: String) -> CommandDelayEdit? {
        if action == "Delay" { return commands.isEmpty ? nil : CommandDelayEdit(index: nil, initial: 700) }
        commands.append(contentsOf: action.components(separatedBy: "|"))
        return nil
    }

    mutating func setDelay(_ ms: Int, for edit: CommandDelayEdit) {
        guard (0...5000).contains(ms) else { return }
        let action = "Delay(\(ms))"
        if let index = edit.index { commands[index] = action } else { commands.append(action) }
    }

    mutating func remove(_ index: Int) {
        commands.remove(at: index)
        selection = commands.isEmpty ? nil : min(index, commands.count - 1)
    }

    mutating func move(by offset: Int) {
        guard let index = selection, commands.indices.contains(index + offset) else { return }
        commands.swapAt(index, index + offset)
        selection = index + offset
    }

    mutating func activate(_ index: Int) -> CommandDelayEdit? {
        let command = commands[index]
        if command.hasPrefix("Delay(") {
            guard let ms = Int(command.dropFirst(6).dropLast()) else { return nil }
            return CommandDelayEdit(index: index, initial: ms)
        }
        remove(index)
        return nil
    }
}

private struct CommandDelayEditor: View {
    @State var ms: Int
    let save: (Int) -> Void
    var body: some View {
        VStack {
            NumberRow("待機時間", $ms, 0...5000, "ms")
            EditorFooter { save(ms); return true }
        }.padding(18).frame(width: 310)
    }
}

struct CommandSequenceEditor: View {
    let commands: [String]
    let save: ([String]) -> Void
    @State private var draft: CommandSequenceDraft
    @State private var editingDelay: CommandDelayEdit?
    @State private var query = ""
    @State private var available: String?

    init(commands: [String], initial: [String], save: @escaping ([String]) -> Void) {
        self.commands = commands
        self.save = save
        _draft = State(initialValue: CommandSequenceDraft(commands: initial))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("コマンド列を編集").font(.title2.bold())
            HStack {
                VStack(alignment: .leading) {
                    TextField("操作名を検索", text: $query)
                    List(selection: $available) {
                        ForEach(([hiraganaCommit] + commands).filter { action in
                            let label = action == hiraganaCommit ? "ひらがなで確定" : localized(action)
                            return query.isEmpty || (label + action).localizedCaseInsensitiveContains(query)
                        }, id: \.self) { action in
                            Text(action == hiraganaCommit ? "ひらがなで確定" : localized(action))
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                .onTapGesture(count: 2) { editingDelay = draft.add(action) }.tag(action)
                                .accessibilityIdentifier(action)
                        }
                    }
                    Button("追加 →") {
                        if let available { editingDelay = draft.add(available) }
                    }.disabled(available == nil)
                }
                VStack(alignment: .leading) {
                    Text("実行する順序").font(.headline)
                    List(selection: $draft.selection) {
                        ForEach(draft.commands.indices, id: \.self) { index in
                            Text(localized(draft.commands[index]))
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    draft.selection = index
                                    editingDelay = draft.activate(index)
                                }.tag(index)
                        }
                    }
                    let index = draft.selection
                    HStack {
                        Button("上へ") { draft.move(by: -1) }.disabled((index ?? 0) < 1)
                        Button("下へ") { draft.move(by: 1) }.disabled((index ?? draft.commands.count) + 1 >= draft.commands.count)
                        Button("削除") { if let index { draft.remove(index) } }.disabled(index == nil)
                        Button("クリア") { draft = CommandSequenceDraft(commands: []) }.disabled(draft.commands.isEmpty)
                    }
                    if let index, draft.commands.indices.contains(index), draft.commands[index].hasPrefix("Delay(") {
                        Button("待機時間を変更…") { editingDelay = draft.activate(index) }
                    }
                }
            }
            EditorFooter {
                if let error = draft.error { return editorError(error) }
                save(draft.commands)
                return true
            }
        }.padding(18).frame(width: 670, height: 400)
        .sheet(item: $editingDelay) { edit in
            CommandDelayEditor(ms: edit.initial) { draft.setDelay($0, for: edit) }
        }
    }
}

struct KeyCapture: View {
    let distinguish: Bool
    let save: (String) -> Void
    @State private var candidate: String
    @State private var canAccept: Bool

    init(initial: String, distinguish: Bool, save: @escaping (String) -> Void) {
        self.distinguish = distinguish
        self.save = save
        _candidate = State(initialValue: initial)
        _canAccept = State(initialValue: !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text("割り当てるキーを押してください")
            Text(candidate).frame(minHeight: 24)
            KeyRecorder(distinguish: distinguish) { key, valid in
                candidate = key
                canAccept = valid
            }.frame(height: 1)
            EditorFooter(canSave: canAccept) { save(candidate); return true }
        }.padding(18).frame(width: 330)
    }
}

struct KeyRecorder: NSViewRepresentable {
    let distinguish: Bool
    let captured: (String, Bool) -> Void
    func makeNSView(context: Context) -> Recorder {
        let view = Recorder(); view.distinguish = distinguish; view.captured = captured; return view
    }
    func updateNSView(_ view: Recorder, context: Context) { view.distinguish = distinguish }
    final class Recorder: NSView {
        var captured: ((String, Bool) -> Void)?
        var distinguish = false
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
            keyDown(with: event); return true
        }
        private let mapping = MKKeyRecorder()
        private var heldFlags: NSEvent.ModifierFlags = []
        override func flagsChanged(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
            let pressed = !flags.subtracting(heldFlags).isEmpty
            heldFlags = flags
            if let key = mapping.binding(for: event, distinguishSides: distinguish) {
                captured?(key, mapping.canAccept)
            } else if pressed {
                let names: [(NSEvent.ModifierFlags, String)] = [(.control, "Ctrl"), (.shift, "Shift"), (.option, "Option")]
                captured?(names.compactMap { flags.contains($0.0) ? $0.1 : nil }.joined(separator: " "), false)
            }
        }
        override func keyDown(with event: NSEvent) {
            guard !event.isARepeat else { return }
            let key = mapping.binding(for: event, distinguishSides: distinguish)
            captured?(key ?? "", mapping.canAccept)
        }
    }
}
