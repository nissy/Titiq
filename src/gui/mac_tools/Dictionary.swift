// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import ToolUI
import LexiconUI

private enum Sheet: Identifiable {
    case entry(Word), importFile(URL, Bool)
    var id: String {
        switch self {
        case .entry(let entry): return "entry-\(entry.id)"
        case .importFile(let url, _): return url.path
        }
    }
}

@MainActor private func prompt(_ title: String, initial: String = "") -> String? {
    let alert = NSAlert()
    alert.messageText = title
    let input = NSTextField(string: initial)
    input.frame.size = CGSize(width: 300, height: 24)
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

private struct FindCell: Equatable {
    let row: Int
    let column: Int
}

@MainActor private final class DictionaryFindPanel: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 405, height: 94),
                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    let input = NSTextField()
    private let upButton = NSButton()
    private let downButton = NSButton()
    private var onClose: (() -> Void)?
    private var onFind: (String, Bool) -> Void = { _, _ in }

    override init() {
        super.init()
        panel.title = "Mozcot 辞書検索"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        input.delegate = self
        input.setAccessibilityLabel("よみ・単語")
        upButton.title = "上に検索"
        downButton.title = "下に検索"
        upButton.target = self
        downButton.target = self
        upButton.action = #selector(find(_:))
        downButton.action = #selector(find(_:))
        downButton.keyEquivalent = "\r"
        let cancel = NSButton(title: "キャンセル", target: panel, action: #selector(NSWindow.performClose(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let field = NSStackView(views: [NSTextField(labelWithString: "よみ・単語"), input])
        let buttons = NSStackView(views: [upButton, downButton, cancel])
        let layout = NSStackView(views: [field, buttons])
        layout.orientation = .vertical
        layout.alignment = .trailing
        layout.spacing = 12
        layout.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.contentView = content
        content.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            layout.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            field.widthAnchor.constraint(equalTo: layout.widthAnchor)
        ])
    }

    func show(for parent: NSWindow?, onClose: @escaping () -> Void, onFind: @escaping (String, Bool) -> Void) {
        self.onFind = onFind
        self.onClose = onClose
        downButton.keyEquivalent = "\r"
        upButton.keyEquivalent = ""
        if panel.parent == nil { parent?.addChildWindow(panel, ordered: .above) }
        if !panel.isVisible { panel.center() }
        updateButtons()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
        input.selectText(nil)
    }
    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
        onFind = { _, _ in }
    }
    func controlTextDidChange(_ notification: Notification) { updateButtons() }
    private func updateButtons() {
        upButton.isEnabled = !input.stringValue.isEmpty
        downButton.isEnabled = upButton.isEnabled
    }
    @objc private func find(_ sender: NSButton) {
        downButton.keyEquivalent = sender === downButton ? "\r" : ""
        upButton.keyEquivalent = sender === upButton ? "\r" : ""
        onFind(input.stringValue, sender === downButton)
    }
    func showMiss(_ query: String) {
        let alert = NSAlert()
        alert.messageText = "\(query) は見つかりませんでした。"
        alert.beginSheetModal(for: panel)
    }
}

