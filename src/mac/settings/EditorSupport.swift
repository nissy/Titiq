// Copyright 2026 Mozcot contributors.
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
            case .feedback: FeedbackPage(store: store)
            }
        }.padding(20).frame(minWidth: 740, idealWidth: 800, minHeight: 480, idealHeight: 520)
    }
}

struct EditorFooter: View {
    @Environment(\.dismiss) private var dismiss
    let save: () -> Bool
    var body: some View {
        Divider()
        HStack {
            Spacer()
            Button("キャンセル") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("決定") {
                NSApp.keyWindow?.makeFirstResponder(nil)
                DispatchQueue.main.async { if save() { dismiss() } }
            }.keyboardShortcut(.defaultAction)
        }
    }
}

@discardableResult func editorError(_ message: String) -> Bool {
    let dialog = NSAlert()
    dialog.messageText = message
    dialog.addButton(withTitle: "閉じる")
    if let window = NSApp.keyWindow { dialog.beginSheetModal(for: window) }
    else { DispatchQueue.main.async { dialog.runModal() } }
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

func openFiles(multiple: Bool = false) -> [URL] {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = multiple
    panel.canChooseDirectories = false
    return panel.runModal() == .OK ? panel.urls : []
}

func saveFile(_ name: String) -> URL? {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    return panel.runModal() == .OK ? panel.url : nil
}

func writeDocument(_ contents: String, as name: String) {
    guard let file = saveFile(name) else { return }
    do { try contents.write(to: file, atomically: true, encoding: .utf8) }
    catch { editorError(error.localizedDescription) }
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
    let id = UUID()
    var cells: [String]
}
func splitRules(_ text: String) -> [RuleRow] {
    text.components(separatedBy: "\n").compactMap { line in
        let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
        return RuleRow(cells: line.components(separatedBy: "\t"))
    }
}

struct RuleList: View {
    let titles: [String]
    let rows: [RuleRow]
    @Binding var selection: Set<UUID>
    let display: (RuleRow) -> [String]
    let edit: (RuleRow) -> Void
    private func columns(_ cells: [String]) -> some View {
        HStack {
            ForEach(titles.indices, id: \.self) { i in
                Text(cells.indices.contains(i) ? cells[i] : "").lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    var body: some View {
        columns(titles).font(.caption.weight(.semibold)).padding(.horizontal, 12)
        List(rows, selection: $selection) { row in
            columns(display(row)).tag(row.id).contentShape(Rectangle())
                .onTapGesture(count: 2) { selection = [row.id]; edit(row) }
        }.listStyle(.inset).border(Color(nsColor: .separatorColor))
    }
}
