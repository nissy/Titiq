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
            window.contentView?.layoutSubtreeIfNeeded()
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
        editor.selectAll(nil)
        for digit in "175" {
            editor.insertText(String(digit), replacementRange: editor.selectedRange())
            refresh()
        }
        XCTAssertEqual(editor.string, "175")
        XCTAssertEqual(store.number("candidate_window_size_percent"), 175)
        editor.selectAll(nil)
        editor.insertText("999", replacementRange: editor.selectedRange())
        refresh()
        XCTAssertEqual(store.number("candidate_window_size_percent"), 300)
        window.makeFirstResponder(nil)
        refresh()
        XCTAssertEqual(sizeField.stringValue, "300")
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
        func update(_ kind: String, _ state: String = "reading", dark: Bool = false) {
            let values = RendererPreview(store: store, kind: kind).values
            preview.update(withValues: values, kind: kind, state: state, dark: dark)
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

        // Switching the system theme must repaint AUTO and FOLLOW_CANDIDATE,
        // even when no preference changed. Explicit themes ignore that switch.
        store.set("candidate_window_color_theme", 4)
        store.set("ruby_window_color_theme", 3)
        func bitmap(_ kind: String, _ viewName: String, dark: Bool) throws -> Data {
            update(kind, dark: dark)
            let view = try XCTUnwrap(visible(viewName))
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            return try XCTUnwrap(image.tiffRepresentation)
        }
        for (kind, viewName) in [("candidate", "CandidateView"), ("suggest", "CandidateView"), ("ruby", "RubyView")] {
            let light = try bitmap(kind, viewName, dark: false)
            let dark = try bitmap(kind, viewName, dark: true)
            XCTAssertNotEqual(light, dark, kind)
            store.set("candidate_window_color_theme", 1)
            XCTAssertEqual(try bitmap(kind, viewName, dark: false), dark, kind)
            store.set("candidate_window_color_theme", 0)
            XCTAssertEqual(try bitmap(kind, viewName, dark: true), light, kind)
            store.set("candidate_window_color_theme", 4)
        }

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
        func editSize(from old: Int, to new: Int) throws {
            refresh()
            let root = try XCTUnwrap(window.contentView)
            let fields = descendants(root).compactMap { $0 as? NSTextField }.filter(\.isEditable)
            let input = try XCTUnwrap(fields.first { $0.stringValue == String(old) },
                                      "Expected \(old) in the size field, found \(fields.map(\.stringValue))")
            XCTAssertTrue(window.makeFirstResponder(input))
            let text = try XCTUnwrap(input.currentEditor() as? NSTextView)
            text.selectAll(nil)
            text.insertText(String(new), replacementRange: text.selectedRange())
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
        reopened.set("candidate_window_size_percent", 147)
        reopened.set("suggest_window_size_percent", 179)
        reopened.set("ruby_window_size_percent", 211)
        try select(0, in: "ルビウィンドウ")
        try editSize(from: 147, to: 153)
        try select(1, in: "ルビウィンドウ")
        try editSize(from: 179, to: 185)
        try select(2, in: "ルビウィンドウ")
        try editSize(from: 211, to: 237)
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
        XCTAssertEqual(committed.number("candidate_window_size_percent"), 153)
        XCTAssertEqual(committed.number("suggest_window_size_percent"), 185)
        XCTAssertEqual(committed.number("ruby_window_size_percent"), 237)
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
        try checkPaletteAndIndicator(window, file: file)
    }

    @MainActor private func checkPaletteAndIndicator(_ window: NSWindow, file: URL) throws {
        let store = SettingsStore()
        store.set("appearance_editor_window", 0)
        store.set("candidate_window_color_theme", 2)
        store.set("candidate_window_shadow_distance", 0)
        store.set("candidate_window_shadow_angle_degrees", 405)
        store.set("candidate_window_font_weight", 651)
        store.set("show_conversion_status_indicator", true)
        store.indicatorPreset = 0
        XCTAssertTrue(store.save(), store.error ?? "")
        let before = try Data(contentsOf: file)
        let weight = AppearancePage(store: store).fontWeight("candidate_window_font_weight")
        XCTAssertEqual(weight.wrappedValue, 700)
        weight.wrappedValue = 800
        weight.wrappedValue = 700
        XCTAssertEqual(store.number("candidate_window_font_weight"), 651)
        XCTAssertFalse(store.dirty)
        func content() -> some View {
            VStack { AppearancePage(store: store) }.fixedSize(horizontal: false, vertical: true)
                .environment(\.accessibilityEnabled, true)
        }
        var page = NSHostingView(rootView: content())
        window.contentView = page
        window.orderBack(nil)
        func refresh() {
            page.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
            page.layoutSubtreeIfNeeded()
        }
        refresh()
        func element(_ name: String) throws -> AnyObject {
            func find(_ item: AnyObject) -> AnyObject? {
                if item.accessibilityIdentifier?() == name || item.accessibilityLabel?() == name { return item }
                for child in item.accessibilityChildren?() ?? [] {
                    if let match = find(child as AnyObject) { return match }
                }
                return nil
            }
            return try XCTUnwrap(find(page), name)
        }
        func press(_ name: String) throws {
            let button = try element(name)
            XCTAssertEqual(button.isAccessibilityEnabled?(), true, name)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, name)
            refresh()
        }
        let angle = try XCTUnwrap(descendants(page).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && $0.placeholderString == "角度" })
        XCTAssertFalse(angle.isEnabled)
        XCTAssertEqual(angle.stringValue, "45")
        try press("↗")
        XCTAssertTrue(angle.isEnabled)
        XCTAssertEqual(store.number("candidate_window_shadow_distance"), 6)
        XCTAssertEqual(store.number("candidate_window_shadow_angle_degrees"), 315)
        try press("●")
        XCTAssertFalse(angle.isEnabled)

        let key = "candidate_window_custom_color_palette.background_color"
        try press("ダーク配色を読み込む")
        XCTAssertEqual(store.number(key), 0x181b20)
        try press("ライト配色を読み込む")
        XCTAssertEqual(store.number(key), 0xffffff)
        for accepted in [false, true] {
            let timer = Timer(timeInterval: 0.04, repeats: true) { timer in
                MainActor.assumeIsolated {
                    guard let panel = NSApp.modalWindow as? NSColorPanel else { return }
                    timer.invalidate()
                    panel.color = NSColor(srgbRed: 0x12/255.0, green: 0x34/255.0, blue: 0x56/255.0, alpha: 1)
                    XCTAssertEqual(store.number(key), 0xffffff)
                    let title = accepted ? "決定" : "キャンセル"
                    if let controls = panel.accessoryView,
                       let button = descendants(controls).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) {
                        button.performClick(nil)
                    } else {
                        XCTFail(title)
                        NSApp.stopModal(withCode: .cancel)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            try press(key)
            XCTAssertEqual(store.number(key), accepted ? 0x123456 : 0xffffff)
        }
        store.set("candidate_window_color_theme", 1)
        refresh()
        XCTAssertEqual(try element(key).isAccessibilityEnabled?(), false)
        XCTAssertTrue(AppearanceFonts.families.all.contains("Menlo"))
        XCTAssertFalse(AppearanceFonts.families.japanese.contains("Menlo"))

        func presetControl() throws -> NSSegmentedControl {
            try XCTUnwrap(descendants(page).compactMap { $0 as? NSSegmentedControl }.first {
                $0.segmentCount == 4 && $0.label(forSegment: 3) == "詳細"
            })
        }
        var picker = try presetControl()
        func choose(_ segment: Int) {
            picker.selectedSegment = segment
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            refresh()
        }
        let height = "conversion_status_indicator_style.height"
        let standardHeight = store.number(height)
        choose(2)
        XCTAssertEqual(store.indicatorPreset, 0)
        XCTAssertEqual(store.number(height), standardHeight)
        page = NSHostingView(rootView: content())
        window.contentView = page
        refresh()
        picker = try presetControl()
        XCTAssertEqual(picker.selectedSegment, 2)
        try press("プリセットを適用")
        XCTAssertEqual(store.indicatorPreset, 1)
        XCTAssertEqual(store.number(height), 14)
        choose(0)
        XCTAssertEqual(store.indicatorPreset, -1)
        XCTAssertEqual(try element("プリセットを適用").isAccessibilityEnabled?(), false)
        choose(3)
        XCTAssertEqual(store.number(height), 14)
        try press("プリセットを適用")
        XCTAssertEqual(store.number(height), 27)
        store.set("show_conversion_status_indicator", false)
        refresh()
        XCTAssertFalse(picker.isEnabled)
        let samples = descendants(page).filter { $0.className == "MozcotStatusView" && !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(samples.count, 4)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.save(), store.error ?? "")
        let reopened = SettingsStore()
        XCTAssertEqual(reopened.indicatorPreset, 2)
        XCTAssertFalse(reopened.bool("show_conversion_status_indicator"))
        XCTAssertEqual(reopened.number(key), 0x123456)
        reopened.pendingIndicatorPreset = 1
        reopened.set("show_conversion_status_indicator", true)
        XCTAssertTrue(reopened.save(), reopened.error ?? "")
        XCTAssertEqual(reopened.pendingIndicatorPreset, 1)
        reopened.reload()
        XCTAssertNil(reopened.pendingIndicatorPreset)
        reopened.pendingIndicatorPreset = 0
        reopened.reset()
        XCTAssertNil(reopened.pendingIndicatorPreset)
    }
}
