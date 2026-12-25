// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

struct ExternalRegistration: Identifiable {
    let id = UUID()
    var fields: [String: Any]
    var unknownFields: Data
    var path: String { fields["path"] as? String ?? "" }
    var name: String { fields["display_name"] as? String ?? "" }
    var mode: Int { fields["match_mode"] as? Int ?? 0 }
    var rule: RuleRow { RuleRow(id: id, cells: [path, name, String(mode)]) }

    mutating func edit(name: String, mode: Int) {
        if !self.name.utf8.elementsEqual(name.utf8) {
            fields["display_name"] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if self.mode != mode {
            fields["match_mode"] = mode
            unknownFields = MKExternalFieldsWithoutMatchMode(unknownFields)
        }
    }
}

struct ExternalDictionaryDraft {
    var files: [ExternalRegistration]
    var enabled: Bool
    private(set) var selection: Set<UUID> = []
    private var current: UUID?

    init(store: SettingsStore) {
        enabled = store.bool("enable_external_dictionary")
        let unknown = store.externalUnknownFields()
        files = store.rows("external_dictionary_source_options").enumerated().map { index, fields in
            ExternalRegistration(
                fields: fields,
                unknownFields: unknown.indices.contains(index) ? unknown[index] : Data()
            )
        }
        selectRow(at: 0)
    }

    var selected: Int? {
        selection.count == 1 ? files.firstIndex { selection.contains($0.id) } : nil
    }
    private var currentIndex: Int { files.firstIndex { $0.id == current } ?? 0 }
    mutating func select(_ ids: Set<UUID>) {
        let added = ids.subtracting(selection)
        if added.count == 1 { current = added.first }
        selection = ids
    }
    private mutating func selectRow(at index: Int) {
        current = files.isEmpty ? nil : files[min(index, files.count - 1)].id
        selection = current.map { [$0] } ?? []
    }
    mutating func add(_ urls: [URL]) -> Bool {
        let previous = currentIndex
        let initialCount = files.count
        var withinLimit = true
        for file in urls {
            guard file.isFileURL else { continue }
            let url = file.standardizedFileURL
            let canonical = url.resolvingSymlinksInPath()
            guard (try? canonical.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  !files.contains(where: {
                      URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath() == canonical
                  }) else { continue }
            guard files.count < 32 else { withinLimit = false; break }
            files.append(ExternalRegistration(fields: ["path": url.path], unknownFields: Data()))
        }
        if files.count != initialCount { selectRow(at: previous) }
        return withinLimit
    }
    mutating func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let previous = currentIndex
        files.removeAll { ids.contains($0.id) }
        selectRow(at: previous)
    }
    mutating func move(by direction: Int) {
        guard let index = selected, files.indices.contains(index + direction) else { return }
        files.swapAt(index, index + direction)
        selectRow(at: index + direction)
    }
    mutating func edit(_ row: RuleRow) {
        guard let index = files.firstIndex(where: { $0.id == row.id }) else { return }
        files[index].edit(name: row.cells[1], mode: Int(row.cells[2]) ?? 0)
        selectRow(at: index)
    }
    func stage(in store: SettingsStore) -> Bool {
        guard !enabled || !files.isEmpty else { return false }
        store.set("enable_external_dictionary", enabled)
        store.stageExternalSources(files.map(\.fields), unknownFields: files.map(\.unknownFields))
        return true
    }
}

struct ExternalPage: View {
    @ObservedObject var store: SettingsStore
    private let save: () -> Bool
    private let close: (() -> Void)?
    @State private var draft: ExternalDictionaryDraft
    @State private var editing: RuleRow?
    @State private var help = false
    /// A sheet of the settings, which save |store| later.
    init(store: SettingsStore) { self.init(store: store, save: { true }, close: nil) }
    /// A window of its own. |save| saves |store|, or shows why it could not and is false.
    init(store: SettingsStore, save: @escaping () -> Bool, close: (() -> Void)?) {
        self.store = store
        self.save = save
        self.close = close
        _draft = State(initialValue: ExternalDictionaryDraft(store: store))
    }
    private func add(_ urls: [URL]) {
        if !draft.add(urls) { editorError("登録できるファイルは最大32個です。") }
    }
    static func fileState(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let regular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        return regular && FileManager.default.isReadableFile(atPath: path) ? "ファイルあり" : "未検出・読込不可"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("外部辞書の設定").font(.title2.bold()); Spacer(); Button("使い方・活用例…") { help = true } }
            Toggle("外部辞書を使用する", isOn: $draft.enabled)
            RuleList(
                titles: ["辞書名", "一致方式", "状態"],
                rows: draft.files.map(\.rule),
                selection: Binding(get: { draft.selection }, set: { draft.select($0) }),
                display: { row in
                    let path = row.cells[0]
                    return [
                        row.cells[1].isEmpty ? URL(fileURLWithPath: path).lastPathComponent : row.cells[1],
                        row.cells[2] == "1" ? "完全一致＋前方一致" : "完全一致",
                        Self.fileState(path)
                    ]
                },
                remove: { ids in
                    draft.select(ids)
                    draft.remove(ids)
                },
                edit: { editing = $0 }
            )
            .onDrop(of: ["public.file-url"], isTargeted: nil) { providers in
                let group = DispatchGroup()
                var urls = [URL?](repeating: nil, count: providers.count)
                for (index, provider) in providers.enumerated() {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                        let url = (item as? URL) ?? (item as? Data).flatMap {
                            URL(dataRepresentation: $0, relativeTo: nil)
                        }
                        DispatchQueue.main.async {
                            urls[index] = url
                            group.leave()
                        }
                    }
                }
                group.notify(queue: .main) { add(urls.compactMap { $0 }) }
                return true
            }
            HStack {
                Button("追加…") { add(openFiles(multiple: true, filters: [.tsv, .all], fromHome: false)) }
                Button("編集…") {
                    if let index = draft.selected { editing = draft.files[index].rule }
                }.disabled(draft.selected == nil)
                Button("削除") { draft.remove(draft.selection) }.disabled(draft.selection.isEmpty)
                Button("上へ") { draft.move(by: -1) }.disabled((draft.selected ?? 0) == 0)
                Button("下へ") { draft.move(by: 1) }
                    .disabled((draft.selected ?? draft.files.count) + 1 >= draft.files.count)
                Spacer()
                Button("パスをコピー") {
                    if let index = draft.selected { copyText(draft.files[index].path) }
                }.disabled(draft.selected == nil)
            }
            Text(draft.selected.map { draft.files[$0].path } ?? (
                draft.selection.isEmpty ? "辞書を選択してください" : "\(draft.selection.count)件の辞書を選択中"
            ))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            EditorFooter(close: close) {
                guard draft.stage(in: store) else { return editorError("使用する TSV ファイルを追加してください。") }
                return save()
            }
        }
        .sheet(item: $editing) { row in ExternalEdit(row: row) { draft.edit($0) } }
        .sheet(isPresented: $help) { HelpPage(topic: "external") }
    }
}

