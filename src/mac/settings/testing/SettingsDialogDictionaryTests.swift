// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

private struct InactiveDictionary: View {
    @ObservedObject var store: SettingsStore
    @State private var editor: Editor?

    var body: some View {
        VStack {
            SettingsView(store: store) {}.dictionary(openEditor: { editor = $0 })
        }
        .sheet(item: $editor) { EditorSheet(editor: $0, store: store) }
    }
}

extension SettingsDialogParityTest {
    private func assertGeneralCategory(_ config: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(MKQtHasField(config, "settings_dialog_category"), file: file, line: line)
        XCTAssertEqual(MKDialogSettingsCategory(config), Category.general.rawValue, file: file, line: line)
    }

    private func doubleClickTextCell(_ table: NSTableView, row: Int, title: String,
                                     in dialog: DialogControls) throws -> NSTextView {
        let column = try XCTUnwrap(table.tableColumns.firstIndex { $0.title == title })
        table.scrollRowToVisible(row)
        dialog.settle()
        let field = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)
        let window = dialog.active
        let frame = table.frameOfCell(atColumn: column, row: row)
        let point = table.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        for count in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                NSApp.postEvent(event, atStart: false)
            }
            let until = Date(timeIntervalSinceNow: 0.12)
            while let event = NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
                if Date() >= until { break }
            }
        }
        XCTAssertNil(window.attachedSheet)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView,
                                   "Expected the \(title) cell's own field editor")
        XCTAssertTrue(window.firstResponder === editor)
        return editor
    }

    private func pressEditingKey(_ code: UInt16, _ characters: String, in dialog: DialogControls) throws {
        let window = dialog.active
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        window.sendEvent(event)
        dialog.settle()
    }

    func testQt20EnglishEditorPreservesRowMetadata() throws {
        try withQtProfile(20) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            assertGeneralCategory(MKQtConfig())
            dialog.host(InactiveDictionary(store: store))
            assertGeneralCategory(try projection(store))
            try dialog.press("表記辞書を管理…")
            let table = try XCTUnwrap(dialog.views(NSTableView.self).first)
            var matches: [Int] = []
            for row in 0..<table.numberOfRows {
                if !NSLocationInRange(row, table.rows(in: table.visibleRect)) {
                    table.scrollRowToVisible(row)
                    dialog.settle(0.02)
                }
                for column in 0..<table.numberOfColumns {
                    let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true))
                    if dialog.items(in: cell).contains(where: { DialogControls.strings($0).contains("sample") }) {
                        matches.append(row)
                    }
                }
            }
            XCTAssertEqual(matches.count, 1)
            let row = try XCTUnwrap(matches.first)
            let editor = try doubleClickTextCell(table, row: row, title: "優先表記", in: dialog)
            XCTAssertEqual(editor.string, "Sample")
            editor.selectAll(nil)
            editor.insertText("SAMPLE", replacementRange: editor.selectedRange())
            try pressEditingKey(36, "\r", in: dialog)
            try dialog.press("決定")
            let staged = try projection(store)
            XCTAssertTrue(MKDialogMatchesEnglishEdit(staged))
            assertGeneralCategory(staged)
            assertGeneralCategory(MKQtConfig())
        }
    }

    func testCancellingEnglishCellEditKeepsCurrentRow() throws {
        try withQtProfile(20) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            dialog.host(InactiveDictionary(store: store))
            try dialog.press("表記辞書を管理…")
            let table = try XCTUnwrap(dialog.views(NSTableView.self).first)
            let row = try XCTUnwrap(store.rows("english_input_exceptions").firstIndex {
                $0["input"] as? String == "sample"
            })
            let original = try projection(store)
            let editor = try doubleClickTextCell(table, row: row, title: "入力", in: dialog)
            XCTAssertEqual(editor.string, "sample")
            editor.selectAll(nil)
            editor.insertText("discardme", replacementRange: editor.selectedRange())
            try pressEditingKey(53, "\u{1b}", in: dialog)
            let field = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTextField)
            XCTAssertEqual(field.stringValue, "sample")
            XCTAssertNil(field.currentEditor())
            try dialog.press("決定")
            XCTAssertEqual(try projection(store), original)
        }
    }

    func testEnglishBehaviorAndEnabledControlsEditTheSelectedRule() throws {
        try withQtProfile(20) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            dialog.host(InactiveDictionary(store: store))
            try dialog.press("表記辞書を管理…")
            let table = try XCTUnwrap(dialog.views(NSTableView.self).first)
            let rows = store.rows("english_input_exceptions")
            let index = try XCTUnwrap(rows.firstIndex { $0["input"] as? String == "sample" })
            table.scrollRowToVisible(index)
            dialog.settle()
            let mode = try XCTUnwrap(table.view(atColumn: 2, row: index, makeIfNecessary: true) as? NSPopUpButton)
            mode.selectItem(at: 1)
            XCTAssertTrue(mode.sendAction(mode.action, to: mode.target))
            dialog.settle()
            let enabled = try XCTUnwrap(table.view(atColumn: 3, row: index, makeIfNecessary: true) as? NSButton)
            XCTAssertEqual(enabled.state, .on)
            enabled.performClick(nil)
            dialog.settle()
            try dialog.press("決定")
            let updated = store.rows("english_input_exceptions")
            XCTAssertEqual(updated[index]["behavior"] as? Int, 1)
            XCTAssertEqual(updated[index]["enabled"] as? Bool, false)
            XCTAssertEqual(updated[index]["preferred"] as? String, "Sample")
            XCTAssertEqual(updated.count, rows.count)
            for otherIndex in rows.indices where otherIndex != index {
                XCTAssertEqual(updated[otherIndex] as NSDictionary, rows[otherIndex] as NSDictionary)
            }
        }
    }

    func testQt21ResetEnglishPresetsThenDeleteKeepsEntrySuppressed() throws {
        try withQtProfile(21) { _ in
            let store = SettingsStore()
            let parent = DialogControls(store)
            defer { parent.window.close() }
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            assertGeneralCategory(MKQtConfig())
            dialog.host(InactiveDictionary(store: store))
            assertGeneralCategory(try projection(store))
            try dialog.press("表記辞書を管理…")
            try dialog.alerts([("初期化", nil)]) { try dialog.menu("推奨語彙", item: "英字表記辞書を完全に初期化…") }
            let table = try XCTUnwrap(dialog.views(NSTableView.self).first)
            XCTAssertGreaterThan(table.numberOfRows, 0)
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let strings = dialog.items(in: cell).flatMap(DialogControls.strings)
            XCTAssertTrue(strings.contains("acer"), "Qt's first reset row is acer: \(strings)")
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            dialog.settle()
            try dialog.press("削除")
            try dialog.press("決定")
            assertGeneralCategory(try projection(store))
            try parent.press("適用")
            MKReloadQtConfig()
            let saved = MKQtConfig()
            XCTAssertTrue(MKDialogSuppressesEnglishInput(saved, "acer"))
            assertGeneralCategory(saved)
        }
    }

    func testQt27ExternalDictionaryNameEditKeepsUnknownMatchMode() throws {
        try withQtProfile(27) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            assertGeneralCategory(MKQtConfig())
            dialog.host(InactiveDictionary(store: store))
            assertGeneralCategory(try projection(store))
            try dialog.press("外部辞書の設定…")
            try dialog.press("編集…")
            let field = try XCTUnwrap(dialog.views(NSTextField.self).first { $0.placeholderString == "辞書名（任意）" })
            try dialog.type("New name", in: field)
            try dialog.press("決定")
            try dialog.press("決定")
            let staged = try projection(store)
            XCTAssertTrue(MKDialogMatchesSourceRename(staged))
            assertGeneralCategory(staged)
            assertGeneralCategory(MKQtConfig())
        }
    }
}
