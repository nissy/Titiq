// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

@MainActor
final class SettingsWindow {
    let window: NSWindow

    init(store: SettingsStore = SettingsStore()) {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 624),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(store: store) { [weak window] in
            window?.close()
        }.environment(\.accessibilityEnabled, true))
        window.setContentSize(NSSize(width: 900, height: 624))
        window.orderBack(nil)
        refresh()
    }

    func refresh() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func controls<T: NSView>(_ type: T.Type) -> [T] {
        func descendants(_ view: NSView) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap(descendants)
        }
        return window.contentView.map(descendants) ?? []
    }

    func press(_ title: String) throws {
        let root = try XCTUnwrap(window.contentView)
        func button(in item: AnyObject) -> AnyObject? {
            if item.accessibilityRole?() == .button,
               item.accessibilityLabel?() == title || item.accessibilityTitle?() == title { return item }
            for child in (item.accessibilityChildren?() ?? []).reversed() {
                if let match = button(in: child as AnyObject) { return match }
            }
            return nil
        }
        let element = try XCTUnwrap(button(in: root), title)
        XCTAssertEqual(element.isAccessibilityEnabled?(), true, title)
        XCTAssertEqual(element.accessibilityPerformPress?(), true, title)
        refresh()
    }

    func picker() throws -> NSSegmentedControl {
        try XCTUnwrap(controls(NSSegmentedControl.self).first {
            $0.segmentCount == 3 && $0.label(forSegment: 2) == "ルビウィンドウ"
        })
    }

    func selectWindow(_ index: Int) throws {
        let control = try picker()
        control.selectedSegment = index
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        refresh()
    }

    func editSize(from old: Int, to new: Int) throws {
        let field = try XCTUnwrap(controls(NSTextField.self).first {
            $0.isEditable && $0.stringValue == String(old)
        })
        XCTAssertTrue(window.makeFirstResponder(field))
        let text = try XCTUnwrap(field.currentEditor() as? NSTextView)
        text.selectAll(nil)
        text.insertText(String(new), replacementRange: text.selectedRange())
    }
}

extension EditorPersistenceTest {
    @MainActor func checkEnglishHeaderSort(_ file: URL) throws {
        let store = SettingsStore()
        store.set("auto_update_english_presets", false)
        store.set("english_input_exceptions", [["input": "beta", "preferred": "A2"],
                                               ["input": "alpha", "preferred": "a10"]])
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        let settings = SettingsWindow()
        defer { settings.window.close() }
        func openEditor() {
            settings.window.contentView = NSHostingView(rootView: EnglishPage(store: store)
                .environment(\.accessibilityEnabled, true))
            settings.refresh()
        }
        func sortBySpelling() throws {
            let table = try XCTUnwrap(settings.controls(NSTableView.self).first)
            let column = try XCTUnwrap(table.tableColumns.first { $0.title == "優先表記" })
            let ascending = try XCTUnwrap(column.sortDescriptorPrototype)
            table.sortDescriptors = [ascending]
            settings.refresh()
        }
        openEditor()
        try sortBySpelling()
        try settings.press("キャンセル")
        XCTAssertFalse(store.dirty)
        openEditor()
        try sortBySpelling()
        try settings.press("決定")
        XCTAssertEqual(store.rows("english_input_exceptions").compactMap { $0["input"] as? String }, ["alpha", "beta"])
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().rows("english_input_exceptions").compactMap { $0["input"] as? String },
                       ["alpha", "beta"])
    }

    @MainActor func checkSettingsWindow(_ file: URL) throws {
        try prepareAppearanceSettings()
        let before = try Data(contentsOf: file)

        var settings = SettingsWindow()
        defer { settings.window.close() }
        try settings.press("入力外観")
        XCTAssertEqual(try settings.picker().selectedSegment, 1)
        try settings.selectWindow(2)
        XCTAssertEqual(try Data(contentsOf: file), before)
        try settings.press("適用")
        XCTAssertTrue(settings.window.isVisible)
        let selected = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(before, selected, ["settings_dialog_category": 3,
                                                                 "appearance_editor_window": 2]))
        try settings.selectWindow(0)
        settings.window.performClose(nil)
        XCTAssertFalse(settings.window.isVisible)

        settings = SettingsWindow()
        XCTAssertEqual(try settings.picker().selectedSegment, 2)
        try settings.editSize(from: 211, to: 237)
        try settings.press("OK")
        XCTAssertFalse(settings.window.isVisible)
        let ruby = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(selected, ruby, ["ruby_window_size_percent": 237]))

        settings = SettingsWindow()
        XCTAssertEqual(try settings.picker().selectedSegment, 2)
        try settings.selectWindow(1)
        try settings.editSize(from: 179, to: 185)
        try settings.press("適用")
        XCTAssertTrue(settings.window.isVisible)
        let applied = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(ruby, applied, ["appearance_editor_window": 1,
                                                              "suggest_window_size_percent": 185]))
        try settings.selectWindow(2)
        try settings.editSize(from: 237, to: 241)
        try settings.press("一般")
        try settings.press("キャンセル")
        XCTAssertFalse(settings.window.isVisible)

        settings = SettingsWindow()
        XCTAssertEqual(try settings.picker().selectedSegment, 1)
        XCTAssertEqual(SettingsStore().number("ruby_window_size_percent"), 237)
        XCTAssertEqual(try Data(contentsOf: file), applied)
        try settings.selectWindow(2)
        settings.window.performClose(nil)
        XCTAssertFalse(settings.window.isVisible)
        settings = SettingsWindow()
        XCTAssertEqual(try settings.picker().selectedSegment, 1)
        try settings.press("OK")
        XCTAssertFalse(settings.window.isVisible)
        XCTAssertEqual(try Data(contentsOf: file), applied)
    }

    @MainActor private func prepareAppearanceSettings() throws {
        let initial = SettingsStore()
        initial.set("settings_dialog_category", Category.general.rawValue)
        initial.set("appearance_editor_window", 1)
        initial.set("ruby_window_size_percent", 211)
        initial.set("suggest_window_size_percent", 179)
        XCTAssertTrue(initial.save(), initial.error ?? "")
    }
}
