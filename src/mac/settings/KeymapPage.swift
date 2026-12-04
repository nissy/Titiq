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
    for (index, command) in commands.enumerated() {
        if command.hasPrefix("Delay("), command.hasSuffix(")") {
            let digits = command.dropFirst(6).dropLast()
            guard (1...4).contains(digits.utf8.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let ms = Int(digits), ms <= 5000 else { return "待機時間は0〜5000 msの整数で指定してください。" }
            if index == 0 { return "待機は2番目以降に指定してください。" }
            continue
        }
        guard available.contains(client.canonicalCommand(command)), command != "Delay" else { return "操作を確認してください：" + command }
        if index == 0 && !client.mode(mode, accepts: command) {
            return "このモードでは最初の操作に「" + localized(command) + "」を指定できません。"
        }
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
    private let originalText: String
    private let source: RuleDocument
    var rows: [RuleRow]

    init(_ text: String) {
        originalText = text
        source = RuleDocument(text, format: .keymap)
        rows = source.rows
    }

    private var matchesSource: Bool { rows.elementsEqual(source.rows) { $0.hasSameCells(as: $1) } }
    var document: String { source.render(rows) }

    func matchesSettings(in store: SettingsStore, preset: Int) -> Bool {
        guard preset == store.number("session_keymap"), matchesSource else { return false }
        // Export may add a header to an old table. Compare the input bytes
        // before rendering so reverting a binding also reverts the edit.
        return preset != 0 || encodeTable(originalText) == store.string("custom_keymap_table")
    }

    func stage(in store: SettingsStore, preset: Int) {
        if preset != 0 && matchesSource {
            store.set("session_keymap", preset)
        } else {
            store.set("custom_keymap_table", encodeTable(document))
            store.set("session_keymap", 0)
        }
    }
}

struct KeymapPage: View {
    @ObservedObject var store: SettingsStore
    @State private var table: KeymapTableDraft
    @State private var selection: Set<UUID> = []
    @State private var query = ""
    @State private var editing: RuleRow?
    @State private var changed = false
    @State private var preset: Int
    @State private var distinguish: Bool
    @State private var insertIndex = 0
    @State private var sortColumn: Int?
    @State private var ascending = true
    private let commands: [String]
    init(store: SettingsStore) {
        self.store = store
        _distinguish = State(initialValue: store.bool("key_editor_distinguish_modifier_sides"))
        commands = store.client.commands().filter { !hiddenCommands.contains($0) }
        let preset = store.number("session_keymap")
        _preset = State(initialValue: preset)
        _table = State(initialValue: KeymapTableDraft(store.keymapTable(preset)))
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
        guard entries.count <= 10000 else { return "登録できる割り当ては10,000件までです。" }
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
    private func replace(with text: String, preset: Int = 0) {
        let parsed = KeymapTableDraft(text)
        guard !parsed.rows.isEmpty else { editorError("割り当てがありません。"); return }
        if let error = validationError(parsed.rows) { editorError(error); return }
        self.preset = preset
        table = parsed; selection = []; changed = true
    }
    func stageEdits(_ table: KeymapTableDraft, preset: Int) -> String? {
        if table.matchesSettings(in: store, preset: preset) { return nil }
        guard !table.rows.isEmpty else { return "割り当てがありません。" }
        if let error = validationError(table.rows) { return error }
        table.stage(in: store, preset: preset)
        return nil
    }
    private func add(_ action: String = "", at index: Int? = nil) {
        guard table.rows.count < 10000 else { editorError("登録できる割り当ては10,000件までです。"); return }
        insertIndex = index ?? table.rows.count
        editing = RuleRow(cells: ["Composition","",action])
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("キー設定").font(.title2.bold())
            TextField("操作・キー・モードを検索", text: $query).textFieldStyle(.roundedBorder)
            let filtered = table.rows.filter { row in
                guard visible(row) else { return false }
                let alias = row.cells[2] == hiraganaCommit ? "ひらがなで確定" : ""
                return query.isEmpty || (display(row) + row.cells + [alias]).joined(separator: " ").localizedCaseInsensitiveContains(query)
            }
            let selected = visibleSelection(selection, in: filtered)
            let ordered = sortColumn.map { column in
                filtered.sorted { a,b in
                    let result = display(a)[column].localizedStandardCompare(display(b)[column])
                    return ascending ? result == .orderedAscending : result == .orderedDescending
                }
            } ?? filtered
            RuleList(titles: ["モード","入力キー","コマンド"], rows: ordered, selection: $selection, display: display) { editing = $0 }
            if !query.isEmpty, "ひらがなで確定".contains(query), !filtered.contains(where: { $0.cells[2] == hiraganaCommit }) {
                Button("「ひらがなで確定」を割り当てる…") { add(hiraganaCommit) }
            }
            HStack {
                Button("追加…") { add() }
                Menu("挿入") {
                    Button("選択行の前") { if let i = table.rows.firstIndex(where: { selected.contains($0.id) }) { add(at: i) } }
                    Button("選択行の後") { if let i = table.rows.firstIndex(where: { selected.contains($0.id) }) { add(at: i + 1) } }
                }.fixedSize().disabled(selected.count != 1)
                Button("編集…") { editing = table.rows.first { selected.contains($0.id) } }.disabled(selected.count != 1)
                Button("削除") { table.rows.removeAll { selected.contains($0.id) }; selection = []; changed = true }.disabled(selected.isEmpty)
                Spacer()
                Menu("並べ替え") {
                    Button("元の順序") { sortColumn = nil }
                    ForEach(Array(["モード","入力キー","コマンド"].enumerated()), id: \.offset) { i,label in
                        Button(label) { ascending = sortColumn == i ? !ascending : true; sortColumn = i }
                    }
                }.fixedSize()
                Menu("読み込み") {
                    ForEach(Array(["ATOK","MS-IME","ことえり"].enumerated()), id: \.offset) { i, name in
                        Button(name) { replace(with: store.client.keymap(i + 1), preset: i + 1) }
                    }
                    Divider()
                    Button("ファイルから…") {
                        guard let url = openFiles().first else { return }
                        do { replace(with: try EditorImport.table.readTable(url)) } catch { editorError(error.localizedDescription) }
                    }
                }.fixedSize()
                Button("書き出し…") { writeDocument(table.document, as: "キー設定.tsv") }
            }
            EditorFooter {
                if changed, let error = stageEdits(table, preset: preset) { return editorError(error) }
                store.set("key_editor_distinguish_modifier_sides", distinguish)
                return true
            }
        }.sheet(item: $editing) { row in
            KeyAssignment(row: row, commands: commands, client: store.client, distinguish: distinguish) { updated, sides in
                distinguish = sides
                if let i = table.rows.firstIndex(where: { $0.id == updated.id }) {
                    if !table.rows[i].hasSameCells(as: updated) { table.rows[i] = updated; changed = true }
                } else {
                    table.rows.insert(updated, at: min(insertIndex, table.rows.count))
                    changed = true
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
    @State private var query = ""
    @State private var available: String?
    @State private var index: Int?
    @State private var sequence: [String]
    @State private var delay = 700
    @State private var recording = false
    @State private var distinguish: Bool
    init(row: RuleRow, commands: [String], client: MKSettingsClient, distinguish: Bool,
         commit: @escaping (RuleRow, Bool) -> Void) {
        _row = State(initialValue: row); self.commands = commands; self.client = client; self.commit = commit
        _sequence = State(initialValue: client.parseCommandSequence(row.cells[2]))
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
    private func add(_ action: String) {
        sequence.append(action == "Delay" ? "Delay(\(delay))" : action)
        index = sequence.count - 1
    }
    private func canAppend(_ action: String) -> Bool {
        !sequence.isEmpty || client.mode(row.cells[0], accepts: action == hiraganaCommit ? "ConvertToHiragana" : action)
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
                Button(recording ? "入力を待っています…" : "キーを記録") { recording.toggle() }
                Toggle("左右を区別", isOn: $distinguish)
            }
            HStack { modifierSide("Ctrl"); modifierSide("Shift") }
            if recording {
                KeyRecorder(distinguish: distinguish) { key in row.cells[1] = key; recording = false }.frame(height: 1)
            }
            HStack {
                VStack(alignment: .leading) {
                    Text("操作を探す").font(.headline)
                    TextField("操作名を検索", text: $query)
                    List(selection: $available) {
                        if canAppend(hiraganaCommit) && (query.isEmpty || "ひらがなで確定".contains(query)) { Text("ひらがなで確定").tag(hiraganaCommit) }
                        ForEach(commands.filter { canAppend($0) && (query.isEmpty || (localized($0) + $0).localizedCaseInsensitiveContains(query)) }
                            .sorted { localized($0) < localized($1) }, id: \.self) { Text(localized($0)).tag($0) }
                    }
                    HStack {
                        Button("追加 →") {
                            if available == hiraganaCommit { sequence += hiraganaCommit.components(separatedBy: "|"); index = sequence.count - 1 }
                            else if let available { add(available) }
                        }.disabled(available.map(canAppend) != true)
                        if available == "Delay" { TextField("ms", value: $delay, format: .number).frame(width: 55); Text("ms") }
                    }
                }
                VStack(alignment: .leading) {
                    Text("実行する順序").font(.headline)
                    List(sequence.indices, id: \.self, selection: $index) { i in Text(localized(sequence[i])).tag(i) }
                    HStack {
                        Button("上へ") { if let i = index, i > 0 { sequence.swapAt(i,i-1); index = i-1 } }.disabled((index ?? 0) < 1)
                        Button("下へ") { if let i = index, i+1 < sequence.count { sequence.swapAt(i,i+1); index = i+1 } }.disabled((index ?? sequence.count)+1 >= sequence.count)
                        Button("削除") { if let i = index { sequence.remove(at: i); index = nil } }.disabled(index == nil)
                        Button("クリア") { sequence = []; index = nil }.disabled(sequence.isEmpty)
                    }
                    if let i = index, sequence.indices.contains(i), sequence[i].hasPrefix("Delay(") {
                        Button("待機時間を変更…") {
                            if let input = requestText("待機時間（0〜5000 ms）", initial: String(sequence[i].dropFirst(6).dropLast())),
                               let ms = Int(input), (0...5000).contains(ms) { sequence[i] = "Delay(\(ms))" }
                        }
                    }
                }
            }
            EditorFooter {
                guard client.visibleKey(row.cells[1]) else { return editorError("割り当てるキーを確認してください。") }
                if let error = sequenceError(sequence, mode: row.cells[0], available: Set(commands), client: client) { return editorError(error) }
                if sequence != client.parseCommandSequence(row.cells[2]) { row.cells[2] = sequence.joined(separator: "|") }
                commit(row, distinguish)
                return true
            }
        }.padding(18).frame(width: 700, height: 470)
    }
}

struct KeyRecorder: NSViewRepresentable {
    let distinguish: Bool
    let captured: (String) -> Void
    func makeNSView(context: Context) -> Recorder {
        let view = Recorder(); view.distinguish = distinguish; view.captured = captured; return view
    }
    func updateNSView(_ view: Recorder, context: Context) { view.distinguish = distinguish }
    final class Recorder: NSView {
        var captured: ((String) -> Void)?
        var distinguish = false
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
            keyDown(with: event); return true
        }
        private let mapping = MKKeyRecorder()
        override func flagsChanged(with event: NSEvent) {
            if let key = mapping.binding(for: event, distinguishSides: distinguish) { captured?(key) }
        }
        override func keyDown(with event: NSEvent) {
            guard let key = mapping.binding(for: event, distinguishSides: distinguish) else {
                NSSound.beep()
                return
            }
            captured?(key)
        }
    }
}