private struct DictionaryView: View {
    @StateObject private var model = Lexicon(showWords: true)
    @State private var selection: Set<Int> = []
    @State private var sort: [KeyPathComparator<Word>] = []
    @State private var findPanel: DictionaryFindPanel?
    @State private var lastMatch: FindCell?
    @State private var highlighted: FindCell?
    @State private var currentColumn = 0
    @State private var sheet: Sheet?
    var current: DictionaryItem? { model.dictionaries.first { $0.id == model.selected } }
    var selectedEntry: Word? {
        guard selection.count == 1, let index = selection.first, model.words.indices.contains(index) else { return nil }
        return model.words[index]
    }
    var orderedWords: [Word] { sort.isEmpty ? model.words : model.words.sorted(using: sort) }
    private func addDictionary() {
        if let name = prompt("新しい辞書の名前"), model.finish(model.bridge.create(name)) {
            model.selected = model.dictionaries.last?.id
        }
    }
    private func renameDictionary() {
        if let dictionary = current, let name = prompt("辞書の名前を変更", initial: dictionary.name) {
            model.finish(model.bridge.rename(dictionary.id, name: name))
        }
    }
    private func deleteDictionary() {
        if let dictionary = current, confirm("「\(dictionary.name)」と登録単語を削除しますか？") {
            model.finish(model.bridge.removeDictionary(dictionary.id))
        }
    }
    private func beginImport(_ create: Bool) {
        let panel = NSOpenPanel()
        if panel.runModal() == .OK, let url = panel.url { sheet = .importFile(url, create) }
    }
    private func export() {
        guard let dictionary = current else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = dictionary.name + ".txt"
        if panel.runModal() == .OK, let url = panel.url {
            model.message = model.bridge.exportDictionary(dictionary.id, file: url) ?? "書き出しました。"
        }
    }
    private func remove() {
        if let id = model.selected, !selection.isEmpty, confirm("選択した \(selection.count) 件の単語を削除しますか？") {
            if model.finish(model.bridge.removeEntries(id, indices: IndexSet(selection))) { selection.removeAll() }
        }
    }
    private func showFind() {
        let finder = findPanel ?? DictionaryFindPanel()
        findPanel = finder
        if !finder.panel.isVisible { lastMatch = nil }
        finder.show(for: NSApp.mainWindow, onClose: {
            lastMatch = nil
            highlighted = nil
        }, onFind: { query, forward in
            let rows = orderedWords
            let startRow = rows.firstIndex { selection.contains($0.id) } ?? 0
            let step = forward ? 1 : -1
            var position = startRow * 2 + currentColumn
            while position >= 0 && position < rows.count * 2 {
                let row = rows[position / 2]
                let column = position % 2
                let cell = FindCell(row: row.id, column: column)
                let value = column == 0 ? row.reading : row.word
                if cell != lastMatch && value.range(of: query, options: .caseInsensitive) != nil {
                    lastMatch = cell
                    highlighted = cell
                    currentColumn = column
                    selection = [row.id]
                    return
                }
                position += step
            }
            lastMatch = nil
            findPanel?.showMiss(query)
        })
    }
    private func wordCell(_ text: String, row: Int, column: Int) -> some View {
        let isMatch = highlighted == FindCell(row: row, column: column)
        return Text(text)
            .foregroundStyle(isMatch ? Color.black : .primary)
            .background(isMatch ? Color.yellow : .clear)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { currentColumn = min(column, 1) })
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
        Button("単語を編集…") { if let entry = selectedEntry { sheet = .entry(entry) } }.disabled(selectedEntry == nil)
        Menu("別の辞書へ移動") {
            ForEach(model.dictionaries.filter { $0.id != model.selected }) { target in
                Button(target.name) {
                    if let id = model.selected,
                       model.finish(model.bridge.moveEntries(id, indices: IndexSet(selection), to: target.id)) {
                        selection = []
                    }
                }
            }
        }.disabled(selection.isEmpty || model.dictionaries.count < 2)
        Menu("品詞を変更") {
            ForEach(model.parts, id: \.self) { pos in Button(pos) {
                if let id = model.selected {
                    model.finish(model.bridge.updateEntries(id, indices: IndexSet(selection), pos: pos, comment: nil))
                }
            }}
        }.disabled(selection.isEmpty)
        Button("コメントを編集…") {
            if let id = model.selected, let comment = prompt("選択した単語のコメント", initial: selectedEntry?.comment ?? "") {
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
                Button("編集…") { if let entry = selectedEntry { sheet = .entry(entry) } }.disabled(selectedEntry == nil)
                Menu("選択した単語") { entryMenu }.fixedSize().disabled(selection.isEmpty)
                Spacer()
                Button("外部辞書の設定…") {
                    siblingTool("ConfigDialog", urls: [URL(string: "mozcot-settings://external-dictionary")!]) {
                        if let error = $0 { model.message = error.localizedDescription }
                    }
                }
            }.padding(12)
            Divider()
            HSplitView {
                List(model.dictionaries, selection: $model.selected) { dictionary in
                    Text(dictionary.name).tag(dictionary.id)
                }
                .contextMenu { dictionariesMenu }.frame(minWidth: 140, idealWidth: 180, maxWidth: 280)
                ScrollViewReader { proxy in
                    Table(orderedWords, selection: $selection, sortOrder: $sort) {
                        TableColumn("よみ", value: \.reading) { wordCell($0.reading, row: $0.id, column: 0) }
                        TableColumn("単語", value: \.word) { wordCell($0.word, row: $0.id, column: 1) }
                        TableColumn("品詞", value: \.pos) { wordCell($0.pos, row: $0.id, column: 2) }
                        TableColumn("コメント", value: \.comment) { wordCell($0.comment, row: $0.id, column: 3) }
                    }.contextMenu { entryMenu }.onDeleteCommand(perform: remove)
                    .onChange(of: selection) { selected in
                        if let row = selected.first { proxy.scrollTo(row) }
                    }
                }.frame(minWidth: 370)
            }
            Divider()
            HStack {
                Text(model.message ?? "\(model.words.count) 件の単語").textSelection(.enabled)
                if model.dictionaries.isEmpty { Button("再読み込み") { model.open() } }
                Spacer()
                Button("検索", action: showFind).keyboardShortcut("f")
            }.font(.callout).padding(8)
        }.frame(minWidth: 650, minHeight: 320)
        .onChange(of: model.selected) { _ in selection = []; lastMatch = nil; highlighted = nil; currentColumn = 0 }
        .onDisappear { findPanel?.panel.close(); findPanel = nil }
        .sheet(item: $sheet) { item in
            switch item {
            case .entry(let entry): EditWord(model: model, entry: entry)
            case .importFile(let url, let create): ImportWords(model: model, url: url, create: create)
            }
        }
    }
}

