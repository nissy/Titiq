// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

func normalizedPresetName(_ text: String, rows: [[String: Any]]) throws -> String {
    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // QString compares NFC names with one-to-one case folding. A full-string
    // Foundation comparison would also equate "ß" with the two letters "ss".
    let proposed = name.precomposedStringWithCanonicalMapping.unicodeScalars
    func matches(_ row: [String: Any]) -> Bool {
        guard let old = row["name"] as? String else { return false }
        let existing = old.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping.unicodeScalars
        return existing.elementsEqual(proposed) { String($0).caseInsensitiveCompare(String($1)) == .orderedSame }
    }
    guard !name.isEmpty, name.utf16.count <= 64, !rows.contains(where: matches) else {
        throw EditorInputError("重複しない64文字以内の名前を指定してください。")
    }
    return name
}

private func requestPresetName(_ title: String, initial: String = "", rows: [[String: Any]]) -> String? {
    guard let text = requestText(title, initial: initial) else { return nil }
    do {
        return try normalizedPresetName(text, rows: rows)
    } catch {
        editorError(error.localizedDescription)
        return nil
    }
}
func checkPersonalPreset(_ text: String, _ store: SettingsStore) -> Bool {
    if let error = store.client.romanError(text, personal: true) { return editorError(error) }
    return !store.client.romanConflicts(text) || confirmChange("同じ入力に異なる規則があります。保存しますか？", "保存")
}
func withinPresetLimits(_ rows: [[String: Any]], adding: Bool = true) -> Bool {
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
        guard withinPresetLimits(rows + [entry]) else { return false }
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
                ForEach(library.rows.indices, id: \.self) { index in
                    let id = library.rows[index]["id"] as? String ?? ""
                    let name = library.rows[index]["name"] as? String ?? ""
                    Text("user:" + id == active ? name + "（使用中）" : name).tag(id)
                }
            }
            if let index = library.index {
                let row = library.rows[index]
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
                        guard checkPersonalPreset(text, store),
                              let name = requestPresetName("個人プリセット名", rows: library.rows) else { return }
                        _ = library.add(name: name, text: text)
                    } catch { editorError(error.localizedDescription) }
                }.disabled(!library.canAdd)
                Button("名前を変更…") {
                    guard let index = library.index else { return }
                    let initial = library.rows[index]["name"] as? String ?? ""
                    let others = library.rows.enumerated().filter { $0.offset != index }.map(\.element)
                    if let name = requestPresetName("個人プリセット名", initial: initial, rows: others) {
                        library.rows[index]["name"] = name
                    }
                }.disabled(library.index == nil)
                Button("書き出し…") {
                    guard let index = library.index else { return }
                    let filename = (library.rows[index]["name"] as? String ?? "プリセット") + ".txt"
                    guard let file = saveFile(filename, filters: [.roman, .all], fromHome: false) else { return }
                    do {
                        try exportPersonalPreset(library.rows[index], to: file)
                    } catch {
                        editorError(error.localizedDescription)
                    }
                }.disabled(library.index == nil)
                Button("削除…") {
                    if confirmChange("個人プリセットを削除しますか？", "削除") { library.removeSelected() }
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
