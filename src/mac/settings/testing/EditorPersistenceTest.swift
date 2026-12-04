// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import XCTest
import SettingsBridge
import SettingsTestSession

private final class UnavailableLoginItemClient: MKSettingsClient {
    override func setLoginItemEnabled(_ enabled: Bool) -> Bool { false }
}

final class EditorPersistenceTest: XCTestCase {
    @MainActor func testSettingsTransactions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }
        checkApplyAfterLoginItemFailure()
        try checkRomanAndKeyEditors()
        checkLegacyKeymapEdits()
        try checkRecordedKeys(session)
        checkRomanImportAndPresetSwitch()
        try checkPersonalPresetChanges(directory)
        try checkImportValidation(directory)
        try checkTableByteOrderMark(directory)
        try checkDictionaryCapacity()
        try checkExternalDictionaryEdits(directory.appendingPathComponent("config1.db"))
        checkEditingIndividualTableRows()
        try checkDeletedBindingsAndConcurrentEdit(directory.appendingPathComponent("config1.db"))
        checkUnavailableRomanPreset()
        try checkCopyingCandidatePalette(directory.appendingPathComponent("config1.db"))
        checkKanaMode()
        checkFilteredSelection()
        try checkRevertedKeymapEdit(directory.appendingPathComponent("config1.db"))
        try checkEnglishRuleEdits(directory.appendingPathComponent("config1.db"))
        try checkReopenedEnglishPreset(directory.appendingPathComponent("config1.db"))
        try checkRevertedCharacterForm(directory.appendingPathComponent("config1.db"))
        try checkResetAfterConcurrentSave(directory.appendingPathComponent("config1.db"))
    }

    @MainActor private func checkRevertedCharacterForm(_ file: URL) throws {
        let store = SettingsStore()
        let key = "character_form_rules", preedit = "preedit_character_form", conversion = "conversion_character_form"
        let first = ["group": "A"]
        let second: [String: Any] = ["group": "0", preedit: 1]
        store.set(key, [first, second])
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        let page = InputPage(store: store, feedback: {})
        for index in [0, 1] {
            page.setCharacterForm(0, row: index, field: preedit)
            page.setCharacterForm(1, row: index, field: preedit)
        }
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), before)
        page.setCharacterForm(2, row: 0, field: conversion)
        XCTAssertTrue(store.save())
        let changed: [String: Any] = ["group": "A", conversion: 2]
        XCTAssertTrue((SettingsStore().rows(key) as NSArray).isEqual(to: [changed, second]))
    }

    private func checkResetAfterConcurrentSave(_ file: URL) throws {
        let store = SettingsStore()
        let preset = ["id": "kept", "name": "個人用", "table": encodeTable("ka\tか\n")]
        store.set("user_roman_table_presets", [preset])
        store.set("appearance_editor_window", 2)
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        store.reset()
        store.set("suggestions_size", 8)
        XCTAssertEqual(try Data(contentsOf: file), before)

        let other = SettingsStore()
        other.set("use_history_suggest", !other.bool("use_history_suggest"))
        XCTAssertTrue(other.save())
        let concurrent = try Data(contentsOf: file)
        XCTAssertFalse(store.save())
        XCTAssertEqual(try Data(contentsOf: file), concurrent)
        store.reload()
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(store.number("appearance_editor_window"), 2)
        XCTAssertEqual(store.bool("use_history_suggest"), other.bool("use_history_suggest"))

        store.reset()
        let defaultWindow = store.number("appearance_editor_window")
        store.set("suggestions_size", 8)
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        XCTAssertEqual(reopened.number("appearance_editor_window"), defaultWindow)
        XCTAssertEqual(reopened.number("suggestions_size"), 8)
        XCTAssertTrue((reopened.rows("user_roman_table_presets") as NSArray).isEqual(to: [preset]))
    }

    @MainActor private func checkRevertedKeymapEdit(_ file: URL) throws {
        let store = SettingsStore()
        let table = "Composition\tF4\tCommit\r\n# memo\r\nComposition\tF5\tCancel"
        store.set("session_keymap", 0)
        store.set("custom_keymap_table", encodeTable(table))
        XCTAssertTrue(store.save())
        let page = KeymapPage(store: store)
        var draft = KeymapTableDraft(store.keymapTable(0))
        draft.rows[0].cells[1] = "F6"
        draft.rows[0].cells[1] = "F4"
        let other = SettingsStore()
        other.set("use_history_suggest", !other.bool("use_history_suggest"))
        XCTAssertTrue(other.save())
        let concurrent = try Data(contentsOf: file)
        XCTAssertNil(page.stageEdits(draft, preset: 0))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), concurrent)
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), encodeTable(table))

        // A legacy row can be retained while confirming an edit that was undone.
        store.reload()
        store.set("custom_keymap_table", encodeTable(table + "\nComposition\tF9\tOldCommand"))
        XCTAssertTrue(store.save())
        var legacy = KeymapTableDraft(store.keymapTable(0))
        legacy.rows[0].cells[1] = "F7"
        XCTAssertNotNil(page.stageEdits(legacy, preset: 0))
        legacy.rows[0].cells[1] = "F4"
        XCTAssertNil(page.stageEdits(legacy, preset: 0))
        XCTAssertFalse(store.dirty)
    }

    private func checkEnglishRuleEdits(_ file: URL) throws {
        let store = SettingsStore()
        let first = ["input": "example", "preferred": "Example"]
        let second = ["input": "sample", "preferred": "Sample"]
        let explicit: [String: Any] = ["input": "swift", "preferred": "Swift", "behavior": 0, "enabled": true]
        store.set("auto_update_english_presets", false)
        store.set("english_input_exceptions", [first, second, explicit])
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        var draft = EnglishDictionaryDraft(store: store)
        var rule = try XCTUnwrap(draft.rules.first)
        rule.mode = "candidate"
        draft.edit(rule)
        rule.mode = "auto"
        draft.edit(rule)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertFalse(store.dirty)

        rule.enabled = false
        draft.edit(rule)
        XCTAssertNil(draft.stage(in: store))
        var undo = EnglishDictionaryDraft(store: store)
        var undoRule = try XCTUnwrap(undo.rules.first)
        undoRule.enabled = true
        undo.edit(undoRule)
        XCTAssertNil(undo.stage(in: store))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(draft.stage(in: store))
        store.reload()
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        let rows = reopened.rows("english_input_exceptions")
        let disabled: [String: Any] = ["input": "example", "preferred": "Example", "enabled": false]
        XCTAssertTrue((rows as NSArray).isEqual(to: [disabled, second, explicit]))

        let applied = try Data(contentsOf: file)
        draft = EnglishDictionaryDraft(store: reopened)
        draft.restoreRecommended(reset: true, all: true)
        XCTAssertNil(draft.stage(in: reopened))
        reopened.reload()
        XCTAssertEqual(try Data(contentsOf: file), applied)
        XCTAssertTrue((reopened.rows("english_input_exceptions") as NSArray).isEqual(to: [disabled, second, explicit]))
    }

    private func checkReopenedEnglishPreset(_ file: URL) throws {
        let store = SettingsStore()
        store.reset()
        let suppressed = ["unused-z", "unused-a"]
        store.set("suppressed_english_preset_ids", suppressed)
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        var draft = EnglishDictionaryDraft(store: store)
        let original = try XCTUnwrap(draft.rules.first { !$0.origin.isEmpty })
        var edited = original
        edited.input = "reopenedpresettest"
        edited.preferred = "ReopenedPresetTest"
        draft.edit(edited)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(Set(store.values["suppressed_english_preset_ids"] as? [String] ?? []),
                       Set(suppressed + [original.origin]))

        func revert(_ draft: inout EnglishDictionaryDraft) throws -> EnglishRule {
            var rule = try XCTUnwrap(draft.rules.first { $0.input == edited.input })
            rule.input = original.input
            rule.preferred = original.preferred
            draft.edit(rule)
            return try XCTUnwrap(draft.rules.first { $0.id == rule.id })
        }
        var reopened = EnglishDictionaryDraft(store: store)
        XCTAssertEqual(try revert(&reopened).origin, original.origin)
        // Cancel the sheet. Reopen and confirm the same reversal.
        reopened = EnglishDictionaryDraft(store: store)
        XCTAssertEqual(try revert(&reopened).origin, original.origin)
        XCTAssertNil(reopened.stage(in: store))
        XCTAssertEqual(store.values["suppressed_english_preset_ids"] as? [String], suppressed)
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), before)

        // A replacement from a file has its own identity, even with identical text.
        XCTAssertNil(draft.stage(in: store))
        var imported = EnglishDictionaryDraft(store: store)
        let index = try XCTUnwrap(imported.rules.firstIndex { $0.input == edited.input })
        imported.rules[index] = EnglishRule(imported.rules[index].proto)
        XCTAssertNil(imported.stage(in: store))
        imported = EnglishDictionaryDraft(store: store)
        XCTAssertEqual(try revert(&imported).origin, "")

        // Applying the customization makes it permanent across editor sessions.
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save())
        var committed = EnglishDictionaryDraft(store: store)
        XCTAssertEqual(try revert(&committed).origin, "")
        XCTAssertNil(committed.stage(in: store))
        XCTAssertTrue(store.save())
        let persisted = EnglishDictionaryDraft(store: SettingsStore())
        XCTAssertEqual(persisted.rules.first { $0.input == original.input }?.origin, "")
    }

    private func checkEditingIndividualTableRows() {
        let store = SettingsStore()
        let roman = "# notes\r\na\tあ\t\t\r\n\n# second\nki\tき\r\n# end"
        var draft = RomanTableDraft(store: store)
        draft.load(roman, preset: "custom")
        draft.rows[1].cells[1] = "木"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let expected = roman.replacingOccurrences(of: "ki\tき", with: "ki\t木")
        XCTAssertEqual(SettingsStore().string("custom_roman_table"), encodeTable(expected))
        draft.rows.removeFirst()
        draft.rows.insert(RuleRow(cells: ["su", "す", "", ""]), at: 0)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let replaced = SettingsStore().table("custom_roman_table")
        XCTAssertTrue(replaced.contains("# notes\r\n"))
        XCTAssertTrue(replaced.contains("# second\n"))
        XCTAssertTrue(replaced.hasSuffix("# end"))
        XCTAssertEqual(RuleDocument(replaced, format: .roman).rows.map { $0.cells[0] }, ["su", "ki"])

        let keys = "status\tkey\tcommand\r\n# bindings\r\nComposition\tCtrl F10\tCommit\r\n" +
            "Conversion\tCtrl Delete\tDeleteSelectedCandidate\nZenzConversion\tCtrl Delete\tBlockVisibleZenzCorrection\n\n# last"
        var keyDraft = KeymapTableDraft(keys)
        keyDraft.rows[0].cells[1] = "Ctrl F11"
        let exported = keys.replacingOccurrences(of: "F10", with: "F11")
        XCTAssertEqual(encodeTable(keyDraft.document), encodeTable(exported))
        keyDraft.stage(in: store, preset: 0)
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(exported))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), encodeTable(exported))

        let duplicates = RuleDocument("#\t＃\r\na\t甲\r\n# 間\na\t乙\r", format: .roman)
        var rows = duplicates.rows
        XCTAssertEqual(rows.map { $0.cells[0] }, ["#", "a", "a"])
        rows[2].cells[1] = "丙"
        XCTAssertEqual(encodeTable(duplicates.render(rows)), encodeTable("#\t＃\r\na\t甲\r\n# 間\na\t丙\r"))
    }

    private func checkDeletedBindingsAndConcurrentEdit(_ file: URL) throws {
        let editor = SettingsStore()
        let stale = SettingsStore()
        let old = editor.keymapTable(0)
        var draft = KeymapTableDraft(old)
        let originalCount = draft.rows.count
        draft.rows.removeAll { $0.cells.prefix(2).elementsEqual(["Conversion", "Ctrl Delete"]) }
        XCTAssertLessThan(draft.rows.count, originalCount)
        draft.stage(in: editor, preset: 0)
        XCTAssertTrue(editor.save())
        let expected = draft.document
        let bytes = try Data(contentsOf: file)
        stale.reset()
        XCTAssertFalse(stale.save())
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        stale.reload()
        XCTAssertEqual(stale.table("custom_keymap_table"), expected)
        stale.selectKeymap(1)
        XCTAssertTrue(stale.save())
        stale.selectKeymap(0)
        XCTAssertTrue(stale.save())
        XCTAssertEqual(SettingsStore().table("custom_keymap_table"), expected)
    }

    private func checkUnavailableRomanPreset() {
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

    @MainActor private func checkCopyingCandidatePalette(_ file: URL) throws {
        let store = SettingsStore()
        store.set("candidate_window_color_theme", 0)
        store.set("candidate_window_custom_color_palette.background_color", 0x123456)
        store.set("candidate_window_custom_color_palette.footer_text_color", 0x654321)
        for (index, name) in [(1, "suggest"), (2, "ruby")] {
            store.set("appearance_editor_window", index)
            store.set(name + "_window_color_theme", 2)
            AppearancePage(store: store).copyCandidatePalette()
            XCTAssertTrue(store.save())
            XCTAssertEqual(SettingsStore().number(name + "_window_custom_color_palette.background_color"), 0x123456)
        }
        XCTAssertEqual(SettingsStore().number("suggest_window_custom_color_palette.footer_text_color"), 0x654321)
        let before = try Data(contentsOf: file)
        store.reset()
        store.set("appearance_editor_window", 2)
        AppearancePage(store: store).copyCandidatePalette()
        store.reload()
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(store.number("ruby_window_custom_color_palette.background_color"), 0x123456)
    }

    private func checkKanaMode() {
        let store = SettingsStore()
        XCTAssertTrue(applyRomanPreset("seoto", store))
        let expected = store.string("custom_roman_table")
        for method in [0, 1, 0] {
            store.set("preedit_method", method)
            XCTAssertTrue(store.save())
            let reopened = SettingsStore()
            XCTAssertEqual(reopened.number("preedit_method"), method)
            XCTAssertEqual(reopened.usesRomanInput, method == 0)
            XCTAssertEqual(romanSelection(reopened), "seoto")
            XCTAssertEqual(reopened.string("custom_roman_table"), expected)
        }
    }

    private func checkFilteredSelection() {
        let store = SettingsStore()
        var dictionary = EnglishDictionaryDraft(store: store)
        dictionary.auto = false
        let hidden = EnglishRule(["input": "hidden", "preferred": "Hidden"])
        let shown = EnglishRule(["input": "shown", "preferred": "Shown"])
        dictionary.rules = [hidden, shown]
        let selection: Set = [hidden.id, shown.id]
        XCTAssertTrue(visibleSelection([hidden.id], in: [shown]).isEmpty)
        let deletable = visibleSelection(selection, in: [shown])
        XCTAssertEqual(deletable, [shown.id])
        dictionary.rules.removeAll { deletable.contains($0.id) }
        XCTAssertNil(dictionary.stage(in: store))
        XCTAssertTrue(store.save())
        let inputs = SettingsStore().rows("english_input_exceptions").compactMap { $0["input"] as? String }
        XCTAssertTrue(inputs.contains("hidden"))
        XCTAssertFalse(inputs.contains("shown"))

        var keys = KeymapTableDraft("Composition\tCtrl F10\tCommit\nComposition\tCtrl F11\tCommit\n")
        let shownKey = keys.rows[1]
        let selectedKeys = visibleSelection(Set(keys.rows.map(\.id)), in: [shownKey])
        XCTAssertEqual(selectedKeys, [shownKey.id])
        keys.rows.removeAll { selectedKeys.contains($0.id) }
        keys.stage(in: store, preset: 0)
        XCTAssertTrue(store.save())
        let saved = SettingsStore().table("custom_keymap_table")
        XCTAssertTrue(saved.contains("Ctrl F10"))
        XCTAssertFalse(saved.contains("Ctrl F11"))
    }

    @MainActor private func checkTableByteOrderMark(_ directory: URL) throws {
        let store = SettingsStore()
        let file = directory.appendingPathComponent("bom.tsv")
        let header = "status\tkey\tcommand\r\n"
        let keys = header + "Composition\tF1\tCancel\r\n# memo\r\nComposition\tF2\tCommit"
        let roman = "ka\tか\r\n# memo\r\nki\tき\t\t"
        for (key, rules) in [("custom_keymap_table", keys), ("custom_roman_table", roman)] {
            let original = "\u{feff}" + rules
            try Data(original.utf8).write(to: file)
            let imported = try EditorImport.table.readTable(file)
            XCTAssertEqual(imported, original)
            store.set(key, encodeTable(imported))
        }
        XCTAssertEqual(try EditorImport.personalPreset.readTable(file), "\u{feff}" + roman)
        store.set("session_keymap", 0)
        store.set("roman_table_preset_id", "")
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        var keyDraft = KeymapTableDraft(reopened.keymapTable(0))
        XCTAssertEqual(keyDraft.rows.map { $0.cells[1] }, ["F1", "F2"])
        keyDraft.rows[1].cells[1] = "F3"
        keyDraft.stage(in: reopened, preset: 0)
        var romanDraft = RomanTableDraft(store: reopened)
        XCTAssertEqual(romanDraft.rows.map { $0.cells[0] }, ["ka", "ki"])
        romanDraft.rows[0].cells[1] = "カ"
        romanDraft.modified = true
        XCTAssertTrue(romanDraft.stage(in: reopened))
        XCTAssertTrue(reopened.save())
        let saved = SettingsStore()
        XCTAssertEqual(saved.string("custom_keymap_table"), encodeTable("\u{feff}" + keys.replacingOccurrences(of: "F2", with: "F3")))
        XCTAssertEqual(saved.string("custom_roman_table"), encodeTable("\u{feff}" + roman.replacingOccurrences(of: "か", with: "カ")))
        let page = KeymapPage(store: saved)
        for invalid in [keys + "\nstatus\tkey\tcommand", "status\twrong\theader\n" + keys,
                        keys + "\nstatus\tF4\tEditInsert", keys + "\nunknown\tF4\tReportBug"] {
            XCTAssertNotNil(page.validationError(KeymapTableDraft(invalid).rows))
        }
        let bindings = String(keys.dropFirst(header.count))
        let headerless = KeymapTableDraft("\u{feff}" + bindings)
        XCTAssertEqual(headerless.document, "\u{feff}status\tkey\tcommand\n" + bindings)
        let literal = RuleDocument("# memo\r\nka\t\u{feff}か\t\t\r", format: .roman)
        var edited = literal.rows
        edited[0].cells[0] = "ki"
        XCTAssertEqual(literal.render(edited), "# memo\r\nki\t\u{feff}か\t\t\r")
    }

    @MainActor private func checkImportValidation(_ directory: URL) throws {
        let store = SettingsStore()
        let oldTable = store.string("custom_roman_table")
        let file = directory.appendingPathComponent("rules.tsv")
        for (format, limit) in [(EditorImport.table, 100 * 1024 - 1), (.personalPreset, 64 * 1024),
                                (.englishDictionary, 2 * 1024 * 1024)] {
            try Data(repeating: 65, count: limit).write(to: file)
            XCTAssertEqual(try format.read(file).count, limit)
            try Data(repeating: 65, count: limit + 1).write(to: file)
            XCTAssertThrowsError(try format.read(file))
        }
        for bytes in [Data("#\0comment\na\tあ".utf8), Data([0xff])] {
            try bytes.write(to: file)
            XCTAssertThrowsError(try EditorImport.table.readTable(file))
            XCTAssertThrowsError(try EditorImport.personalPreset.readTable(file))
        }
        XCTAssertThrowsError(try EditorImport.table.read(directory))
        XCTAssertNil(ExternalPage.pathToAdd(directory, existing: []))
        XCTAssertNil(ExternalPage.pathToAdd(URL(fileURLWithPath: "/dev/null"), existing: []))
        let alias = directory.appendingPathComponent("alias.tsv")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        XCTAssertNotNil(ExternalPage.pathToAdd(alias, existing: []))
        XCTAssertNil(ExternalPage.pathToAdd(alias, existing: [RuleRow(cells: [file.path, "", "0"])]))
        for preset in ["", "simplified_azik", "shingetsu", "seoto", "seoto_plus"] {
            XCTAssertNil(store.client.romanError(store.client.romanTable(preset), personal: false), preset)
        }
        let page = KeymapPage(store: store)
        XCTAssertNotNil(page.validationError(Array(repeating: RuleRow(cells: ["Direct","Ctrl F10","Reconvert"]), count: 10001)))
        XCTAssertEqual(try normalizedPresetName("  配列  ", rows: []), "配列")
        XCTAssertThrowsError(try normalizedPresetName("  old ", rows: [["name": "Old"]]))
        XCTAssertThrowsError(try normalizedPresetName("か\u{3099}", rows: [["name": "が"]]))
        XCTAssertThrowsError(try normalizedPresetName("予備", rows: [["name": "  予備  "]]))
        XCTAssertEqual(try normalizedPresetName(String(repeating: "字", count: 64), rows: []).count, 64)
        XCTAssertThrowsError(try normalizedPresetName(String(repeating: "字", count: 65), rows: []))
        for (personal, limit) in [(true, 4000), (false, 10000)] {
            let full = String(repeating: "aa\tあ\n", count: limit)
            XCTAssertNil(store.client.romanError(full, personal: personal))
            XCTAssertNotNil(store.client.romanError(full + "bb\tび\n", personal: personal))
        }

        let json = directory.appendingPathComponent("rules.json")
        let entry = #"{"input":"example","preferred":"Example","mode":"auto","enabled":true}"#
        func load(_ version: String, _ entries: String) throws -> [EnglishRule] {
            try Data("{\"schema_version\":\(version),\"rules\":[\(entries)]}".utf8).write(to: json)
            return try EnglishDictionaryDraft.importedRules(json)
        }
        XCTAssertEqual(try load("1", entry).first?.input, "example")
        XCTAssertThrowsError(try load("true", entry))
        XCTAssertThrowsError(try load("1", entry.replacingOccurrences(of: "true", with: "1")))
        XCTAssertThrowsError(try load("1", entry.replacingOccurrences(of: "auto", with: "other")))
        XCTAssertThrowsError(try load("1", entry + "," + entry))
        let header = "\u{feff} input\tpreferred\tmode\tenabled \r\n"
        try Data((header + "example\tExample\tauto\ttrue\r\n").utf8).write(to: file)
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(file).first?.input, "example")
        try Data((header + "\rexample\tExample\tauto\ttrue\r\n").utf8).write(to: file)
        XCTAssertThrowsError(try EnglishDictionaryDraft.importedRules(file))
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(SettingsStore().string("custom_roman_table"), oldTable)
        let previousWindow = store.number("appearance_editor_window")
        store.set("appearance_editor_window", previousWindow == 2 ? 0 : 2)
        let invalid = ["id": "loop", "name": "循環", "table": encodeTable("a\t\tb\nb\t\ta")]
        store.set("user_roman_table_presets", [invalid])
        XCTAssertFalse(applyRomanPreset("user:loop", store))
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.string("custom_roman_table"), oldTable)
        store.set("roman_table_preset_id", "user:loop")
        store.set("custom_roman_table", invalid["table"]!)
        XCTAssertFalse(store.save())
        XCTAssertEqual(SettingsStore().string("custom_roman_table"), oldTable)
        store.reload()
        XCTAssertEqual(store.number("appearance_editor_window"), previousWindow)
        let originalPaths = store.values["external_dictionary_paths"] as? [String]
        let tooManyPaths = (0...32).map { ["path": "/test/\($0).tsv"] }
        for sources in [tooManyPaths, [["path": "/test/a.tsv"], ["path": "/test/a.tsv"]], [["path": ""]]] {
            store.set("external_dictionary_source_options", sources)
            XCTAssertFalse(store.save())
            store.reload()
            XCTAssertEqual(store.values["external_dictionary_paths"] as? [String], originalPaths)
        }
    }

    @MainActor private func checkExternalDictionaryEdits(_ file: URL) throws {
        let editor = SettingsStore()
        let first = ["path": "/first.tsv", "display_name": "  辞書名  "]
        let second = ["path": "/second.tsv"]
        editor.set("external_dictionary_source_options", [first, second])
        XCTAssertTrue(editor.save())
        let saved = try Data(contentsOf: file)
        let files = [RuleRow(cells: ["/first.tsv", "  辞書名  ", "1"]),
                     RuleRow(cells: ["/second.tsv", "", "0"])]
        let stale = SettingsStore()
        let originalRows = [RuleRow(cells: ["/first.tsv", "  辞書名  ", "0"]), files[1]]
        let enabled = editor.bool("enable_external_dictionary")
        ExternalPage.stage([RuleRow(cells: ["/first.tsv", "別名", "1"]),
                            RuleRow(cells: ["/second.tsv", "追加名", "1"])], enabled: enabled, in: editor)
        ExternalPage.stage(originalRows, enabled: enabled, in: editor)
        XCTAssertFalse(editor.dirty)
        XCTAssertTrue(editor.save())
        XCTAssertEqual(try Data(contentsOf: file), saved)
        ExternalPage.stage(files, enabled: true, in: editor)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        editor.reload()
        XCTAssertFalse(editor.dirty)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        ExternalPage.stage(files, enabled: true, in: editor)
        XCTAssertTrue(editor.save())
        let applied = try Data(contentsOf: file)
        let reopened = SettingsStore()
        let rows = reopened.rows("external_dictionary_source_options")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?["display_name"] as? String, "  辞書名  ")
        XCTAssertEqual(rows.first?["match_mode"] as? Int, 1)
        XCTAssertTrue((rows.last as NSDictionary?)?.isEqual(to: second) == true)
        stale.set("enable_external_dictionary", true)
        stale.set("suggestions_size", 8)
        XCTAssertFalse(stale.save())
        XCTAssertEqual(try Data(contentsOf: file), applied)
        stale.reload()
        XCTAssertTrue(stale.bool("enable_external_dictionary"))
        XCTAssertEqual(stale.number("suggestions_size"), reopened.number("suggestions_size"))

        let renamed = [RuleRow(cells: ["/second.tsv", "  二番目  ", "0"]), files[0]]
        ExternalPage.stage(renamed, enabled: true, in: reopened)
        XCTAssertTrue(reopened.save())
        let reordered = SettingsStore().rows("external_dictionary_source_options")
        XCTAssertEqual(reordered.map { $0["path"] as? String }, ["/second.tsv", "/first.tsv"])
        XCTAssertEqual(reordered.first?["display_name"] as? String, "二番目")
        XCTAssertNil(reordered.first?["match_mode"])
        XCTAssertTrue((reordered.last as NSDictionary?)?.isEqual(rows.first) == true)
    }

    private func checkDictionaryCapacity() throws {
        let store = SettingsStore()
        var draft = EnglishDictionaryDraft(store: store)
        draft.auto = false
        draft.rules = (0..<4095).map { i in
            let suffix = [i / 676, i / 26 % 26, i % 26].map { Character(UnicodeScalar(97 + $0)!) }
            return EnglishRule(["input": "limit" + String(suffix), "preferred": "Limit"])
        }
        draft.restoreRecommended(reset: false)
        XCTAssertEqual(draft.rules.count, 4096)
        draft.restoreRecommended(reset: true)
        XCTAssertEqual(draft.rules.count, 4096)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().rows("english_input_exceptions").count, 4096)
        var edited = EnglishRule(["input": " word ", "preferred": " Word "])
        edited.trimEditedText()
        XCTAssertTrue(edited.valid)
        store.set("english_input_exceptions", store.rows("english_input_exceptions") + [edited.proto])
        XCTAssertFalse(store.save())
        XCTAssertEqual(SettingsStore().rows("english_input_exceptions").count, 4096)
    }

    private func checkRomanAndKeyEditors() throws {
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
        let custom = RomanTableDraft(store: store, selectCustom: true)
        XCTAssertEqual(custom.preset, "custom")
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(custom.stage(in: store))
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

        let available = Set(store.client.commands())
        XCTAssertEqual(store.keymapTable(0), store.client.keymap(3))
        for preset in [4, 5] {
            XCTAssertFalse(store.keymapTable(preset).isEmpty)
            reopened.set("custom_keymap_table", "")
            reopened.set("session_keymap", preset)
            reopened.selectKeymap(0)
            XCTAssertTrue(reopened.save())
            XCTAssertEqual(SettingsStore().table("custom_keymap_table"), store.client.keymap(preset))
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
            XCTAssertTrue(reopened.save())
            XCTAssertEqual(SettingsStore().table("custom_keymap_table"), presetTable)
            for row in rows where row.cells.first != "status" {
                let cells = row.cells
                XCTAssertEqual(cells.count, 3)
                if cells.count == 3 {
                    let commands = cells[2].components(separatedBy: "|")
                    if commands[0] == "ReportBug" {
                        // Shipped legacy binding, preserved in the table and hidden by the editor.
                        XCTAssertFalse(available.contains(commands[0]))
                    } else {
                        XCTAssertTrue(store.client.mode(cells[0], accepts: commands[0]), cells.joined(separator: "\t"))
                    }
                }
            }
        }
    }

    private func checkApplyAfterLoginItemFailure() {
        let store = SettingsStore(client: UnavailableLoginItemClient())
        let original = store.number("appearance_editor_window")
        let ruby = original == 2 ? 0 : 2
        let startup = store.bool("startup")
        store.set("appearance_editor_window", ruby)
        store.set("startup", !startup)
        XCTAssertFalse(store.save())
        XCTAssertTrue(store.dirty)
        XCTAssertEqual(SettingsStore().number("appearance_editor_window"), ruby)
        store.set("appearance_editor_window", original)
        store.set("startup", startup)
        XCTAssertTrue(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().number("appearance_editor_window"), original)
        XCTAssertFalse(store.dirty)
    }

    @MainActor private func checkRecordedKeys(_ session: MKTestSession) throws {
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
        var recorded: String?
        recorder.captured = { recorded = $0 }
        let cases: [(UInt16, String, String, NSEvent.ModifierFlags, String)] = [
            (82, "0", "0", .numericPad, "Numpad0"), (29, "0", "0", [], "0"),
            (76, "\r", "\r", .numericPad, "Separator"), (36, "\r", "\r", [], "Enter"),
            (69, "+", "+", .numericPad, "Add"), (65, ".", ".", .numericPad, "Decimal"),
            (0, "A", "a", .shift, "A"), (19, "@", "2", .shift, "@"),
            (93, "¥", "¥", [], "\\")
        ]
        for (code, chars, raw, flags, expected) in cases {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: chars, charactersIgnoringModifiers: raw, isARepeat: false, keyCode: code))
            recorded = nil
            recorder.keyDown(with: event)
            let key = try XCTUnwrap(recorded)
            XCTAssertTrue(store.client.validKey(key), key)
            XCTAssertTrue(store.client.key(key, overlaps: expected), "\(key) / \(expected)")
        }

        let leftControl = NSEvent.ModifierFlags.control.union(.init(rawValue: 0x1))
        let keypad = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [leftControl, .numericPad], timestamp: 0, windowNumber: 0, context: nil,
            characters: "0", charactersIgnoringModifiers: "0", isARepeat: false, keyCode: 82))
        recorder.keyDown(with: keypad)
        XCTAssertEqual(recorded?.lowercased(), "ctrl numpad0")
        recorder.distinguish = true
        recorded = nil
        recorder.keyDown(with: keypad)
        let shortcut = try XCTUnwrap(recorded)
        XCTAssertEqual(shortcut.lowercased(), "leftctrl numpad0")

        var draft = KeymapTableDraft("\u{feff}Direct\tCtrl F10\tReconvert\r\n# old\r\nComposition\tF2\tConvertToHiragana|Commit")
        XCTAssertEqual(draft.rows.count, 2)
        draft.rows[1].cells[1] = shortcut
        XCTAssertNil(KeymapPage(store: store).validationError(draft.rows))
        draft.stage(in: store, preset: 0)
        XCTAssertTrue(store.save())
        let restored = KeymapTableDraft(SettingsStore().table("custom_keymap_table"))
        XCTAssertEqual(restored.rows.map(\.cells), [
            ["Direct", "Ctrl F10", "Reconvert"], ["Composition", shortcut, "ConvertToHiragana|Commit"]
        ])
        XCTAssertTrue(restored.document.contains("# old\r\n"))
        XCTAssertTrue(session.verifyHiraganaCommit(key: shortcut))
    }

    @MainActor private func checkLegacyKeymapEdits() {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        func error(_ text: String) -> String? { page.validationError(RuleDocument(text, format: .keymap).rows) }
        let alias = "Direct\tCtrl F10\tInputModeHiragana"
        XCTAssertFalse(store.client.validKey("Ctrl F10\0x"))
        XCTAssertNotNil(error(alias + "\0invalid"))
        let second = "DirectInput\tCtrl F11\tReconvert"
        XCTAssertTrue(store.client.mode("Direct", accepts: "InputModeHiragana"))
        XCTAssertNil(error(alias + "\n" + second))
        XCTAssertNil(error("Direct\tCtrl F7\t IMEOff \r\n" + alias))
        XCTAssertNil(error("Composition\tCtrl F10\t | Commit || Delay(20) | Commit | "))
        XCTAssertNotNil(error("Composition\tCtrl F10\t || "))
        XCTAssertEqual(error("Direct\tCtrl F10\tReconvert | ReportBug\n" + alias) == nil,
                       !store.client.mode("Conversion", accepts: "ReportBug"))
        let bindings = [alias, second, "Conversion\tCtrl Delete\tDeleteSelectedCandidate",
                        "ZenzConversion\tCtrl Delete\tBlockVisibleZenzCorrection"]
        let table = "status\tkey\tcommand\n" + bindings.joined(separator: "\n") + "\n"
        store.set("custom_keymap_table", encodeTable(table))
        store.set("session_keymap", 0)
        XCTAssertTrue(store.save())
        XCTAssertNil(error(SettingsStore().table("custom_keymap_table").components(separatedBy: "\n").dropFirst().joined(separator: "\n")))
        let imported = "status\tkey\tcommand\r\n# my bindings\r\n" + bindings.joined(separator: "\r\n")
        let draft = KeymapTableDraft(imported)
        XCTAssertEqual(encodeTable(draft.document), encodeTable(imported))
        draft.stage(in: store, preset: 0)
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), encodeTable(imported))
        let headerless = KeymapTableDraft(bindings.joined(separator: "\n") + "\n")
        headerless.stage(in: store, preset: 0)
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().table("custom_keymap_table"), table)
        let canonical = "Direct\tCtrl F10\tCompositionModeHiragana"
        XCTAssertNotNil(error(canonical + "\nDirectInput\tCtrl F10\tReconvert"))
        let reserved = "Direct\tCtrl F10\tIMEOn"
        XCTAssertNotNil(error(reserved + "|UnknownAction"))
        XCTAssertNotNil(error("Composition\tKeyDown a\tCommit|Delay(5001)"))
        XCTAssertNil(error("Composition\tKeyDown a\tCommit|Delay(5000)"))
        for rows in [[reserved, canonical], [canonical, reserved]] {
            XCTAssertNotNil(error(rows.joined(separator: "\n")))
        }
        XCTAssertNil(error(canonical + "\nComposition\tCtrl F10\tCommit"))
        XCTAssertNil(error(alias + "\nDirectInput\tCtrl F10\tCompositionModeHiragana"))
        for preset in 1...5 {
            let table = store.client.keymap(preset)
            XCTAssertNil(page.validationError(RuleDocument(table, format: .keymap).rows), "preset \(preset)")
        }
    }

    private func checkPersonalPresetChanges(_ directory: URL) throws {
        let store = SettingsStore()
        let old = "# memo\r\nqa\t旧\r\n", new = "# memo\r\nqa\t新\r\n"
        let preset = ["id": "mine", "name": "元の名前", "table": encodeTable(old)]
        store.set("user_roman_table_presets", [preset])
        XCTAssertTrue(applyRomanPreset("user:mine", store))
        XCTAssertTrue(store.save())
        let db = directory.appendingPathComponent("config1.db")
        let original = try Data(contentsOf: db)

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
        XCTAssertEqual(try Data(contentsOf: db), original)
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

    private func checkRomanImportAndPresetSwitch() {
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
        draft.preset = "custom"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        XCTAssertEqual(romanSelection(reopened), "custom")
        XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable(named))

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
