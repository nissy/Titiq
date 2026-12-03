// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

private let modes = ["DirectInput","Precomposition","Composition","Conversion","LiveConversion","ZenzConversion","Suggestion","Prediction"]
private let hiddenCommands: Set<String> = ["IMEOn","IMEOff","InsertCharacter","EditInsert","ReportBug"]
private let labels = Bundle.main.url(forResource: "KeymapLabels", withExtension: "plist")
    .flatMap { NSDictionary(contentsOf: $0) as? [String: String] } ?? [:]
private func localized(_ raw: String) -> String {
    if raw.hasPrefix("Delay(") { return "待機 " + raw.dropFirst(6).dropLast() + " ms" }
    return labels[raw] ?? raw
}
private let hiraganaCommit = "ConvertToHiragana|Commit"
private func commandTitle(_ sequence: String) -> String {
    sequence.components(separatedBy: "|").map(localized).joined(separator: " → ")
}
private func sequenceError(_ commands: [String], available: Set<String>) -> String? {
    if commands.isEmpty { return "操作を追加してください。" }
    for (index, command) in commands.enumerated() {
        if command.hasPrefix("Delay("), command.hasSuffix(")"),
           let ms = Int(command.dropFirst(6).dropLast()), (0...5000).contains(ms) {
            if index == 0 { return "待機は2番目以降に指定してください。" }
            continue
        }
        guard available.contains(command), command != "Delay" else { return "操作を確認してください：" + command }
        if ["RevertZenzToMozc","BlockVisibleZenzCorrection"].contains(command) && commands.count != 1 {
            return "この操作は単独で割り当ててください。"
        }
        if ["ForceZenzLiveCorrection","ForceZenzLiveCorrectionWithoutFeedback"].contains(command) && index != commands.count - 1 {
            return "手動のZenz補正は最後に指定してください。"
        }
    }
    return nil
}

