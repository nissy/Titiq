// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsAppearancePreview
import SettingsTestSession

/// The preview of the input panel follows the settings being edited, before
/// they are saved, and shows what each feature brings with it.
@MainActor
final class AppearancePreviewTest: XCTestCase {
    private var store: SettingsStore!
    private var preview: MKAppearancePreview!

    private func descendants(_ root: NSView) -> [NSView] {
        root.subviews.flatMap { [$0] + descendants($0) }
    }
    private func visible(_ name: String) -> [NSView] {
        descendants(preview).filter { $0.className == name && !$0.isHiddenOrHasHiddenAncestor }
    }
    private func update(dark: Bool = false) {
        preview.update(withValues: PanelPreview(store: store).values, dark: dark)
        preview.needsLayout = true
        preview.layoutSubtreeIfNeeded()
    }
    private func bitmap(_ view: NSView) throws -> Data {
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return try XCTUnwrap(image.tiffRepresentation)
    }
    private func picture(dark: Bool = false) throws -> Data {
        update(dark: dark)
        return try bitmap(preview)
    }

    func testPreviewFollowsUnsavedSettings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }
        let file = directory.appendingPathComponent("config1.db")
        let saved = try Data(contentsOf: file)
        store = SettingsStore()
        XCTAssertTrue(store.loaded)
        store.set("use_live_conversion", true)
        store.set("show_reading_only_panel", true)
        store.set("use_history_suggest", true)
        store.set("use_spelling_correction", true)
        store.set("selection_shortcut", 1)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 260),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        preview = MKAppearancePreview(frame: NSRect(x: 0, y: 0, width: 640, height: 260))
        window.contentView = preview

        try checkThemes()
        try checkSizes()
        try checkFont()
        try checkFeatures()
        try checkTypingPanel()
        try checkOlderProfiles()
        // Nothing of this was saved.
        XCTAssertEqual(try Data(contentsOf: file), saved)
    }

    private func checkThemes() throws {
        store.set(PanelAppearance.theme, 4)
        let light = try picture(dark: false)
        let dark = try picture(dark: true)
        XCTAssertNotEqual(light, dark)
        // A chosen theme does not follow the system.
        store.set(PanelAppearance.theme, 1)
        XCTAssertEqual(try picture(dark: false), dark)
        store.set(PanelAppearance.theme, 0)
        XCTAssertEqual(try picture(dark: true), light)
        store.set(PanelAppearance.theme, 4)
    }

    private func checkSizes() throws {
        var heights: [CGFloat] = []
        for size in PanelAppearance.fontSizes {
            store.set(PanelAppearance.fontSize, size)
            update()
            heights.append(try XCTUnwrap(visible("RubyView").map(\.frame.height).max()))
        }
        // The panels grow with the text, each size a little more.
        XCTAssertEqual(heights, heights.sorted())
        XCTAssertEqual(Set(heights).count, PanelAppearance.fontSizes.count)
        store.set(PanelAppearance.fontSize, 14)
        // The change is drawn at once, not only after a second layout.
        let first = try picture()
        XCTAssertEqual(try picture(), first)
    }

    private func checkFont() throws {
        store.set(PanelAppearance.font, "")
        let system = try picture()
        store.set(PanelAppearance.font, "Hiragino Mincho ProN")
        XCTAssertNotEqual(try picture(), system)
        store.set(PanelAppearance.font, "")
        XCTAssertEqual(try picture(), system, "back to the system font")
        // A font that is not installed falls back to the system font.
        store.set(PanelAppearance.font, "No Such Font For Titiq")
        XCTAssertEqual(try picture(), system)
        store.set(PanelAppearance.font, "")
    }

    private func checkFeatures() throws {
        update()
        XCTAssertEqual(visible("RubyView").count, 2)
        XCTAssertEqual(visible("CandidateView").count, 2)
        // No tag tells how the text was converted, with live conversion or without.
        XCTAssertTrue(visible("TitiqStatusView").isEmpty)
        let all = try picture()
        store.set("use_live_conversion", false)
        update()
        XCTAssertTrue(visible("TitiqStatusView").isEmpty)
        store.set("use_live_conversion", true)

        // The correction and the number keys are drawn only with their features.
        for (key, off) in [("use_spelling_correction", false as Any), ("selection_shortcut", 0)] {
            let enabled = store.values[key]
            store.set(key, off)
            XCTAssertNotEqual(try picture(), all, key)
            store.set(key, enabled as Any)
        }
        XCTAssertEqual(try picture(), all)

        // Without live conversion the text stays as typed.
        store.set("use_live_conversion", false)
        XCTAssertNotEqual(try picture(), all)
        store.set("use_live_conversion", true)
        XCTAssertEqual(try picture(), all)
    }

    /// A setting of the typing panel and what it shows while typing.
    private struct Row {
        let live, alone, history, dictionary, correction, panel, list: Bool
    }

    // The dictionary contributes the conversion of the whole example.
    private static let typingTable = [
        Row(live: false, alone: false, history: false, dictionary: false, correction: false, panel: false, list: false),
        Row(live: false, alone: true, history: false, dictionary: false, correction: false, panel: false, list: false),
        Row(live: false, alone: true, history: false, dictionary: false, correction: true, panel: false, list: false),
        Row(live: false, alone: false, history: true, dictionary: false, correction: false, panel: true, list: true),
        Row(live: false, alone: false, history: false, dictionary: true, correction: false, panel: true, list: true),
        Row(live: true, alone: true, history: false, dictionary: false, correction: false, panel: true, list: false),
        Row(live: true, alone: false, history: false, dictionary: false, correction: false, panel: false, list: false),
        Row(live: true, alone: false, history: false, dictionary: true, correction: false, panel: false, list: false),
        Row(live: true, alone: false, history: true, dictionary: false, correction: false, panel: true, list: true),
        Row(live: true, alone: false, history: false, dictionary: false, correction: true, panel: true, list: false),
        Row(live: true, alone: false, history: true, dictionary: true, correction: false, panel: true, list: true)
    ]

    /// While typing, the example shows what the IME shows with these settings
    /// (CandidateController, ShowsPanelWhileTyping): the panel opens with the
    /// reading alone only with live conversion and when set so; otherwise
    /// only new suggestions or the correction line open it. Choosing always shows it.
    private func checkTypingPanel() throws {
        let keys = ["use_live_conversion", "show_reading_only_panel", "use_history_suggest",
                    "use_dictionary_suggest", "use_realtime_conversion", "use_spelling_correction",
                    "suggestions_size", "presentation_mode"]
        let saved = keys.map { store.values[$0] }
        defer { zip(keys, saved).forEach { store.set($0, $1 as Any) } }
        checkTypingTable()
        checkHistoryLimits()
        checkTypingSuggestions()
        try checkTypingNothing()
    }

    /// Panels and lists seen while typing, beside the one while choosing.
    private func typing() -> (panel: Bool, list: Bool) {
        update()
        return (visible("RubyView").count == 2, visible("CandidateView").count == 2)
    }

    private func checkTypingTable() {
        for row in Self.typingTable {
            store.set("use_live_conversion", row.live)
            store.set("show_reading_only_panel", row.alone)
            store.set("use_history_suggest", row.history)
            store.set("use_dictionary_suggest", row.dictionary)
            store.set("use_spelling_correction", row.correction)
            let shown = typing()
            XCTAssertEqual(shown.panel, row.panel, "panel: \(row)")
            XCTAssertEqual(shown.list, row.list, "list: \(row)")
        }
    }

    private func checkHistoryLimits() {
        store.set("use_live_conversion", false)
        store.set("use_dictionary_suggest", false)
        store.set("use_history_suggest", true)
        let limits: [(String, Any)] = [
            ("history_learning_level", 2),
            ("incognito_mode", true), ("presentation_mode", true)
        ]
        for (key, blocked) in limits {
            let saved = store.values[key] ?? false
            store.set(key, blocked)
            XCTAssertFalse(typing().list, key)
            store.set(key, saved)
            XCTAssertTrue(typing().list, key)
        }
    }

    private func checkTypingSuggestions() {
        // The stored flag no longer controls the presence of the conversion.
        store.set("use_live_conversion", false)
        store.set("use_history_suggest", false)
        store.set("use_spelling_correction", false)
        for previous in [false, true] {
            store.set("use_realtime_conversion", previous)
            XCTAssertNil(PanelPreview(store: store).values["use_realtime_conversion"])
            for dictionary in [false, true] {
                store.set("use_dictionary_suggest", dictionary)
                XCTAssertEqual(typing().list, dictionary)
            }
        }
        store.set("presentation_mode", true)
        XCTAssertFalse(typing().panel)
        store.set("presentation_mode", false)

        // No more suggestions than the count set: the history comes first.
        store.set("use_history_suggest", true)
        store.set("use_dictionary_suggest", true)
        func height(_ count: Int) -> CGFloat {
            store.set("suggestions_size", count)
            update()
            return visible("CandidateView").map(\.frame.height).min() ?? 0
        }
        XCTAssertLessThan(height(1), height(2))
        XCTAssertEqual(height(2), height(9))

        // With live conversion the second row repeats the preedit. The
        // first remains visible, with a single row even at the largest limit.
        store.set("use_live_conversion", true)
        XCTAssertTrue(typing().list)
        XCTAssertEqual(height(1), height(9))
        store.set("use_history_suggest", false)
        XCTAssertFalse(typing().list)
    }

    private func checkTypingNothing() throws {
        // Nothing while typing: the choosing example stays as it was.
        store.set("use_live_conversion", true)
        store.set("show_reading_only_panel", true)
        store.set("use_history_suggest", false)
        store.set("use_dictionary_suggest", false)
        store.set("use_spelling_correction", false)
        update()
        let choosing = try XCTUnwrap(visible("CandidateView").first).frame
        store.set("show_reading_only_panel", false)
        XCTAssertFalse(typing().panel)
        XCTAssertEqual(try XCTUnwrap(visible("CandidateView").first).frame.size, choosing.size)
    }

    /// Choices of older versions are drawn as the nearest ones (what the renderer
    /// makes of the other settings of those versions: renderer_style_config_test).
    private func checkOlderProfiles() throws {
        let plain = try picture()
        // A custom theme and a size of no choice are shown as what the panel uses.
        store.set(PanelAppearance.theme, 2)
        store.set(PanelAppearance.fontSize, 15)
        let nearest = try picture()
        store.set(PanelAppearance.theme, 4)
        store.set(PanelAppearance.fontSize, 16)
        XCTAssertEqual(try picture(), nearest)
        XCTAssertEqual(PanelAppearance.theme(2), 4)
        XCTAssertEqual(PanelAppearance.fontSize(15), 16)
        XCTAssertEqual(PanelAppearance.fontSize(17), 18)
        XCTAssertEqual(PanelAppearance.fontSize(300), 24)
        XCTAssertEqual(PanelAppearance.fontSize(0), 11)
        store.set(PanelAppearance.fontSize, 14)
        XCTAssertEqual(try picture(), plain)
    }
}
