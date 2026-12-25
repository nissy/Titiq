// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EditorSheet: View {
    let editor: Editor
    @ObservedObject var store: SettingsStore
    var body: some View {
        Group {
            switch editor {
            case .keys: KeymapPage(store: store)
            case .roman: RomanPage(store: store)
            case .english: EnglishPage(store: store)
            case .external: ExternalPage(store: store)
            }
        }.padding(20).frame(minWidth: 740, idealWidth: 800, minHeight: 480, idealHeight: 520)
    }
}

struct EditorFooter: View {
    @Environment(\.dismiss) private var dismiss
    @State private var place = WindowReader.Holder()
    var canSave = true
    var close: (() -> Void)?
    let save: () -> Bool
    private func finish() {
        if let close { close() } else { dismiss() }
    }
    var body: some View {
        Divider()
        HStack {
            Spacer()
            Button("キャンセル") { finish() }.keyboardShortcut(.cancelAction)
            Button("決定") {
                let window = place.view?.window
                guard finishInput(in: window) else { return }
                window?.makeFirstResponder(nil)
                DispatchQueue.main.async { if save() { finish() } }
            }.keyboardShortcut(.defaultAction).disabled(!canSave)
        }.background(WindowReader(holder: place))
    }
}

@discardableResult func editorError(_ message: String, in window: NSWindow? = NSApp.keyWindow,
                                    then: @escaping () -> Void = {}) -> Bool {
    let dialog = NSAlert()
    dialog.messageText = message
    dialog.addButton(withTitle: "閉じる")
    if let window {
        dialog.beginSheetModal(for: window) { _ in then() }
    } else {
        DispatchQueue.main.async {
            dialog.runModal()
            then()
        }
    }
    return false
}

func confirmChange(_ message: String, _ action: String) -> Bool {
    let dialog = NSAlert()
    dialog.messageText = message
    dialog.addButton(withTitle: "キャンセル")
    dialog.addButton(withTitle: action)
    return dialog.runModal() == .alertSecondButtonReturn
}

func requestText(_ title: String, initial: String = "") -> String? {
    let alert = NSAlert()
    alert.messageText = title
    let input = NSTextField(string: initial)
    input.frame.size = NSSize(width: 280, height: 24)
    alert.accessoryView = input
    alert.addButton(withTitle: "決定")
    alert.addButton(withTitle: "キャンセル")
    alert.window.initialFirstResponder = input
    return alert.runModal() == .alertFirstButtonReturn ? input.stringValue : nil
}

enum EditorFileFilter {
    case roman, tsv, json, all
    var title: String {
        switch self {
        case .roman: return "ローマ字テーブル (*.txt *.tsv)"
        case .tsv: return "TSV (*.tsv)"
        case .json: return "JSON (*.json)"
        case .all: return "すべてのファイル (*)"
        }
    }
    var types: [UTType] {
        switch self {
        case .roman: return [.plainText, .tabSeparatedText]
        case .tsv: return [.tabSeparatedText]
        case .json: return [.json]
        case .all: return []
        }
    }
}

private final class EditorFilterPicker: NSPopUpButton, NSOpenSavePanelDelegate {
    weak var panel: NSSavePanel?
    let filters: [EditorFileFilter]
    init(_ filters: [EditorFileFilter], panel: NSSavePanel) {
        self.filters = filters
        self.panel = panel
        super.init(frame: .zero, pullsDown: false)
        addItems(withTitles: filters.map(\.title))
        target = self
        action = #selector(selectFilter)
        sizeToFit()
        if filters.contains(.roman), panel is NSOpenPanel { panel.delegate = self }
        selectFilter()
    }
    required init?(coder: NSCoder) { nil }
    @objc private func selectFilter() {
        let filter = filters[indexOfSelectedItem]
        panel?.allowsOtherFileTypes = filter == .all
        panel?.allowedContentTypes = filter.types
        panel?.validateVisibleColumns()
    }
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        guard filters[indexOfSelectedItem] == .roman else { return true }
        if url.hasDirectoryPath || ["txt", "tsv"].contains(url.pathExtension.lowercased()) { return true }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
}

func configureEditorPanel(_ panel: NSSavePanel, filters: [EditorFileFilter], fromHome: Bool) {
    if fromHome { panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser }
    if !filters.isEmpty {
        panel.accessoryView = EditorFilterPicker(filters, panel: panel)
        (panel as? NSOpenPanel)?.isAccessoryViewDisclosed = true
    }
}

func openFiles(multiple: Bool = false, filters: [EditorFileFilter] = [], fromHome: Bool = true) -> [URL] {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = multiple
    panel.canChooseDirectories = false
    configureEditorPanel(panel, filters: filters, fromHome: fromHome)
    return panel.runModal() == .OK ? panel.urls : []
}

