// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

extension EditorPersistenceTest {
    @MainActor func checkPersonalManager(_ directory: URL) throws {
        let old = ["id": "old", "name": "Original", "table": encodeTable("aa\tA\n")]
        let bytes = Data("\u{feff}# memo\r\nqa\tあ".utf8)
        let input = directory.appendingPathComponent("subset.tsv")
        let output = directory.appendingPathComponent("export.txt")
        try bytes.write(to: input)
        for closeAt in 0...3 {
            let store = SettingsStore()
            store.set("user_roman_table_presets", [old])
            XCTAssertTrue(applyRomanPreset("user:old", store))
            XCTAssertTrue(store.save())
            var draft = RomanTableDraft(store: store)
            var manager = PersonalPresetLibrary(draft.personal)
            XCTAssertEqual(manager.index, 0)
            XCTAssertFalse(draft.canOverwritePreset)
            draft.rows[0].cells[1] = "他"
            draft.modified = true
            XCTAssertTrue(draft.canOverwritePreset)
            XCTAssertEqual(draft.displayedPreset, "user:old")
            draft.rows[0].cells[1] = "A"
            XCTAssertFalse(draft.canOverwritePreset)
            let text = try EditorImport.personalPreset.readTable(input)
            let name = try normalizedPresetName("  Imported  ", rows: manager.rows)
            XCTAssertTrue(manager.add(name: name, text: text))
            let index = try XCTUnwrap(manager.index)
            XCTAssertEqual(index, 1)
            let imported = manager.rows[index]
            XCTAssertEqual(imported["name"] as? String, "Imported")
            XCTAssertEqual(store.client.personalRuleCount(bytes), 1)
            try exportPersonalPreset(imported, to: output)
            XCTAssertEqual(try Data(contentsOf: output), bytes)
            if closeAt > 0 { draft.updatePersonalPresets(manager.rows) }
            if closeAt > 1 { XCTAssertTrue(draft.stage(in: store)) }
            XCTAssertEqual(store.rows("user_roman_table_presets").count, closeAt > 1 ? 2 : 1)
            if closeAt == 3 { XCTAssertTrue(store.save()) } else { store.reload() }
            let reopened = SettingsStore()
            XCTAssertEqual(reopened.rows("user_roman_table_presets").count, closeAt == 3 ? 2 : 1)
            if closeAt == 3 {
                XCTAssertEqual(
                    reopened.rows("user_roman_table_presets").last?["table"] as? String,
                    bytes.base64EncodedString()
                )
            }
            manager.removeSelected()
            XCTAssertEqual(manager.index, 0)
            manager.removeSelected()
            XCTAssertNil(manager.index)
        }
        try checkPersonalManagerWindow(old)
    }

    @MainActor private func checkPersonalManagerWindow(_ old: [String: String]) throws {
        let harness = SettingsWindow()
        defer { harness.window.close() }
        var saved = false
        for accept in [false, true] {
            harness.window.contentView = NSHostingView(rootView: PersonalPresets(
                rows: [old],
                active: "user:old",
                store: SettingsStore()
            ) { rows in
                saved = true
                XCTAssertEqual(rows.first?["id"] as? String, "old")
            }.environment(\.accessibilityEnabled, true))
            harness.refresh()
            let root = try XCTUnwrap(harness.window.contentView)
            for action in ["名前を変更…", "書き出し…", "削除…"] {
                XCTAssertEqual(
                    try XCTUnwrap(accessibilityControl(action, in: root)).isAccessibilityEnabled?(),
                    true
                )
            }
            try harness.press(accept ? "決定" : "キャンセル")
            XCTAssertEqual(saved, accept)
        }
        let store = SettingsStore()
        var builtin = RomanTableDraft(store: store)
        builtin.load("aa\tA\n", preset: "default")
        builtin.rows[0].cells[1] = "B"
        builtin.modified = true
        XCTAssertEqual(builtin.displayedPreset, "custom")
        builtin.rows[0].cells[1] = "A"
        XCTAssertEqual(builtin.displayedPreset, "default")
        for (key, containsCapital) in [("A", true), ("Ａ", true), ("Σ", false), ("あ", false), ("z", false)] {
            builtin.load(key + "\t出力\n", preset: "custom")
            XCTAssertEqual(builtin.usesCapitalInput, containsCapital)
        }
        builtin.personal = Array(repeating: old, count: 16)
        XCTAssertFalse(PersonalPresetLibrary(builtin.personal).canAdd)
        XCTAssertFalse(builtin.canCreatePreset)
        builtin.personal = []
        builtin.rows.removeAll()
        XCTAssertFalse(builtin.canCreatePreset)
    }

    @MainActor func checkPresetLicenses(_ directory: URL) throws {
        let names = ["simplified_azik.LICENSE", "shingetsu.LICENSE", "seoto.LICENSE", "seoto.BSD-LICENSE"]
        XCTAssertThrowsError(try PresetNotices(directory: directory))
        for filename in names {
            try Data(("license " + filename).utf8).write(to: directory.appendingPathComponent(filename))
        }
        let notices = try PresetNotices(directory: directory)
        XCTAssertEqual(
            notices.text.components(separatedBy: "\n\n").filter { $0.hasPrefix("license ") },
            names.map { "license " + $0 }
        )
        let harness = SettingsWindow()
        defer { harness.window.close() }
        for _ in 0..<2 {
            harness.window.contentView = NSHostingView(rootView: PresetLicenses(notices: notices).environment(
                \.accessibilityEnabled,
                true
            ))
            harness.refresh()
            try harness.press("詳細を表示")
            try harness.press("詳細を隠す")
            try harness.press("閉じる")
        }
    }

