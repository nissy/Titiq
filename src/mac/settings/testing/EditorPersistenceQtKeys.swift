// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

extension EditorPersistenceTest {
    @MainActor func checkQtCaptureSequence() throws {
        let harness = SettingsWindow()
        defer { harness.window.close() }
        let original = "LeftCtrl RightCtrl LeftShift RightShift PageDown"
        harness.window
            .contentView = NSHostingView(rootView: KeyCapture(initial: original, distinguish: false) { _ in }
                .environment(\.accessibilityEnabled, true))
        harness.refresh()
        let root = try XCTUnwrap(harness.window.contentView)
        let confirm = try XCTUnwrap(accessibilityControl("決定", in: root))
        let recorder = try XCTUnwrap(harness.controls(KeyRecorder.Recorder.self).first)
        XCTAssertTrue(containsEditorText(original, root))
        XCTAssertEqual(confirm.isAccessibilityEnabled?(), true)
        func event(_ type: NSEvent.EventType, _ code: UInt16, _ chars: String,
                   _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: harness.window.windowNumber, context: nil,
                                           characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
        }
        for (code, chars, binding) in [(UInt16(82), "0", "Numpad0"), (92, "9", "Numpad9"), (69, "+", "Add"),
                                       (65, ".", "Decimal"), (76, "\r", "Separator"), (36, "\r", "Enter")] {
            let flags: NSEvent.ModifierFlags = binding == "Enter" ? [] : .numericPad
            recorder.keyDown(with: try event(.keyDown, code, chars, flags))
            harness.refresh()
            XCTAssertEqual(confirm.isAccessibilityEnabled?(), true, binding)
            XCTAssertTrue(containsEditorText(binding, root), binding)
            recorder.keyUp(with: try event(.keyUp, code, chars, flags))
        }
        recorder.flagsChanged(with: try event(.flagsChanged, 58, "", .option))
        recorder.keyDown(with: try event(.keyDown, 120, "\u{f705}", .option))
        harness.refresh()
        XCTAssertTrue(containsEditorText("Option F2", root))
    }

    @MainActor private func checkQtHiddenError(_ store: SettingsStore, original: String, corrected: String) throws {
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        harness.window
            .contentView = NSHostingView(rootView: KeymapPage(store: store).environment(\.accessibilityEnabled,
                                                                                        true))
        harness.refresh()
        XCTAssertEqual(try XCTUnwrap(harness.controls(NSTableView.self).first).numberOfRows, 1)
        try editFirstRow(harness, from: "F2", to: "F1")
        var dismissed = false
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isVisible {
                    guard let root = window.contentView,
                          let button = accessibilityControl("閉じる", in: root) else { continue }
                    dismissed = true
                    _ = button.accessibilityPerformPress?()
                    return
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        try harness.press("決定")
        waitForEditor(harness) { dismissed && harness.window.attachedSheet == nil }
        XCTAssertTrue(dismissed)
        XCTAssertEqual(store.keymapData(), Data(original.utf8))
        try editFirstRow(harness, from: "F1", to: "F3")
        try harness.press("決定")
        XCTAssertEqual(store.keymapData(), Data(corrected.utf8))
    }

    @MainActor func checkQtKeyTableCases() throws {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        let header = "status\tkey\tcommand\n"
        try checkQtKeyImports(store, page: page, header: header)

        try checkQtKeySort(store)

        // Qt 12. A rejected replacement leaves the prior document editable.
        let prior = header + "Composition\tEnter\tCommit"
        store.set("custom_keymap_table", encodeTable(prior))
        var draft = KeymapTableDraft(store: store)
        for invalid in ["Composition\tEnter\tCommit\ninvalid line", "Precomposition\tF1\tUnknownCommand",
                        "Composition\tF1\tCommit\nComposition\tF1\tCancel", "# no bindings"] {
            XCTAssertThrowsError(draft = try page.importedTable(invalid))
            XCTAssertNil(page.stageEdits(draft))
            XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(prior))
        }
        draft = try page.importedTable("Composition\tEscape\tCancel")
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(header + "Composition\tEscape\tCancel"))