func saveFile(_ name: String, filters: [EditorFileFilter] = [], fromHome: Bool = true) -> URL? {
    let panel = NSSavePanel()
    panel.isExtensionHidden = false
    configureEditorPanel(panel, filters: filters, fromHome: fromHome)
    panel.nameFieldStringValue = name
    return panel.runModal() == .OK ? panel.url : nil
}

func writeDocument(_ contents: Data?, as name: String, chooseFile: (String) -> URL? = { saveFile($0) }) {
    guard let contents else {
        editorError("書き出すテーブルを読み込めませんでした。")
        return
    }
    guard let file = chooseFile(name) else { return }
    do { try contents.write(to: file, options: .atomic) } catch { editorError(error.localizedDescription) }
}

func copyText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

struct HelpPage: View {
    let topic: String
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0
    private static let topics = Bundle.main.url(forResource: "EditorHelp", withExtension: "plist")
        .flatMap { NSDictionary(contentsOf: $0) as? [String: [[String: String]]] } ?? [:]
    var body: some View {
        let sections = Self.topics[topic] ?? []
        VStack(alignment: .leading, spacing: 12) {
            if sections.indices.contains(page) {
                let item = sections[page]
                if sections.count > 1 {
                    Picker("項目", selection: $page) {
                        ForEach(sections.indices, id: \.self) { Text(sections[$0]["title"] ?? "").tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                } else { Text(item["title"] ?? "").font(.headline) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(item["text"] ?? "").textSelection(.enabled)
                        if let example = item["example"], !example.isEmpty {
                            Text(example).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            Button(topic == "english" ? "AI用プロンプトをコピー" : "例をコピー") { copyText(example) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack { Spacer(); Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 650, height: 430)
    }
}

struct RuleRow: Identifiable {
    let id: UUID
    var cells: [String]
    init(id: UUID = UUID(), cells: [String]) {
        self.id = id
        self.cells = cells
    }
    func hasSameCells(as other: RuleRow) -> Bool {
        cells.elementsEqual(other.cells) { $0.utf8.elementsEqual($1.utf8) }
    }
}

enum RuleInsertion {
    case end, before(UUID), after(UUID)

    func index<T>(in items: [T], id: (T) -> UUID?) -> Int {
        switch self {
        case .end: return items.endIndex
        case .before(let anchor): return items.firstIndex { id($0) == anchor } ?? items.endIndex
        case .after(let anchor): return items.firstIndex { id($0) == anchor }.map { $0 + 1 } ?? items.endIndex
        }
    }
}

// Keep the source lines alongside the editable rows. Comments and formatting
// survive changes to other rows, including duplicate rules and mixed endings.
struct RuleDocument {
    enum Format { case keymap, storedKeymap, roman }
    private struct Line {
        let body: String
        let ending: String
        let bytes: Data
        let row: RuleRow?
    }
    private let format: Format
    private let hasBOM: Bool
    private var lines: [Line]
    private let newline: String
    var rows: [RuleRow] { lines.compactMap(\.row) }
    let hiddenBindings: Int

    init(_ text: String, format: Format, rowIDs: [UUID] = []) {
        self.init(data: Data(text.utf8), format: format, rowIDs: rowIDs)
    }

    init(data: Data, format: Format, rowIDs: [UUID] = [],
         hideBinding: ([String]) -> Bool = { _ in false }) {
        self.format = format
        let bom: [UInt8] = [0xef, 0xbb, 0xbf]
        hasBOM = data.starts(with: bom)
        let contents = data.dropFirst(hasBOM ? bom.count : 0)
        var parts = contents.split(separator: 10, omittingEmptySubsequences: false)
        let header = Data("status\tkey\tcommand".utf8)
        if format != .roman && parts.first != header && parts.first != header + [13] {
            parts.insert(header, at: 0)
        }
        var ids = rowIDs.makeIterator()
        var hidden = 0
        lines = parts.enumerated().map { index, part in
            let hasCarriageReturn = part.last == 13
            let ending = (hasCarriageReturn ? "\r" : "") + (index < parts.count - 1 ? "\n" : "")
            let bytes = hasCarriageReturn ? part.dropLast() : part
            guard let body = decodeTableBytes(bytes) else {
                if format == .storedKeymap, bytes.first != 35,
                   bytes.split(separator: 9, omittingEmptySubsequences: false).count == 3 {
                    hidden += 1
                }
                return Line(body: "", ending: ending, bytes: bytes, row: nil)
            }
            var cells = body.components(separatedBy: "\t")
            let hashInput = format == .roman && (2...4).contains(cells.count)
            let skipped = body.isEmpty || (body.hasPrefix("#") && !hashInput) ||
                (format != .roman && index == 0)
            if format == .roman {
                while cells.count < 4 { cells.append("") }
            }
            let opaque = !skipped && format == .storedKeymap && cells.count == 3 && hideBinding(cells)
            if opaque { hidden += 1 }
            let editable = !skipped && !opaque && (format != .storedKeymap || cells.count == 3)
            let row = editable ? RuleRow(id: ids.next() ?? UUID(), cells: cells) : nil
            return Line(body: body, ending: ending, bytes: bytes, row: row)
        }
        if lines.last?.bytes.isEmpty == true && lines.last?.ending == "" { lines.removeLast() }
        newline = lines.first.flatMap { $0.ending.utf8.last == 10 ? $0.ending : nil } ?? "\n"
        hiddenBindings = hidden
    }

    private func sameRule(_ original: RuleRow, _ edited: RuleRow) -> Bool {
        if original.hasSameCells(as: edited) { return true }
        guard format == .roman, original.cells.count == 4, edited.cells.count == 4,
              original.cells.prefix(3).elementsEqual(edited.cells.prefix(3), by: { $0.utf8.elementsEqual($1.utf8) })
        else { return false }
        // The composer treats the last column as a set of space-separated flags.
        return Set(original.cells[3].split(separator: " ")) == Set(edited.cells[3].split(separator: " "))
    }

    mutating func insert(_ row: RuleRow, into edited: inout [RuleRow], at position: RuleInsertion) {
        let line = Line(body: "", ending: newline, bytes: Data(), row: RuleRow(id: row.id, cells: []))
        lines.insert(line, at: position.index(in: lines) { $0.row?.id })
        edited.insert(row, at: position.index(in: edited) { $0.id })
    }

    func render(_ edited: [RuleRow]) -> String {
        tableText(repairingUTF8: renderData(edited))
    }

    func renderData(_ edited: [RuleRow]) -> Data {
        let byID = Dictionary(uniqueKeysWithValues: edited.map { ($0.id, $0) })
        var result = hasBOM ? Data([0xef, 0xbb, 0xbf]) : Data()
        var needsSeparator = false
        for line in lines {
            var bytes = line.bytes
            if let original = line.row {
                guard let row = byID[original.id] else { continue }
                if !sameRule(original, row) {
                    var cells = row.cells
                    if format == .roman {
                        let count = max(2, line.body.components(separatedBy: "\t").count)
                        while cells.count > count && cells.last == "" { cells.removeLast() }
                    }
                    bytes = Data(cells.joined(separator: "\t").utf8)
                }
            }
            if needsSeparator { result += Data((result.last == 13 ? "\n" : newline).utf8) }
            result += bytes
            result += Data(line.ending.utf8)
            needsSeparator = line.ending.utf8.last != 10
        }
        return result
    }
}

func visibleSelection<Row: Identifiable>(_ selection: Set<Row.ID>, in rows: [Row]) -> Set<Row.ID> {
    selection.intersection(rows.lazy.map(\.id))
}

struct RuleList: View {
    let titles: [String]
    let rows: [RuleRow]
    @Binding var selection: Set<UUID>
    let display: (RuleRow) -> [String]
    var highlighted: UUID?
    var sort: ((Int) -> Void)?
    var insert: ((RuleInsertion) -> Void)?
    var canInsert = true
    var remove: ((Set<UUID>) -> Void)?
    let edit: (RuleRow) -> Void
    private func columns(_ cells: [String]) -> some View {
        HStack {
            ForEach(titles.indices, id: \.self) { index in
                Text(cells.indices.contains(index) ? cells[index] : "").lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    var body: some View {
        HStack {
            ForEach(titles.indices, id: \.self) { index in
                if let sort {
                    Button(titles[index]) { sort(index) }.buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(titles[index]).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.font(.caption.weight(.semibold)).padding(.horizontal, 12)
        List(rows, selection: $selection) { row in
            let item = columns(display(row))
                .overlay {
                    if highlighted == row.id {
                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
                    }
                }
                .tag(row.id).contentShape(Rectangle())
                .onTapGesture(count: 2) { selection = [row.id]; edit(row) }
            if let remove {
                item.contextMenu {
                    let ids = selection.contains(row.id) ? selection : [row.id]
                    if let insert {
                        if ids.count == 1 { Button("編集…") { selection = ids; edit(row) } }
                        Button("末尾に追加…") { selection = ids; insert(.end) }.disabled(!canInsert)
                        Button("この行の前に挿入…") { selection = ids; insert(.before(row.id)) }.disabled(!canInsert)
                        Button("この行の後に挿入…") { selection = ids; insert(.after(row.id)) }.disabled(!canInsert)
                    }
                    Button("選択中の\(ids.count)件を削除") { remove(ids) }
                }
            } else { item }
        }.listStyle(.inset).border(Color(nsColor: .separatorColor))
    }
}