struct ExternalEdit: View {
    @State var row: RuleRow
    let save: (RuleRow) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("辞書の設定").font(.headline)
            Text(row.cells[0]).foregroundStyle(.secondary).textSelection(.enabled)
            TextField("辞書名（任意）", text: $row.cells[1])
            Picker("一致方式", selection: $row.cells[2]) { Text("完全一致").tag("0"); Text("完全一致＋前方一致").tag("1") }
            EditorFooter {
                save(row)
                return true
            }
        }.padding(18).frame(width: 440)
    }
}

func exportEnglishRules(_ rules: [EnglishRule], to file: URL) throws {
    var text: String
    if file.lastPathComponent.lowercased().hasSuffix(".json") {
        func quoted(_ value: String) throws -> String {
            let data = try JSONSerialization.data(
                withJSONObject: value,
                options: [.fragmentsAllowed, .withoutEscapingSlashes]
            )
            guard let string = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            return string
        }
        // Keep the same four-space indentation and trailing newline as the Qt exporter.
        let objects = try rules.map { row in
            """
                    {
                        "enabled": \(row.enabled),
                        "input": \(try quoted(row.input)),
                        "mode": \(try quoted(row.mode)),
                        "preferred": \(try quoted(row.preferred))
                    }
            """
        }
        text = "{\n    \"rules\": [\n"
        if !objects.isEmpty { text += objects.joined(separator: ",\n") + "\n" }
        text += "    ],\n    \"schema_version\": 1\n}\n"
    } else {
        text = "input\tpreferred\tmode\tenabled\n" + rules.map { $0.fields.joined(separator: "\t") + "\n" }.joined()
    }
    try Data(text.utf8).write(to: file, options: .atomic)
}

