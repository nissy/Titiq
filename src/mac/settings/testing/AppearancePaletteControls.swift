// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

@MainActor
final class AppearancePaletteControls {
    let store: SettingsStore
    let window: NSWindow
    let backgroundKey = "candidate_window_custom_color_palette.background_color"
    private lazy var page: NSView = NSHostingView(rootView: content())

    init(store: SettingsStore, window: NSWindow) {
        self.store = store
        self.window = window
    }

    func open() {
        window.contentView = page
        window.orderBack(nil)
        refresh()
    }

    private func content() -> some View {
        VStack { AppearancePage(store: store) }.fixedSize(horizontal: false, vertical: true)
            .environment(\.accessibilityEnabled, true)
    }

    private func refresh() {
        page.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
        page.layoutSubtreeIfNeeded()
    }

    private func element(_ name: String) throws -> AnyObject {
        func find(_ item: AnyObject) -> AnyObject? {
            if item.accessibilityIdentifier?() == name || item.accessibilityLabel?() == name { return item }
            for child in item.accessibilityChildren?() ?? [] {
                if let match = find(child as AnyObject) { return match }
            }
            return nil
        }
        return try XCTUnwrap(find(page), name)
    }

    private func press(_ name: String) throws {
        let button = try element(name)
        XCTAssertEqual(button.isAccessibilityEnabled?(), true, name)
        XCTAssertEqual(button.accessibilityPerformPress?(), true, name)
        refresh()
    }

    func checkShadowAngle() throws {
        let angle = try XCTUnwrap(appearanceDescendants(page).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && $0.placeholderString == "角度" })
        XCTAssertFalse(angle.isEnabled)
        XCTAssertEqual(angle.stringValue, "45")
        try press("↗")
        XCTAssertTrue(angle.isEnabled)
        XCTAssertEqual(store.number("candidate_window_shadow_distance"), 6)
        XCTAssertEqual(store.number("candidate_window_shadow_angle_degrees"), 315)
        try press("●")
        XCTAssertFalse(angle.isEnabled)
    }

    func checkPalette() throws {
        try press("ダーク配色を読み込む")
        XCTAssertEqual(store.number(backgroundKey), 0x181b20)
        try press("ライト配色を読み込む")
        XCTAssertEqual(store.number(backgroundKey), 0xffffff)
        for accepted in [false, true] {
            let timer = Timer(timeInterval: 0.04, repeats: true) { timer in
                MainActor.assumeIsolated {
                    guard let panel = NSApp.modalWindow as? NSColorPanel else { return }
                    timer.invalidate()
                    panel.color = NSColor(srgbRed: 0x12/255.0, green: 0x34/255.0, blue: 0x56/255.0, alpha: 1)
                    XCTAssertEqual(self.store.number(self.backgroundKey), 0xffffff)
                    let title = accepted ? "決定" : "キャンセル"
                    if let controls = panel.accessoryView,
                       let button = appearanceDescendants(controls).compactMap({ $0 as? NSButton })
                           .first(where: { $0.title == title }) {
                        button.performClick(nil)
                    } else {
                        XCTFail(title)
                        NSApp.stopModal(withCode: .cancel)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            try press(backgroundKey)
            XCTAssertEqual(store.number(backgroundKey), accepted ? 0x123456 : 0xffffff)
        }
        store.set("candidate_window_color_theme", 1)
        refresh()
        XCTAssertEqual(try element(backgroundKey).isAccessibilityEnabled?(), false)
        XCTAssertTrue(AppearanceFonts.families.all.contains("Menlo"))
        XCTAssertFalse(AppearanceFonts.families.japanese.contains("Menlo"))
    }

    func checkIndicator() throws {
        func presetControl() throws -> NSSegmentedControl {
            try XCTUnwrap(appearanceDescendants(page).compactMap { $0 as? NSSegmentedControl }.first {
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
        let samples = appearanceDescendants(page).filter {
            $0.className == "MozcotStatusView" && !$0.isHiddenOrHasHiddenAncestor
        }
        XCTAssertEqual(samples.count, 4)
    }
}
