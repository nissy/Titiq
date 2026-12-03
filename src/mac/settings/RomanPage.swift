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
private func romanContents(_ id: String, _ store: SettingsStore, _ personal: [[String: Any]]) -> String {
    if id == "custom", !store.string("custom_roman_table").isEmpty { return store.table("custom_roman_table") }
    if id.hasPrefix("user:"), let row = personal.first(where: { $0["id"] as? String == String(id.dropFirst(5)) }) {
        return decodeTable(row["table"] as? String ?? "")
    }
    return store.client.romanTable(["custom","default"].contains(id) ? "" : id)
}
func applyRomanPreset(_ id: String, _ store: SettingsStore) {
    store.set("custom_roman_table", id == "default" ? "" : encodeTable(romanContents(id, store, store.rows("user_roman_table_presets"))))
    store.set("roman_table_preset_id", ["custom","default"].contains(id) ? "" : id)
}

private func romanRows(_ text: String) -> [RuleRow] {
    splitRules(text).map { row in
        var row = row
        while row.cells.count < 4 { row.cells.append("") }
        return row
    }
}
private func romanDocument(_ rows: [RuleRow]) -> String {
    rows.map { row in
        var cells = row.cells
        while cells.count > 2 && cells.last == "" { cells.removeLast() }
        return cells.joined(separator: "\t") + "\n"
    }.joined()
}
struct RomanPage: View {
    @ObservedObject var store: SettingsStore
    @State private var preset: String
    @State private var personal: [[String: Any]]
    @State private var rows: [RuleRow]
    @State private var selection: Set<UUID> = []
    @State private var query = ""
    @State private var scope = 0
    @State private var editing: RuleRow?
    @State private var insertion = 0
    @State private var modified = false
    @State private var managing = false
    @State private var licenses = false
    init(store: SettingsStore) {
        self.store = store
        let local = store.rows("user_roman_table_presets"), id = romanSelection(store)
        _personal = State(initialValue: local); _preset = State(initialValue: id)
        _rows = State(initialValue: romanRows(romanContents(id, store, local)))
    }
    private var selectedIndex: Int? { rows.firstIndex { selection.contains($0.id) } }
    private var matches: [UUID] {
        guard !query.isEmpty else { return [] }
        return rows.filter { row in
            (scope != 2 && row.cells[0].localizedCaseInsensitiveContains(query)) ||
            (scope != 1 && row.cells[1].localizedCaseInsensitiveContains(query))
        }.map(\.id)
    }
    private func jump(_ step: Int, proxy: ScrollViewProxy) {
        let ids = matches
        guard !ids.isEmpty else { return }
        let current = ids.firstIndex { selection.contains($0) } ?? (step > 0 ? -1 : 0)
        let id = ids[(current + step + ids.count) % ids.count]
        selection = [id]; proxy.scrollTo(id, anchor: .center)
    }
    private func select(_ id: String) {
        guard id != preset || modified else { return }
        if id == "custom" { preset = id; modified = true; return }
        if modified && !confirmChange("編集したテーブルを切り替えますか？", "切り替える") { return }
        preset = id; rows = romanRows(romanContents(id, store, personal)); modified = false; selection = []
    }
    private func add(at index: Int) {
        guard rows.count < 10000 else { editorError("登録できる規則は10,000件までです。"); return }
        insertion = index; editing = RuleRow(cells: ["","","",""])
    }
    private func storePreset(overwrite: Bool) {
        let text = romanDocument(rows)
        guard checkPersonal(text, store) else { return }
        let existing = personal.firstIndex { "user:" + ($0["id"] as? String ?? "") == preset }
        var proposed = personal
        if overwrite, let i = existing {
            guard confirmChange("個人プリセットを上書きしますか？", "上書き") else { return }
            proposed[i]["table"] = encodeTable(text)
        } else {
            guard let name = requestText("個人プリセット名"), validName(name, personal) else { return }
            proposed.append(["name": name, "id": UUID().uuidString.lowercased(), "table": encodeTable(text)])
        }
        guard withinLimits(proposed) else { return }
        personal = proposed
        if !overwrite, let id = personal.last?["id"] as? String { preset = "user:" + id }
        modified = false
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ローマ字テーブル").font(.title2.bold())
            HStack {
                Picker("プリセット", selection: Binding(get: { preset }, set: select)) {
                    ForEach(options(personal), id: \.id) { Text($0.name).tag($0.id) }
                }.fixedSize()
                if modified { Text("編集中").foregroundStyle(.secondary) }
                Spacer()
                Button("出典とライセンス…") { licenses = true }
                Menu("個人プリセット") {
                    Button("名前を付けて保存…") { storePreset(overwrite: false) }
                    Button("上書き保存…") { storePreset(overwrite: true) }.disabled(!preset.hasPrefix("user:"))
                    Button("管理…") { managing = true }
                }.fixedSize()
            }
            ScrollViewReader { proxy in
                HStack {
                    TextField("入力・出力を検索", text: $query).onSubmit { jump(1, proxy: proxy) }
                    Picker("検索対象", selection: $scope) {
                        Text("入力と出力").tag(0); Text("入力のみ").tag(1); Text("出力のみ").tag(2)
                    }.labelsHidden().fixedSize()
                    Button("前へ") { jump(-1, proxy: proxy) }; Button("次へ") { jump(1, proxy: proxy) }
                    if !query.isEmpty { Text("\(matches.count)件").foregroundStyle(.secondary) }
                }
                RuleList(titles: ["入力","出力","次の入力","途中一致表示"], rows: rows, selection: $selection, display: {
                    [$0.cells[0],$0.cells[1],$0.cells[2],$0.cells[3].split(separator: " ").contains("DisplayAmbiguousResult") ? "オン" : "オフ"]
                }) { editing = $0 }
            }
            HStack {
                Menu("追加") {
                    Button("末尾に追加") { add(at: rows.count) }
                    Button("選択行の前に挿入") { add(at: selectedIndex ?? rows.count) }
                    Button("選択行の後に挿入") { add(at: selectedIndex.map { $0 + 1 } ?? rows.count) }
                }.fixedSize()
                Button("編集…") { if let i = selectedIndex { editing = rows[i] } }.disabled(selection.count != 1)
                Button("削除") { rows.removeAll { selection.contains($0.id) }; selection = []; modified = true }.disabled(selection.isEmpty)
                Spacer()
                Button("初期値に戻す") { select("default") }
                Button("読み込み…") {
                    guard let url = openFiles().first else { return }
                    do {
                        let text = try String(contentsOf: url, encoding: .utf8)
                        if let error = store.client.romanError(text, personal: false) { editorError(error); return }
                        rows = romanRows(text); preset = "custom"; modified = true; selection = []
                    } catch { editorError(error.localizedDescription) }
                }
                Button("書き出し…") { writeDocument(romanDocument(rows), as: "ローマ字テーブル.tsv") }
            }
            EditorFooter {
                let text = romanDocument(rows)
                if let error = store.client.romanError(text, personal: false) { return editorError(error) }
                if modified && store.client.romanConflicts(text) && !confirmChange("同じ入力に異なる規則があります。行順を保持して使いますか？", "使用する") { return false }
                store.set("user_roman_table_presets", personal)
                if modified {
                    store.set("custom_roman_table",encodeTable(text)); store.set("roman_table_preset_id","")
                } else if preset != romanSelection(store) || preset.hasPrefix("user:") { applyRomanPreset(preset,store) }
                return true
            }
        }.sheet(item: $editing) { row in
            RomanEdit(row: row) { updated in
                if let i = rows.firstIndex(where: { $0.id == updated.id }) { rows[i] = updated }
                else { rows.insert(updated, at: min(insertion, rows.count)) }
                modified = true; selection = [updated.id]
            }
        }.sheet(isPresented: $licenses) { PresetLicenses() }
        .sheet(isPresented: $managing) {
            PersonalPresets(rows: personal, store: store) { updated in
                personal = updated
                if preset.hasPrefix("user:"), !options(updated).contains(where: { $0.id == preset }) { preset = "custom"; modified = true }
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
                      !row.cells.contains(where: { $0.contains("\t") || $0.contains("\n") || $0.contains("\r") }) else { return editorError("入力と、出力または次の入力を指定してください。") }
                save(row); return true
            }
        }.padding(18).frame(width: 400)
    }
}

