// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

extension EditorPersistenceTest {
    func checkRomanAndKeyEditors() throws {
        let store = SettingsStore()
        let table = "# comment\r\n#\tしゃーぷ\r\naa\tあ\r\n"
        store.set("user_roman_table_presets", [["id": "test", "name": "個人", "table": encodeTable(table)]])
        applyRomanPreset("user:test", store)
        XCTAssertTrue(store.save())

        var unchanged = RomanTableDraft(store: store)
        unchanged.modified = true
        unchanged.rows[1].cells[1] = "仮"
        unchanged.rows[1].cells[1] = "あ"
        XCTAssertTrue(unchanged.stage(in: store))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(applyRomanPreset("custom", store))
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(romanSelection(SettingsStore()), "user:test")
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        XCTAssertEqual(romanSelection(reopened), "custom")
        XCTAssertEqual(reopened.table("custom_roman_table"), table)
        var edited = RomanTableDraft(store: reopened)
        edited.rows[1].cells[1] = "亜"
        edited.modified = true
        XCTAssertTrue(edited.stage(in: reopened))
        XCTAssertTrue(reopened.save())
        XCTAssertEqual(RomanTableDraft(store: SettingsStore()).rows.map { Array($0.cells.prefix(2)) },
                       [["#", "しゃーぷ"], ["aa", "亜"]])

        checkBuiltinKeyBindings(store, reopened: reopened)
    }

    private func checkBuiltinKeyBindings(_ store: SettingsStore, reopened: SettingsStore) {
        let available = Set(store.client.commands())
        XCTAssertTrue(store.table("custom_keymap_table").isEmpty)
        for preset in [4, 5] {
            XCTAssertFalse(store.client.keymap(preset).isEmpty)
            reopened.set("custom_keymap_table", "")
            reopened.set("session_keymap", preset)
            reopened.selectKeymap(0)
            XCTAssertFalse(reopened.save())
            XCTAssertTrue(KeymapTableDraft(store: reopened).rows.isEmpty)
        }
        func error(_ sequence: [String], _ mode: String) -> String? {
            sequenceError(sequence, mode: mode, available: available, client: store.client)
        }
        XCTAssertNotNil(error(["ConvertToHiragana"], "DirectInput"))
        XCTAssertNil(error(["ConvertToHiragana", "Delay(20)", "Commit"], "Composition"))
        XCTAssertNotNil(error(["ConvertToHiragana", "Delay(+20)"], "Composition"))
        XCTAssertNotNil(error(["ConvertToHiragana", "Delay(00020)"], "Composition"))
        XCTAssertNotNil(error(["Delay(0)", "Commit"], "Composition"))
        for preset in 1...3 {
            let presetTable = store.client.keymap(preset)
            let rows = RuleDocument(presetTable, format: .keymap).rows
            reopened.set("custom_keymap_table", "")
            reopened.selectKeymap(preset)
            reopened.selectKeymap(0)
            XCTAssertFalse(reopened.save())
            XCTAssertTrue(KeymapTableDraft(store: reopened).rows.isEmpty)
            for row in rows where row.cells.first != "status" {
                let cells = row.cells
                XCTAssertEqual(cells.count, 3)
                if cells.count == 3 {
                    let commands = cells[2].components(separatedBy: "|")
                    if commands[0] == "ReportBug" {
                        // Shipped legacy binding, preserved in the table and hidden by the editor.
                        XCTAssertFalse(available.contains(commands[0]))
                    } else {
                        XCTAssertTrue(store.client.mode(cells[0], accepts: commands[0]),
                                      cells.joined(separator: "\t"))
                    }
                }
            }
        }
    }

