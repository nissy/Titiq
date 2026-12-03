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
    private var originalFiles: [[String]] {
        store.rows("external_dictionary_source_options").map {
            [$0["path"] as? String ?? "", $0["display_name"] as? String ?? "", String($0["match_mode"] as? Int ?? 0)]
        }
    }
    private var selected: Int? { selection.count == 1 ? files.firstIndex { selection.contains($0.id) } : nil }
    private func add(_ urls: [URL]) {
        for file in urls where file.isFileURL {
            let path = file.standardizedFileURL.path
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue else { continue }
            let canonical = file.resolvingSymlinksInPath().standardizedFileURL
            guard !files.contains(where: { URL(fileURLWithPath: $0.cells[0]).resolvingSymlinksInPath().standardizedFileURL == canonical }) else { continue }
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
                store.set("enable_external_dictionary", enabled)
                guard files.map(\.cells) != originalFiles else { return true }
                store.set("external_dictionary_source_options", files.map {
                    ["path":$0.cells[0],"display_name":$0.cells[1],"match_mode":Int($0.cells[2]) ?? 0] as [String: Any]
                })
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
            EditorFooter { save(row); return true }
        }.padding(18).frame(width: 440)
    }
}

private struct EnglishRule: Identifiable {
    let id = UUID()
    var input: String, preferred: String, mode: String, enabled: Bool, origin: String
    init(_ proto: [String: Any] = [:]) {
        input = proto["input"] as? String ?? ""; preferred = proto["preferred"] as? String ?? ""
        mode = proto["behavior"] as? Int == 1 ? "candidate" : "auto"
        enabled = proto["enabled"] as? Bool ?? true; origin = proto["system_preset_id"] as? String ?? ""
    }
    var proto: [String: Any] {
        var dict: [String: Any] = ["input": input, "preferred": preferred, "behavior": mode == "candidate" ? 1 : 0, "enabled": enabled]
        if !origin.isEmpty { dict["system_preset_id"] = origin }
        return dict
    }
    var behaviorLabel: String { mode == "auto" ? "自動英字化" : "候補のみ" }
    var enabledLabel: String { enabled ? "オン" : "オフ" }
    var originLabel: String { origin.isEmpty ? "カスタム" : "システム" }
    var fields: [String] { [input,preferred,mode,String(enabled)] }
    var valid: Bool {
        (2...64).contains(input.utf8.count) && input.utf8.allSatisfy { (97...122).contains($0) } &&
        (1...128).contains(preferred.utf8.count) && preferred.utf8.allSatisfy { (33...126).contains($0) } &&
        ["auto","candidate"].contains(mode)
    }
}

