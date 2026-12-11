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

    /// A pop-up of the appearance page, known by one of its items.
    func popUp(with item: String) throws -> NSPopUpButton {
        try XCTUnwrap(controls(NSPopUpButton.self).first { $0.itemTitles.contains(item) }, item)
    }

    func choose(_ item: String) throws {
        let control = try popUp(with: item)
        control.selectItem(withTitle: item)
        XCTAssertTrue(control.sendAction(control.action, to: control.target), item)
        refresh()
    }

    /// The font size of the input panel, in points.
    func fontSizePopUp() throws -> NSPopUpButton { try popUp(with: "14 pt") }
    func selectFontSize(_ points: Int) throws { try choose("\(points) pt") }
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

    /// The theme, the font and the font size of the input panel are saved as
    /// soon as they are chosen, and nothing else with them. The page shown is
    /// an edit too (settings_dialog_category), saved with the others.
    ///
    /// | state / operation       | choose theme, font, size  | choose what is shown | 適用          | キャンセル     |
    /// |-------------------------|---------------------------|----------------------|---------------|----------------|
    /// | no edit of another page | that key saved at once    | nothing saved        | the page only | choice kept    |
    /// | another page edited     | that key alone saved      | nothing saved        | the edit too  | edit dropped   |
    /// | reset waiting           | saved, the reset waits    | nothing saved        | reset, kept   | reset dropped  |
    /// | stored size not offered | shown as the nearest      | stored value kept    | —             | —              |
    @MainActor func checkSettingsWindow(_ file: URL) throws {
        try prepareAppearanceSettings()
        try checkChoosingAlone(file)
        try checkChoosingBesideOtherEdits(file)
        try checkChoosingWhileResetWaits(file)
    }

    /// No edit of another page.
    @MainActor private func checkChoosingAlone(_ file: URL) throws {
        let before = try Data(contentsOf: file)
        let store = SettingsStore()
        var settings = SettingsWindow(store: store)
        defer { settings.window.close() }
        try settings.press("入力外観")
        // A size of no choice is shown as the nearest one (15 → 16).
        XCTAssertEqual(try settings.fontSizePopUp().titleOfSelectedItem, "16 pt")
        // Choosing the size it is shown as keeps the stored value.
        try settings.selectFontSize(16)
        XCTAssertEqual(store.number(PanelAppearance.fontSize), 15)
        XCTAssertEqual(try Data(contentsOf: file), before)

        // Each choice is saved at once, alone, and the window stays open.
        try settings.selectFontSize(11)
        let small = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(before, small, [PanelAppearance.fontSize: 11]))
        XCTAssertTrue(settings.window.isVisible)
        try settings.choose("ダーク")
        let dark = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(small, dark, [
            PanelAppearance.theme: 1, "use_dark_mode_candidate_window": true
        ]))
        try settings.choose("OS 標準")
        let systemFont = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(dark, systemFont, [
            PanelAppearance.font: "", "candidate_ruby_font_name": NSNull()
        ]))
        // The page shown is still an edit, applied with the others.
        XCTAssertEqual(store.number("settings_dialog_category"), Category.appearance.rawValue)
        XCTAssertTrue(store.dirty)

        // キャンセル does not take a choice back.
        try settings.selectFontSize(24)
        let large = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(systemFont, large, [PanelAppearance.fontSize: 24]))
        try settings.press("キャンセル")
        XCTAssertFalse(settings.window.isVisible)
        XCTAssertEqual(try Data(contentsOf: file), large)
        settings = SettingsWindow()
        try settings.press("入力外観")
        XCTAssertEqual(try settings.fontSizePopUp().titleOfSelectedItem, "24 pt")
        // Choosing what is shown saves nothing.
        try settings.selectFontSize(24)
        try settings.choose("ダーク")
        XCTAssertEqual(try Data(contentsOf: file), large)
        // 適用 saves what is left: the page shown.
        try settings.press("適用")
        XCTAssertNil(MKSettingsFileDifference(large, try Data(contentsOf: file), [
            "settings_dialog_category": Category.appearance.rawValue
        ]))
    }

    /// Another page has an edit not yet applied.
    @MainActor private func checkChoosingBesideOtherEdits(_ file: URL) throws {
        let other = "use_history_suggest"
        for apply in [true, false] {
            let store = SettingsStore()
            let edited = !store.bool(other)
            store.set(other, edited)
            let settings = SettingsWindow(store: store)
            defer { settings.window.close() }
            try settings.press("入力外観")
            let before = try Data(contentsOf: file)
            let size = store.number(PanelAppearance.fontSize) == 12 ? 13 : 12
            try settings.selectFontSize(size)
            let chosen = try Data(contentsOf: file)
            // The size alone; the other edit waits.
            XCTAssertNil(MKSettingsFileDifference(before, chosen, [PanelAppearance.fontSize: size]))
            XCTAssertTrue(store.dirty)
            XCTAssertEqual(store.bool(other), edited)
            if apply {
                try settings.press("適用")
                XCTAssertNil(MKSettingsFileDifference(chosen, try Data(contentsOf: file), [other: edited]))
                XCTAssertFalse(store.dirty)
            } else {
                try settings.press("キャンセル")
                XCTAssertEqual(try Data(contentsOf: file), chosen)
                let saved = SettingsStore()
                XCTAssertEqual(saved.number(PanelAppearance.fontSize), size)
                XCTAssertEqual(saved.bool(other), !edited)
            }
        }
    }

    /// 初期値に戻す was pressed and not yet applied. Only what is chosen is
    /// saved: the other panel settings, shown as their defaults, wait with
    /// the reset.
    @MainActor private func checkChoosingWhileResetWaits(_ file: URL) throws {
        let other = "use_history_suggest"
        for apply in [true, false] {
            let store = SettingsStore()
            let defaults = store.client.defaults()
            let initial = try XCTUnwrap(defaults[other] as? Bool)
            let defaultTheme = try XCTUnwrap(defaults[PanelAppearance.theme] as? Int)
            let theme = defaultTheme == 1 ? 0 : 1
            store.set(other, !initial)
            store.set(PanelAppearance.theme, theme)
            XCTAssertTrue(store.save(), store.error ?? "")
            let size = store.number(PanelAppearance.fontSize) == 18 ? 20 : 18
            store.reset()
            let settings = SettingsWindow(store: store)
            defer { settings.window.close() }
            try settings.press("入力外観")
            let before = try Data(contentsOf: file)
            try settings.selectFontSize(size)
            // The panel takes the size at once, alone; the reset still waits.
            XCTAssertNil(MKSettingsFileDifference(before, try Data(contentsOf: file), [
                PanelAppearance.fontSize: size
            ]))
            XCTAssertTrue(store.dirty)
            if apply {
                try settings.press("適用")
                let reset = SettingsStore()
                XCTAssertEqual(reset.number(PanelAppearance.fontSize), size, "the reset keeps the choice")
                XCTAssertEqual(reset.bool(other), initial)
                XCTAssertEqual(reset.number(PanelAppearance.theme), defaultTheme)
                XCTAssertFalse(store.dirty)
            } else {
                let saved = try Data(contentsOf: file)
                try settings.press("キャンセル")
                XCTAssertEqual(try Data(contentsOf: file), saved)
                let kept = SettingsStore()
                XCTAssertEqual(kept.number(PanelAppearance.fontSize), size)
                XCTAssertEqual(kept.bool(other), !initial)
                XCTAssertEqual(kept.number(PanelAppearance.theme), theme, "the reset was not applied")
            }
        }
    }

    @MainActor private func prepareAppearanceSettings() throws {
        let initial = SettingsStore()
        initial.set("settings_dialog_category", Category.general.rawValue)
        initial.set(PanelAppearance.fontSize, 15)
        initial.set(PanelAppearance.theme, 0)
        initial.set(PanelAppearance.font, "Hiragino Mincho ProN")
        XCTAssertTrue(initial.save(), initial.error ?? "")
        // Values of no choice are shown as the nearest one, the larger of two equally near.
        XCTAssertEqual(PanelAppearance.fontSize(15), 16)
        XCTAssertEqual(PanelAppearance.fontSize(0), 11)
        XCTAssertEqual(PanelAppearance.fontSize(22), 24)
        XCTAssertEqual(PanelAppearance.fontSize(211), 24)
        XCTAssertEqual(PanelAppearance.theme(2), 4)
        // A page open before the update opens as the page that took it over.
        XCTAssertEqual((0...7).map { Category(stored: $0) },
                       [.general, .dictionary, .conversion, .appearance, .conversion, .privacy, .general, .general])
    }
}
