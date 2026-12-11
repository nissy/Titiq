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
        // The test session starts with Zenz off; the IME always has it on.
        store.set("use_zenz_live_correction", true)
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

        // The list while typing follows the kinds of suggestion. With live
        // conversion a result that only repeats the text is not shown.
        let kinds = ["use_history_suggest", "use_dictionary_suggest", "use_realtime_conversion"]
        let saved = kinds.map { store.bool($0) }
        func lists(_ history: Bool, _ dictionary: Bool, _ result: Bool, live: Bool) -> Int {
            zip(kinds, [history, dictionary, result]).forEach { store.set($0, $1) }
            store.set("use_live_conversion", live)
            update()
            return visible("CandidateView").count
        }
        XCTAssertEqual(lists(false, false, false, live: true), 1)
        XCTAssertEqual(lists(true, false, false, live: true), 2)
        XCTAssertEqual(lists(false, true, true, live: true), 1)
        XCTAssertEqual(lists(false, false, true, live: false), 1)
        XCTAssertEqual(lists(false, true, false, live: false), 2)
        XCTAssertEqual(lists(true, false, false, live: false), 2)
        zip(kinds, saved).forEach { store.set($0, $1) }
        store.set("use_live_conversion", true)
        // Without live conversion the text stays as typed.
        store.set("use_live_conversion", false)
        XCTAssertNotEqual(try picture(), all)
        store.set("use_live_conversion", true)
        XCTAssertEqual(try picture(), all)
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
