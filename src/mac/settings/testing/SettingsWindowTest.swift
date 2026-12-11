// Copyright 2026 Titiq contributors.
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

    /// The display size of the input panel: small, standard, large.
    func sizePicker() throws -> NSSegmentedControl {
        try XCTUnwrap(controls(NSSegmentedControl.self).first {
            $0.segmentCount == 3 && $0.label(forSegment: 1) == "標準"
        })
    }

    func selectSize(_ index: Int) throws {
        let control = try sizePicker()
        control.selectedSegment = index
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        refresh()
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
        // A size from an older version is shown as the nearest of the three.
        XCTAssertEqual(try settings.sizePicker().selectedSegment, 2)
        // Choosing the size it is shown as keeps the stored value.
        try settings.selectSize(1)
        try settings.selectSize(2)
        try settings.press("OK")
        let kept = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(before, kept, [
            "settings_dialog_category": Category.appearance.rawValue
        ]))
        XCTAssertEqual(SettingsStore().number("candidate_window_size_percent"), 211)

        settings = SettingsWindow()
        try settings.selectSize(0)
        XCTAssertEqual(try Data(contentsOf: file), kept)
        try settings.press("適用")
        XCTAssertTrue(settings.window.isVisible)
        let small = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(kept, small, ["candidate_window_size_percent": 85]))
        // A choice that is not applied is not saved.
        try settings.selectSize(1)
        settings.window.performClose(nil)
        XCTAssertFalse(settings.window.isVisible)
        XCTAssertEqual(try Data(contentsOf: file), small)

        settings = SettingsWindow()
        XCTAssertEqual(try settings.sizePicker().selectedSegment, 0)
        try settings.selectSize(1)
        try settings.press("OK")
        XCTAssertFalse(settings.window.isVisible)
        let standard = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(small, standard, ["candidate_window_size_percent": 100]))

        settings = SettingsWindow()
        XCTAssertEqual(try settings.sizePicker().selectedSegment, 1)
        try settings.selectSize(2)
        try settings.press("一般")
        try settings.press("キャンセル")
        XCTAssertFalse(settings.window.isVisible)
        XCTAssertEqual(try Data(contentsOf: file), standard)
    }

    @MainActor private func prepareAppearanceSettings() throws {
        let initial = SettingsStore()
        initial.set("settings_dialog_category", Category.general.rawValue)
        initial.set("candidate_window_size_percent", 211)
        XCTAssertTrue(initial.save(), initial.error ?? "")
        // Values of older versions are shown as the nearest choice.
        XCTAssertEqual(PanelAppearance.size(211), 125)
        XCTAssertEqual(PanelAppearance.size(92), 85)
        XCTAssertEqual(PanelAppearance.size(93), 100)
        XCTAssertEqual(PanelAppearance.theme(2), 4)
        // A page open before the update opens as the page that took it over.
        XCTAssertEqual((0...7).map { Category(stored: $0) },
                       [.general, .dictionary, .conversion, .appearance, .conversion, .privacy, .general, .general])
    }
}
