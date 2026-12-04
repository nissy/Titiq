// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import XCTest
import SettingsTestSession

extension EditorPersistenceTest {
    @MainActor func checkReopenedPresetEdits(_ file: URL) throws {
        let store = SettingsStore()
        let personal = "# memo\r\naa\tあ\r\n"
        let oldKeys = encodeTable("Composition\tF11\tCommit\n")
        store.set("user_roman_table_presets", [["id": "roundtrip", "name": "個人用", "table": encodeTable(personal)]])
        XCTAssertTrue(applyRomanPreset("user:roundtrip", store))
        store.set("custom_keymap_table", oldKeys)
        store.selectKeymap(3)
        XCTAssertTrue(store.save())
        let saved = try Data(contentsOf: file)
        let keys = KeymapTableDraft(store: store)
        let index = try XCTUnwrap(keys.rows.firstIndex { $0.cells[0] == "Composition" && $0.cells[2] == "Commit" })
        let key = keys.rows[index].cells[1]
        func editTables(key: String, kana: String) {
            var keys = KeymapTableDraft(store: store)
            keys.rows[index].cells[1] = key
            XCTAssertNil(KeymapPage(store: store).stageEdits(keys))
            var roman = RomanTableDraft(store: store)
            roman.rows[0].cells[1] = kana
            roman.modified = true
            XCTAssertTrue(roman.stage(in: store))
        }
        editTables(key: "Ctrl Alt Shift F12", kana: "亜")
        XCTAssertEqual(store.number("session_keymap"), 0)
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertEqual(try Data(contentsOf: file), saved)

        editTables(key: key, kana: "あ")
        XCTAssertEqual(store.number("session_keymap"), 0)
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(store.client.keymap(3)))
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertTrue(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertNotEqual(try Data(contentsOf: file), saved)

        func toggleAttributeTwice() {
            for attribute in ["DisplayAmbiguousResult", ""] {
                var roman = RomanTableDraft(store: store)
                roman.rows[0].cells[3] = attribute
                roman.modified = true
                XCTAssertTrue(roman.stage(in: store))
            }
        }
        toggleAttributeTwice()
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable("# memo\r\naa\tあ\t\t\r\n"))
        XCTAssertTrue(store.dirty)

        checkImportedOrAppliedTables(store, key: key, personal: personal, editTables: editTables)