struct KeymapPage: View {
    @ObservedObject var store: SettingsStore
    @State private var rows: [RuleRow]
    @State private var selection: Set<UUID> = []
    @State private var query = ""
    @State private var editing: RuleRow?
    @State private var changed = false
    @State private var insertIndex = 0
    @State private var sortColumn: Int?
    @State private var ascending = true
    private let commands: [String]
    init(store: SettingsStore) {
        self.store = store
        commands = store.client.commands().filter { !hiddenCommands.contains($0) }
        let preset = store.number("session_keymap")
        let table = preset == 0 ? store.table("custom_keymap_table") : store.client.keymap(preset < 0 ? 3 : preset)
        _rows = State(initialValue: splitRules(table).filter { $0.cells.first != "status" })
    }
    private func visible(_ row: RuleRow) -> Bool {
        let c = row.cells
        return c.count == 3 && store.client.visibleKey(c[1]) &&
            !c[2].components(separatedBy: "|").contains(where: hiddenCommands.contains)
    }
    private func display(_ row: RuleRow) -> [String] {
        [localized(row.cells[0]),row.cells[1],commandTitle(row.cells[2])]
    }
    private var document: String {
        "status\tkey\tcommand\n" + rows.map { $0.cells.joined(separator: "\t") }.joined(separator: "\n") + "\n"
    }
    private func validate(_ entries: [RuleRow]) -> Bool {
        var previous: [String: [RuleRow]] = [:]
        let valid = Set(commands)
        for row in entries {
            let c = row.cells
            guard c.count == 3, store.client.validKey(c[1]) else { return editorError("キー設定の形式を確認してください。") }
            if !visible(row) { continue }
            if let error = sequenceError(c[2].components(separatedBy: "|"), available: valid) { return editorError(error) }
            if let conflict = previous[c[0]]?.first(where: { $0.cells[2] != c[2] && store.client.key(c[1], overlaps: $0.cells[1]) }) {
                return editorError("\(localized(c[0]))で「\(c[1])」と「\(conflict.cells[1])」の割り当てが重なっています。")
            }
            previous[c[0], default: []].append(row)
        }
        return true
    }
    private func replace(with text: String) {
        let parsed = splitRules(text).filter { $0.cells.first != "status" }
        guard !parsed.isEmpty else { editorError("割り当てがありません。"); return }
        guard validate(parsed) else { return }
        rows = parsed; selection = []; changed = true
    }
    private func add(_ action: String = "", at index: Int? = nil) {
        guard rows.count < 10000 else { editorError("登録できる割り当ては10,000件までです。"); return }
        insertIndex = index ?? rows.count
        editing = RuleRow(cells: ["Composition","",action])
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("キー設定").font(.title2.bold())
            TextField("操作・キー・モードを検索", text: $query).textFieldStyle(.roundedBorder)
            let filtered = rows.filter { row in
                guard visible(row) else { return false }
                let alias = row.cells[2] == hiraganaCommit ? "ひらがなで確定" : ""
                return query.isEmpty || (display(row) + row.cells + [alias]).joined(separator: " ").localizedCaseInsensitiveContains(query)
            }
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
                    Button("選択行の前") { if let i = rows.firstIndex(where: { selection.contains($0.id) }) { add(at: i) } }
                    Button("選択行の後") { if let i = rows.firstIndex(where: { selection.contains($0.id) }) { add(at: i + 1) } }
                }.fixedSize().disabled(selection.count != 1)
                Button("編集…") { editing = rows.first { selection.contains($0.id) } }.disabled(selection.count != 1)
                Button("削除") { rows.removeAll { selection.contains($0.id) }; selection = []; changed = true }.disabled(selection.isEmpty)
                Spacer()
                Menu("並べ替え") {
                    Button("元の順序") { sortColumn = nil }
                    ForEach(Array(["モード","入力キー","コマンド"].enumerated()), id: \.offset) { i,label in
                        Button(label) { ascending = sortColumn == i ? !ascending : true; sortColumn = i }
                    }
                }.fixedSize()
                Menu("読み込み") {
                    ForEach(Array(["ATOK","MS-IME","ことえり"].enumerated()), id: \.offset) { i, name in
                        Button(name) { replace(with: store.client.keymap(i + 1)) }
                    }
                    Divider()
                    Button("ファイルから…") {
                        guard let url = openFiles().first else { return }
                        do { replace(with: try String(contentsOf: url, encoding: .utf8)) } catch { editorError(error.localizedDescription) }
                    }
                }.fixedSize()
                Button("書き出し…") { writeDocument(document, as: "キー設定.tsv") }
            }
            EditorFooter {
                guard changed else { return true }
                guard !rows.isEmpty else { return editorError("割り当てがありません。") }
                guard validate(rows) else { return false }
                store.set("custom_keymap_table", encodeTable(document)); store.set("session_keymap", 0)
                return true
            }
        }.sheet(item: $editing) { row in
            KeyAssignment(row: row, commands: commands, client: store.client) { updated in
                if let i = rows.firstIndex(where: { $0.id == updated.id }) { rows[i] = updated }
                else { rows.insert(updated, at: min(insertIndex, rows.count)) }
                selection = [updated.id]; changed = true
            }
        }
    }
}

