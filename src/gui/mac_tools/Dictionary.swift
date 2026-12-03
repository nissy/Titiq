// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import ToolUI
import LexiconUI

private enum Sheet: Identifiable {
    case entry(Word), importFile(URL, Bool)
    var id: String {
        switch self { case .entry(let entry): return "entry-\(entry.id)"; case .importFile(let url, _): return url.path }
    }
}

@MainActor private func prompt(_ title: String, initial: String = "") -> String? {
    let alert = NSAlert()
    alert.messageText = title
    let input = NSTextField(string: initial)
    input.frame.size = CGSize(width: 300,height: 24)
    alert.accessoryView = input
    alert.addButton(withTitle: "決定"); alert.addButton(withTitle: "キャンセル")
    alert.window.initialFirstResponder = input
    return alert.runModal() == .alertFirstButtonReturn ? input.stringValue : nil
}
@MainActor private func confirm(_ title: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.addButton(withTitle: "キャンセル")
    alert.addButton(withTitle: "削除")
    return alert.runModal() == .alertSecondButtonReturn
}

private struct DictionaryView: View {
    @StateObject private var model = Lexicon(showWords: true)
    @State private var selection: Set<Int> = []
    @State private var sort: [KeyPathComparator<Word>] = []
    @State private var query = ""
    @State private var sheet: Sheet?
    @FocusState private var searching: Bool
    var current: DictionaryItem? { model.dictionaries.first { $0.id == model.selected } }
    var selectedEntry: Word? {
        guard selection.count == 1, let index = selection.first, model.words.indices.contains(index) else { return nil }
        return model.words[index]
    }
    var visible: [Word] {
        let filtered = query.isEmpty ? model.words : model.words.filter {
            $0.reading.localizedCaseInsensitiveContains(query) || $0.word.localizedCaseInsensitiveContains(query)
        }
        return sort.isEmpty ? filtered : filtered.sorted(using: sort)
    }
    private func addDictionary() {
        if let name = prompt("新しい辞書の名前"), model.finish(model.bridge.create(name)) {
            model.selected = model.dictionaries.last?.id
        }
    }
    private func renameDictionary() {
        if let d = current, let name = prompt("辞書の名前を変更",initial: d.name) {
            model.finish(model.bridge.rename(d.id,name: name))
        }
    }
    private func deleteDictionary() {
        if let d = current, confirm("「\(d.name)」と登録単語を削除しますか？") {
            model.finish(model.bridge.removeDictionary(d.id))
        }
    }
    private func beginImport(_ create: Bool) {
        let panel = NSOpenPanel()
        if panel.runModal() == .OK, let url = panel.url { sheet = .importFile(url,create) }
    }
    private func export() {
        guard let d = current else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = d.name + ".txt"
        if panel.runModal() == .OK, let url = panel.url { model.message = model.bridge.exportDictionary(d.id,file: url) ?? "書き出しました。" }
    }
    private func remove() {
        if let id = model.selected, !selection.isEmpty, confirm("選択した \(selection.count) 件の単語を削除しますか？") {
            if model.finish(model.bridge.removeEntries(id,indices: IndexSet(selection))) { selection.removeAll() }
        }
    }
    private func advance(_ direction: Int, rows: [Word], proxy: ScrollViewProxy) {
        guard !rows.isEmpty else { return }
        let position = rows.firstIndex { selection.contains($0.id) } ?? (direction > 0 ? -1 : 0)
        let id = rows[(position + direction + rows.count) % rows.count].id
        selection = [id]; proxy.scrollTo(id)
    }
    @ViewBuilder private var dictionariesMenu: some View {
        Button("新しい辞書…", action: addDictionary)
        Button("名前を変更…", action: renameDictionary).disabled(current == nil)
        Button("辞書を削除…", action: deleteDictionary).disabled(current == nil)
        Divider()
        Button("新しい辞書として読み込む…") { beginImport(true) }
        Button("選択した辞書に読み込む…") { beginImport(false) }.disabled(current == nil)
        Button("選択した辞書を書き出す…", action: export).disabled(current == nil)
    }
    @ViewBuilder private var entryMenu: some View {
        Button("単語を追加…") { sheet = .entry(Word()) }.disabled(current == nil)
        Button("単語を編集…") { if let e = selectedEntry { sheet = .entry(e) } }.disabled(selectedEntry == nil)
        Menu("別の辞書へ移動") {
            ForEach(model.dictionaries.filter { $0.id != model.selected }) { target in
                Button(target.name) {
                    if let id = model.selected, model.finish(model.bridge.moveEntries(id, indices: IndexSet(selection), to: target.id)) { selection = [] }
                }
            }
        }.disabled(selection.isEmpty || model.dictionaries.count < 2)
        Menu("品詞を変更") {
            ForEach(model.parts,id: \.self) { pos in Button(pos) {
                if let id = model.selected { model.finish(model.bridge.updateEntries(id, indices: IndexSet(selection), pos: pos, comment: nil)) }
            }}
        }.disabled(selection.isEmpty)
        Button("コメントを編集…") {
            if let id = model.selected, let comment = prompt("選択した単語のコメント",initial: selectedEntry?.comment ?? "") {
                model.finish(model.bridge.updateEntries(id, indices: IndexSet(selection), pos: nil, comment: comment))
            }
        }.disabled(selection.isEmpty)
        Divider()
        Button("単語を削除…", action: remove).disabled(selection.isEmpty)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu("辞書") { dictionariesMenu }.fixedSize()
                Button("単語を追加…") { sheet = .entry(Word()) }.disabled(current == nil)
                Button("編集…") { if let e = selectedEntry { sheet = .entry(e) } }.disabled(selectedEntry == nil)
                Menu("選択した単語") { entryMenu }.fixedSize().disabled(selection.isEmpty)
                Spacer()
                Button("外部辞書の設定…") {
                    siblingTool("ConfigDialog",urls: [URL(string:"mozcot-settings://external-dictionary")!]) {
                        if let error = $0 { model.message = error.localizedDescription }
                    }
                }
            }.padding(12)
            Divider()
            HSplitView {
                List(model.dictionaries,selection: $model.selected) { d in Text(d.name).tag(d.id) }
                    .contextMenu { dictionariesMenu }.frame(minWidth: 140,idealWidth: 180,maxWidth: 280)
                ScrollViewReader { proxy in
                    let rows = visible
                    VStack(spacing: 8) {
                        HStack {
                            TextField("読み・単語を検索", text: $query).focused($searching)
                                .onSubmit { advance(1,rows: rows,proxy: proxy) }
                            Button("前へ") { advance(-1,rows: rows,proxy: proxy) }.disabled(rows.isEmpty)
                            Button("次へ") { advance(1,rows: rows,proxy: proxy) }.disabled(rows.isEmpty)
                        }.padding([.horizontal,.top],8)
                        Table(rows,selection: $selection,sortOrder: $sort) {
                            TableColumn("よみ",value: \.reading); TableColumn("単語",value: \.word)
                            TableColumn("品詞",value: \.pos); TableColumn("コメント",value: \.comment)
                        }.contextMenu { entryMenu }.onDeleteCommand(perform: remove)
                    }.onChange(of: query) { _ in selection = [] }
                }.frame(minWidth: 370)
            }
            Divider()
            HStack {
                Text(model.message ?? "\(model.words.count) 件の単語").textSelection(.enabled)
                if model.dictionaries.isEmpty { Button("再読み込み") { model.open() } }
                Spacer()
                Button("検索") { searching = true }.keyboardShortcut("f")
            }.font(.callout).padding(8)
        }.frame(minWidth: 650,minHeight: 320)
        .onChange(of: model.selected) { _ in selection = []; query = "" }
        .sheet(item: $sheet) { item in
            switch item {
            case .entry(let entry): EditWord(model: model,entry: entry)
            case .importFile(let url,let create): ImportWords(model: model,url: url,create: create)
            }
        }
    }
}

