// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI

struct ExternalPage: View {
    @ObservedObject var store: SettingsStore
    @State private var files: [RuleRow]
    @State private var enabled: Bool
    @State private var selection: Set<UUID> = []
    @State private var editing: RuleRow?
    @State private var help = false
    init(store: SettingsStore) {
        self.store = store
        _enabled = State(initialValue: store.bool("enable_external_dictionary"))
        _files = State(initialValue: store.rows("external_dictionary_source_options").map {
            RuleRow(cells: [$0["path"] as? String ?? "", $0["display_name"] as? String ?? "", String($0["match_mode"] as? Int ?? 0)])
        })
    }
    private var selected: Int? { selection.count == 1 ? files.firstIndex { selection.contains($0.id) } : nil }
    static func pathToAdd(_ file: URL, existing: [RuleRow]) -> String? {
        guard file.isFileURL else { return nil }
        let canonical = file.resolvingSymlinksInPath().standardizedFileURL
        guard (try? canonical.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              !existing.contains(where: { URL(fileURLWithPath: $0.cells[0]).resolvingSymlinksInPath().standardizedFileURL == canonical }) else { return nil }
        return file.standardizedFileURL.path
    }

    static func stage(_ files: [RuleRow], enabled: Bool, in store: SettingsStore) {
        store.set("enable_external_dictionary", enabled)
        // Compare existing registrations with the last applied values, even
        // when the sheet has already been confirmed once in this window.
        let key = "external_dictionary_source_options"
        let original = store.baselineRows(key) + store.rows(key)
        let updated = files.map { file -> [String: Any] in
            let path = file.cells[0]
            var source = original.first {
                ($0["path"] as? String)?.utf8.elementsEqual(path.utf8) == true
            } ?? ["path": path]
            let originalName = source["display_name"] as? String ?? ""
            let name = file.cells[1]
            if !name.utf8.elementsEqual(originalName.utf8) {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.utf8.elementsEqual(originalName.utf8) { source["display_name"] = trimmed }
            }
            let mode = Int(file.cells[2]) ?? 0
            if mode != (source["match_mode"] as? Int ?? 0) { source["match_mode"] = mode }
            return source
        }
        store.set(key, updated)
    }

    private func add(_ urls: [URL]) {
        for file in urls {
            guard let path = Self.pathToAdd(file, existing: files) else { continue }
            guard files.count < 32 else { editorError("登録できるファイルは最大32個です。"); return }
            files.append(RuleRow(cells: [path,"","0"]))
        }
    }
    private func remove() { files.removeAll { selection.contains($0.id) }; selection = [] }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("外部辞書の設定").font(.title2.bold()); Spacer(); Button("使い方・活用例…") { help = true } }
            Toggle("外部辞書を使用する", isOn: $enabled)
            RuleList(titles: ["辞書名","一致方式","状態"], rows: files, selection: $selection, display: { row in
                let path = row.cells[0]
                return [row.cells[1].isEmpty ? URL(fileURLWithPath: path).lastPathComponent : row.cells[1],
                        row.cells[2] == "1" ? "完全一致＋前方一致" : "完全一致",
                        FileManager.default.isReadableFile(atPath: path) ? "ファイルあり" : "未検出・読込不可"]
            }) { editing = $0 }
            .onDrop(of: ["public.file-url"], isTargeted: nil) { providers in
                let group = DispatchGroup()
                var urls = [URL?](repeating: nil, count: providers.count)
                for (i, provider) in providers.enumerated() {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                        let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                        DispatchQueue.main.async { urls[i] = url; group.leave() }
                    }
                }
                group.notify(queue: .main) { add(urls.compactMap { $0 }) }
                return true
            }.contextMenu { Button("選択中の辞書を削除", action: remove).disabled(selection.isEmpty) }
            HStack {
                Button("追加…") { add(openFiles(multiple: true)) }
                Button("編集…") { if let i = selected { editing = files[i] } }.disabled(selected == nil)
                Button("削除", action: remove).disabled(selection.isEmpty)
                Button("上へ") { if let i = selected, i > 0 { files.swapAt(i,i-1) } }.disabled((selected ?? 0) == 0)
                Button("下へ") { if let i = selected, i+1 < files.count { files.swapAt(i,i+1) } }.disabled((selected ?? files.count)+1 >= files.count)
                Spacer()
                Button("パスをコピー") { if let i = selected { copyText(files[i].cells[0]) } }.disabled(selected == nil)
            }
            Text(selected.map { files[$0].cells[0] } ?? "ファイルパス").foregroundStyle(.secondary).textSelection(.enabled)
            EditorFooter {
                guard !enabled || !files.isEmpty else { return editorError("使用する TSV ファイルを追加してください。") }
                Self.stage(files, enabled: enabled, in: store)
                return true
            }
        }.sheet(item: $editing) { row in ExternalEdit(row: row) { edited in
            if let i = files.firstIndex(where: { $0.id == edited.id }) { files[i] = edited }
        } }.sheet(isPresented: $help) { HelpPage(topic: "external") }
    }
}