        // Qt 13. Rejected hidden-row conflicts can be corrected in the same draft.
        let hidden = header + "Composition\tF1\tInsertCharacter\n"
        draft = try page.importedTable(hidden + "Composition\tF2\tCancel")
        XCTAssertNil(page.stageEdits(draft))
        let shown = page.displayedRows(draft.rows, column: 1, ascending: true)
        XCTAssertEqual(shown.count, 1)
        let row = try XCTUnwrap(draft.rows.firstIndex { $0.id == shown.first?.id })
        draft.rows[row].cells[1] = "F1"
        XCTAssertNotNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(hidden + "Composition\tF2\tCancel"))
        draft.rows[row].cells[1] = "F3"
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(hidden + "Composition\tF3\tCancel"))

        XCTAssertNil(page.stageEdits(try page.importedTable(hidden + "Composition\tF2\tCancel")))
        try checkQtHiddenError(store, original: hidden + "Composition\tF2\tCancel",
                               corrected: hidden + "Composition\tF3\tCancel")

        try checkQtInsertionAndRemoval(store, page: page, header: header)
    }

    @MainActor private func checkQtKeyImports(_ store: SettingsStore, page: KeymapPage, header: String) throws {
        let direct = "Direct\tCtrl F7\t IMEOff \r\n"
        let body = "Composition\tF1\tCancel\r\n# memo\r\nComposition\tF2\tCommit"
        let bom = "\u{feff}"

        // Qt 7. Check every accepted and rejected replacement in the same order.
        let originalBOM = bom + "status\tkey\tcommand\r\n" + body
        var imported = try page.importedTable(originalBOM)
        XCTAssertNil(page.stageEdits(imported))
        XCTAssertEqual(store.keymapData(), Data(originalBOM.utf8))
        imported = KeymapTableDraft(store: store)
        let matches = imported.rows.indices.filter { imported.rows[$0].cells[1] == "F2" }
        XCTAssertEqual(matches.count, 1)
        imported.rows[try XCTUnwrap(matches.first)].cells[1] = "F3"
        XCTAssertNil(page.stageEdits(imported))
        XCTAssertEqual(store.keymapData(), Data(originalBOM.replacingOccurrences(of: "F2", with: "F3").utf8))
        let start = "status\tkey\tcommand\r\nComposition\tF1\tCancel\r\n# memo\r\n"
        for tail in ["status\tkey\tcommand", "status\tF4\tEditInsert", "unknown\tF4\tReportBug"] {
            XCTAssertThrowsError(imported = try page.importedTable(start + tail))
        }
        for prefix in [direct, ""] {
            imported = try page.importedTable(bom + prefix + body)
            XCTAssertNil(page.stageEdits(imported))
            XCTAssertEqual(store.keymapData(), Data((bom + header + prefix + body).utf8))
        }
    }

    @MainActor private func checkQtInsertionAndRemoval(_ store: SettingsStore, page: KeymapPage,
                                                       header: String) throws {
        // Qt 28. Insert below the first displayed shortcut, then remove the inserted line.
        let bindings = header + "Composition\tF9\tCancel\nComposition\tF1\tCancel\n"
        store.set("custom_keymap_table", encodeTable(bindings))
        var draft = KeymapTableDraft(store: store)
        let anchor = try XCTUnwrap(page.displayedRows(draft.rows, column: 1, ascending: true).first)
        XCTAssertEqual(anchor.cells[1], "F1")
        let inserted = RuleRow(cells: ["Composition", "F3", "Commit"])
        draft.insert(inserted, at: .after(anchor.id))
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(bindings + "Composition\tF3\tCommit\n"))
        draft.rows.removeAll { $0.id == inserted.id }
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(bindings))
        try checkQtSortedInsertion(store, bindings: bindings)
    }

    @MainActor private func checkQtKeySort(_ store: SettingsStore) throws {
        // Qt 10 starts with mode sorting active before loading the document.
        let prefix = "status\tkey\tcommand\r\n# saved layout\r\n" +
            "Conversion\tEnter\tCommit\r\nComposition\tTextInput\tInsertCharacter\r\n"
        let suffix = "\nZeroQuerySuggestion\tDown\tPredictAndConvert"
        let original = prefix + "Composition\tEscape\tCancel" + suffix
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(original.utf8).write(to: input)
        defer { try? FileManager.default.removeItem(at: input) }
        store.set("custom_keymap_table", "")
        let exported = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: exported) }
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        harness.window.contentView = NSHostingView(rootView: KeymapPage(store: store, chooseImportFile: { input },
                                                                        chooseExportFile: { _ in exported })
                .environment(\.accessibilityEnabled, true))
        harness.refresh()
        try harness.press("モード")
        try chooseMenu("読み込み", item: "ファイルから…", in: harness)
        let list = try XCTUnwrap(harness.controls(NSTableView.self).first)
        XCTAssertEqual(list.numberOfRows, 3)
        try harness.press("入力キー")
        try harness.press("入力キー")
        try harness.press("書き出し…")
        XCTAssertEqual(try Data(contentsOf: exported), Data(original.utf8))
        let escape = (0..<list.numberOfRows).filter { index in
            list.rowView(atRow: index, makeIfNecessary: true).map { containsEditorText("Escape", $0) } ?? false
        }
        XCTAssertEqual(escape.count, 1)
        try editFirstRow(harness, from: "Escape", to: "F1", row: try XCTUnwrap(escape.first))
        try harness.press("決定")
        XCTAssertEqual(store.keymapData(), Data((prefix + "Composition\tF1\tCancel" + suffix).utf8))
    }

    @MainActor private func checkQtSortedInsertion(_ store: SettingsStore, bindings: String) throws {
        let exported = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: exported) }
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        harness.window.contentView = NSHostingView(rootView: KeymapPage(store: store,
                                                                        chooseExportFile: { _ in exported })
                .environment(\.accessibilityEnabled,
                             true))
        harness.refresh()
        try harness.press("入力キー")
        let list = try XCTUnwrap(harness.controls(NSTableView.self).first)
        list.selectRowIndexes([0], byExtendingSelection: false)
        harness.refresh()
        XCTAssertTrue(containsEditorText("F1", try XCTUnwrap(list.rowView(atRow: 0, makeIfNecessary: true))))
        try chooseMenu("挿入", item: "選択行の後", in: harness)
        let assignment = try editorSheet(of: harness.window, harness: harness)
        try setEditorText(harness, in: assignment, from: "", to: "F3", placeholder: "例：Ctrl j")
        let assignmentControls = DialogControls(window: assignment)
        try assignmentControls.press("コマンド列を編集…")
        let sequence = try editorSheet(of: assignment, harness: harness)
        try setEditorText(harness, in: sequence, from: "", to: "Commit", placeholder: "操作名を検索")
        func tables(_ view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
        }
        let available = try XCTUnwrap(tables(try XCTUnwrap(sequence.contentView)).first { $0.numberOfRows > 0 })
        let commit = try XCTUnwrap((0..<available.numberOfRows).first { index in
            available.scrollRowToVisible(index)
            return available.rowView(atRow: index, makeIfNecessary: true)
                .map { containsEditorText("Commit", $0) } ?? false
        })
        available.selectRowIndexes(IndexSet(integer: commit), byExtendingSelection: false)
        harness.refresh()
        let sequenceControls = DialogControls(window: sequence)
        try sequenceControls.press("追加 →")
        try sequenceControls.press("決定")
        waitForEditor(harness) { assignment.attachedSheet == nil }
        try assignmentControls.press("決定")
        waitForEditor(harness) { harness.window.attachedSheet == nil }
        try harness.press("書き出し…")
        XCTAssertEqual(try Data(contentsOf: exported), Data((bindings + "Composition\tF3\tCommit\n").utf8))
        XCTAssertEqual(list.numberOfSelectedRows, 1)
        try harness.press("削除")
        try harness.press("決定")
        XCTAssertEqual(store.keymapData(), Data(bindings.utf8))
    }

    @MainActor func checkKeyHeaderSort(_ file: URL) throws {
        let store = SettingsStore()
        let bindings = "status\tkey\tcommand\nComposition\tF2\tCommit\n" +
            "Composition\tF10\tCancel\nComposition\tF1\tCommit"
        store.set("session_keymap", 0)
        store.set("custom_keymap_table", encodeTable(bindings))
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        let original = ["F2", "F10", "F1"]
        for (clicks, ordered) in [(1, ["F1", "F10", "F2"]), (2, ["F2", "F10", "F1"])] {
            for (row, expectedKey) in ordered.enumerated() {
                harness.window
                    .contentView = NSHostingView(rootView: KeymapPage(store: store)
                        .environment(\.accessibilityEnabled,
                                     true))
                harness.refresh()
                for _ in 0..<clicks { try harness.press("入力キー") }
                let table = try XCTUnwrap(harness.controls(NSTableView.self).first)
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                harness.refresh()
                try harness.press("削除")
                try harness.press("決定")
                let actual = KeymapTableDraft(store: store).rows.map { $0.cells[1] }
                XCTAssertEqual(actual, original.filter { $0 != expectedKey })
                XCTAssertEqual(try Data(contentsOf: file), before)
                store.reload()
            }
        }
        XCTAssertEqual(SettingsStore().table("custom_keymap_table"), bindings)
    }
}
