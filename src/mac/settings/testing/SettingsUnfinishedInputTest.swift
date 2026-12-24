// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import XCTest

/// What the fields of the settings window show is what 適用 and OK save.
extension SettingsLifecycleTest {
    private static let numbers = [
        ("ライブ変換開始の最小文字数", "live_conversion_min_key_length"),
        ("サジェストの最大候補数", "suggestions_size"),
        ("文脈で直し始める文字数", "zenz_live_correction_min_key_length")
    ]
    private static let conditions = [
        ("プロファイル", "zenz_live_correction_profile"), ("トピック", "zenz_live_correction_topic"),
        ("スタイル", "zenz_live_correction_style"), ("設定", "zenz_live_correction_settings")
    ]
    private struct Typing {
        let button: String, label: String, key: String, text: String, composing: Bool
        var name: String { "\(button) \(label) \(text) \(composing ? "composing" : "committed")" }
    }

    func checkShownInputIsSaved(_ delegate: SettingsDelegate) throws {
        let (label, key) = Self.numbers[1]
        for (button, text, composing) in [
            ("OK", "5", false), ("適用", "5", true), ("OK", "５", true), ("適用", "５", false)
        ] {
            try checkSaved(Typing(button: button, label: label, key: key, text: text, composing: composing),
                           as: 5 as NSNumber, delegate)
        }
        for (button, text, composing) in [
            ("OK", "99", false), ("適用", "０", true), ("OK", "", false), ("OK", "ご", true)
        ] {
            try checkRefused(Typing(button: button, label: label, key: key, text: text, composing: composing), delegate)
        }
        for (label, key) in [Self.numbers[0], Self.numbers[2]] {
            try checkSaved(Typing(button: "OK", label: label, key: key, text: "5", composing: true),
                           as: 5 as NSNumber, delegate)
            try checkRefused(Typing(button: "OK", label: label, key: key, text: "99", composing: false), delegate)
        }
        for ((label, key), button) in zip(Self.conditions, ["OK", "適用", "OK", "適用"]) {
            try checkSaved(Typing(button: button, label: label, key: key, text: "医療", composing: true),
                           as: "医療" as NSString, delegate)
        }
        try checkCancelledComposition(delegate)
        try checkOtherPage(delegate)
        try checkLeftWithRefusedText(delegate)
        try checkStepper(delegate)
        try checkReturn(delegate)
        try checkReset(delegate)
        try checkDisabled(delegate)
    }

    private func seed() throws -> SettingsStore {
        let store = SettingsStore()
        store.set("settings_dialog_category", Category.conversion.rawValue)
        store.set("use_live_conversion", true)
        for (_, key) in Self.numbers { store.set(key, 3) }
        for (_, key) in Self.conditions { store.set(key, "") }
        XCTAssertTrue(store.save(), store.error ?? "")
        return store
    }

    /// The conversion page with its details open.
    private func conversion(_ delegate: SettingsDelegate) throws -> NSWindow {
        let window = try normal(delegate)
        for name in ["details.live", "details.zenz"] { try press(name, in: window) }
        return window
    }

