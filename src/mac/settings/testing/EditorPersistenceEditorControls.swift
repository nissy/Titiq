// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

@MainActor func accessibilityText(_ item: AnyObject, _ attribute: String) -> String? {
    let selector = NSSelectorFromString(attribute)
    guard let object = item as? NSObject, object.responds(to: selector),
          let value = object.perform(selector)?.takeUnretainedValue() else { return nil }
    return (value as? NSAttributedString)?.string ?? value as? String
}

@MainActor func accessibilityControl(_ title: String, role: NSAccessibility.Role = .button,
                                     in element: AnyObject) -> AnyObject? {
    if element.accessibilityRole?() == role,
       accessibilityText(element, "accessibilityLabel") == title || accessibilityText(
           element,
           "accessibilityTitle"
       ) == title { return element }
    for child in element.accessibilityChildren?() ?? [] {
        if let match = accessibilityControl(title, role: role, in: child as AnyObject) { return match }
    }
    return nil
}

@MainActor func containsEditorText(_ value: String, _ item: AnyObject) -> Bool {
    if ["accessibilityValue", "accessibilityLabel", "accessibilityTitle", "accessibilityIdentifier"]
        .contains(where: {
            accessibilityText(item, $0) == value
        }) { return true }
    return (item.accessibilityChildren?() ?? []).contains { containsEditorText(value, $0 as AnyObject) }
}

extension EditorPersistenceTest {
    @MainActor func checkKeyCapacityControls() throws {
        let store = SettingsStore()
        store.set("session_keymap", 0)
        let full = "status\tkey\tcommand\n" + String(repeating: "Composition\tF1\tInsertCharacter\n", count: 9999) +
            "Composition\tF2\tCancel"
        store.set("custom_keymap_table", encodeTable(full))
        let page = KeymapPage(store: store)
        XCTAssertThrowsError(try page.importedTable(full + "\nComposition\tF3\tCommit"))
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        harness.window.contentView = NSHostingView(rootView: page.environment(\.accessibilityEnabled, true))
        harness.refresh()
        let root = try XCTUnwrap(harness.window.contentView)
        XCTAssertEqual(try XCTUnwrap(accessibilityControl("追加…", in: root)).isAccessibilityEnabled?(), false)
        let table = try XCTUnwrap(harness.controls(NSTableView.self).first)
        XCTAssertEqual(table.numberOfRows, 1)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        harness.refresh()
        try harness.press("削除")
        XCTAssertEqual(try XCTUnwrap(accessibilityControl("追加…", in: root)).isAccessibilityEnabled?(), true)
        try harness.press("キャンセル")
    }

    @MainActor func waitForEditor(_ harness: SettingsWindow, until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 3)
        while !condition() && Date() < deadline { harness.refresh() }
    }

    @MainActor func editorSheet(
        of window: NSWindow,
        harness: SettingsWindow,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSWindow {
        waitForEditor(harness) { window.attachedSheet != nil }
        return try XCTUnwrap(window.attachedSheet, file: file, line: line)
    }

    @MainActor func pressEditor(_ title: String, in window: NSWindow, harness: SettingsWindow) throws {
        let root = try XCTUnwrap(window.contentView)
        var control = accessibilityControl(title, in: root)
        if control == nil {
            search: for vertical in stride(from: root.bounds.maxY - 4, through: 0, by: -8) {
                for horizontal in stride(from: 4, to: root.bounds.maxX, by: 12) {
                    let point = window.convertPoint(toScreen: root.convert(
                        NSPoint(x: horizontal, y: vertical),
                        to: nil
                    ))
                    guard let hit = root.accessibilityHitTest(point) as AnyObject?,
                          hit.accessibilityRole?() == .button else { continue }
                    if accessibilityText(hit, "accessibilityLabel") == title || accessibilityText(
                        hit,
                        "accessibilityTitle"
                    ) == title {
                        control = hit
                        break search
                    }
                }
            }
        }
        let button = try XCTUnwrap(control, title)
        XCTAssertEqual(button.isAccessibilityEnabled?(), true, title)
        XCTAssertEqual(button.accessibilityPerformPress?(), true, title)
        harness.refresh()
    }

    @MainActor func editFirstRow(
        _ harness: SettingsWindow,
        from old: String,
        to new: String,
        row: Int = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let table = try XCTUnwrap(harness.controls(NSTableView.self).first)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        harness.refresh()
        try harness.press("編集…")
        let sheet = try editorSheet(of: harness.window, harness: harness, file: file, line: line)
        try setEditorText(harness, in: sheet, from: old, to: new)
        try pressEditor("決定", in: sheet, harness: harness)
        waitForEditor(harness) { harness.window.attachedSheet == nil }
        XCTAssertNil(harness.window.attachedSheet)
    }

    @MainActor func setEditorText(
        _ harness: SettingsWindow,
        in sheet: NSWindow,
        from old: String,
        to new: String,
        placeholder: String? = nil
    ) throws {
        func field(in view: NSView) -> NSTextField? {
            if let text = view as? NSTextField, text.isEditable, text.stringValue == old,
               placeholder == nil || text.placeholderString == placeholder { return text }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        let text = try XCTUnwrap(field(in: try XCTUnwrap(sheet.contentView)), old)
        XCTAssertTrue(sheet.makeFirstResponder(text))
        let editor = try XCTUnwrap(text.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(new, replacementRange: editor.selectedRange())
        sheet.makeFirstResponder(nil)
        harness.refresh()
    }

    @MainActor func chooseMenu(_ title: String, item name: String, in harness: SettingsWindow) throws {
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: nil
        ) { note in
            guard let menu = note.object as? NSMenu else { return }
            RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                let index = menu.indexOfItem(withTitle: name)
                XCTAssertGreaterThanOrEqual(index, 0)
                if index >= 0 { menu.performActionForItem(at: index) }
                menu.cancelTracking()
            }
        }
        let root = try XCTUnwrap(harness.window.contentView)
        let menu = try XCTUnwrap([NSAccessibility.Role.popUpButton, .menuButton, .button].compactMap {
            accessibilityControl(title, role: $0, in: root)
        }.first)
        XCTAssertEqual(menu.accessibilityPerformPress?(), true)
        harness.refresh()
        NotificationCenter.default.removeObserver(observer)
    }
}
