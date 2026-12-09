// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import XCTest
import SettingsTestSession

@MainActor
final class InputPageParityTest: XCTestCase {
    private var window: NSWindow!
    private var shown: SettingsStore!
    private let futureBit = 1 << 24
    private let longProfile = String(repeating: "a", count: 135)

    /// The controls of the input pages, saved and loaded again. The buttons of
    /// the window (適用, キャンセル, OK) are operated in SettingsLifecycleTest and
    /// SettingsWindowTest; here they stand for saving and for leaving unsaved.
    func testInputControlsAcrossSaveAndReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config1.db")
        try Data().write(to: file)
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }

        let store = SettingsStore()
        store.set("use_live_conversion", true)
        store.set("use_zenz_live_correction", true)
        store.set("use_zenz_live_correction_right_context", true)
        store.set("use_direct_commit", false)
        store.set("auto_conversion_key", futureBit | 4)
        store.set("direct_commit_key", futureBit | 256)
        store.set("live_conversion_delay_msec", 1200)
        store.set("zenz_live_correction_profile", longProfile)
        store.set("character_form_rules", [["group": "A", "preedit_character_form": 3], ["group": "ア"]])
        XCTAssertTrue(store.save(), store.error ?? "")

        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 624),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        open(store)
        try checkInputEdits(store, file: file)
        try checkSuggestionCount(file)
    }
}

extension InputPageParityTest {
    private func refresh() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        window.contentView?.layoutSubtreeIfNeeded()
    }
    private func open(_ current: SettingsStore) {
        // Every input page at once, with the folded settings open: the checks
        // go from a control of one page to a control of another.
        shown = current
        window.contentView = NSHostingView(rootView: VStack { InputPage(store: current) }
            .environment(\.accessibilityEnabled, true))
        window.setContentSize(NSSize(width: 900, height: 2600))
        window.orderBack(nil)
        refresh()
    }

    private func controls<T: NSView>(_ type: T.Type) -> [T] {
        func descendants(_ view: NSView) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap(descendants)
        }
        return window.contentView.map(descendants) ?? []
    }
    private func element(_ key: String) throws -> AnyObject {
        func search(_ item: AnyObject) -> AnyObject? {
            if item.accessibilityIdentifier?() == key || item.accessibilityLabel?() == key { return item }
            for child in item.accessibilityChildren?() ?? [] {
                if let match = search(child as AnyObject) { return match }
            }
            return nil
        }
        return try XCTUnwrap(search(try XCTUnwrap(window.contentView)), key)
    }
    private func press(_ key: String) throws {
        // The pages are shown without the window around them: 適用 saves, and
        // キャンセル leaves what was not saved (the next step opens a new store).
        if key == "適用" { XCTAssertTrue(shown.save(), shown.error ?? ""); refresh(); return }
        if key == "キャンセル" { return }
        let item = try element(key)
        XCTAssertEqual(item.isAccessibilityEnabled?(), true, key)
        XCTAssertEqual(item.accessibilityPerformPress?(), true, key)
        refresh()
    }
    private func field(_ placeholder: String) throws -> NSTextField {
        try XCTUnwrap(controls(NSTextField.self).first { $0.placeholderString == placeholder }, placeholder)
    }
    private func replace(_ control: NSTextField, _ text: String, range: NSRange? = nil) throws {
        XCTAssertTrue(window.makeFirstResponder(control))
        let editor = try XCTUnwrap(control.currentEditor() as? NSTextView)
        if let range { editor.setSelectedRange(range) } else { editor.selectAll(nil) }
        editor.insertText(text, replacementRange: editor.selectedRange())
        refresh()
    }
    private func step(_ label: String, by direction: Int) throws {
        let input = try field(label)
        let row = input.convert(input.bounds, to: nil).midY
        let control = try XCTUnwrap(controls(NSStepper.self).first {
            abs($0.convert($0.bounds, to: nil).midY - row) < 4
        }, label)
        control.integerValue = direction
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        refresh()
    }
}