        toggleAttributeTwice()
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable("# memo\r\naa\tあ\t\t\r\n"))
        XCTAssertTrue(store.dirty)

        checkDetachedPersonalPreset(store, personal: personal)
    }

    @MainActor private func checkImportedOrAppliedTables(_ store: SettingsStore, key: String, personal: String,
                                                         editTables: (String, String) -> Void) {
        // An explicit file import, or applying an edit, creates a custom
        // table that can coincidentally match the old preset later.
        for importFile in [true, false] {
            store.selectKeymap(3)
            XCTAssertTrue(applyRomanPreset("user:roundtrip", store))
            editTables("Ctrl Alt Shift F12", "亜")
            if importFile {
                let imported = KeymapTableDraft(store.table("custom_keymap_table"))
                XCTAssertNil(KeymapPage(store: store).stageEdits(imported))
                var roman = RomanTableDraft(store: store)
                roman.load(roman.document, preset: "custom")
                XCTAssertTrue(roman.stage(in: store))
            } else {
                XCTAssertTrue(store.save())
            }
            editTables(key, "あ")
            XCTAssertTrue(store.save())
            let reopened = SettingsStore()
            XCTAssertEqual(reopened.number("session_keymap"), 0)
            XCTAssertEqual(reopened.string("custom_keymap_table"), encodeTable(store.client.keymap(3)))
            XCTAssertEqual(romanSelection(reopened), "custom")
            XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable(personal))
        }
    }

    @MainActor private func checkDetachedPersonalPreset(_ store: SettingsStore, personal: String) {
        XCTAssertTrue(applyRomanPreset("user:roundtrip", store))
        var detached = RomanTableDraft(store: store)
        detached.rows[0].cells[1] = "亜"
        detached.modified = true
        XCTAssertTrue(detached.stage(in: store))
        detached = RomanTableDraft(store: store)
        detached.updatePersonalPresets([])
        detached.rows[0].cells[1] = "あ"
        detached.modified = true
        XCTAssertTrue(detached.stage(in: store))
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        XCTAssertEqual(romanSelection(reopened), "custom")
        XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable(personal))
        XCTAssertTrue(reopened.rows("user_roman_table_presets").isEmpty)
    }

    func checkUnavailableRomanPreset() {
        let store = SettingsStore()
        let original = encodeTable("aa\tあ\n")
        store.set("custom_roman_table", original)
        store.set("roman_table_preset_id", "")
        store.set("user_roman_table_presets", [["id": "empty", "name": "空", "table": ""]])
        XCTAssertTrue(store.save())
        for id in ["user:empty", "user:missing"] {
            XCTAssertFalse(applyRomanPreset(id, store))
            XCTAssertNotNil(store.error)
            XCTAssertFalse(store.dirty)
            XCTAssertEqual(store.string("custom_roman_table"), original)
        }
        store.set("roman_table_preset_id", "user:empty")
        store.set("custom_roman_table", "")
        XCTAssertFalse(store.save())
        XCTAssertEqual(SettingsStore().string("custom_roman_table"), original)
        store.reload()
        let valid = ["id": "working", "name": "配列", "table": original]
        store.set("user_roman_table_presets", [valid])
        XCTAssertTrue(applyRomanPreset("user:working", store))
        XCTAssertTrue(store.save())
        for invalid in ["", encodeTable("a\t\tb\nb\t\ta"), Data([0xff]).base64EncodedString(),
                        encodeTable(String(repeating: "a\tあ\n", count: 4001)),
                        encodeTable(String(repeating: "x", count: 65537))] {
            var replacement = valid
            replacement["table"] = invalid
            store.set("user_roman_table_presets", [replacement])
            XCTAssertFalse(store.save())
            store.reload()
            XCTAssertEqual(store.string("roman_table_preset_id"), "user:working")
            XCTAssertEqual(store.string("custom_roman_table"), original)
            XCTAssertEqual(store.rows("user_roman_table_presets").first?["table"] as? String, original)
        }
        store.set("user_roman_table_presets", [])
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("roman_table_preset_id"), "")
        XCTAssertEqual(SettingsStore().string("custom_roman_table"), original)
    }

    func checkEditingAfterSavingPreset(_ file: URL) throws {
        let store = SettingsStore()
        let old = "\u{feff}aa\tあ\r\n# note\r\nbb\tい"
        let updated = old.replacingOccurrences(of: "bb\tい", with: "bb\t伊")
        for newID in ["mine", "copy"] {
            let preset = ["id": "mine", "name": "元", "table": encodeTable(old)]
            store.set("user_roman_table_presets", [preset])
            XCTAssertTrue(applyRomanPreset("user:mine", store))
            XCTAssertTrue(store.save())
            let before = try Data(contentsOf: file)
            var draft = RomanTableDraft(store: store)
            draft.rows[1].cells[1] = "伊"
            draft.modified = true
            let saved = ["id": newID, "name": newID, "table": encodeTable(draft.document)]
            draft.personal = newID == "mine" ? [saved] : [preset, saved]
            let ids = draft.rows.map(\.id)
            draft.savedPreset(newID, text: draft.document)
            XCTAssertEqual(draft.rows.map(\.id), ids)
            let removed = draft.rows.removeLast()
            draft.insert(RuleRow(cells: removed.cells))
            draft.modified = true
            XCTAssertEqual(draft.exportData, Data((updated + "\r\n").utf8))
            XCTAssertTrue(draft.stage(in: store))
            XCTAssertEqual(try Data(contentsOf: file), before)
            XCTAssertTrue(store.save())
            let reopened = SettingsStore()
            XCTAssertEqual(romanSelection(reopened), "custom")
            XCTAssertEqual(reopened.table("custom_roman_table"), updated + "\r\n")
            XCTAssertEqual(reopened.rows("user_roman_table_presets").last?["table"] as? String,
                           encodeTable(updated))
        }
    }

    func checkDeletingLegacyPreset(_ session: MKTestSession, file: URL) throws {
        for raw in [Data([0x61, 0x09, 0xff]), Data("a\t\tb\nb\t\ta\n".utf8)] {
            XCTAssertTrue(session.installLegacyRomanPreset(raw))
            let store = SettingsStore()
            XCTAssertEqual(romanSelection(store), "user:legacy")
            let before = try Data(contentsOf: file)
            let invalidEdit = SettingsStore()
            invalidEdit.set("user_roman_table_presets", [])
            invalidEdit.set("roman_table_preset_id", "")
            invalidEdit.set("custom_roman_table", encodeTable("x\t\tx\n"))
            XCTAssertFalse(invalidEdit.save())
            XCTAssertEqual(try Data(contentsOf: file), before)
            XCTAssertNotNil(romanEditorError(store))
            XCTAssertTrue(applyRomanPreset("custom", store))
            XCTAssertEqual(store.string("custom_roman_table"), raw.base64EncodedString())
            // Detaching keeps the original bytes. Delete the inactive preset from
            // the library, as the manager does after opening a working table.
            store.set("user_roman_table_presets", [])
            XCTAssertEqual(try Data(contentsOf: file), before)
            XCTAssertTrue(store.save(), store.error ?? "")
            let reopened = SettingsStore()
            XCTAssertEqual(romanSelection(reopened), "custom")
            XCTAssertTrue(reopened.rows("user_roman_table_presets").isEmpty)
            XCTAssertEqual(RomanTableDraft(store: reopened).exportData, raw)
            let detached = try Data(contentsOf: file)
            var draft = RomanTableDraft(store: reopened)
            draft.load("x\t\tx\n", preset: "custom")
            var validationError: String?
            XCTAssertFalse(draft.stage(in: reopened, reportError: { validationError = $0 }))
            XCTAssertNotNil(validationError)
            XCTAssertFalse(reopened.dirty)
            reopened.set("custom_roman_table", encodeTable("x\t\tx\n"))
            XCTAssertFalse(reopened.save())
            XCTAssertEqual(try Data(contentsOf: file), detached)
        }
    }

    @MainActor func checkUndoingLegacyTableRepairs(_ session: MKTestSession, file: URL) throws {
        let keys = "Composition\tF3\tCommit\r\nComposition\tF3\tCancel"
        let fixed = "status\tkey\tcommand\nComposition\tF3\tCommit\r\nComposition\tF4\tCancel"
        for raw in [Data("a\t\tb\nb\t\ta\n".utf8), Data([0x61, 0x09, 0xff])] {
            for commit in [false, true] {
                let store = SettingsStore()
                store.set("custom_keymap_table", encodeTable(keys))
                store.set("session_keymap", 0)
                store.set("settings_dialog_category", Category.general.rawValue)
                store.set("preedit_method", 0)
                XCTAssertTrue(store.save())
                XCTAssertTrue(session.installLegacyRomanPreset(raw))
                store.reload()
                let before = try Data(contentsOf: file)
                let window = SettingsWindow(store: store)
                defer { window.window.close() }
                XCTAssertNil(SettingsView(store: store, close: {}).romanEditor())
                XCTAssertNotNil(store.error)
                XCTAssertEqual(store.string("custom_roman_table"), raw.base64EncodedString())
                XCTAssertFalse(store.dirty)
                store.error = nil
                window.refresh()

                checkInvalidKeyRepair(store, keys: keys, fixed: fixed)

                XCTAssertEqual(try Data(contentsOf: file), before)
                window.refresh()
                try window.press(commit ? "適用" : "キャンセル")
                let reopened = SettingsStore()
                XCTAssertEqual(reopened.table("custom_keymap_table"), commit ? fixed : keys)
                XCTAssertEqual(romanSelection(reopened), "user:legacy")
                XCTAssertEqual(reopened.string("custom_roman_table"), raw.base64EncodedString())
                if commit {
                    XCTAssertNil(MKSettingsFileDifference(before, try Data(contentsOf: file),
                                                          ["custom_keymap_table": encodeTable(fixed)]))
                } else { XCTAssertEqual(try Data(contentsOf: file), before) }
                let saved = try Data(contentsOf: file)
                XCTAssertTrue(applyRomanPreset("default", reopened))
                XCTAssertFalse(applyRomanPreset("user:legacy", reopened))
                XCTAssertNotNil(reopened.error)
                XCTAssertEqual(romanSelection(reopened), "default")
                XCTAssertEqual(try Data(contentsOf: file), saved)
            }
        }
    }

    @MainActor private func checkInvalidKeyRepair(_ store: SettingsStore, keys: String, fixed: String) {
        let page = KeymapPage(store: store)
        var keysDraft = KeymapTableDraft(store: store)
        XCTAssertNotNil(page.stageEdits(keysDraft))
        keysDraft.rows[1].cells[1] = "F4"
        XCTAssertNil(page.stageEdits(keysDraft))
        XCTAssertEqual(store.table("custom_keymap_table"), fixed)
        keysDraft = KeymapTableDraft(store: store)
        keysDraft.rows[1].cells[1] = "F3"
        XCTAssertNotNil(page.stageEdits(keysDraft))
        XCTAssertNotNil(page.stageEdits(KeymapTableDraft(keys)))
        XCTAssertEqual(store.table("custom_keymap_table"), fixed)
    }

    func checkRestoringConflictingRomanRules(_ file: URL) throws {
        let store = SettingsStore()
        let saved = "aa\tあ\naa\t亜\n"
        store.set("roman_table_preset_id", "")
        store.set("custom_roman_table", encodeTable(saved))
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        var draft = RomanTableDraft(store: store)
        draft.rows[1].cells[0] = "bb"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        draft = RomanTableDraft(store: store)
        draft.rows[1].cells[0] = "aa"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), before)
        draft = RomanTableDraft(store: store)
        draft.load("bb\tび\nbb\t美\n", preset: "custom")
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().table("custom_roman_table"), "bb\tび\nbb\t美\n")

        // Ordinary custom tables allow repeated input keys in source order.
        draft = RomanTableDraft(store: store)
        draft.load("cc\tし\ncc\t詩\n", preset: "custom")
        draft.rows[1].cells[0] = "cd"
        XCTAssertTrue(draft.stage(in: store))
        draft = RomanTableDraft(store: store)
        draft.rows[1].cells[0] = "cc"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().table("custom_roman_table"), "cc\tし\ncc\t詩\n")
    }
}