private struct KeyAssignment: View {
    @State var row: RuleRow
    let commands: [String]
    let client: MKSettingsClient
    let commit: (RuleRow) -> Void
    @State private var query = ""
    @State private var available: String?
    @State private var index: Int?
    @State private var sequence: [String]
    @State private var delay = 700
    @State private var recording = false
    @State private var distinguish = false
    init(row: RuleRow, commands: [String], client: MKSettingsClient, commit: @escaping (RuleRow) -> Void) {
        _row = State(initialValue: row); self.commands = commands; self.client = client; self.commit = commit
        _sequence = State(initialValue: row.cells[2].split(separator: "|").map(String.init))
    }
    private func modifierSide(_ modifier: String) -> some View {
        let tokens = row.cells[1].split(separator: " ").map(String.init)
        let names = [modifier, "Left" + modifier, "Right" + modifier]
        let matched = tokens.firstIndex { token in names.contains { $0.caseInsensitiveCompare(token) == .orderedSame } }
        return Picker(modifier, selection: Binding<Int>(get: {
            matched.flatMap { i in names.firstIndex { $0.caseInsensitiveCompare(tokens[i]) == .orderedSame } } ?? 0
        }, set: { value in
            guard let i = matched else { return }
            var updated = tokens; updated[i] = names[value]; row.cells[1] = updated.joined(separator: " ")
        })) {
            Text("左右共通").tag(0); Text("左のみ").tag(1); Text("右のみ").tag(2)
        }.fixedSize().disabled(matched == nil)
    }
    private func add(_ action: String) {
        sequence.append(action == "Delay" ? "Delay(\(delay))" : action)
        index = sequence.count - 1
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("キーの割り当て").font(.title2.bold())
            Picker("モード", selection: $row.cells[0]) {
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
                        if query.isEmpty || "ひらがなで確定".contains(query) { Text("ひらがなで確定").tag(hiraganaCommit) }
                        ForEach(commands.filter { query.isEmpty || (localized($0) + $0).localizedCaseInsensitiveContains(query) }
                            .sorted { localized($0) < localized($1) }, id: \.self) { Text(localized($0)).tag($0) }
                    }
                    HStack {
                        Button("追加 →") {
                            if available == hiraganaCommit { sequence += hiraganaCommit.components(separatedBy: "|"); index = sequence.count - 1 }
                            else if let available { add(available) }
                        }.disabled(available == nil)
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
                if let error = sequenceError(sequence, available: Set(commands)) { return editorError(error) }
                row.cells[2] = sequence.joined(separator: "|"); commit(row); return true
            }
        }.padding(18).frame(width: 700, height: 470)
    }
}

private struct KeyRecorder: NSViewRepresentable {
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
        private var soloModifier: String?
        override func flagsChanged(with event: NSEvent) {
            let mask = event.modifierFlags.intersection([.control,.shift,.option,.command])
            if mask.isEmpty {
                if let name = soloModifier { captured?(name) }
                soloModifier = nil
            } else if mask == .control || mask == .shift {
                soloModifier = [59:"LeftCtrl",62:"RightCtrl",56:"LeftShift",60:"RightShift"][event.keyCode]
            } else { soloModifier = nil }
        }
        override func keyDown(with event: NSEvent) {
            soloModifier = nil
            var parts: [String] = []
            let flags = event.modifierFlags.rawValue
            for (flag, name, left, right) in [(NSEvent.ModifierFlags.control,"Ctrl",1,0x2000),(.option,"Alt",0x20,0x40),(.shift,"Shift",2,4)] where event.modifierFlags.contains(flag) {
                if distinguish && flags & UInt(left|right) != 0 {
                    if flags & UInt(left) != 0 { parts.append("Left" + name) }
                    if flags & UInt(right) != 0 { parts.append("Right" + name) }
                } else { parts.append(name) }
            }
            guard !event.modifierFlags.contains(.command) else { NSSound.beep(); return }
            let special: [UInt16:String] = [36:"Enter",48:"Tab",49:"Space",51:"Backspace",53:"Escape",115:"Home",116:"PageUp",117:"Delete",119:"End",121:"PageDown",123:"Left",124:"Right",125:"Down",126:"Up",102:"Eisu",104:"Kana",76:"NumpadEnter"]
            var key = special[event.keyCode] ?? event.charactersIgnoringModifiers?.lowercased() ?? ""
            if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first, (0xf704...0xf726).contains(scalar.value) { key = "F" + String(scalar.value - 0xf704 + 1) }
            guard !key.isEmpty else { return }
            captured?((parts + [key]).joined(separator: " "))
        }
    }
}