private struct EditWord: View {
    @ObservedObject var model: Lexicon
    @State var entry: Word
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(entry.id < 0 ? "単語を追加" : "単語を編集").font(.headline)
            Form { WordFields($entry, parts: model.parts) }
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
        VStack(alignment: .leading, spacing: 14) {
            Text("辞書の読み込み").font(.headline)
            Text(url.path).foregroundStyle(.secondary).textSelection(.enabled)
            Form {
                if create { TextField("新しい辞書名", text: $name) }
                Picker("辞書形式", selection: $format) {
                    Text("自動判別").tag(0); Text("Mozc／Google").tag(1); Text("ことえり").tag(4)
                    Text("ATOK").tag(3); Text("Microsoft IME").tag(2); Text("Gboard").tag(5)
                }
                Picker("文字コード", selection: $encoding) {
                    Text("自動判別").tag(0); Text("Unicode（UTF-16）").tag(2); Text("Shift JIS").tag(3); Text("UTF-8").tag(1)
                }
            }
            if let message = model.message { Text(message).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("読み込む") {
                    let destination = create ? 0 : model.selected ?? 0
                    let error = model.bridge.importFile(url, dictionary: destination, newName: name,
                                                        format: format, encoding: encoding)
                    if model.finish(error) {
                        if create { model.selected = model.dictionaries.last?.id }; dismiss()
                    }
                }.disabled(create && name.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 460).onAppear { name = url.deletingPathExtension().lastPathComponent }
    }
}
@main enum DictionaryTool {
    @MainActor static func main() {
        runTool("Mozcot 辞書ツール", size: CGSize(width: 860, height: 520)) { DictionaryView() }
    }
}
