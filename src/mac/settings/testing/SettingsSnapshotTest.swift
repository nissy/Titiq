// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

/// Draws every page of the settings window into PNG files, for looking at a
/// change of the settings without installing anything. The files are in the
/// test's outputs.zip (bazel-testlogs/mac/settings/settings_snapshot_test).
@MainActor
final class SettingsSnapshotTest: XCTestCase {
    private var window: NSWindow!

    private func refresh() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func show(_ store: SettingsStore, dark: Bool, details: Bool = false) {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: SettingsView(store: store) {}
            .environment(\.accessibilityEnabled, true).environment(\.detailsOpen, details))
        window.setContentSize(NSSize(width: 900, height: 1100))
        window.orderBack(nil)
        refresh()
    }

    private func write(_ name: String, to directory: URL) throws {
        let view = try XCTUnwrap(window.contentView)
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(data.count, 10_000, name)
        try data.write(to: directory.appendingPathComponent(name + ".png"))
    }

    func testEveryPage() throws {
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: profile) }
        let session = try XCTUnwrap(MKTestSession(directory: profile.path))
        defer { session.shutdown() }
        let outputs = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_UNDECLARED_OUTPUTS_DIR"]
            ?? NSTemporaryDirectory())

        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 1100),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let store = SettingsStore()
        XCTAssertTrue(store.loaded)
        // The test profile turns live conversion off; show what a new user gets.
        store.reset()
        for category in Category.allCases {
            store.set("settings_dialog_category", category.rawValue)
            show(store, dark: false)
            try write("\(category.rawValue)_\(category)", to: outputs)
            show(store, dark: false, details: true)
            try write("\(category.rawValue)_\(category)_details", to: outputs)
        }
        try writeAppearance(store, to: outputs)
        store.reload()
        store.set("use_history_suggest", false)
        store.set("settings_dialog_category", Category.dictionary.rawValue)
        show(store, dark: false)
        try write("history_pending", to: outputs)
        store.set("config_recovery_required", true)
        show(store, dark: false)
        try write("history_recovery", to: outputs)
    }

    private func writeAppearance(_ store: SettingsStore, to outputs: URL) throws {
        // The appearance page in each of its settings.
        store.set("settings_dialog_category", Category.appearance.rawValue)
        for (theme, themeName) in [(4, "auto"), (0, "light"), (1, "dark")] {
            // The ends of the sizes and the standard one.
            for size in [11, 14, 24] {
                store.set(PanelAppearance.theme, theme)
                store.set(PanelAppearance.fontSize, size)
                show(store, dark: false)
                try write("appearance_\(themeName)_\(size)pt", to: outputs)
            }
        }
        store.set(PanelAppearance.theme, 4)
        store.set(PanelAppearance.fontSize, 14)
        store.set(PanelAppearance.font, "Hiragino Mincho ProN")
        show(store, dark: true)
        try write("appearance_dark_window_mincho", to: outputs)
        // Features off: no correction, no number keys.
        store.set(PanelAppearance.font, "")
        store.set("use_spelling_correction", false)
        store.set("selection_shortcut", 0)
        show(store, dark: false)
        try write("appearance_features_off", to: outputs)
        for category in [Category.conversion, .dictionary, .privacy] {
            store.set("use_live_conversion", false)
            store.set("auto_history_suggest", false)
            store.set("use_dictionary_suggest", false)
            store.set("use_realtime_conversion", false)
            store.set("settings_dialog_category", category.rawValue)
            show(store, dark: false)
            try write("off_\(category)", to: outputs)
        }
    }
}