    func checkPersonalPresetChanges(_ directory: URL) throws {
        let store = SettingsStore()
        let old = "# memo\r\nqa\t旧\r\n", new = "# memo\r\nqa\t新\r\n"
        let preset = ["id": "mine", "name": "元の名前", "table": encodeTable(old)]
        store.set("user_roman_table_presets", [preset])
        XCTAssertTrue(applyRomanPreset("user:mine", store))
        XCTAssertTrue(store.save())
        let database = directory.appendingPathComponent("config1.db")
        let original = try Data(contentsOf: database)

        var draft = RomanTableDraft(store: store)
        var renamed = preset
        renamed["name"] = "新しい名前"
        draft.updatePersonalPresets([renamed])
        draft.rows[0].cells[1] = "新"
        draft.modified = true
        renamed["table"] = encodeTable(draft.document)
        draft.updatePersonalPresets([renamed])
        draft.savedPreset("mine", text: draft.document)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(try Data(contentsOf: database), original)
        store.reload()  // Cancel the parent settings window.
        XCTAssertEqual(store.rows("user_roman_table_presets").first?["name"] as? String, "元の名前")
        XCTAssertEqual(store.table("custom_roman_table"), old)

        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        XCTAssertEqual(romanSelection(reopened), "user:mine")
        XCTAssertEqual(reopened.rows("user_roman_table_presets").first?["name"] as? String, "新しい名前")
        XCTAssertEqual(reopened.table("custom_roman_table"), new)
        var detached = RomanTableDraft(store: reopened)
        detached.updatePersonalPresets([])
        XCTAssertEqual(detached.preset, "custom")
        XCTAssertTrue(detached.stage(in: reopened))
        XCTAssertTrue(reopened.save())
        let saved = SettingsStore()
        XCTAssertEqual(romanSelection(saved), "custom")
        XCTAssertTrue(saved.rows("user_roman_table_presets").isEmpty)
        XCTAssertEqual(saved.table("custom_roman_table"), new)

        let file = directory.appendingPathComponent("recovered.tsv")
        let bytes = Data([0x61, 0x09, 0xff, 0x0a])
        try exportPersonalPreset(["table": bytes.base64EncodedString()], to: file)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertThrowsError(try exportPersonalPreset(["table": "invalid base64"], to: file))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func checkRomanImportAndPresetSwitch() {
        let store = SettingsStore()
        let original = "# first\naa\tあ\n"
        let imported = "# second\r\n\r\naa\tあ\r\n"
        let named = "# third\r\naa\tあ"
        store.set("custom_roman_table", encodeTable(original))
        store.set("roman_table_preset_id", "")
        store.set("user_roman_table_presets", [["id": "named", "name": "個人", "table": encodeTable(named)]])
        XCTAssertTrue(store.save())

        var draft = RomanTableDraft(store: store)
        draft.load(imported, preset: "custom")
        XCTAssertEqual(encodeTable(draft.document), encodeTable(imported))
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("custom_roman_table"), encodeTable(imported))

        let rowID = draft.rows[0].id
        let copy = draft.document
        draft.personal.append(["id": "copy", "name": "複製", "table": encodeTable(copy)])
        draft.savedPreset("copy", text: copy)
        XCTAssertEqual(draft.rows[0].id, rowID)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let copied = SettingsStore()
        XCTAssertEqual(romanSelection(copied), "user:copy")
        XCTAssertEqual(copied.string("custom_roman_table"), encodeTable(imported))

        draft.load(named, preset: "user:named")
        // Recreate a rule in the same sheet, before pressing OK for the first time.
        let last = draft.rows.removeLast()
        draft.insert(RuleRow(cells: last.cells))
        draft.modified = true
        XCTAssertEqual(draft.document, named + "\r\n")
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable(named + "\r\n"))
        draft.preset = "custom"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        XCTAssertEqual(romanSelection(reopened), "custom")
        XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable(named + "\r\n"))

        checkRestoredRomanAttributes(store, draft: &draft)
    }

    private func checkRestoredRomanAttributes(_ store: SettingsStore, draft: inout RomanTableDraft) {
        let flags = "DisplayAmbiguousResult   DirectInput"
        let attributed = "aa\tあ\t\t" + flags + "\r\n"
        store.set("custom_roman_table", encodeTable(attributed))
        store.set("roman_table_preset_id", "")
        XCTAssertTrue(store.save())
        for separateSheets in [false, true] {
            draft = RomanTableDraft(store: store)
            draft.rows[0].cells[3] = "DirectInput"
            draft.modified = true
            if separateSheets {
                XCTAssertTrue(draft.stage(in: store))
                draft = RomanTableDraft(store: store)
            }
            draft.rows[0].cells[3] = "DirectInput DisplayAmbiguousResult"
            draft.modified = true
            XCTAssertTrue(draft.stage(in: store))
            let expected = separateSheets ? "aa\tあ\t\tDirectInput DisplayAmbiguousResult\r\n" : attributed
            XCTAssertEqual(store.string("custom_roman_table"), encodeTable(expected))
            XCTAssertEqual(store.dirty, separateSheets)
            XCTAssertTrue(store.save())
        }

        let composed = "aa\tが\n"
        let decomposed = "か\u{3099}"
        draft.load(composed, preset: "custom")
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        draft.rows[0].cells[1] = decomposed
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("custom_roman_table"), encodeTable("aa\t" + decomposed + "\n"))
    }
}