private struct EditWord: View {
    @ObservedObject var model: Lexicon
    @State var entry: Word
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading,spacing: 14) {
            Text(entry.id < 0 ? "単語を追加" : "単語を編集").font(.headline)
            Form { WordFields($entry,parts: model.parts) }
            if let message = model.message { Text(message).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { if model.save(entry) { dismiss() } }.keyboardShortcut(.defaultAction)
                    .disabled(entry.reading.isEmpty || entry.word.isEmpty)
            }
        }.padding(18).frame(width: 440)
    }
}
private struct ImportWords: View {
    @ObservedObject var model: Lexicon
    let url: URL, create: Bool
    @State var name = ""
    @State var format = 0
    @State var encoding = 0
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading,spacing: 14) {
            Text("辞書の読み込み").font(.headline)
            Text(url.path).foregroundStyle(.secondary).textSelection(.enabled)
            Form {
                if create { TextField("新しい辞書名", text: $name) }
                Picker("辞書形式",selection: $format) {
                    Text("自動判別").tag(0); Text("Mozc／Google").tag(1); Text("ことえり").tag(4)
                    Text("ATOK").tag(3); Text("Microsoft IME").tag(2); Text("Gboard").tag(5)
                }
                Picker("文字コード",selection: $encoding) {
                    Text("自動判別").tag(0); Text("Unicode（UTF-16）").tag(2); Text("Shift JIS").tag(3); Text("UTF-8").tag(1)
                }
            }
            if let message = model.message { Text(message).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("読み込む") {
                    if model.finish(model.bridge.importFile(url,dictionary: create ? 0 : model.selected ?? 0,newName: name,format: format,encoding: encoding)) {
                        if create { model.selected = model.dictionaries.last?.id }; dismiss()
                    }
                }.disabled(create && name.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 460).onAppear { name = url.deletingPathExtension().lastPathComponent }
    }
}
@main enum DictionaryTool {
    @MainActor static func main() { runTool("Mozcot 辞書ツール",size: CGSize(width: 860,height: 520)) { DictionaryView() } }
}
