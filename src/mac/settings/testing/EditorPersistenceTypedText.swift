// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

/// What 決定 does with a field that is still edited.
extension EditorPersistenceTest {
    /// Types |text| over the field showing |old|, and presses 決定 with the field still edited.
    @MainActor private func decide(_ harness: SettingsWindow, typing text: String, over old: String,
                                   composing: Bool, withReturn: Bool = false) throws -> NSTextField {
        let field = try XCTUnwrap(harness.controls(NSTextField.self).first { $0.isEditable && $0.stringValue == old })
        XCTAssertTrue(harness.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        if composing {
            editor.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        } else {
            editor.deleteBackward(nil)
            for character in text { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        }
        harness.refresh()
        if withReturn {
            editor.doCommand(by: #selector(NSResponder.insertNewline))
            harness.refresh()
        } else {
            try harness.press("決定")
        }
        return field
    }

    /// The delay shown is the delay saved, or the editor says why it is not.
    @MainActor func checkTypedDelay() throws {
        let harness = SettingsWindow()
        defer { harness.window.close() }
        for composing in [false, true] {
            for (text, expected) in [("0", 0), ("5000", 5000), ("２０", 20), ("5001", nil), ("", nil), ("ご", nil)] {
                if composing && text.isEmpty { continue }
                let name = "\(text) \(composing)"
                var saved: Int?
                harness.window.contentView = NSHostingView(rootView: CommandDelayEditor(milliseconds: 700) {
                    saved = $0
                }.environment(\.accessibilityEnabled, true))
                harness.refresh()
                let field = try decide(harness, typing: text, over: "700", composing: composing)
                XCTAssertEqual(saved, expected, name)
                guard expected == nil else {
                    XCTAssertNil(harness.window.attachedSheet, name)
                    continue
                }
                try dismissDelayError(harness)
                // The refused text stays to be corrected.
                XCTAssertEqual(field.stringValue, text, name)
                // Corrected, it is saved.
                _ = try decide(harness, typing: "30", over: field.stringValue, composing: false)
                XCTAssertEqual(saved, 30, name)
            }
        }
        // Return refuses it as well, and キャンセル after a refusal saves nothing.
        var saved: Int?
        harness.window.contentView = NSHostingView(rootView: CommandDelayEditor(milliseconds: 700) {
            saved = $0
        }.environment(\.accessibilityEnabled, true))
        harness.refresh()
        _ = try decide(harness, typing: "5001", over: "700", composing: false, withReturn: true)
        try dismissDelayError(harness)
        try harness.press("キャンセル")
        XCTAssertNil(saved)
    }

    /// Closes the error that names the range.
    @MainActor private func dismissDelayError(_ harness: SettingsWindow) throws {
        let alert = try editorSheet(of: harness.window, harness: harness)
        XCTAssertTrue(containsEditorText("「待機時間」は、0〜5000の整数で入力してください。",
                                         try XCTUnwrap(alert.contentView)))
        // A button that closes its alert can say that it was not pressed.
        _ = try DialogControls(window: alert).element("閉じる", roles: [.button]).accessibilityPerformPress?()
        waitForEditor(harness) { harness.window.attachedSheet == nil }
        XCTAssertNil(harness.window.attachedSheet)
    }

    /// 決定 takes the text an input method still composes in the other fields of the editors.
    @MainActor func checkComposedEditorText() throws {
        let harness = SettingsWindow()
        defer { harness.window.close() }
        var saved: RuleRow?
        harness.window.contentView = NSHostingView(rootView: ExternalEdit(
            row: RuleRow(cells: ["/a.tsv", "辞書", "0"])) { saved = $0 }.environment(\.accessibilityEnabled, true))
        harness.refresh()
        _ = try decide(harness, typing: "医療", over: "辞書", composing: true)
        XCTAssertEqual(saved?.cells, ["/a.tsv", "医療", "0"])

        harness.window.contentView = NSHostingView(rootView: RomanEdit(
            row: RuleRow(cells: ["ka", "か", "", ""])) { saved = $0 }.environment(\.accessibilityEnabled, true))
        harness.refresh()
        _ = try decide(harness, typing: "仮", over: "か", composing: true)
        XCTAssertEqual(saved?.cells, ["ka", "仮", "", ""])

        var rule: EnglishRule?
        harness.window.contentView = NSHostingView(rootView: EnglishEdit(
            row: EnglishRule(["input": "github", "preferred": "Github"])) { rule = $0 }
            .environment(\.accessibilityEnabled, true))
        harness.refresh()
        _ = try decide(harness, typing: "GitHub", over: "Github", composing: true)
        XCTAssertEqual(rule?.preferred, "GitHub")
    }
}