    private func fields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
    }

    /// Types |text| over the whole field: key by key, or still composed by the input method.
    private func type(_ text: String, composing: Bool, into label: String, of window: NSWindow) throws -> NSTextField {
        let field = try XCTUnwrap(fields(XCTUnwrap(window.contentView)).first { $0.placeholderString == label }, label)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        if composing {
            editor.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(editor.hasMarkedText())
        } else {
            editor.deleteBackward(nil)
            for character in text { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        }
        settle()
        return field
    }

    private func checkSaved(_ typing: Typing, as expected: NSObject, _ delegate: SettingsDelegate) throws {
        _ = try seed()
        let window = try conversion(delegate)
        _ = try type(typing.text, composing: typing.composing, into: typing.label, of: window)
        try press(typing.button, in: window)
        XCTAssertEqual(SettingsStore().values[typing.key] as? NSObject, expected, typing.name)
        XCTAssertEqual(delegate.window == nil, typing.button == "OK", typing.name)
        if delegate.window != nil {
            XCTAssertEqual(element("適用", in: window)?.isAccessibilityEnabled?(), false, typing.name)
            try press("キャンセル", in: window)
        }
    }

    private func checkRefused(_ typing: Typing, _ delegate: SettingsDelegate) throws {
        let saved = try seed().number(typing.key)
        let window = try conversion(delegate)
        let field = try type(typing.text, composing: typing.composing, into: typing.label, of: window)
        try press(typing.button, in: window)
        XCTAssertTrue(delegate.window === window, typing.name)
        XCTAssertEqual(SettingsStore().number(typing.key), saved, typing.name)
        let alert = try XCTUnwrap(window.attachedSheet, typing.name)
        XCTAssertTrue(fields(try XCTUnwrap(alert.contentView)).contains {
            $0.stringValue.hasPrefix("「\(typing.label)」は、")
        }, typing.name)
        try dismiss("閉じる", sheet: alert)
        // The text stays to be corrected, and what is then typed is saved.
        XCTAssertEqual(field.stringValue, typing.text, typing.name)
        _ = try type("7", composing: false, into: typing.label, of: window)
        try press("OK", in: window)
        XCTAssertNil(delegate.window, typing.name)
        XCTAssertEqual(SettingsStore().number(typing.key), 7, typing.name)
    }

    private func checkCancelledComposition(_ delegate: SettingsDelegate) throws {
        _ = try seed()
        let window = try conversion(delegate)
        let (label, key) = Self.conditions[0]
        let field = try type("医療", composing: true, into: label, of: window)
        XCTAssertEqual(element("適用", in: window)?.isAccessibilityEnabled?(), true)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        settle()
        XCTAssertEqual(element("適用", in: window)?.isAccessibilityEnabled?(), false)
        try press("OK", in: window)
        XCTAssertEqual(SettingsStore().string(key), "")
    }

    private func checkOtherPage(_ delegate: SettingsDelegate) throws {
        _ = try seed()
        let window = try conversion(delegate)
        let (label, key) = Self.numbers[1]
        _ = try type("５", composing: true, into: label, of: window)
        try press("プライバシー", in: window)
        try press("OK", in: window)
        XCTAssertNil(delegate.window)
        XCTAssertEqual(SettingsStore().number(key), 5)
    }

    /// A number on the way to refused text ("9" of "99") is not kept, however the field is left.
    private func checkLeftWithRefusedText(_ delegate: SettingsDelegate) throws {
        let (label, key) = Self.numbers[0]
        for leave in ["Tab", "alert", "プライバシー", "details.live"] {
            _ = try seed()
            let window = try conversion(delegate)
            let field = try type("99", composing: false, into: label, of: window)
            switch leave {
            case "Tab": field.currentEditor()?.insertTab(nil)
            case "alert":
                try press("OK", in: window)
                try dismiss("閉じる", sheet: XCTUnwrap(window.attachedSheet, leave))
                window.makeFirstResponder(nil)
            default: try press(leave, in: window)
            }
            settle()
            try press("OK", in: window)
            XCTAssertNil(delegate.window, leave)
            XCTAssertEqual(SettingsStore().number(key), 3, leave)
        }
        // What was applied is what a later edit goes back to.
        _ = try seed()
        let window = try conversion(delegate)
        _ = try type("5", composing: false, into: label, of: window)
        try press("適用", in: window)
        _ = try type("99", composing: false, into: label, of: window)
        window.makeFirstResponder(nil)
        settle()
        try press("OK", in: window)
        XCTAssertEqual(SettingsStore().number(key), 5)
    }

    /// The stepper's value replaces text that cannot be saved.
    private func checkStepper(_ delegate: SettingsDelegate) throws {
        _ = try seed()
        let window = try conversion(delegate)
        let (label, key) = Self.numbers[1]
        let field = try type("", composing: false, into: label, of: window)
        func steppers(_ view: NSView) -> [NSStepper] {
            (view as? NSStepper).map { [$0] } ?? view.subviews.flatMap(steppers)
        }
        let row = field.convert(field.bounds, to: nil).midY
        let stepper = try XCTUnwrap(steppers(XCTUnwrap(window.contentView)).first {
            abs($0.convert($0.bounds, to: nil).midY - row) < 4
        })
        stepper.integerValue = 1
        XCTAssertTrue(stepper.sendAction(stepper.action, to: stepper.target))
        settle()
        XCTAssertEqual(field.stringValue, "4")
        try press("OK", in: window)
        XCTAssertNil(delegate.window)
        XCTAssertEqual(SettingsStore().number(key), 4)
    }

    /// Return reaches OK as the application's current event.
    private func pressReturn(in window: NSWindow) throws {
        NSApp.postEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)), atStart: true)
        window.sendEvent(try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default,
                                                       dequeue: true)))
        settle()
    }

    /// Return in a field is OK.
    private func checkReturn(_ delegate: SettingsDelegate) throws {
        let (label, key) = Self.numbers[1]
        for text in ["99", ""] {
            _ = try seed()
            let window = try conversion(delegate)
            let field = try type(text, composing: false, into: label, of: window)
            try pressReturn(in: window)
            XCTAssertTrue(delegate.window === window, text)
            try dismiss("閉じる", sheet: XCTUnwrap(window.attachedSheet, text))
            XCTAssertEqual(field.stringValue, text)
            _ = try type("５", composing: false, into: label, of: window)
            try pressReturn(in: window)
            XCTAssertNil(delegate.window, text)
            XCTAssertEqual(SettingsStore().number(key), 5, text)
        }
    }

    /// The defaults replace whatever a field shows.
    private func checkReset(_ delegate: SettingsDelegate) throws {
        let (number, condition) = (Self.numbers[1], Self.conditions[0])
        for (label, key, text, composing) in [
            (number.0, number.1, "99", false), (number.0, number.1, "5", true),
            (condition.0, condition.1, "医療", false), (condition.0, condition.1, "医療", true)
        ] {
            _ = try seed()
            let window = try conversion(delegate)
            let field = try type(text, composing: composing, into: label, of: window)
            try press("初期値に戻す", in: window)
            try dismiss("実行", sheet: XCTUnwrap(window.attachedSheet))
            let expected = label == number.0 ? "3" : ""
            XCTAssertEqual(field.stringValue, expected, text)
            try press("OK", in: window)
            XCTAssertNil(delegate.window, text)
            XCTAssertEqual("\(SettingsStore().values[key] ?? "")", expected, text)
        }
    }

    /// A field that cannot be used any more has nothing to save.
    private func checkDisabled(_ delegate: SettingsDelegate) throws {
        let (label, key) = Self.numbers[0]
        for (text, composing) in [("99", false), ("5", true)] {
            _ = try seed()
            let window = try conversion(delegate)
            let field = try type(text, composing: composing, into: label, of: window)
            try press("use_live_conversion", in: window)
            XCTAssertFalse(field.isEnabled)
            XCTAssertEqual(field.stringValue, "3", text)
            try press("適用", in: window)
            XCTAssertEqual(element("適用", in: window)?.isAccessibilityEnabled?(), false, text)
            try press("OK", in: window)
            XCTAssertNil(delegate.window, text)
            XCTAssertEqual(SettingsStore().number(key), 3, text)
        }
    }
}