private struct ExternalEdit: View {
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

struct EnglishPage: View {
    @ObservedObject var store: SettingsStore
    @State private var draft: EnglishDictionaryDraft
    @State private var sort: [KeyPathComparator<EnglishRule>] = []
    @State private var query = ""
    @State private var selection: Set<UUID> = []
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
        draft.restoreRecommended(reset: reset, all: all)
    }
    private func importFile(replace: Bool) {
        guard let file = openFiles().first else { return }
        do {
            let imported = try EnglishDictionaryDraft.importedRules(file)
            if replace && !confirmChange("現在の規則を読み込んだ規則で置き換えますか？","置き換える") { return }
            var proposed = replace ? [] : draft.rules
            for rule in imported {
                if let i = proposed.firstIndex(where: { $0.input == rule.input }) { proposed[i] = rule }
                else { proposed.append(rule) }
            }
            if validate(proposed) { draft.rules = proposed; selection = [] }
        } catch { editorError(error.localizedDescription) }
    }
    private func export(_ json: Bool) {
        guard validate(draft.rules) else { return }
        if json {
            let entries: [[String:Any]] = draft.rules.map { ["input":$0.input,"preferred":$0.preferred,"mode":$0.mode,"enabled":$0.enabled] }
            do {
                let data = try JSONSerialization.data(withJSONObject: ["schema_version":1,"rules":entries], options: [.prettyPrinted,.sortedKeys])
                writeDocument(String(decoding: data, as: UTF8.self), as: "英字表記辞書.json")
            } catch { editorError(error.localizedDescription) }
        } else { writeDocument("input\tpreferred\tmode\tenabled\n" + draft.rules.map { $0.fields.joined(separator: "\t") + "\n" }.joined(), as: "英字表記辞書.tsv") }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("英字表記辞書").font(.title2.bold()); Spacer(); Button("使い方…") { help = true } }
            TextField("入力・優先表記を検索", text: $query)
            Toggle("推奨語彙をバージョン更新時に自動更新する", isOn: $draft.auto)
            let filtered = draft.rules.filter { query.isEmpty || ($0.input + " " + $0.preferred).localizedCaseInsensitiveContains(query) }
            let selected = visibleSelection(selection, in: filtered)
            Table(filtered.sorted(using: sort), selection: $selection, sortOrder: $sort) {
                TableColumn("入力", value: \.input); TableColumn("優先表記", value: \.preferred)
                TableColumn("動作", value: \.behaviorLabel)
                TableColumn("有効", value: \.enabledLabel)
                TableColumn("管理区分", value: \.originLabel)
            }
            HStack {
                Button("追加…") { editing = EnglishRule() }.disabled(draft.rules.count >= EnglishDictionaryDraft.maxRules)
                Button("編集…") { editing = draft.rules.first { selected.contains($0.id) } }.disabled(selected.count != 1)
                Button("削除") { draft.rules.removeAll { selected.contains($0.id) }; selection = [] }.disabled(selected.isEmpty)
                Spacer()
                Menu("推奨語彙") {
                    Button("推奨語彙を追加") { recommended(reset: false) }
                    Button("推奨語彙を初期状態に戻す…") { recommended(reset: true) }
                    Button("英字表記辞書を完全に初期化…") { recommended(reset: true, all: true) }
                }.fixedSize()
                Menu("読み込み") { Button("追加…") { importFile(replace: false) }; Button("置き換え…") { importFile(replace: true) } }.fixedSize()
                Menu("書き出し") { Button("TSV…") { export(false) }; Button("JSON…") { export(true) } }.fixedSize()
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

private struct EnglishEdit: View {
    @State var row: EnglishRule
    let save: (EnglishRule) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("英字表記の規則").font(.headline)
            SettingRow("入力") { TextField("例：github", text: $row.input).frame(width: 220) }
            SettingRow("優先表記") { TextField("例：GitHub", text: $row.preferred).frame(width: 220) }
            Picker("動作", selection: $row.mode) { Text("自動英字化").tag("auto"); Text("候補のみ").tag("candidate") }.pickerStyle(.segmented)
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