    @MainActor func checkRecordedKeys(_ session: MKTestSession) throws {
        let store = SettingsStore()
        // The session types "ai" before invoking the recorded shortcut.
        XCTAssertTrue(applyRomanPreset("default", store))
        let both = ModifierSideBinding("leftctrl RIGHTCTRL RightShift F10", modifier: "Ctrl")
        XCTAssertEqual(both.side, .both)
        XCTAssertNil(both.setting(.either))
        let shift = ModifierSideBinding("leftctrl RIGHTCTRL RightShift F10", modifier: "Shift")
        XCTAssertEqual(shift.setting(.either), "leftctrl RIGHTCTRL Shift F10")
        let alias = ModifierSideBinding("Control leftCTRL F10", modifier: "Ctrl")
        XCTAssertEqual(alias.side, .left)
        XCTAssertEqual(alias.setting(.right), "RightCtrl F10")
        let recorder = KeyRecorder.Recorder()
        let capture = CapturedKey()
        recorder.captured = { capture.value = $0; capture.accepted = $1 }
        try checkRecorderEvents(recorder, store: store, capture: capture)

        for (code, modifier, bits, generic, side) in [
            (59, NSEvent.ModifierFlags.control, UInt(0x1), "Ctrl", "LeftCtrl"),
            (62, .control, 0x2000, "Ctrl", "RightCtrl"), (56, .shift, 0x2, "Shift", "LeftShift"),
            (60, .shift, 0x4, "Shift", "RightShift"), (58, .option, 0x20, "Option", "LeftAlt")
        ] {
            for distinguish in [false, true] {
                recorder.distinguish = distinguish
                for flags: NSEvent.ModifierFlags in [modifier.union(.init(rawValue: bits)), []] {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero,
                                                               modifierFlags: flags,
                                                               timestamp: 0, windowNumber: 0, context: nil,
                                                               characters: "", charactersIgnoringModifiers: "",
                                                               isARepeat: false, keyCode: UInt16(code)))
                    recorder.flagsChanged(with: event)
                }
                XCTAssertEqual(capture.value, distinguish ? side : generic)
                XCTAssertEqual(capture.accepted, distinguish && modifier != .option)
            }
        }
        recorder.distinguish = false
        let leftControl = NSEvent.ModifierFlags.control.union(.init(rawValue: 0x1))
        let keypad = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                                    modifierFlags: [leftControl, .numericPad], timestamp: 0,
                                                    windowNumber: 0, context: nil,
                                                    characters: "0", charactersIgnoringModifiers: "0",
                                                    isARepeat: false, keyCode: 82))
        recorder.keyDown(with: keypad)
        XCTAssertEqual(capture.value?.lowercased(), "ctrl numpad0")
        recorder.distinguish = true
        capture.value = nil
        recorder.keyDown(with: keypad)
        let shortcut = try XCTUnwrap(capture.value)
        XCTAssertEqual(shortcut.lowercased(), "leftctrl numpad0")

        try checkCapturedKeyWindow(store, keypad: keypad, shortcut: shortcut, session: session)
    }

    private final class CapturedKey {
        var value: String?
        var accepted = false
    }

    private struct RecordedKeyCase {
        let code: UInt16
        let characters: String
        let unmodified: String
        let modifiers: NSEvent.ModifierFlags
        let expected: String
        let valid: Bool
    }

    private var recordedKeyCases: [RecordedKeyCase] {
        [
            .init(code: 92, characters: "9", unmodified: "9", modifiers: .numericPad, expected: "Numpad9",
                  valid: true),
            .init(code: 82, characters: "0", unmodified: "0", modifiers: .numericPad, expected: "Numpad0",
                  valid: true),
            .init(code: 29, characters: "0", unmodified: "0", modifiers: [], expected: "0", valid: false),
            .init(code: 76, characters: "\r", unmodified: "\r", modifiers: .numericPad, expected: "Separator",
                  valid: true),
            .init(code: 36, characters: "\r", unmodified: "\r", modifiers: [], expected: "Enter", valid: true),
            .init(code: 69, characters: "+", unmodified: "+", modifiers: .numericPad, expected: "Add", valid: true),
            .init(code: 65, characters: ".", unmodified: ".", modifiers: .numericPad, expected: "Decimal",
                  valid: true),
            .init(code: 0, characters: "a", unmodified: "a", modifiers: [], expected: "a", valid: false),
            .init(code: 0, characters: "A", unmodified: "a", modifiers: .shift, expected: "Shift a", valid: false),
            .init(code: 19, characters: "@", unmodified: "2", modifiers: .shift, expected: "Shift @", valid: false),
            .init(code: 19, characters: "@", unmodified: "@", modifiers: [.control, .shift],
                  expected: "Ctrl Shift @", valid: false),
            .init(code: 0, characters: "\u{1}", unmodified: "A", modifiers: [.control, .shift],
                  expected: "Ctrl Shift a", valid: true),
            .init(code: 120, characters: "\u{f705}", unmodified: "\u{f705}", modifiers: .option,
                  expected: "Option F2", valid: true),
            .init(code: 120, characters: "\u{f705}", unmodified: "\u{f705}", modifiers: [.control, .shift, .option],
                  expected: "Ctrl Shift Option F2", valid: true),
            .init(code: 48, characters: "\u{19}", unmodified: "\t", modifiers: .shift, expected: "Shift Tab",
                  valid: true),
            .init(code: 102, characters: "", unmodified: "", modifiers: .control, expected: "Eisu", valid: true),
            .init(code: 104, characters: "", unmodified: "", modifiers: .shift, expected: "Hiragana", valid: true),
            .init(code: 93, characters: "¥", unmodified: "¥", modifiers: [], expected: "\\", valid: true),
            .init(code: 0, characters: "a", unmodified: "a", modifiers: .command, expected: "", valid: false),
            .init(code: 0, characters: "\u{f719}", unmodified: "\u{f719}", modifiers: [], expected: "F22",
                  valid: true),
            .init(code: 0, characters: "\u{f727}", unmodified: "\u{f727}", modifiers: [], expected: "Insert",
                  valid: true)
        ]
    }

    @MainActor private func checkRecorderEvents(_ recorder: KeyRecorder.Recorder, store: SettingsStore,
                                                capture: CapturedKey) throws {
        for sample in recordedKeyCases {
            func event(repeatKey: Bool) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                               modifierFlags: sample.modifiers, timestamp: 0, windowNumber: 0,
                                               context: nil,
                                               characters: sample.characters,
                                               charactersIgnoringModifiers: sample.unmodified, isARepeat: repeatKey,
                                               keyCode: sample.code))
            }
            capture.value = nil
            recorder.keyDown(with: try event(repeatKey: false))
            XCTAssertEqual(capture.value, sample.expected)
            XCTAssertEqual(capture.accepted, sample.valid, sample.expected)
            if sample.valid { XCTAssertTrue(store.client.visibleKey(sample.expected), sample.expected) }
            capture.value = nil
            recorder.keyDown(with: try event(repeatKey: true))
            XCTAssertNil(capture.value)
        }
    }

    @MainActor private func checkCapturedKeyWindow(_ store: SettingsStore, keypad: NSEvent, shortcut: String,
                                                   session: MKTestSession) throws {
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        let imported = "LeftCtrl RightCtrl LeftShift RightShift PageDown"
        var savedKey = ""
        harness.window.contentView = NSHostingView(rootView: KeyCapture(initial: imported, distinguish: false) {
            savedKey = $0
        }.environment(\.accessibilityEnabled, true))
        harness.refresh()
        try harness.press("決定")
        XCTAssertEqual(savedKey, imported)
        savedKey = "F10"
        for accept in [false, true] {
            harness.window.contentView = NSHostingView(rootView: KeyCapture(initial: savedKey, distinguish: false) {
                savedKey = $0
            }.environment(\.accessibilityEnabled, true))
            harness.refresh()
            let capture = try XCTUnwrap(harness.controls(KeyRecorder.Recorder.self).first)
            let invalid = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                         timestamp: 0, windowNumber: 0, context: nil,
                                                         characters: "a",
                                                         charactersIgnoringModifiers: "a",
                                                         isARepeat: false, keyCode: 0))
            capture.keyDown(with: invalid)
            harness.refresh()
            let root = try XCTUnwrap(harness.window.contentView)
            XCTAssertEqual(try XCTUnwrap(accessibilityControl("決定", in: root)).isAccessibilityEnabled?(), false)
            capture.keyDown(with: keypad)
            harness.refresh()
            try harness.press(accept ? "決定" : "キャンセル")
            XCTAssertEqual(savedKey, accept ? "Ctrl Numpad0" : "F10")
        }
        checkSavedShortcut(shortcut, store: store, session: session)
    }

    @MainActor private func checkSavedShortcut(_ shortcut: String, store: SettingsStore, session: MKTestSession) {
        var draft = KeymapTableDraft(
            "\u{feff}Direct\tCtrl F10\tReconvert\r\n# old\r\n" + "Composition\tF2\tConvertToHiragana|Commit"
        )
        XCTAssertEqual(draft.rows.count, 2)
        draft.rows[1].cells[1] = shortcut
        XCTAssertNil(KeymapPage(store: store).validationError(draft.rows))
        XCTAssertNil(KeymapPage(store: store).stageEdits(draft))
        XCTAssertTrue(store.save())
        let restored = KeymapTableDraft(SettingsStore().table("custom_keymap_table"))
        XCTAssertEqual(restored.rows.map(\.cells), [
            ["Direct", "Ctrl F10", "Reconvert"], ["Composition", shortcut, "ConvertToHiragana|Commit"]
        ])
        XCTAssertTrue(restored.document.contains("# old\r\n"))
        XCTAssertTrue(session.verifyHiraganaCommit(key: shortcut))
    }

    @MainActor func checkCommandEditor() throws {
        let store = SettingsStore()
        var edited = CommandSequenceDraft(commands: store.client
            .parseCommandSequence(" Commit | Delay(10) | Cancel "))
        XCTAssertNil(edited.selection)
        edited.selection = 1
        edited.move(by: -1)
        XCTAssertNotNil(edited.error)
        edited.move(by: 1)
        edited.remove(1)
        XCTAssertEqual(edited.selection, 1)
        let newDelay = try XCTUnwrap(edited.add("Delay"))
        XCTAssertEqual(newDelay.initial, 700)
        XCTAssertEqual(edited.commands, ["Commit", "Cancel"])
        edited.setDelay(5000, for: newDelay)
        XCTAssertEqual(edited.selection, 1)
        XCTAssertNil(edited.activate(1))
        let existingDelay = try XCTUnwrap(edited.activate(1))
        XCTAssertEqual(existingDelay.initial, 5000)
        XCTAssertEqual(edited.commands, ["Commit", "Delay(5000)"])
        edited.setDelay(0, for: existingDelay)
        XCTAssertEqual(edited.commands, ["Commit", "Delay(0)"])
        XCTAssertNil(edited.error)
        var empty = CommandSequenceDraft(commands: [])
        XCTAssertNil(empty.add("Delay"))
        XCTAssertTrue(empty.commands.isEmpty)
        XCTAssertNil(empty.error)
        for invalid in [["RevertZenzToMozc", "Commit"], ["Commit", "BlockVisibleZenzCorrection"],
                        ["ForceZenzLiveCorrection", "Commit"], [
                            "ForceZenzLiveCorrectionWithoutFeedback",
                            "Commit"
                        ]] {
            XCTAssertNotNil(CommandSequenceDraft(commands: invalid).error)
        }

        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }
        var result = ["Commit", "Cancel"]
        for accept in [false, true] {
            harness.window
                .contentView = NSHostingView(rootView: CommandSequenceEditor(commands: store.client.commands(),
                                                                             initial: result) {
                        result = $0
                    }.environment(\.accessibilityEnabled, true))
            harness.refresh()
            try harness.press("クリア")
            try harness.press(accept ? "決定" : "キャンセル")
            XCTAssertEqual(result, accept ? [] : ["Commit", "Cancel"])
        }
    }
}
