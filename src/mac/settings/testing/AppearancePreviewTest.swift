// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsAppearancePreview
import SettingsTestSession

private func descendants(_ root: NSView) -> [NSView] {
    root.subviews.flatMap { [$0] + descendants($0) }
}

private func renderedColorCount(_ view: NSView, red: Bool) throws -> Int {
    let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: image)
    var count = 0
    for y in stride(from: 0, to: image.pixelsHigh, by: 3) {
        for x in stride(from: 0, to: image.pixelsWide, by: 3) {
            guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            // AppKit color-matches the cached bitmap to the display profile.
            let primary = red ? c.redComponent : c.greenComponent
            let other = red ? c.greenComponent : c.redComponent
            if primary - max(other, c.blueComponent) > 0.45 { count += 1 }
        }
    }
    return count
}

final class AppearancePreviewTest: XCTestCase {
    @MainActor func testUnappliedAppearance() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }
        let file = directory.appendingPathComponent("config1.db")
        let saved = try Data(contentsOf: file)
        let store = SettingsStore()
        XCTAssertTrue(store.loaded)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 590),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let page = NSHostingView(rootView: ScrollView { AppearancePage(store: store) })
        window.contentView = page
        func refresh() {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
            window.displayIfNeeded()
            page.layoutSubtreeIfNeeded()
        }
        refresh()
        let candidate = try XCTUnwrap(descendants(page).first { $0.className == "CandidateView" })
        let original = candidate.frame.size
        let initialSize = store.number("candidate_window_size_percent")
        let sizeField = try XCTUnwrap(descendants(page).compactMap { $0 as? NSTextField }.first {
            $0.isEditable && $0.stringValue == String(initialSize)
        })
        XCTAssertTrue(window.makeFirstResponder(sizeField))
        let editor = try XCTUnwrap(sizeField.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("150", replacementRange: editor.selectedRange())
        refresh()
        XCTAssertEqual(store.number("candidate_window_size_percent"), 150)
        XCTAssertGreaterThan(candidate.frame.height, original.height)
        window.makeFirstResponder(nil)
        store.set("candidate_window_color_theme", 2)
        store.set("candidate_window_custom_color_palette.background_color", 0xff0000)
        refresh()
        XCTAssertGreaterThan(try renderedColorCount(candidate, red: true), 30)
        store.set("candidate_window_custom_color_palette.background_color", 0x00ff00)
        store.set("candidate_window_size_percent", 200)
        store.set("candidate_window_opacity_percent", 65)
        refresh()
        XCTAssertGreaterThan(try renderedColorCount(candidate, red: false), 30)
        XCTAssertEqual(try renderedColorCount(candidate, red: true), 0)
        XCTAssertGreaterThan(candidate.frame.height, original.height)
        XCTAssertEqual(candidate.alphaValue, 0.65, accuracy: 0.001)

        // Render the other states in the same embedded AppKit view used by the tab.
        let preview = MKAppearancePreview(frame: NSRect(x: 0, y: 0, width: 460, height: 240))
        window.contentView = preview
        func update(_ kind: String, _ state: String = "reading") {
            let values = RendererPreview(store: store, kind: kind).values
            preview.update(withValues: values, kind: kind, state: state, dark: false)
            preview.layoutSubtreeIfNeeded()
        }
        func visible(_ name: String) -> NSView? {
            descendants(preview).first { $0.className == name && !$0.isHiddenOrHasHiddenAncestor }
        }
        store.set("suggest_window_color_theme", 3)
        update("suggest")
        let suggestion = try XCTUnwrap(visible("CandidateView"))
        XCTAssertGreaterThan(try renderedColorCount(suggestion, red: false), 30)
        let passiveHeight = suggestion.frame.height
        update("suggest", "prediction")
        XCTAssertGreaterThan(suggestion.frame.height, passiveHeight)

        store.set("ruby_window_placement_mode", 0)
        update("ruby")
        let ruby = try XCTUnwrap(visible("RubyView"))
        let followingY = ruby.frame.minY
        store.set("ruby_window_composition_gap", 25)
        update("ruby")
        XCTAssertLessThan(ruby.frame.minY, followingY)
        store.set("ruby_window_placement_mode", 1)
        store.set("ruby_window_fixed_y_percent", 20)
        update("ruby")
        let top = ruby.frame.minY
        store.set("ruby_window_fixed_y_percent", 70)
        update("ruby")
        XCTAssertGreaterThan(ruby.frame.minY, top)
        store.set("ruby_window_fixed_wrap_width_percent", 100)
        update("ruby")
        let wideHeight = ruby.frame.height
        store.set("ruby_window_fixed_wrap_width_percent", 40)
        update("ruby")
        XCTAssertGreaterThan(ruby.frame.height, wideHeight)

        store.set("show_conversion_status_indicator", true)
        store.set("conversion_status_indicator_style.reading_color", 0xff0000)
        store.set("conversion_status_indicator_style.zenz_color", 0x00ff00)
        update("status")
        let indicator = try XCTUnwrap(visible("MozcotStatusView"))
        XCTAssertGreaterThan(try renderedColorCount(indicator, red: true), 2)
        let indicatorX = indicator.frame.minX
        store.set("conversion_status_indicator_style.offset_x", 28)
        update("status", "zenz")
        XCTAssertGreaterThan(indicator.frame.minX, indicatorX)
        XCTAssertGreaterThan(try renderedColorCount(indicator, red: false), 2)
        store.set("show_conversion_status_indicator", false)
        update("status")
        XCTAssertNil(visible("MozcotStatusView"))
        XCTAssertEqual(try Data(contentsOf: file), saved)

        func openPage(_ store: SettingsStore) {
            let page = NSHostingView(rootView: ScrollView { AppearancePage(store: store) })
            window.contentView = page
            page.layoutSubtreeIfNeeded()
        }
        func picker(endingWith label: String) throws -> NSSegmentedControl {
            let page = try XCTUnwrap(window.contentView)
            return try XCTUnwrap(descendants(page).compactMap { $0 as? NSSegmentedControl }.first {
                $0.segmentCount > 0 && $0.label(forSegment: $0.segmentCount - 1) == label
            })
        }
        func select(_ index: Int, in label: String) throws {
            let control = try picker(endingWith: label)
            control.selectedSegment = index
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let editing = SettingsStore()
        openPage(editing)
        XCTAssertEqual(try picker(endingWith: "ルビウィンドウ").selectedSegment, 0)
        try select(2, in: "ルビウィンドウ")
        XCTAssertTrue(editing.dirty)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertTrue(editing.save(), editing.error ?? "save")

        let reopened = SettingsStore()
        openPage(reopened)
        XCTAssertEqual(try picker(endingWith: "ルビウィンドウ").selectedSegment, 2)
        try select(1, in: "ルビウィンドウ")
        try select(1, in: "候補選択中")
        try select(3, in: "Zenz適用済み")
        reopened.indicatorPreset = 1
        XCTAssertEqual(reopened.number("conversion_status_indicator_style.height"), 14)
        let beforeSave = SettingsStore()
        XCTAssertEqual(beforeSave.number("appearance_editor_window"), 2)
        XCTAssertFalse(beforeSave.bool("suggest_preview_candidate_selected"))
        XCTAssertEqual(beforeSave.number("indicator_preview_state"), 0)
        XCTAssertEqual(beforeSave.indicatorPreset, 0)
        XCTAssertTrue(reopened.save(), reopened.error ?? "save")

        let committed = SettingsStore()
        openPage(committed)
        XCTAssertEqual(try picker(endingWith: "候補選択中").selectedSegment, 1)
        XCTAssertEqual(try picker(endingWith: "Zenz適用済み").selectedSegment, 3)
        XCTAssertEqual(committed.indicatorPreset, 1)
        committed.indicatorPreset = -1
        XCTAssertTrue(committed.save())
        let custom = SettingsStore()
        XCTAssertEqual(custom.indicatorPreset, -1)
        XCTAssertEqual(custom.number("conversion_status_indicator_style.height"), 14)
        custom.indicatorPreset = 2
        XCTAssertEqual(custom.number("conversion_status_indicator_style.width"), 84)
        custom.set("conversion_status_indicator_style.width", 85)
        XCTAssertEqual(custom.indicatorPreset, -1)
        custom.indicatorPreset = 0
        XCTAssertTrue(custom.save())
        XCTAssertEqual(SettingsStore().indicatorPreset, 0)
    }
}