private func validName(_ name: String, _ rows: [[String: Any]]) -> Bool {
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf16.count <= 64,
          !rows.contains(where: { ($0["name"] as? String)?.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
        return editorError("重複しない64文字以内の名前を指定してください。")
    }
    return true
}
private func checkPersonal(_ text: String, _ store: SettingsStore) -> Bool {
    if text.utf8.count > 65536 { return editorError("プリセットは64 KB以内にしてください。") }
    if let error = store.client.romanError(text, personal: true) { return editorError(error) }
    return !store.client.romanConflicts(text) || confirmChange("同じ入力に異なる規則があります。保存しますか？","保存")
}
private func withinLimits(_ rows: [[String: Any]]) -> Bool {
    let bytes = rows.reduce(0) { $0 + (Data(base64Encoded: $1["table"] as? String ?? "")?.count ?? 0) }
    return (rows.count <= 16 && bytes <= 262144) || editorError("個人プリセットは16件、合計256 KBまで登録できます。")
}

private struct PersonalPresets: View {
    @State var rows: [[String: Any]]
    let store: SettingsStore
    let save: ([[String: Any]]) -> Void
    @State private var id: String?
    private var index: Int? { rows.firstIndex { $0["id"] as? String == id } }
    var body: some View {
        VStack(alignment: .leading) {
            Text("個人プリセットの管理").font(.title2.bold())
            List(selection: $id) {
                ForEach(rows.indices, id: \.self) { i in Text(rows[i]["name"] as? String ?? "").tag(rows[i]["id"] as? String ?? "") }
            }
            HStack {
                Button("読み込み…") {
                    guard let file = openFiles().first else { return }
                    do {
                        let text = try String(contentsOf: file, encoding: .utf8)
                        guard checkPersonal(text, store), let name = requestText("個人プリセット名",initial: file.deletingPathExtension().lastPathComponent), validName(name,rows) else { return }
                        let entry: [String: Any] = ["id":UUID().uuidString.lowercased(),"name":name,"table":encodeTable(text)]
                        if withinLimits(rows + [entry]) { rows.append(entry); id = entry["id"] as? String }
                    } catch { editorError(error.localizedDescription) }
                }
                Button("名前を変更…") {
                    if let i = index, let name = requestText("個人プリセット名",initial: rows[i]["name"] as? String ?? ""),
                       validName(name,rows.enumerated().filter { $0.offset != i }.map(\.element)) { rows[i]["name"] = name }
                }.disabled(index == nil)
                Button("書き出し…") {
                    if let i = index { writeDocument(decodeTable(rows[i]["table"] as? String ?? ""), as: (rows[i]["name"] as? String ?? "プリセット") + ".tsv") }
                }.disabled(index == nil)
                Button("削除…") { if let i = index, confirmChange("個人プリセットを削除しますか？","削除") { rows.remove(at: i); id = nil } }.disabled(index == nil)
            }
            EditorFooter { save(rows); return true }
        }.padding(18).frame(width: 500, height: 340)
    }
}

private struct PresetLicenses: View {
    @Environment(\.dismiss) private var dismiss
    private let notices = [
        ("Simplified-AZIK","simplified_azik.LICENSE","https://github.com/yuru7/Simplified-AZIK"),
        ("新月配列","shingetsu.LICENSE","https://github.com/nagamine-git/shingetsu-layout"),
        ("せおと配列 / せおと配列 Plus","seoto.LICENSE","https://github.com/koyasi777/seoto-romaji-table"),
        ("せおと配列 / せおと配列 Plus（Mozc由来の規則）","seoto.BSD-LICENSE","https://koyasi777.com/seoto/")
    ]
    @State private var index = 0
    var body: some View {
        let notice = notices[index]
        let file = Bundle.main.url(forResource: notice.1, withExtension: nil)
        let license = file.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        VStack(alignment: .leading, spacing: 12) {
            Text("出典とライセンス").font(.title2.bold())
            Picker("配列", selection: $index) {
                ForEach(notices.indices, id: \.self) { Text(notices[$0].0).tag($0) }
            }
            if let url = URL(string: notice.2) { Link(notice.2, destination: url) }
            ScrollView { Text(license ?? "ライセンスを読み込めませんでした。").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            HStack { Spacer(); Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 600, height: 400)
    }
}