struct EnglishPage: View {
    @ObservedObject var store: SettingsStore
    @State private var draft: EnglishDictionaryDraft
    @State private var sort: [NSSortDescriptor] = []
    @State private var query = ""
    @State private var selection: Set<UUID> = []
    @State private var newInput: UUID?
    @State private var editing: EnglishRule?
    @State private var help = false
    init(store: SettingsStore) {
        self.store = store
        _draft = State(initialValue: EnglishDictionaryDraft(store: store))
    }
    private func validate(_ proposed: [EnglishRule]) -> Bool {
        if let error = EnglishDictionaryDraft.validationError(proposed) { return editorError(error) }
        return true
    }
    private func recommended(reset: Bool, all: Bool = false) {
        if reset && !confirmChange(all ? "カスタム語を含めて英字表記辞書を初期化しますか？" : "推奨語彙を初期状態に戻しますか？", "初期化") { return }
        if !all && !validate(draft.rules) { return }
        let previous = draft.rules.count
        draft.restoreRecommended(reset: reset, all: all)
        if !query.isEmpty { selection = [] }
        query = ""
        if !reset {
            let notice = NSAlert()
            notice.messageText = "推奨語彙を\(draft.rules.count - previous)件追加しました。"
            notice.addButton(withTitle: "OK")
            notice.runModal()
        }
    }
    private func insert(at index: Int) {
        guard draft.rules.count < EnglishDictionaryDraft.maxRules else { editorError("規則は4096件まで登録できます。"); return }
        let row = draft.insertExample(at: index)
        sort = []
        query = ""
        selection = [row.id]
        newInput = row.id
    }
    private func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if ids.count > 1 {
            let alert = NSAlert()
            alert.messageText = "選択した\(ids.count)行を削除しますか？"
            alert.addButton(withTitle: "はい")
            alert.addButton(withTitle: "いいえ").keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        draft.rules.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
    }
    private func importFile() {
        guard let file = openFiles(filters: [.json, .tsv], fromHome: false).first else { return }
        do {
            let imported = try EnglishDictionaryDraft.importedRules(file)
            let choice = NSAlert()
            choice.messageText = "読み込んだ規則をどう反映しますか？"
            choice.informativeText = "「追加・更新」は同じ入力の規則を更新し、新しい入力を追加します。「全件置換」は一覧を読み込んだ規則で置き換えます。"
            choice.addButton(withTitle: "追加・更新")
            choice.addButton(withTitle: "全件置換")
            choice.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
            let answer = choice.runModal()
            guard answer == .alertFirstButtonReturn || answer == .alertSecondButtonReturn else { return }
            try draft.importRules(imported, replacing: answer == .alertSecondButtonReturn)
            selection = []
            query = ""
        } catch { editorError(error.localizedDescription) }
    }
    private func export() {
        guard validate(draft.rules),
              let file = saveFile("english_exceptions.tsv", filters: [.tsv, .json], fromHome: false) else { return }
        do { try exportEnglishRules(draft.rules, to: file) } catch { editorError(error.localizedDescription) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("英字表記辞書").font(.title2.bold()); Spacer(); Button("使い方…") { help = true } }
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let filtered = draft.rules.filter {
                term.isEmpty || $0.input.localizedCaseInsensitiveContains(term)
                    || $0.preferred.localizedCaseInsensitiveContains(term)
            }
            HStack {
                TextField("入力・優先表記を検索", text: Binding(get: { query }, set: { query = $0; selection = [] }))
                Text("\(filtered.count) / \(draft.rules.count) 件")
            }
            Toggle("推奨語彙をバージョン更新時に自動更新する", isOn: $draft.auto)
            let selected = visibleSelection(selection, in: filtered)
            EnglishRulesTable(
                rows: filtered, selection: $selection, sort: $sort, newInput: $newInput,
                sorted: { key, ascending in
                    draft.rules.sort { lhs, rhs in
                        let order = lhs[keyPath: key].compare(rhs[keyPath: key], options: .caseInsensitive)
                        return ascending ? order == .orderedAscending : order == .orderedDescending
                    }
                },
                insert: { position in insert(at: position.index(in: draft.rules) { $0.id }) },
                remove: remove, update: { draft.edit($0) }
            )
            HStack {
                Button("追加…") { insert(at: draft.rules.count) }
                    .disabled(draft.rules.count >= EnglishDictionaryDraft.maxRules)
                Button("編集…") { editing = draft.rules.first { selected.contains($0.id) } }.disabled(selected.count != 1)
                Button("削除") { remove(selected) }.disabled(selected.isEmpty)
                Spacer()
                Menu("推奨語彙") {
                    Button("推奨語彙を追加") { recommended(reset: false) }
                    Button("推奨語彙を初期状態に戻す…") { recommended(reset: true) }
                    Button("英字表記辞書を完全に初期化…") { recommended(reset: true, all: true) }
                }.fixedSize()
                Button("読み込み…") { importFile() }
                Button("書き出し…") { export() }
            }
            EditorFooter {
                if let error = draft.stage(in: store) { return editorError(error) }
                return true
            }
        }.sheet(item: $editing) { row in EnglishEdit(row: row) { edited in
            draft.edit(edited)
            selection = [edited.id]
        } }.sheet(isPresented: $help) { HelpPage(topic: "english") }
    }
}

struct EnglishEdit: View {
    @State var row: EnglishRule
    let save: (EnglishRule) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("英字表記の規則").font(.headline)
            SettingRow("入力") { TextField("例：github", text: $row.input).frame(width: 220) }
            SettingRow("優先表記") { TextField("例：GitHub", text: $row.preferred).frame(width: 220) }
            Picker("動作", selection: $row.mode) {
                Text("自動英字化").tag("auto")
                Text("候補のみ").tag("candidate")
            }.pickerStyle(.segmented)
            Toggle("有効", isOn: $row.enabled)
            EditorFooter {
                row.trimEditedText()
                guard row.valid else { return editorError("入力は小文字の英字2〜64文字、優先表記は空白のない半角ASCII 1〜128文字です。") }
                save(row)
                return true
            }
        }.padding(18).frame(width: 360)
    }
}