struct EnglishPage: View {
    @ObservedObject var store: SettingsStore
    @State private var rules: [EnglishRule]
    @State private var sort: [KeyPathComparator<EnglishRule>] = []
    @State private var suppressed: Set<String>
    @State private var auto: Bool
    @State private var query = ""
    @State private var selection: Set<UUID> = []
    @State private var editing: EnglishRule?
    @State private var help = false
    private let catalog: [EnglishRule]
    private let originalRules: [UUID: EnglishRule]
    @State private var didReset = false
    init(store: SettingsStore) {
        self.store = store
        let entries = store.rows("english_input_exceptions").map(EnglishRule.init)
        originalRules = Dictionary(uniqueKeysWithValues: entries.map { ($0.id,$0) })
        _rules = State(initialValue: entries)
        _suppressed = State(initialValue: Set(store.values["suppressed_english_preset_ids"] as? [String] ?? []))
        _auto = State(initialValue: store.bool("auto_update_english_presets"))
        catalog = (store.client.recommendedEnglish() as? [[String: Any]] ?? []).map(EnglishRule.init)
    }
    private func validate(_ proposed: [EnglishRule]) -> Bool {
        guard proposed.count <= 4096 else { return editorError("規則は4096件まで登録できます。") }
        var seen: Set<String> = []
        for r in proposed {
            if !r.valid { return editorError("「\(r.input)」の入力または優先表記が無効です。") }
            if !seen.insert(r.input).inserted { return editorError("入力「\(r.input)」が重複しています。") }
        }
        return true
    }
    private func recommended(reset: Bool, all: Bool = false) {
        if reset && !confirmChange(all ? "カスタム語を含めて英字表記辞書を初期化しますか？" : "推奨語彙を初期状態に戻しますか？", "初期化") { return }
        if all { rules = []; auto = true }
        if reset { rules.removeAll { !$0.origin.isEmpty }; suppressed = []; didReset = true }
        var used = Set(rules.map(\.input))
        for r in catalog where used.insert(r.input).inserted {
            rules.append(r); suppressed.remove(r.origin)
        }
    }
    private func importFile(replace: Bool) {
        guard let file = openFiles().first else { return }
        do {
            let data = try Data(contentsOf: file)
            guard data.count <= 2 * 1024 * 1024 else { editorError("ファイルが2 MiBを超えています。"); return }
            var lines: [[String]] = []
            if file.pathExtension.lowercased() == "json" {
                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["schema_version"] as? Int == 1,
                      let entries = root["rules"] as? [[String: Any]] else { editorError("未対応のJSON形式です。"); return }
                for e in entries {
                    guard let input = e["input"] as? String, let preferred = e["preferred"] as? String, let mode = e["mode"] as? String,
                          let enabled = e["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID() else { editorError("JSONに必須項目がありません。"); return }
                    lines.append([input,preferred,mode,String(enabled.boolValue)])
                }
            } else {
                guard var text = String(data: data, encoding: .utf8) else { editorError("UTF-8のTSVを選択してください。"); return }
                if text.first == "\u{feff}" { text.removeFirst() }
                var records = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
                guard records.first == "input\tpreferred\tmode\tenabled" else { editorError("TSVの見出しを確認してください。"); return }
                records.removeFirst(); lines = records.filter { !$0.isEmpty }.map { $0.components(separatedBy: "\t") }
            }
            var imported: [EnglishRule] = []
            for f in lines {
                guard f.count == 4, let enabled = Bool(f[3]) else { editorError("辞書ファイルの列または有効値が不正です。"); return }
                var r = EnglishRule(); r.input = f[0]; r.preferred = f[1]; r.mode = f[2]; r.enabled = enabled; imported.append(r)
            }
            guard validate(imported) else { return }
            if replace && !confirmChange("現在の規則を読み込んだ規則で置き換えますか？","置き換える") { return }
            var proposed = replace ? [] : rules
            for rule in imported {
                if let i = proposed.firstIndex(where: { $0.input == rule.input }) { proposed[i] = rule }
                else { proposed.append(rule) }
            }
            if validate(proposed) { rules = proposed; selection = [] }
        } catch { editorError(error.localizedDescription) }
    }
    private func export(_ json: Bool) {
        guard validate(rules) else { return }
        if json {
            let entries: [[String:Any]] = rules.map { ["input":$0.input,"preferred":$0.preferred,"mode":$0.mode,"enabled":$0.enabled] }
            do {
                let data = try JSONSerialization.data(withJSONObject: ["schema_version":1,"rules":entries], options: [.prettyPrinted,.sortedKeys])
                writeDocument(String(decoding: data, as: UTF8.self), as: "英字表記辞書.json")
            } catch { editorError(error.localizedDescription) }
        } else { writeDocument("input\tpreferred\tmode\tenabled\n" + rules.map { $0.fields.joined(separator: "\t") + "\n" }.joined(), as: "英字表記辞書.tsv") }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("英字表記辞書").font(.title2.bold()); Spacer(); Button("使い方…") { help = true } }
            TextField("入力・優先表記を検索", text: $query)
            Toggle("推奨語彙をバージョン更新時に自動更新する", isOn: $auto)
            Table(rules.filter { query.isEmpty || ($0.input + " " + $0.preferred).localizedCaseInsensitiveContains(query) }, selection: $selection, sortOrder: $sort) {
                TableColumn("入力", value: \.input); TableColumn("優先表記", value: \.preferred)
                TableColumn("動作", value: \.behaviorLabel)
                TableColumn("有効", value: \.enabledLabel)
                TableColumn("管理区分", value: \.originLabel)
            }.onChange(of: sort) { order in rules.sort(using: order) }
            HStack {
                Button("追加…") { editing = EnglishRule() }
                Button("編集…") { editing = rules.first { selection.contains($0.id) } }.disabled(selection.count != 1)
                Button("削除") { rules.removeAll { selection.contains($0.id) }; selection = [] }.disabled(selection.isEmpty)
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
                let original = store.rows("english_input_exceptions").map(EnglishRule.init)
                let originalSuppressed = Set(store.values["suppressed_english_preset_ids"] as? [String] ?? [])
                if original.map({ $0.fields + [$0.origin] }) == rules.map({ $0.fields + [$0.origin] }) && originalSuppressed == suppressed {
                    store.set("auto_update_english_presets", auto)
                    return true
                }
                guard validate(rules) else { return false }
                let kept = Set(rules.map(\.origin)), inputs = Set(rules.map(\.input)), official = Set(catalog.map(\.origin))
                for old in originalRules.values where !didReset {
                    if !old.origin.isEmpty && !kept.contains(old.origin) { suppressed.insert(old.origin) }
                    if old.origin.isEmpty && official.contains(old.input) && !inputs.contains(old.input) { suppressed.insert(old.input) }
                }
                suppressed.subtract(kept)
                store.set("auto_update_english_presets", auto)
                store.set("suppressed_english_preset_ids", suppressed.sorted()); store.set("english_input_exceptions", rules.map(\.proto))
                return true
            }
        }.sheet(item: $editing) { row in EnglishEdit(row: row) { edited in
            var rule = edited
            if let i = rules.firstIndex(where: { $0.id == edited.id }) {
                if let original = originalRules[edited.id], !original.origin.isEmpty,
                   original.fields == edited.fields || catalog.contains(where: { $0.origin == original.origin && $0.fields == edited.fields }) {
                    rule.origin = original.origin
                } else if rules[i].fields != edited.fields { rule.origin = "" }
                rules[i] = rule
            } else { rules.append(rule) }
            selection = [rule.id]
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
            EditorFooter { guard row.valid else { return editorError("入力は小文字の英字2〜64文字、優先表記は空白のない半角ASCII 1〜128文字です。") }; save(row); return true }
        }.padding(18).frame(width: 360)
    }
}
