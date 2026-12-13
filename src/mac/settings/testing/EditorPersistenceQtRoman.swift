// Copyright 2026 Titiq contributors.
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
        for position in [CGFloat(0), 0.5, 1] {
            try checkQtRomanScope(session, file: file, position: position)
        }
    }

    @MainActor private func checkQtRomanScope(_ session: MKTestSession, file: URL, position: CGFloat) throws {
        XCTAssertTrue(session.installRomanSearchScopeProfile())
        let store = SettingsStore()
        let before = try Data(contentsOf: file)
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        let dialog = DialogControls(window: harness.window)
        // SwiftUI draws a picker with a hidden label. Address the pop-up
        // by its visible selection in the active sheet, as the user does.
        func checkScope(_ selected: String) throws {
            let picker = try dialog.element(selected, roles: [.popUpButton, .menuButton])
            XCTAssertEqual(accessibilityText(picker, "accessibilityValue"), selected)
        }
        for accept in [false, true] {
            // Vary only the starting viewport. DialogControls must find the
            // same button even when SwiftUI has scrolled it out of view.
            let scroll = try XCTUnwrap(dialog.views(NSScrollView.self).first)
            let clip = scroll.contentView
            let extent = try XCTUnwrap(scroll.documentView).bounds.height - clip.bounds.height
            XCTAssertGreaterThan(extent, 0)
            clip.scroll(to: NSPoint(x: 0, y: position * extent))
            scroll.reflectScrolledClipView(clip)
            harness.refresh()
            XCTAssertEqual(clip.bounds.minY, position * extent, accuracy: 1)
            try dialog.press("ローマ字テーブルを編集")
            let sheet = try editorSheet(of: harness.window, harness: harness)
            XCTAssertTrue(dialog.active === sheet)
            try checkScope("出力のみ")
            try dialog.menu("出力のみ", item: "入力のみ")
            try checkScope("入力のみ")
            try dialog.press(accept ? "決定" : "キャンセル")
            waitForEditor(harness) { harness.window.attachedSheet == nil }
            XCTAssertNil(harness.window.attachedSheet)
            XCTAssertEqual(store.number("roman_editor_search_scope"), accept ? 1 : 2)
            XCTAssertEqual(SettingsStore().number("roman_editor_search_scope"), 2)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
        try dialog.press("適用")
        session.reloadProfile()
        let reopened = SettingsStore()
        XCTAssertEqual(reopened.number("roman_editor_search_scope"), 1)
        XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable("ka\tか"))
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
