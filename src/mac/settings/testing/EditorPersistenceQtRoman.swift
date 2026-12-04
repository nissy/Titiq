// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

extension EditorPersistenceTest {
    @MainActor func checkQtRomanTableCases(_ session: MKTestSession) throws {
        let store = SettingsStore()
        let bom = "\u{feff}ka\tか\r\n# memo\r\nki\tき\t\t"
        XCTAssertNil(store.client.romanError(bom + "\nka\tカ", personal: true))
        XCTAssertTrue(store.client.romanConflicts(bom + "\nka\tカ"))
        var draft = RomanTableDraft(store: store)
        try draft.importTable(bom, store: store)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable(bom))
        draft = RomanTableDraft(store: store)
        XCTAssertEqual(draft.rows.count, 2)
        XCTAssertEqual(draft.rows[0].cells[0], "ka")
        draft.rows[0].cells[1] = "カ"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable("\u{feff}ka\tカ\r\n# memo\r\nki\tき\t\t"))

        let literal = "# memo\r\nka\t\u{feff}か\t\t\r"
        draft.load(literal, preset: "custom")
        XCTAssertEqual(Data(draft.rows[0].cells[1].utf8), Data("\u{feff}か".utf8))
        draft.rows[0].cells[0] = "ki"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable("# memo\r\nki\t\u{feff}か\t\t\r"))

        let prefix = "# my mappings\r\na\tあ\t\t\r\n\r\n"
        draft.load(prefix + "ka\tか", preset: "custom")
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable(prefix + "ka\tか"))
        draft.rows[1].cells[1] = "カ"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable(prefix + "ka\tカ"))
        store.set("roman_table_preset_id", "simplified_azik")
        store.set("custom_roman_table", "")
        draft = RomanTableDraft(store: store)
        XCTAssertEqual(draft.preset, "default")
        XCTAssertEqual(Data(draft.document.utf8), Data(store.client.romanTable("").utf8))
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), "")
        XCTAssertEqual(store.string("roman_table_preset_id"), "")
        try checkQtEmptyRomanLibrary(store, session: session)
    }

    @MainActor private func checkQtEmptyRomanLibrary(_ store: SettingsStore, session: MKTestSession) throws {
        // Qt 30 supplies an empty library and separate table and preset arguments.
        XCTAssertTrue(session.installEmptyProfile())
        store.reload()
        XCTAssertEqual(store.number("roman_editor_search_scope"), 0)
        XCTAssertTrue(store.rows("user_roman_table_presets").isEmpty)
        for text in ["ka\tか\r\n", store.client.romanTable("simplified_azik")] {
            store.set("roman_table_preset_id", "simplified_azik")
            store.set("custom_roman_table", encodeTable(text))
            var draft = RomanTableDraft(store: store)
            XCTAssertEqual(Data(draft.document.utf8), Data(text.utf8))
            XCTAssertTrue(draft.personal.isEmpty)
            if text == "ka\tか\r\n" {
                let harness = SettingsWindow(store: store)
                defer { harness.window.close() }
                harness.window
                    .contentView = NSHostingView(rootView: RomanPage(store: store)
                        .environment(\.accessibilityEnabled,
                                     true))
                harness.refresh()
                XCTAssertEqual(try XCTUnwrap(harness.controls(NSTableView.self).first).numberOfRows, 1)
                try editFirstRow(harness, from: "か", to: "仮")
                try editFirstRow(harness, from: "仮", to: "か")
                try harness.press("決定")
                XCTAssertEqual(store.string("custom_roman_table"), encodeTable(text))
                XCTAssertEqual(store.string("roman_table_preset_id"), "simplified_azik")
            }
            let old = draft.rows[0].cells[1]
            draft.rows[0].cells[1] = "仮"
            draft.modified = true
            XCTAssertEqual(draft.displayedPreset, "custom")
            draft.rows[0].cells[1] = old
            XCTAssertTrue(draft.stage(in: store))
            XCTAssertEqual(romanSelection(store), "simplified_azik")
            XCTAssertEqual(store.string("custom_roman_table"), encodeTable(text))
        }
        XCTAssertTrue(store.save())
        XCTAssertEqual(romanSelection(SettingsStore()), "simplified_azik")
    }

    @MainActor func checkQtRomanScope(_ session: MKTestSession, file: URL) throws {
        XCTAssertTrue(session.installRomanSearchScopeProfile())
        let store = SettingsStore()
        let before = try Data(contentsOf: file)
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        for accept in [false, true] {
            for scroll in harness.controls(NSScrollView.self) {
                if let doc = scroll.documentView {
                    doc.scrollToVisible(NSRect(x: 0, y: doc.isFlipped ? doc.bounds.maxY - 2 : 0, width: 1,
                                               height: 2))
                }
            }
            harness.refresh()
            try pressEditor("ローマ字テーブルを編集", in: harness.window, harness: harness)
            let sheet = try editorSheet(of: harness.window, harness: harness)
            let root = try XCTUnwrap(sheet.contentView)

            XCTAssertEqual(accessibilityText(try scopePicker(in: root, sheet: sheet), "accessibilityValue"), "出力のみ")
            let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                                  object: nil, queue: nil) { note in
                guard let menu = note.object as? NSMenu else { return }
                RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                    let index = menu.indexOfItem(withTitle: "入力のみ")
                    XCTAssertGreaterThanOrEqual(index, 0)
                    if index >= 0 { menu.performActionForItem(at: index) }
                    menu.cancelTracking()
                }
            }
            XCTAssertEqual((try scopePicker(in: root, sheet: sheet) as AnyObject).accessibilityPerformPress?(),
                           true)
            harness.refresh()
            NotificationCenter.default.removeObserver(observer)
            XCTAssertEqual(accessibilityText(try scopePicker(in: root, sheet: sheet), "accessibilityValue"), "入力のみ")
            try pressEditor(accept ? "決定" : "キャンセル", in: sheet, harness: harness)
            waitForEditor(harness) { harness.window.attachedSheet == nil }
            XCTAssertEqual(store.number("roman_editor_search_scope"), accept ? 1 : 2)
            XCTAssertEqual(SettingsStore().number("roman_editor_search_scope"), 2)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
        try harness.press("適用")
        session.reloadProfile()
        let reopened = SettingsStore()
        XCTAssertEqual(reopened.number("roman_editor_search_scope"), 1)
        XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable("ka\tか"))
    }

    @MainActor private func scopePicker(in root: NSView, sheet: NSWindow) throws -> NSObject {
        func match(_ item: AnyObject) -> NSObject? {
            guard let object = item as? NSObject,
                  object.responds(to: NSSelectorFromString("accessibilityPerformPress")) else { return nil }
            for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
                if let text = accessibilityText(object, key), ["検索対象", "入力のみ", "出力のみ"].contains(text) {
                    return object
                }
            }
            return nil
        }
        func search(_ item: AnyObject) -> NSObject? {
            if let control = match(item) { return control }
            for child in item.accessibilityChildren?() ?? [] {
                if let control = search(child as AnyObject) { return control }
            }
            return nil
        }
        if let control = search(root) { return control }
        for vertical in stride(from: root.bounds.maxY - 6, through: 0, by: -12) {
            for horizontal in stride(from: 8, to: root.bounds.maxX, by: 16) {
                let point = sheet.convertPoint(toScreen: root.convert(NSPoint(x: horizontal, y: vertical), to: nil))
                if let hit = root.accessibilityHitTest(point) as AnyObject?,
                   let control = match(hit) { return control }
            }
        }
        throw EditorInputError("検索対象の選択欄を取得できませんでした。")
    }

    @MainActor func checkRomanSearch(_ file: URL) throws {
        let store = SettingsStore()
        store.set("roman_table_preset_id", "")
        store.set("custom_roman_table", encodeTable("qa\tあ\nqb\tい\nqc\tあ"))
        store.set("roman_editor_search_scope", 0)
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        harness.window
            .contentView = NSHostingView(rootView: RomanPage(store: store).environment(\.accessibilityEnabled,
                                                                                       true))
        harness.refresh()
        let root = try XCTUnwrap(harness.window.contentView)
        let next = try XCTUnwrap(accessibilityControl("次へ", in: root))
        XCTAssertEqual(next.isAccessibilityEnabled?(), false)
        let field = try XCTUnwrap(harness.controls(NSTextField.self).first { $0.isEditable })
        let table = try XCTUnwrap(harness.controls(NSTableView.self).first)
        XCTAssertTrue(harness.window.makeFirstResponder(field))
        let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
        input.insertText("あ", replacementRange: input.selectedRange())
        harness.refresh()
        XCTAssertEqual(table.selectedRow, 0)
        try harness.press("次へ")
        XCTAssertEqual(table.selectedRow, 2)
        try harness.press("次へ")
        XCTAssertEqual(table.selectedRow, 0)
        try harness.press("前へ")
        XCTAssertEqual(table.selectedRow, 2)
        try harness.press("削除")
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(table.numberOfRows, 2)
        try harness.press("キャンセル")
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
}