extension InputPageParityTest {
    private func checkInputEdits(_ store: SettingsStore, file: URL) throws {
        let before = try Data(contentsOf: file)
        let visible = String(longProfile.prefix(128))
        try checkDelayAndProfile(store, visible: visible)
        XCTAssertEqual(try Data(contentsOf: file), before)
        try checkDependentControls(store)
        open(store)
        try press("適用")
        let applied = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(before, applied, [
            "use_direct_commit": true,
            "auto_conversion_key": futureBit | 5, "direct_commit_key": futureBit,
            "use_zenz_live_correction_right_context": false
        ]))
        try step("ライブ変換の遅延", by: -1)
        try press("キャンセル")
        open(SettingsStore())
        XCTAssertEqual(try field("ライブ変換の遅延").stringValue, "1000")
        XCTAssertEqual(try field("プロファイル").stringValue, visible)
        XCTAssertEqual(try Data(contentsOf: file), applied)
    }

    private func checkDelayAndProfile(_ store: SettingsStore, visible: String) throws {
        XCTAssertEqual(try field("ライブ変換の遅延").stringValue, "1000")
        try step("ライブ変換の遅延", by: -1)
        XCTAssertEqual(store.number("live_conversion_delay_msec"), 999)
        try step("ライブ変換の遅延", by: 1)
        XCTAssertFalse(store.dirty)
        for (name, zeroLabel) in [("ライブ変換の遅延", "即時"), ("Zenz 右文脈長", "使わない")] {
            let control = try field(name)
            let previous = control.stringValue
            try replace(control, "0")
            XCTAssertTrue(window.makeFirstResponder(nil))
            XCTAssertEqual(control.stringValue, zeroLabel)
            try replace(control, previous)
        }
        XCTAssertFalse(store.dirty)
        let profile = try field("プロファイル")
        XCTAssertEqual(profile.stringValue, visible)
        try replace(profile, "X", range: NSRange(location: 0, length: 0))
        XCTAssertEqual(profile.stringValue, visible)
        try replace(profile, "XYZ", range: NSRange(location: 3, length: 1))
        XCTAssertEqual(profile.stringValue, "aaaX" + String(repeating: "a", count: 124))
        let kana = String(repeating: "あ", count: 127)
        try replace(profile, kana + "🍎")
        XCTAssertEqual(store.string("zenz_live_correction_profile"), kana)
        try replace(profile, visible)
        XCTAssertFalse(store.dirty)
    }

    private func checkDependentControls(_ store: SettingsStore) throws {
        // Host the complete page so its off-screen SwiftUI controls can be operated together.
        open(store)
        let minLength = try field("Zenz 補正開始の最小文字数")
        try press("use_zenz_live_correction")
        XCTAssertFalse(minLength.isEnabled)
        // Everything of Zenz correction waits for it to be turned on.
        XCTAssertFalse(try field("プロファイル").isEnabled)
        try press("use_zenz_live_correction")
        try press("use_auto_conversion")
        XCTAssertFalse(store.bool("use_live_conversion"))
        XCTAssertEqual(try element("use_zenz_live_correction").isAccessibilityEnabled?(), false)
        XCTAssertEqual(try element("show_candidate_window_on_initial_conversion").isAccessibilityEnabled?(), true)
        try press("auto_conversion_key.0")
        try press("use_direct_commit")
        XCTAssertFalse(store.bool("use_auto_conversion"))
        XCTAssertEqual(try element("auto_conversion_key.0").isAccessibilityEnabled?(), false)
        try press("direct_commit_key.8")
        try press("use_live_conversion")
        XCTAssertTrue(store.bool("use_direct_commit"))
        XCTAssertTrue(minLength.isEnabled)
        XCTAssertEqual(try element("show_candidate_window_on_initial_conversion").isAccessibilityEnabled?(), false)
        try press("use_zenz_live_correction_right_context")
        XCTAssertFalse(try field("Zenz 右文脈長").isEnabled)
        let unknown = try element("character_form.0.preedit_character_form")
        let selected = (unknown as? NSObject)?.perform(NSSelectorFromString("accessibilityValue"))
        XCTAssertEqual(selected?.takeUnretainedValue() as? String, "不明")
        XCTAssertEqual(try element("character_form.1.preedit_character_form").isAccessibilityEnabled?(), false)
    }

    private func checkSuggestionCount(_ file: URL) throws {
        let suggestions = SettingsStore()
        suggestions.set("suggestions_size", 16)
        XCTAssertTrue(suggestions.save())
        open(suggestions)
        let label = "サジェストの最大候補数"
        XCTAssertEqual(try field(label).stringValue, "9")
        try step(label, by: -1)
        try step(label, by: 1)
        XCTAssertFalse(suggestions.dirty)
        let legacy = try Data(contentsOf: file)
        try step(label, by: -1)
        try press("キャンセル")
        open(SettingsStore())
        XCTAssertEqual(try field(label).stringValue, "9")
        XCTAssertEqual(try Data(contentsOf: file), legacy)
        try step(label, by: -1)
        try press("適用")
        open(SettingsStore())
        XCTAssertEqual(try field(label).stringValue, "8")
        XCTAssertNil(MKSettingsFileDifference(legacy, try Data(contentsOf: file), ["suggestions_size": 8]))

        let oversized = SettingsStore()
        oversized.set("suggestions_size", Int(UInt32.max))
        XCTAssertTrue(oversized.save())
        open(oversized)
        XCTAssertEqual(try field(label).stringValue, "1")
        try step(label, by: 1)
        try step(label, by: -1)
        XCTAssertFalse(oversized.dirty)
        XCTAssertEqual(oversized.number("suggestions_size"), Int(UInt32.max))
    }
}
