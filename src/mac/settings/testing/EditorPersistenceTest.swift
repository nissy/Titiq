// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
import SettingsBridge
import SettingsTestSession

private final class UnavailableLoginItemClient: MKSettingsClient {
    override func isLoginItemEnabled() -> Bool { false }
    override func setLoginItemEnabled(_ enabled: Bool) -> Bool { false }
}

@MainActor private func accessibilityText(_ item: AnyObject, _ attribute: String) -> String? {
    let selector = NSSelectorFromString(attribute)
    guard let object = item as? NSObject, object.responds(to: selector),
          let value = object.perform(selector)?.takeUnretainedValue() else { return nil }
    return (value as? NSAttributedString)?.string ?? value as? String
}

@MainActor private func accessibilityControl(_ title: String, role: NSAccessibility.Role = .button, in element: AnyObject) -> AnyObject? {
    if element.accessibilityRole?() == role,
       accessibilityText(element, "accessibilityLabel") == title || accessibilityText(element, "accessibilityTitle") == title { return element }
    for child in element.accessibilityChildren?() ?? [] {
        if let match = accessibilityControl(title, role: role, in: child as AnyObject) { return match }
    }
    return nil
}

@MainActor private func containsEditorText(_ value: String, _ item: AnyObject) -> Bool {
    if ["accessibilityValue", "accessibilityLabel", "accessibilityTitle", "accessibilityIdentifier"].contains(where: {
        accessibilityText(item, $0) == value
    }) { return true }
    return (item.accessibilityChildren?() ?? []).contains { containsEditorText(value, $0 as AnyObject) }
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
        try checkCommandEditor()
        try checkPersonalManager(directory)
        try checkPresetLicenses(directory)
        try checkRomanSearch(directory.appendingPathComponent("config1.db"))
        try checkKeyHeaderSort(directory.appendingPathComponent("config1.db"))
        try checkStoredKeymapSeparators(session)
        checkRomanImportAndPresetSwitch()
        try checkRestoringConflictingRomanRules(directory.appendingPathComponent("config1.db"))
        try checkPersonalPresetChanges(directory)
        try checkEditingAfterSavingPreset(directory.appendingPathComponent("config1.db"))
        try checkDeletingLegacyPreset(session, file: directory.appendingPathComponent("config1.db"))
        try checkUndoingLegacyTableRepairs(session, file: directory.appendingPathComponent("config1.db"))
        try checkImportValidation(directory)
        try checkEnglishExportFormats(directory)
        try checkEnglishMenuActions(directory.appendingPathComponent("config1.db"))
        try checkTableByteOrderMark(directory)
        try checkUnreadableTableExports(directory.appendingPathComponent("config1.db"))
        try checkDictionaryCapacity()
        try checkExternalDictionaryEdits(session, file: directory.appendingPathComponent("config1.db"))
        checkEditingIndividualTableRows()
        try checkDeletedBindingsAndConcurrentEdit(directory.appendingPathComponent("config1.db"))
        checkUnavailableRomanPreset()
        try checkCopyingCandidatePalette(directory.appendingPathComponent("config1.db"))
        checkKanaMode()
        checkFilteredSelection()
        try checkRevertedKeymapEdit(directory.appendingPathComponent("config1.db"))
        try checkKeymapRowRoundTrips(directory.appendingPathComponent("config1.db"))
        try checkImportingBuiltinKeymap(directory.appendingPathComponent("config1.db"))
        try checkReopenedPresetEdits(directory.appendingPathComponent("config1.db"))
        try checkEnglishRuleEdits(directory.appendingPathComponent("config1.db"))
        try checkRenamedEnglishRuleMetadata(session, file: directory.appendingPathComponent("config1.db"))
        checkEnglishEditsWithPresetRestore()
        try checkReopenedEnglishPreset(directory.appendingPathComponent("config1.db"))
        try checkRevertedCharacterForm(directory.appendingPathComponent("config1.db"))
        try checkResetAfterConcurrentSave(directory.appendingPathComponent("config1.db"))
        try checkReplacingIdenticalEnglishRule(session, directory: directory)
        try checkEnglishHeaderSort(directory.appendingPathComponent("config1.db"))
        try checkSettingsWindow(directory.appendingPathComponent("config1.db"))
        try checkQtCaptureSequence()
        try checkQtKeyTableCases()
        try checkKeyCapacityControls()
        try checkQtRomanTableCases(session)
        try checkQtRomanScope(session, file: directory.appendingPathComponent("config1.db"))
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
        let table = "status\tkey\tcommand\nComposition\tF4\tCommit\r\n# memo\r\nComposition\tF5\tCancel"
        store.set("session_keymap", 0)
        store.set("custom_keymap_table", encodeTable(table))
        XCTAssertTrue(store.save())
        let page = KeymapPage(store: store)
        var draft = KeymapTableDraft(store: store)
        draft.rows[0].cells[1] = "F6"
        draft.rows[0].cells[1] = "F4"
        let other = SettingsStore()
        other.set("use_history_suggest", !other.bool("use_history_suggest"))
        XCTAssertTrue(other.save())
        let concurrent = try Data(contentsOf: file)
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), concurrent)
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), encodeTable(table))

        store.reload()
        let reopenedPage = KeymapPage(store: store)
        for key in ["F6", "F4"] {
            var reopened = KeymapTableDraft(store: store)
            reopened.rows[0].cells[1] = key
            XCTAssertNil(reopenedPage.stageEdits(reopened))
        }
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(table))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), concurrent)

        // A legacy row can be retained while confirming an edit that was undone.
        store.set("custom_keymap_table", encodeTable(table + "\nComposition\tF9\tOldCommand"))
        XCTAssertTrue(store.save())
        let imported = KeymapTableDraft(store.table("custom_keymap_table"))
        XCTAssertNotNil(page.stageEdits(imported))
        var legacy = KeymapTableDraft(store: store)
        legacy.rows[0].cells[1] = "F7"
        XCTAssertNil(page.stageEdits(legacy))
        legacy.rows[0].cells[1] = "F4"
        XCTAssertNil(page.stageEdits(legacy))
        XCTAssertFalse(store.dirty)
    }

    @MainActor private func checkKeymapRowRoundTrips(_ file: URL) throws {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        for newline in ["\n", "\r\n"] {
            for header in ["", "\u{feff}status\tkey\tcommand" + newline] {
                for ending in ["", newline] {
                    let rows = ["Composition\tF4\tCommit", "# memo", "Composition\tF5\tCancel"].joined(separator: newline)
                    let text = header + rows + ending
                    for add in [true, false] {
                        store.set("session_keymap", 0)
                        store.set("custom_keymap_table", encodeTable(text))
                        XCTAssertTrue(store.save())
                        let before = try Data(contentsOf: file)
                        var draft = KeymapTableDraft(store: store)
                        let last = try XCTUnwrap(draft.rows.last).cells
                        if add { draft.insert(RuleRow(cells: ["Composition", "F6", "Commit"])) }
                        else { draft.rows.removeLast() }
                        XCTAssertNil(page.stageEdits(draft))
                        XCTAssertTrue(store.dirty)
                        draft = KeymapTableDraft(store: store)
                        if add { draft.rows.removeLast() }
                        else { draft.insert(RuleRow(cells: last)) }
                        XCTAssertNil(page.stageEdits(draft))
                        let insertedEnding = header.isEmpty ? "\n" : newline
                        let expected = (header.isEmpty ? "status\tkey\tcommand\n" : header) + rows +
                            (add && !ending.isEmpty ? ending : insertedEnding)
                        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(expected))
                        XCTAssertEqual(store.dirty, expected != text)
                        XCTAssertEqual(try Data(contentsOf: file), before)
                        XCTAssertTrue(store.save())
                        XCTAssertNil(MKSettingsFileDifference(before, try Data(contentsOf: file),
                                                            ["custom_keymap_table": encodeTable(expected)]))
                    }
                }
            }
        }
        let header = "status\tkey\tcommand\r\n"
        let first = "Composition\tF4\tCommit\r\n", last = "Composition\tF5\tCancel"
        let memo = "# memo\n", added = "Composition\tF6\tCommit\r\n"
        for below in [false, true] {
            store.set("custom_keymap_table", encodeTable(header + first + memo + last))
            XCTAssertTrue(store.save())
            var draft = KeymapTableDraft(store: store)
            let position: RuleInsertion = below ? .after(draft.rows[0].id) : .before(draft.rows[1].id)
            draft.insert(RuleRow(cells: ["Composition", "F6", "Commit"]), at: position)
            XCTAssertNil(page.stageEdits(draft))
            XCTAssertTrue(store.save())
            XCTAssertEqual(SettingsStore().table("custom_keymap_table"), header + first + (below ? added + memo : memo + added) + last)
        }
    }

    @MainActor private func checkImportingBuiltinKeymap(_ file: URL) throws {
        let original = "status\tkey\tcommand\nComposition\tF11\tCommit\n"
        for preset in [3, 1] {
            for apply in [false, true] {
                let store = SettingsStore()
                store.selectKeymap(3)
                store.set("custom_keymap_table", encodeTable(original))
                XCTAssertTrue(store.save())
                let bytes = try Data(contentsOf: file)
                let imported = store.client.keymap(preset)
                let expected = preset == 3 ? original : imported
                let selection = preset == 3 ? 3 : 0
                let page = KeymapPage(store: store)
                XCTAssertNil(page.stageEdits(KeymapTableDraft(imported)))
                XCTAssertEqual(store.number("session_keymap"), selection)
                XCTAssertEqual(store.table("custom_keymap_table"), expected)
                XCTAssertEqual(try Data(contentsOf: file), bytes)
                if apply { XCTAssertTrue(store.save()) } else { store.reload() }
                let reopened = SettingsStore()
                XCTAssertEqual(reopened.number("session_keymap"), apply ? selection : 3)
                XCTAssertEqual(reopened.table("custom_keymap_table"), apply ? expected : original)
            }
        }
    }

    @MainActor private func checkReopenedPresetEdits(_ file: URL) throws {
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

        // An explicit file import, or applying an edit, creates a custom
        // table that can coincidentally match the old preset later.
        for importFile in [true, false] {
            store.selectKeymap(3)
            XCTAssertTrue(applyRomanPreset("user:roundtrip", store))
            editTables(key: "Ctrl Alt Shift F12", kana: "亜")
            if importFile {
                let imported = KeymapTableDraft(store.table("custom_keymap_table"))
                XCTAssertNil(KeymapPage(store: store).stageEdits(imported))
                var roman = RomanTableDraft(store: store)
                roman.load(roman.document, preset: "custom")
                XCTAssertTrue(roman.stage(in: store))
            } else {
                XCTAssertTrue(store.save())
            }
            editTables(key: key, kana: "あ")
            XCTAssertTrue(store.save())
            let reopened = SettingsStore()
            XCTAssertEqual(reopened.number("session_keymap"), 0)
            XCTAssertEqual(reopened.string("custom_keymap_table"), encodeTable(store.client.keymap(3)))
            XCTAssertEqual(romanSelection(reopened), "custom")
            XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable(personal))
        }
        toggleAttributeTwice()
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable("# memo\r\naa\tあ\t\t\r\n"))
        XCTAssertTrue(store.dirty)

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
        rule.input = "renamed"
        rule.mode = "candidate"
        rule.enabled = false
        draft.edit(rule)
        var neighbor = draft.rules[1]
        neighbor.enabled = false
        draft.edit(neighbor)
        XCTAssertNil(draft.stage(in: store))
        draft = EnglishDictionaryDraft(store: store)
        rule = try XCTUnwrap(draft.rules.first)
        rule.input = "example"
        rule.mode = "auto"
        rule.enabled = true
        draft.edit(rule)
        XCTAssertNil(draft.stage(in: store))
        let disabledNeighbor: [String: Any] = ["input": "sample", "preferred": "Sample", "enabled": false]
        XCTAssertTrue((store.rows("english_input_exceptions") as NSArray).isEqual(to: [first, disabledNeighbor, explicit]))
        draft = EnglishDictionaryDraft(store: store)
        neighbor = draft.rules[1]
        neighbor.enabled = true
        draft.edit(neighbor)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), before)
        draft = EnglishDictionaryDraft(store: store)
        rule = try XCTUnwrap(draft.rules.first)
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

    @MainActor private func checkRenamedEnglishRuleMetadata(_ session: MKTestSession, file: URL) throws {
        let store = SettingsStore()
        store.set("auto_update_english_presets", false)
        store.set("english_input_exceptions", [["input": "first", "preferred": "First"],
                                               ["input": "second", "preferred": "Second"]])
        XCTAssertTrue(store.save())
        XCTAssertTrue(session.markEnglishRule("first", value: 11))
        XCTAssertTrue(session.markEnglishRule("second", value: 22))
        store.reload()
        let before = try Data(contentsOf: file)
        XCTAssertEqual(MKEnglishRuleMarks(before), ["first": 11, "second": 22])
        func rename(_ from: String, _ to: String, in draft: inout EnglishDictionaryDraft) throws {
            var row = try XCTUnwrap(draft.rules.first { $0.input == from })
            row.input = to
            draft.edit(row)
        }
        var draft = EnglishDictionaryDraft(store: store)
        try rename("first", "intermediate", in: &draft)
        XCTAssertNil(draft.stage(in: store))
        draft = EnglishDictionaryDraft(store: store)
        try rename("second", "first", in: &draft)
        try rename("intermediate", "renamed", in: &draft)
        draft.edit(EnglishRule(["input": "second", "preferred": "New"]))
        XCTAssertNil(draft.stage(in: store))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.save())
        let after = try Data(contentsOf: file)
        XCTAssertEqual(MKEnglishRuleMarks(after), ["renamed": 11, "first": 22])
        let reopened = EnglishDictionaryDraft(store: SettingsStore())
        XCTAssertEqual(reopened.rules.map(\.input), ["renamed", "first", "second"])
        XCTAssertEqual(reopened.rules.map(\.preferred), ["First", "Second", "New"])

        draft = EnglishDictionaryDraft(store: store)
        draft.restoreRecommended(reset: false)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let managed = try XCTUnwrap(draft.rules.first { !$0.origin.isEmpty })
        XCTAssertTrue(session.markEnglishRule(managed.input, value: 33))
        store.reload()
        draft = EnglishDictionaryDraft(store: store)
        draft.restoreRecommended(reset: true)
        let index = try XCTUnwrap(draft.rules.firstIndex { $0.input == "renamed" })
        draft.rules[index] = EnglishRule(["input": "renamed", "preferred": "Imported"])
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(MKEnglishRuleMarks(try Data(contentsOf: file)), ["first": 22])

        for applyDeletion in [false, true] {
            for applyRestoration in [false, true] {
                draft = EnglishDictionaryDraft(store: store)
                draft.restoreRecommended(reset: false)
                XCTAssertNil(draft.stage(in: store))
                XCTAssertTrue(store.save())
                XCTAssertTrue(session.markEnglishRule(managed.input, value: 33))
                store.reload()
                let parent = SettingsWindow(store: store)
                defer { parent.window.close() }
                draft = EnglishDictionaryDraft(store: store)
                draft.rules.removeAll { $0.origin == managed.origin }
                XCTAssertNil(draft.stage(in: store))
                if applyDeletion { parent.refresh(); try parent.press("適用") }
                let beforeAdd = try Data(contentsOf: file)
                draft = EnglishDictionaryDraft(store: store)
                draft.restoreRecommended(reset: false)
                XCTAssertNil(draft.stage(in: store))
                XCTAssertEqual(try Data(contentsOf: file), beforeAdd)
                parent.refresh()
                try parent.press(applyRestoration ? "適用" : "キャンセル")
                store.reload()
                let saved = try Data(contentsOf: file)
                if !applyRestoration { XCTAssertEqual(saved, beforeAdd) }
                let row = store.rows("english_input_exceptions").first { $0["input"] as? String == managed.input }
                XCTAssertEqual(row != nil, applyRestoration || !applyDeletion)
                if let row { XCTAssertEqual(row["system_preset_id"] as? String, managed.origin) }
                let marks = try XCTUnwrap(MKEnglishRuleMarks(saved))
                XCTAssertEqual(marks[managed.input], !applyDeletion && !applyRestoration ? 33 : nil)
                XCTAssertEqual(marks["first"], 22)
                XCTAssertNil(marks["renamed"])
            }
        }
        XCTAssertTrue(session.markEnglishRule(managed.input, value: 44))
        store.reload()
        draft = EnglishDictionaryDraft(store: store)
        try rename(managed.input, "detachedword", in: &draft)
        XCTAssertNil(draft.stage(in: store))
        draft = EnglishDictionaryDraft(store: store)
        draft.restoreRecommended(reset: false)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(MKEnglishRuleMarks(try Data(contentsOf: file)), ["first": 22, "detachedword": 44])
    }

    private func checkReplacingIdenticalEnglishRule(_ session: MKTestSession, directory: URL) throws {
        let store = SettingsStore()
        let alpha = ["input": "alpha", "preferred": "Alpha"]
        let beta = ["input": "beta", "preferred": "Beta"]
        let explicit: [String: Any] = ["input": "alpha", "preferred": "Alpha", "behavior": 0, "enabled": true]
        let db = directory.appendingPathComponent("config1.db")
        let tsv = directory.appendingPathComponent("alpha.tsv")
        let json = directory.appendingPathComponent("alpha.json")
        try "input\tpreferred\tmode\tenabled\nalpha\tAlpha\tauto\ttrue\n"
            .write(to: tsv, atomically: true, encoding: .utf8)
        try #"{"schema_version":1,"rules":[{"input":"alpha","preferred":"Alpha","mode":"auto","enabled":true}]}"#
            .write(to: json, atomically: true, encoding: .utf8)
        store.set("auto_update_english_presets", false)
        for file in [tsv, json] {
            for replace in [false, true] {
                // Both omitted defaults and already explicit defaults occur in profiles.
                for original in [alpha as [String: Any], explicit] {
                    store.set("english_input_exceptions", [original, beta])
                    XCTAssertTrue(store.save())
                    XCTAssertTrue(session.markEnglishRule("alpha", value: 11))
                    XCTAssertTrue(session.markEnglishRule("beta", value: 22))
                    store.reload()
                    let before = try Data(contentsOf: db)
                    let imported = try EnglishDictionaryDraft.importedRules(file)
                    XCTAssertEqual(imported.first?.proto as NSDictionary?, explicit as NSDictionary)
                    var draft = EnglishDictionaryDraft(store: store)
                    try draft.importRules(imported, replacing: replace)
                    XCTAssertFalse(store.dirty)
                    draft = EnglishDictionaryDraft(store: store)  // Cancel the editor.
                    XCTAssertEqual(draft.rules.count, 2)
                    try draft.importRules(imported, replacing: replace)
                    XCTAssertNil(draft.stage(in: store))
                    XCTAssertTrue(store.dirty)
                    XCTAssertEqual(try Data(contentsOf: db), before)
                    draft = EnglishDictionaryDraft(store: store)
                    XCTAssertNil(draft.stage(in: store))
                    XCTAssertTrue(store.save())
                    let after = try Data(contentsOf: db)
                    XCTAssertEqual(MKEnglishRuleMarks(after), replace ? [:] : ["beta": 22])
                    let expected = replace ? [explicit] : [explicit, beta]
                    XCTAssertTrue((SettingsStore().rows("english_input_exceptions") as NSArray).isEqual(to: expected))
                    draft = EnglishDictionaryDraft(store: store)
                    try draft.importRules(imported, replacing: replace)
                    XCTAssertNil(draft.stage(in: store))
                    XCTAssertFalse(store.dirty)
                    XCTAssertTrue(store.save())
                    XCTAssertEqual(try Data(contentsOf: db), after)
                }
            }
        }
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

    private func checkEnglishEditsWithPresetRestore() {
        let store = SettingsStore()
        let custom = ["input": "customword", "preferred": "CustomWord"]
        store.set("english_input_exceptions", [custom])
        XCTAssertTrue(store.save())
        var draft = EnglishDictionaryDraft(store: store)
        var rule = draft.rules[0]
        rule.input = "changedword"
        rule.enabled = false
        draft.edit(rule)
        XCTAssertNil(draft.stage(in: store))
        draft = EnglishDictionaryDraft(store: store)
        draft.restoreRecommended(reset: true)
        XCTAssertNil(draft.stage(in: store))
        draft = EnglishDictionaryDraft(store: store)
        rule = draft.rules[0]
        rule.input = "customword"
        rule.enabled = true
        draft.edit(rule)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertEqual(store.rows("english_input_exceptions").first as NSDictionary?, custom as NSDictionary)
        XCTAssertGreaterThan(draft.rules.count, 1)
    }

    @MainActor private func checkEditingIndividualTableRows() {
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
        draft.insert(RuleRow(cells: ["su", "す", "", ""]), at: .before(draft.rows[0].id))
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
        XCTAssertNil(KeymapPage(store: store).stageEdits(keyDraft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(exported))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), encodeTable(exported))

        let duplicates = RuleDocument("#\t＃\r\na\t甲\r\n# 間\na\t乙\r", format: .roman)
        var rows = duplicates.rows
        XCTAssertEqual(rows.map { $0.cells[0] }, ["#", "a", "a"])
        rows[2].cells[1] = "丙"
        XCTAssertEqual(encodeTable(duplicates.render(rows)), encodeTable("#\t＃\r\na\t甲\r\n# 間\na\t丙\r"))
    }

    @MainActor private func checkDeletedBindingsAndConcurrentEdit(_ file: URL) throws {
        let editor = SettingsStore()
        let stale = SettingsStore()
        let old = editor.table("custom_keymap_table")
        var draft = KeymapTableDraft(old)
        let originalCount = draft.rows.count
        draft.rows.removeAll { $0.cells.prefix(2).elementsEqual(["Conversion", "Ctrl Delete"]) }
        XCTAssertLessThan(draft.rows.count, originalCount)
        XCTAssertNil(KeymapPage(store: editor).stageEdits(draft))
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

    @MainActor private func checkFilteredSelection() {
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
        XCTAssertNil(KeymapPage(store: store).stageEdits(keys))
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
        var keyDraft = KeymapTableDraft(reopened.table("custom_keymap_table"))
        XCTAssertEqual(keyDraft.rows.map { $0.cells[1] }, ["F1", "F2"])
        keyDraft.rows[1].cells[1] = "F3"
        XCTAssertNil(KeymapPage(store: reopened).stageEdits(keyDraft))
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
        var registrations = ExternalDictionaryDraft(store: store)
        let count = registrations.files.count
        XCTAssertTrue(registrations.add([directory, URL(fileURLWithPath: "/dev/null")]))
        XCTAssertEqual(registrations.files.count, count)
        XCTAssertEqual(ExternalPage.fileState(directory.path), "未検出・読込不可")
        let alias = directory.appendingPathComponent("alias.tsv")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        XCTAssertTrue(registrations.add([alias, file]))
        XCTAssertEqual(registrations.files.count, count + 1)
        XCTAssertEqual(registrations.files.last?.path, alias.path)
        XCTAssertEqual(ExternalPage.fileState(alias.path), "ファイルあり")
        for preset in ["", "simplified_azik", "shingetsu", "seoto", "seoto_plus"] {
            XCTAssertNil(store.client.romanError(store.client.romanTable(preset), personal: false), preset)
        }
        let page = KeymapPage(store: store)
        XCTAssertNotNil(page.validationError(Array(repeating: RuleRow(cells: ["Direct","Ctrl F10","Reconvert"]), count: 10001)))
        XCTAssertEqual(try normalizedPresetName("  配列  ", rows: []), "配列")
        XCTAssertThrowsError(try normalizedPresetName("  old ", rows: [["name": "Old"]]))
        XCTAssertThrowsError(try normalizedPresetName("か\u{3099}", rows: [["name": "が"]]))
        for (old, new) in [("ẞ", "ß"), ("ﬅ", "ﬆ"), ("Σ", "ς")] {
            XCTAssertThrowsError(try normalizedPresetName(new, rows: [["name": old]]))
        }
        for (old, new) in [("ß", "ss"), ("ﬀ", "ff"), ("sß", "ßs"), ("i", "İ"), ("Ａ", "A")] {
            XCTAssertEqual(try normalizedPresetName(new, rows: [["name": old]]), new)
        }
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
        let duplicate = #"{"schema_version":0,"schema_version":1,"rules":[{"input":"alpha","input":"beta","preferred":"B,}","mode":"auto","enabled":true}]}"#
        let hidden = directory.appendingPathComponent(".json")
        try Data(duplicate.utf8).write(to: hidden)
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(hidden).first?.fields, ["beta","B,}","auto","true"])
        for bytes in [duplicate.data(using: .utf16)!, duplicate.data(using: .utf32)!,
                      Data(duplicate.replacingOccurrences(of: "true}", with: "true,}").utf8),
                      Data(duplicate.replacingOccurrences(of: "}]", with: "}, ]").utf8)] {
            try bytes.write(to: hidden)
            XCTAssertThrowsError(try EnglishDictionaryDraft.importedRules(hidden))
        }
        try (Data([0xef,0xbb,0xbf]) + Data(duplicate.utf8)).write(to: hidden)
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(hidden).first?.input, "beta")
        let imported = try load("1", entry)
        var invalidDraft = EnglishDictionaryDraft(store: store)
        invalidDraft.rules = [EnglishRule(["input": "example", "preferred": "Bad spelling"])]
        XCTAssertThrowsError(try invalidDraft.importRules(imported, replacing: false))
        XCTAssertEqual(invalidDraft.rules.first?.preferred, "Bad spelling")
        XCTAssertNotNil(invalidDraft.stage(in: store))
        try invalidDraft.importRules(imported, replacing: true)
        XCTAssertEqual(invalidDraft.rules.first?.preferred, "Example")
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

    @MainActor private func checkEnglishMenuActions(_ file: URL) throws {
        let store = SettingsStore()
        store.set("auto_update_english_presets", false)
        store.set("english_input_exceptions", ["alpha", "bravo"].map { ["input": $0, "preferred": $0] })
        XCTAssertTrue(store.save(), store.error ?? "")
        let before = try Data(contentsOf: file)
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        func open() {
            ui.window.contentView = NSHostingView(rootView: EnglishPage(store: store).environment(\.accessibilityEnabled, true))
            ui.window.orderBack(nil)
            ui.refresh()
        }
        func contextMenu(_ table: NSTableView, at row: Int) throws -> NSMenu {
            let y = row < table.numberOfRows ? table.rect(ofRow: row).midY : table.rect(ofRow: row - 1).maxY + 6
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown,
                location: table.convert(NSPoint(x: 30, y: y), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            let menu = try XCTUnwrap(table.menu(for: event))
            menu.update()
            return menu
        }
        func choose(_ title: String, in menu: NSMenu) throws {
            let item = try XCTUnwrap(menu.item(withTitle: title), "\(title) / \(menu.items.map(\.title))")
            menu.performActionForItem(at: menu.index(of: item))
            ui.refresh()
        }
        func withAlert(_ text: String, pressing title: String, perform: () throws -> Void) throws {
            var seen = false
            let deadline = Date(timeIntervalSinceNow: 4)
            let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let modal = NSApp.modalWindow else { return }
                    guard let root = modal.contentView, let button = accessibilityControl(title, in: root) else {
                        if Date() >= deadline { XCTFail(text); NSApp.abortModal() }
                        return
                    }
                    XCTAssertTrue(containsEditorText(text, root), text)
                    seen = true
                    _ = button.accessibilityPerformPress?()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            try perform()
            XCTAssertTrue(seen, text)
        }

        open()
        let table = try XCTUnwrap(ui.controls(NSTableView.self).first)
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        ui.refresh()
        let menu = try contextMenu(table, at: 0)
        XCTAssertTrue(menu.items.contains { $0.title == "この行の上に追加" })
        XCTAssertTrue(menu.items.contains { $0.title == "この行の下に追加" })
        XCTAssertTrue(menu.items.contains { $0.title == "選択した2行を削除" })
        try withAlert("選択した2行を削除しますか？", pressing: "いいえ") { try ui.press("削除") }
        XCTAssertEqual(table.numberOfRows, 2)
        try withAlert("選択した2行を削除しますか？", pressing: "はい") {
            try choose("選択した2行を削除", in: contextMenu(table, at: 1))
        }
        XCTAssertEqual(table.numberOfRows, 0)
        try ui.press("キャンセル")
        XCTAssertEqual(try Data(contentsOf: file), before)
        open()
        let newTable = try XCTUnwrap(ui.controls(NSTableView.self).first)
        let blank = try contextMenu(newTable, at: newTable.numberOfRows)
        XCTAssertEqual(blank.items.map(\.title), ["末尾に追加"])
        newTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        ui.refresh()
        try choose("この行の上に追加", in: contextMenu(newTable, at: 1))
        let edit = try XCTUnwrap(ui.window.firstResponder as? NSTextView)
        XCTAssertTrue(edit.isFieldEditor)
        XCTAssertEqual(edit.string, "example")
        edit.selectAll(nil)
        edit.insertText("middle", replacementRange: edit.selectedRange())
        edit.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        ui.refresh()
        XCTAssertEqual(newTable.numberOfRows, 3)
        try choose("この行の下に追加", in: contextMenu(newTable, at: 2))
        let second = try XCTUnwrap(ui.window.firstResponder as? NSTextView)
        XCTAssertTrue(second.isFieldEditor)
        XCTAssertEqual(second.string, "example")
        second.selectAll(nil)
        second.insertText("discardme", replacementRange: second.selectedRange())
        second.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        ui.refresh()
        try ui.press("決定")
        let inputs = ["alpha", "middle", "bravo", "example"]
        XCTAssertEqual(store.rows("english_input_exceptions").compactMap { $0["input"] as? String }, inputs)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.save(), store.error ?? "")
        store.reload()
        XCTAssertEqual(store.rows("english_input_exceptions").compactMap { $0["input"] as? String }, inputs)
        open()
        let catalog = store.client.recommendedEnglish()
        let count = catalog.filter { !inputs.contains($0["input"] as? String ?? "") }.count
        for expected in [count, 0] {
            try withAlert("推奨語彙を\(expected)件追加しました。", pressing: "OK") {
                try chooseMenu("推奨語彙", item: "推奨語彙を追加", in: ui)
            }
        }
        try ui.press("キャンセル")
        XCTAssertEqual(SettingsStore().rows("english_input_exceptions").compactMap { $0["input"] as? String }, inputs)
    }

    @MainActor private func checkEnglishExportFormats(_ directory: URL) throws {
        let panel = NSSavePanel()
        configureEditorPanel(panel, filters: [.tsv, .json], fromHome: false)
        XCTAssertEqual(panel.allowedContentTypes, [.tabSeparatedText])
        XCTAssertFalse(panel.allowsOtherFileTypes)
        let formats = try XCTUnwrap(panel.accessoryView as? NSPopUpButton)
        formats.selectItem(at: 1)
        XCTAssertTrue(formats.sendAction(formats.action, to: formats.target))
        XCTAssertEqual(panel.allowedContentTypes, [.json])
        XCTAssertFalse(panel.allowsOtherFileTypes)
        let open = NSOpenPanel()
        configureEditorPanel(open, filters: [.roman, .all], fromHome: true)
        XCTAssertEqual(open.directoryURL?.standardizedFileURL, FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
        let all = try XCTUnwrap(open.accessoryView as? NSPopUpButton)
        all.selectItem(at: 1)
        XCTAssertTrue(all.sendAction(all.action, to: all.target))
        XCTAssertTrue(open.allowedContentTypes.isEmpty)

        let rule = EnglishRule(["input": "alpha", "preferred": "Alpha"])
        let json = directory.appendingPathComponent("rules.JSON")
        let tsv = directory.appendingPathComponent("rules.tsv")
        let expected = """
        {
            "rules": [
                {
                    "enabled": true,
                    "input": "alpha",
                    "mode": "auto",
                    "preferred": "Alpha"
                }
            ],
            "schema_version": 1
        }

        """
        try exportEnglishRules([rule], to: json)
        XCTAssertEqual(try Data(contentsOf: json), Data(expected.utf8))
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(json).map(\.fields), [rule.fields])
        try exportEnglishRules([rule], to: tsv)
        XCTAssertEqual(try Data(contentsOf: tsv), Data("input\tpreferred\tmode\tenabled\nalpha\tAlpha\tauto\ttrue\n".utf8))
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(tsv).map(\.fields), [rule.fields])
        try exportEnglishRules([], to: json)
        XCTAssertEqual(try Data(contentsOf: json), Data("{\n    \"rules\": [\n    ],\n    \"schema_version\": 1\n}\n".utf8))
        let escaped = EnglishRule(["input": "path", "preferred": #"A/"B\"#])
        try exportEnglishRules([escaped], to: json)
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(json).map(\.fields), [escaped.fields])
    }

    @MainActor private func checkUnreadableTableExports(_ file: URL) throws {
        let store = SettingsStore()
        let raw = Data([0x61, 0x09, 0xff, 0x0a])
        store.set("session_keymap", 0)
        store.set("custom_keymap_table", raw.base64EncodedString())
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        var keymap = KeymapTableDraft(store: store)
        XCTAssertTrue(keymap.rows.isEmpty)
        XCTAssertEqual(keymap.exportData, raw)
        keymap.insert(RuleRow(cells: ["Composition", "F4", "Commit"]))
        let page = KeymapPage(store: store)
        XCTAssertNil(page.stageEdits(keymap))
        let repaired = Data("status\tkey\tcommand\n".utf8) + raw + Data("Composition\tF4\tCommit\n".utf8)
        XCTAssertEqual(store.string("custom_keymap_table"), repaired.base64EncodedString())
        keymap = KeymapTableDraft(store: store)
        XCTAssertEqual(keymap.rows.count, 1)
        keymap.rows.removeAll()
        XCTAssertNotNil(page.stageEdits(keymap))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), repaired.base64EncodedString())
        store.set("roman_table_preset_id", "")
        store.set("custom_roman_table", raw.base64EncodedString())
        var roman = RomanTableDraft(store: store)
        XCTAssertEqual(roman.exportData, raw)
        XCTAssertNotNil(romanEditorError(store))
        var warning: String?
        XCTAssertFalse(roman.stage(in: store, reportError: { warning = $0 }))
        XCTAssertNotNil(warning)
        XCTAssertEqual(store.string("custom_roman_table"), raw.base64EncodedString())
        roman.load("ka\tか\n", preset: "custom")
        XCTAssertEqual(roman.exportData, Data("ka\tか\n".utf8))
    }

    @MainActor private func checkExternalDictionaryEdits(_ session: MKTestSession, file: URL) throws {
        let directory = file.deletingLastPathComponent()
        let paths = ["first.tsv", "second.tsv"].map { directory.appendingPathComponent($0) }
        for url in paths { try Data("a\tb\n".utf8).write(to: url) }
        let symlink = directory.appendingPathComponent("first-link.tsv")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: paths[0])
        enum Operation: CaseIterable { case duplicate, editAndRestore, reregister, removeAll }
        enum Decision: CaseIterable { case cancelSheet, cancelParent, apply }
        for operation in Operation.allCases {
            for decision in Decision.allCases {
                let store = SettingsStore()
                store.set("enable_external_dictionary", true)
                store.set("external_dictionary_source_options", paths.map { ["path": $0.path] })
                XCTAssertTrue(store.save())
                XCTAssertTrue(session.markExternalSources())
                store.reload()
                let before = try Data(contentsOf: file)
                let original = try XCTUnwrap(MKExternalSourceState(before))
                var draft = ExternalDictionaryDraft(store: store)
                XCTAssertEqual(draft.selected, 0)
                let originalIds = draft.files.map(\.id)
                var expected = original
                switch operation {
                case .duplicate:
                    XCTAssertTrue(draft.add([paths[0], symlink]))
                    XCTAssertEqual(draft.files.map(\.id), originalIds)
                    draft.move(by: 1)
                    XCTAssertEqual(draft.selected, 1)
                    draft.move(by: -1)
                    XCTAssertEqual(draft.files.map(\.id), originalIds)
                case .editAndRestore:
                    var edited = draft.files[0].rule
                    edited.cells[1] = "  仮  "
                    edited.cells[2] = "1"
                    draft.edit(edited)
                    XCTAssertEqual(draft.files[0].name, "仮")
                    XCTAssertTrue(draft.stage(in: store))
                    draft = ExternalDictionaryDraft(store: store)
                    edited = draft.files[0].rule
                    edited.cells[1] = " "
                    edited.cells[2] = "0"
                    draft.edit(edited)
                    expected[0]["name"] = ""
                    expected[0]["mode"] = 0
                    expected[0].removeValue(forKey: "unknownMode")
                case .reregister:
                    draft.remove(draft.selection)
                    XCTAssertEqual(draft.selected, 0)
                    XCTAssertTrue(draft.add([paths[0]]))
                    XCTAssertEqual(draft.files.map(\.path), [paths[1].path, paths[0].path])
                    draft.move(by: 1)
                    XCTAssertEqual(draft.selected, 1)
                    expected[0] = ["path": paths[0].path]
                case .removeAll:
                    draft.select(Set(originalIds))
                    XCTAssertNil(draft.selected)
                    draft.move(by: 1)
                    XCTAssertEqual(draft.files.map(\.id), originalIds)
                    draft.remove(draft.selection)
                    XCTAssertFalse(draft.stage(in: store))
                    draft.enabled = false
                    expected = []
                }
                XCTAssertEqual(try Data(contentsOf: file), before)
                if decision == .cancelSheet {
                    // For the split edit, only the already-confirmed sheet remains staged.
                    if operation == .editAndRestore {
                        let current = ExternalDictionaryDraft(store: store)
                        XCTAssertEqual(current.files.first?.name, "仮")
                        XCTAssertEqual(current.files.first?.mode, 1)
                    } else { XCTAssertFalse(store.dirty) }
                    store.reload()
                } else {
                    XCTAssertTrue(draft.stage(in: store))
                    XCTAssertEqual(try Data(contentsOf: file), before)
                    if decision == .apply { XCTAssertTrue(store.save(), store.error ?? "") }
                    else { store.reload() }
                }
                let after = try Data(contentsOf: file)
                let state = try XCTUnwrap(MKExternalSourceState(after))
                XCTAssertTrue((state as NSArray).isEqual(to: decision == .apply ? expected : original))
                let reopened = ExternalDictionaryDraft(store: SettingsStore())
                XCTAssertEqual(reopened.enabled, decision != .apply || operation != .removeAll)
                XCTAssertEqual(reopened.files.map(\.path), state.compactMap { $0["path"] as? String })
                if decision != .apply || operation == .duplicate { XCTAssertEqual(after, before) }
                XCTAssertTrue(paths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            }
        }

        let hardLink = directory.appendingPathComponent("first-hardlink.tsv")
        try FileManager.default.linkItem(at: paths[0], to: hardLink)
        for apply in [false, true] {
            let store = SettingsStore()
            store.set("enable_external_dictionary", true)
            store.set("external_dictionary_source_options", paths.map { ["path": $0.path] })
            XCTAssertTrue(store.save())
            XCTAssertTrue(session.markExternalSources())
            store.reload()
            let before = try Data(contentsOf: file)
            let original = try XCTUnwrap(MKExternalSourceState(before))
            var draft = ExternalDictionaryDraft(store: store)
            draft.remove(draft.selection)
            XCTAssertTrue(draft.stage(in: store))
            draft = ExternalDictionaryDraft(store: store)
            XCTAssertTrue(draft.add([paths[0], symlink, hardLink, paths[0]]))
            let expectedPaths = [paths[1].path, paths[0].path, hardLink.path]
            XCTAssertEqual(draft.files.map(\.path), expectedPaths)
            XCTAssertTrue(draft.stage(in: store))
            XCTAssertEqual(try Data(contentsOf: file), before)
            if apply { XCTAssertTrue(store.save()) } else { store.reload() }
            let actual = try XCTUnwrap(MKExternalSourceState(Data(contentsOf: file)))
            let expected = [original[1], ["path": paths[0].path], ["path": hardLink.path]]
            XCTAssertTrue((actual as NSArray).isEqual(to: apply ? expected : original))
        }

        let full = SettingsStore()
        let fillers = (1..<31).map { directory.appendingPathComponent("missing-\($0).tsv").path }
        full.set("external_dictionary_source_options", ([paths[0].path] + fillers).map { ["path": $0] })
        XCTAssertTrue(full.save())
        let extra = directory.appendingPathComponent("overflow.tsv")
        try Data().write(to: extra)
        var limit = ExternalDictionaryDraft(store: full)
        XCTAssertFalse(limit.add([directory, paths[0], paths[1], extra]))
        XCTAssertEqual(limit.files.count, 32)
        XCTAssertEqual(limit.files.last?.path, paths[1].path)
        XCTAssertEqual(limit.selected, 0)
        XCTAssertTrue(limit.add([paths[1]]))
        XCTAssertTrue(limit.stage(in: full))
        XCTAssertTrue(full.save())
        XCTAssertEqual(ExternalDictionaryDraft(store: SettingsStore()).files.map(\.path), limit.files.map(\.path))
        let store = SettingsStore()
        store.set("external_dictionary_source_options", [["path": paths[0].path, "display_name": "  辞書名  "], ["path": paths[1].path]])
        XCTAssertTrue(store.save())
        let bytes = try Data(contentsOf: file)
        let window = SettingsWindow(store: store)
        defer { window.window.close() }
        func openExternalEditor() {
            window.window.contentView = NSHostingView(rootView: ExternalPage(store: store)
                .environment(\.accessibilityEnabled, true))
            window.refresh()
        }
        openExternalEditor()
        try window.press("下へ")
        try window.press("削除")
        try window.press("キャンセル")
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        openExternalEditor()
        try window.press("下へ")
        try window.press("削除")
        try window.press("決定")
        XCTAssertEqual(store.rows("external_dictionary_source_options").compactMap { $0["path"] as? String },
                       [paths[1].path])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        store.reload()
        let stale = SettingsStore()
        var draft = ExternalDictionaryDraft(store: store)
        var row = draft.files[0].rule
        row.cells[2] = "1"
        draft.edit(row)
        draft.move(by: 1)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let applied = try Data(contentsOf: file)
        let reopened = ExternalDictionaryDraft(store: SettingsStore())
        XCTAssertEqual(reopened.files.map(\.path), [paths[1].path, paths[0].path])
        XCTAssertEqual(reopened.files.last?.name, "  辞書名  ")
        XCTAssertEqual(reopened.files.last?.mode, 1)
        XCTAssertNil(reopened.files.first?.fields["match_mode"])
        stale.set("suggestions_size", 8)
        XCTAssertFalse(stale.save())
        XCTAssertEqual(try Data(contentsOf: file), applied)
        stale.reload()
        XCTAssertEqual(ExternalDictionaryDraft(store: stale).files.map(\.path), reopened.files.map(\.path))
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
        var accepted = false
        recorder.captured = { recorded = $0; accepted = $1 }
        let cases: [(UInt16, String, String, NSEvent.ModifierFlags, String, Bool)] = [
            (92, "9", "9", .numericPad, "Numpad9", true), (82, "0", "0", .numericPad, "Numpad0", true), (29, "0", "0", [], "0", false),
            (76, "\r", "\r", .numericPad, "Separator", true), (36, "\r", "\r", [], "Enter", true),
            (69, "+", "+", .numericPad, "Add", true), (65, ".", ".", .numericPad, "Decimal", true),
            (0, "a", "a", [], "a", false), (0, "A", "a", .shift, "Shift a", false),
            (19, "@", "2", .shift, "Shift @", false), (19, "@", "@", [.control, .shift], "Ctrl Shift @", false),
            (0, "\u{1}", "A", [.control, .shift], "Ctrl Shift a", true),
            (120, "\u{f705}", "\u{f705}", .option, "Option F2", true),
            (120, "\u{f705}", "\u{f705}", [.control, .shift, .option], "Ctrl Shift Option F2", true),
            (48, "\u{19}", "\t", .shift, "Shift Tab", true),
            (102, "", "", .control, "Eisu", true), (104, "", "", .shift, "Hiragana", true),
            (93, "¥", "¥", [], "\\", true), (0, "a", "a", .command, "", false),
            (0, "\u{f719}", "\u{f719}", [], "F22", true), (0, "\u{f727}", "\u{f727}", [], "Insert", true)
        ]
        for (code, chars, raw, flags, expected, valid) in cases {
            func event(repeatKey: Bool) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: chars, charactersIgnoringModifiers: raw, isARepeat: repeatKey, keyCode: code))
            }
            recorded = nil
            recorder.keyDown(with: try event(repeatKey: false))
            XCTAssertEqual(recorded, expected)
            XCTAssertEqual(accepted, valid, expected)
            if valid { XCTAssertTrue(store.client.visibleKey(expected), expected) }
            recorded = nil
            recorder.keyDown(with: try event(repeatKey: true))
            XCTAssertNil(recorded)
        }

        for (code, modifier, bits, generic, side) in [
            (59, NSEvent.ModifierFlags.control, UInt(0x1), "Ctrl", "LeftCtrl"),
            (62, .control, 0x2000, "Ctrl", "RightCtrl"), (56, .shift, 0x2, "Shift", "LeftShift"),
            (60, .shift, 0x4, "Shift", "RightShift"), (58, .option, 0x20, "Option", "LeftAlt")
        ] {
            for distinguish in [false, true] {
                recorder.distinguish = distinguish
                for flags: NSEvent.ModifierFlags in [modifier.union(.init(rawValue: bits)), []] {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                        timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                        isARepeat: false, keyCode: UInt16(code)))
                    recorder.flagsChanged(with: event)
                }
                XCTAssertEqual(recorded, distinguish ? side : generic)
                XCTAssertEqual(accepted, distinguish && modifier != .option)
            }
        }
        recorder.distinguish = false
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

        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        let imported = "LeftCtrl RightCtrl LeftShift RightShift PageDown"
        var savedKey = ""
        ui.window.contentView = NSHostingView(rootView: KeyCapture(initial: imported, distinguish: false) {
            savedKey = $0
        }.environment(\.accessibilityEnabled, true))
        ui.refresh()
        try ui.press("決定")
        XCTAssertEqual(savedKey, imported)
        savedKey = "F10"
        for accept in [false, true] {
            ui.window.contentView = NSHostingView(rootView: KeyCapture(initial: savedKey, distinguish: false) {
                savedKey = $0
            }.environment(\.accessibilityEnabled, true))
            ui.refresh()
            let capture = try XCTUnwrap(ui.controls(KeyRecorder.Recorder.self).first)
            let invalid = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a",
                isARepeat: false, keyCode: 0))
            capture.keyDown(with: invalid)
            ui.refresh()
            let root = try XCTUnwrap(ui.window.contentView)
            XCTAssertEqual(try XCTUnwrap(accessibilityControl("決定", in: root)).isAccessibilityEnabled?(), false)
            capture.keyDown(with: keypad)
            ui.refresh()
            try ui.press(accept ? "決定" : "キャンセル")
            XCTAssertEqual(savedKey, accept ? "Ctrl Numpad0" : "F10")
        }

        var draft = KeymapTableDraft("\u{feff}Direct\tCtrl F10\tReconvert\r\n# old\r\nComposition\tF2\tConvertToHiragana|Commit")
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

    @MainActor private func checkCommandEditor() throws {
        let store = SettingsStore()
        var edited = CommandSequenceDraft(commands: store.client.parseCommandSequence(" Commit | Delay(10) | Cancel "))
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
                        ["ForceZenzLiveCorrection", "Commit"], ["ForceZenzLiveCorrectionWithoutFeedback", "Commit"]] {
            XCTAssertNotNil(CommandSequenceDraft(commands: invalid).error)
        }

        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        var result = ["Commit", "Cancel"]
        for accept in [false, true] {
            ui.window.contentView = NSHostingView(rootView: CommandSequenceEditor(commands: store.client.commands(), initial: result) {
                result = $0
            }.environment(\.accessibilityEnabled, true))
            ui.refresh()
            try ui.press("クリア")
            try ui.press(accept ? "決定" : "キャンセル")
            XCTAssertEqual(result, accept ? [] : ["Commit", "Cancel"])
        }
    }

    @MainActor private func checkPersonalManager(_ directory: URL) throws {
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
                XCTAssertEqual(reopened.rows("user_roman_table_presets").last?["table"] as? String, bytes.base64EncodedString())
            }
            manager.removeSelected()
            XCTAssertEqual(manager.index, 0)
            manager.removeSelected()
            XCTAssertNil(manager.index)
        }
        let ui = SettingsWindow()
        defer { ui.window.close() }
        var saved = false
        for accept in [false, true] {
            ui.window.contentView = NSHostingView(rootView: PersonalPresets(rows: [old], active: "user:old", store: SettingsStore()) { rows in
                saved = true
                XCTAssertEqual(rows.first?["id"] as? String, "old")
            }.environment(\.accessibilityEnabled, true))
            ui.refresh()
            let root = try XCTUnwrap(ui.window.contentView)
            for action in ["名前を変更…", "書き出し…", "削除…"] {
                XCTAssertEqual(try XCTUnwrap(accessibilityControl(action, in: root)).isAccessibilityEnabled?(), true)
            }
            try ui.press(accept ? "決定" : "キャンセル")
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

    @MainActor private func checkKeyCapacityControls() throws {
        let store = SettingsStore()
        store.set("session_keymap", 0)
        let full = "status\tkey\tcommand\n" + String(repeating: "Composition\tF1\tInsertCharacter\n", count: 9999) +
            "Composition\tF2\tCancel"
        store.set("custom_keymap_table", encodeTable(full))
        let page = KeymapPage(store: store)
        XCTAssertThrowsError(try page.importedTable(full + "\nComposition\tF3\tCommit"))
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        ui.window.contentView = NSHostingView(rootView: page.environment(\.accessibilityEnabled, true))
        ui.refresh()
        let root = try XCTUnwrap(ui.window.contentView)
        XCTAssertEqual(try XCTUnwrap(accessibilityControl("追加…", in: root)).isAccessibilityEnabled?(), false)
        let table = try XCTUnwrap(ui.controls(NSTableView.self).first)
        XCTAssertEqual(table.numberOfRows, 1)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        ui.refresh()
        try ui.press("削除")
        XCTAssertEqual(try XCTUnwrap(accessibilityControl("追加…", in: root)).isAccessibilityEnabled?(), true)
        try ui.press("キャンセル")
    }

    @MainActor private func waitForEditor(_ ui: SettingsWindow, until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 3)
        while !condition() && Date() < deadline { ui.refresh() }
    }

    @MainActor private func editorSheet(of window: NSWindow, ui: SettingsWindow, file: StaticString = #filePath, line: UInt = #line) throws -> NSWindow {
        waitForEditor(ui) { window.attachedSheet != nil }
        return try XCTUnwrap(window.attachedSheet, file: file, line: line)
    }

    @MainActor private func pressEditor(_ title: String, in window: NSWindow, ui: SettingsWindow) throws {
        let root = try XCTUnwrap(window.contentView)
        var control = accessibilityControl(title, in: root)
        if control == nil {
            search: for y in stride(from: root.bounds.maxY - 4, through: 0, by: -8) {
                for x in stride(from: 4, to: root.bounds.maxX, by: 12) {
                    let point = window.convertPoint(toScreen: root.convert(NSPoint(x: x, y: y), to: nil))
                    guard let hit = root.accessibilityHitTest(point) as AnyObject?,
                          hit.accessibilityRole?() == .button else { continue }
                    if accessibilityText(hit, "accessibilityLabel") == title || accessibilityText(hit, "accessibilityTitle") == title {
                        control = hit
                        break search
                    }
                }
            }
        }
        let button = try XCTUnwrap(control, title)
        XCTAssertEqual(button.isAccessibilityEnabled?(), true, title)
        XCTAssertEqual(button.accessibilityPerformPress?(), true, title)
        ui.refresh()
    }

    @MainActor private func editFirstRow(_ ui: SettingsWindow, from old: String, to new: String, row: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws {
        let table = try XCTUnwrap(ui.controls(NSTableView.self).first)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        ui.refresh()
        try ui.press("編集…")
        let sheet = try editorSheet(of: ui.window, ui: ui, file: file, line: line)
        try setEditorText(ui, in: sheet, from: old, to: new)
        try pressEditor("決定", in: sheet, ui: ui)
        waitForEditor(ui) { ui.window.attachedSheet == nil }
        XCTAssertNil(ui.window.attachedSheet)
    }

    @MainActor private func setEditorText(_ ui: SettingsWindow, in sheet: NSWindow, from old: String, to new: String, placeholder: String? = nil) throws {
        func field(in view: NSView) -> NSTextField? {
            if let text = view as? NSTextField, text.isEditable, text.stringValue == old,
               placeholder == nil || text.placeholderString == placeholder { return text }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        let text = try XCTUnwrap(field(in: try XCTUnwrap(sheet.contentView)), old)
        XCTAssertTrue(sheet.makeFirstResponder(text))
        let editor = try XCTUnwrap(text.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(new, replacementRange: editor.selectedRange())
        sheet.makeFirstResponder(nil)
        ui.refresh()
    }

    @MainActor private func checkQtCaptureSequence() throws {
        let ui = SettingsWindow()
        defer { ui.window.close() }
        let original = "LeftCtrl RightCtrl LeftShift RightShift PageDown"
        ui.window.contentView = NSHostingView(rootView: KeyCapture(initial: original, distinguish: false) { _ in }
            .environment(\.accessibilityEnabled, true))
        ui.refresh()
        let root = try XCTUnwrap(ui.window.contentView)
        let ok = try XCTUnwrap(accessibilityControl("決定", in: root))
        let recorder = try XCTUnwrap(ui.controls(KeyRecorder.Recorder.self).first)
        XCTAssertTrue(containsEditorText(original, root))
        XCTAssertEqual(ok.isAccessibilityEnabled?(), true)
        func event(_ type: NSEvent.EventType, _ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: ui.window.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
        }
        for (code, chars, binding) in [(UInt16(82), "0", "Numpad0"), (92,"9","Numpad9"), (69,"+","Add"),
                                       (65,".","Decimal"), (76,"\r","Separator"), (36,"\r","Enter")] {
            let flags: NSEvent.ModifierFlags = binding == "Enter" ? [] : .numericPad
            recorder.keyDown(with: try event(.keyDown, code, chars, flags))
            ui.refresh()
            XCTAssertEqual(ok.isAccessibilityEnabled?(), true, binding)
            XCTAssertTrue(containsEditorText(binding, root), binding)
            recorder.keyUp(with: try event(.keyUp, code, chars, flags))
        }
        recorder.flagsChanged(with: try event(.flagsChanged, 58, "", .option))
        recorder.keyDown(with: try event(.keyDown, 120, "\u{f705}", .option))
        ui.refresh()
        XCTAssertTrue(containsEditorText("Option F2", root))
    }

    @MainActor private func checkQtHiddenError(_ store: SettingsStore, original: String, corrected: String) throws {
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        ui.window.contentView = NSHostingView(rootView: KeymapPage(store: store).environment(\.accessibilityEnabled, true))
        ui.refresh()
        XCTAssertEqual(try XCTUnwrap(ui.controls(NSTableView.self).first).numberOfRows, 1)
        try editFirstRow(ui, from: "F2", to: "F1")
        var dismissed = false
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isVisible {
                    guard let root = window.contentView,
                          let button = accessibilityControl("閉じる", in: root) else { continue }
                    dismissed = true
                    _ = button.accessibilityPerformPress?()
                    return
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        try ui.press("決定")
        waitForEditor(ui) { dismissed && ui.window.attachedSheet == nil }
        XCTAssertTrue(dismissed)
        XCTAssertEqual(store.keymapData(), Data(original.utf8))
        try editFirstRow(ui, from: "F1", to: "F3")
        try ui.press("決定")
        XCTAssertEqual(store.keymapData(), Data(corrected.utf8))
    }

    @MainActor private func checkQtKeyTableCases() throws {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        let header = "status\tkey\tcommand\n"
        let direct = "Direct\tCtrl F7\t IMEOff \r\n"
        let body = "Composition\tF1\tCancel\r\n# memo\r\nComposition\tF2\tCommit"
        let bom = "\u{feff}"

        // Qt 7. Check every accepted and rejected replacement in the same order.
        let originalBOM = bom + "status\tkey\tcommand\r\n" + body
        var imported = try page.importedTable(originalBOM)
        XCTAssertNil(page.stageEdits(imported))
        XCTAssertEqual(store.keymapData(), Data(originalBOM.utf8))
        imported = KeymapTableDraft(store: store)
        let matches = imported.rows.indices.filter { imported.rows[$0].cells[1] == "F2" }
        XCTAssertEqual(matches.count, 1)
        imported.rows[try XCTUnwrap(matches.first)].cells[1] = "F3"
        XCTAssertNil(page.stageEdits(imported))
        XCTAssertEqual(store.keymapData(), Data(originalBOM.replacingOccurrences(of: "F2", with: "F3").utf8))
        let start = "status\tkey\tcommand\r\nComposition\tF1\tCancel\r\n# memo\r\n"
        for tail in ["status\tkey\tcommand", "status\tF4\tEditInsert", "unknown\tF4\tReportBug"] {
            XCTAssertThrowsError(imported = try page.importedTable(start + tail))
        }
        for prefix in [direct, ""] {
            imported = try page.importedTable(bom + prefix + body)
            XCTAssertNil(page.stageEdits(imported))
            XCTAssertEqual(store.keymapData(), Data((bom + header + prefix + body).utf8))
        }

        try checkQtKeySort(store)

        // Qt 12. A rejected replacement leaves the prior document editable.
        let prior = header + "Composition\tEnter\tCommit"
        store.set("custom_keymap_table", encodeTable(prior))
        var draft = KeymapTableDraft(store: store)
        for invalid in ["Composition\tEnter\tCommit\ninvalid line", "Precomposition\tF1\tUnknownCommand",
                        "Composition\tF1\tCommit\nComposition\tF1\tCancel", "# no bindings"] {
            XCTAssertThrowsError(draft = try page.importedTable(invalid))
            XCTAssertNil(page.stageEdits(draft))
            XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(prior))
        }
        draft = try page.importedTable("Composition\tEscape\tCancel")
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(header + "Composition\tEscape\tCancel"))

        // Qt 13. Rejected hidden-row conflicts can be corrected in the same draft.
        let hidden = header + "Composition\tF1\tInsertCharacter\n"
        draft = try page.importedTable(hidden + "Composition\tF2\tCancel")
        XCTAssertNil(page.stageEdits(draft))
        let shown = page.displayedRows(draft.rows, column: 1, ascending: true)
        XCTAssertEqual(shown.count, 1)
        let row = try XCTUnwrap(draft.rows.firstIndex { $0.id == shown.first?.id })
        draft.rows[row].cells[1] = "F1"
        XCTAssertNotNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(hidden + "Composition\tF2\tCancel"))
        draft.rows[row].cells[1] = "F3"
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(hidden + "Composition\tF3\tCancel"))

        XCTAssertNil(page.stageEdits(try page.importedTable(hidden + "Composition\tF2\tCancel")))
        try checkQtHiddenError(store, original: hidden + "Composition\tF2\tCancel", corrected: hidden + "Composition\tF3\tCancel")

        // Qt 28. Insert below the first displayed shortcut, then remove the inserted line.
        let bindings = header + "Composition\tF9\tCancel\nComposition\tF1\tCancel\n"
        store.set("custom_keymap_table", encodeTable(bindings))
        draft = KeymapTableDraft(store: store)
        let anchor = try XCTUnwrap(page.displayedRows(draft.rows, column: 1, ascending: true).first)
        XCTAssertEqual(anchor.cells[1], "F1")
        let inserted = RuleRow(cells: ["Composition", "F3", "Commit"])
        draft.insert(inserted, at: .after(anchor.id))
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(bindings + "Composition\tF3\tCommit\n"))
        draft.rows.removeAll { $0.id == inserted.id }
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertEqual(store.string("custom_keymap_table"), encodeTable(bindings))
        try checkQtSortedInsertion(store, bindings: bindings)
    }

    @MainActor private func chooseMenu(_ title: String, item name: String, in ui: SettingsWindow) throws {
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                let index = menu.indexOfItem(withTitle: name)
                XCTAssertGreaterThanOrEqual(index, 0)
                if index >= 0 { menu.performActionForItem(at: index) }
                menu.cancelTracking()
            }
        }
        let root = try XCTUnwrap(ui.window.contentView)
        let menu = try XCTUnwrap([NSAccessibility.Role.popUpButton, .menuButton, .button].compactMap {
            accessibilityControl(title, role: $0, in: root)
        }.first)
        XCTAssertEqual(menu.accessibilityPerformPress?(), true)
        ui.refresh()
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private func checkQtKeySort(_ store: SettingsStore) throws {
        // Qt 10 starts with mode sorting active before loading the document.
        let prefix = "status\tkey\tcommand\r\n# saved layout\r\nConversion\tEnter\tCommit\r\nComposition\tTextInput\tInsertCharacter\r\n"
        let suffix = "\nZeroQuerySuggestion\tDown\tPredictAndConvert"
        let original = prefix + "Composition\tEscape\tCancel" + suffix
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(original.utf8).write(to: input)
        defer { try? FileManager.default.removeItem(at: input) }
        store.set("custom_keymap_table", "")
        let exported = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: exported) }
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        ui.window.contentView = NSHostingView(rootView: KeymapPage(store: store, chooseImportFile: { input }, chooseExportFile: { _ in exported })
            .environment(\.accessibilityEnabled, true))
        ui.refresh()
        try ui.press("モード")
        try chooseMenu("読み込み", item: "ファイルから…", in: ui)
        let list = try XCTUnwrap(ui.controls(NSTableView.self).first)
        XCTAssertEqual(list.numberOfRows, 3)
        try ui.press("入力キー")
        try ui.press("入力キー")
        try ui.press("書き出し…")
        XCTAssertEqual(try Data(contentsOf: exported), Data(original.utf8))
        let escape = (0..<list.numberOfRows).filter { index in
            list.rowView(atRow: index, makeIfNecessary: true).map { containsEditorText("Escape", $0) } ?? false
        }
        XCTAssertEqual(escape.count, 1)
        try editFirstRow(ui, from: "Escape", to: "F1", row: try XCTUnwrap(escape.first))
        try ui.press("決定")
        XCTAssertEqual(store.keymapData(), Data((prefix + "Composition\tF1\tCancel" + suffix).utf8))
    }

    @MainActor private func checkQtSortedInsertion(_ store: SettingsStore, bindings: String) throws {
        let exported = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: exported) }
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        ui.window.contentView = NSHostingView(rootView: KeymapPage(store: store, chooseExportFile: { _ in exported }).environment(\.accessibilityEnabled, true))
        ui.refresh()
        try ui.press("入力キー")
        let list = try XCTUnwrap(ui.controls(NSTableView.self).first)
        list.selectRowIndexes([0], byExtendingSelection: false)
        ui.refresh()
        XCTAssertTrue(containsEditorText("F1", try XCTUnwrap(list.rowView(atRow: 0, makeIfNecessary: true))))
        try chooseMenu("挿入", item: "選択行の後", in: ui)
        let assignment = try editorSheet(of: ui.window, ui: ui)
        try setEditorText(ui, in: assignment, from: "", to: "F3", placeholder: "例：Ctrl j")
        try pressEditor("コマンド列を編集…", in: assignment, ui: ui)
        let sequence = try editorSheet(of: assignment, ui: ui)
        try setEditorText(ui, in: sequence, from: "", to: "Commit", placeholder: "操作名を検索")
        func tables(_ view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
        }
        let available = try XCTUnwrap(tables(try XCTUnwrap(sequence.contentView)).first { $0.numberOfRows > 0 })
        let commit = try XCTUnwrap((0..<available.numberOfRows).first { i in
            available.scrollRowToVisible(i)
            return available.rowView(atRow: i, makeIfNecessary: true).map { containsEditorText("Commit", $0) } ?? false
        })
        available.selectRowIndexes(IndexSet(integer: commit), byExtendingSelection: false)
        ui.refresh()
        try pressEditor("追加 →", in: sequence, ui: ui)
        try pressEditor("決定", in: sequence, ui: ui)
        waitForEditor(ui) { assignment.attachedSheet == nil }
        try pressEditor("決定", in: assignment, ui: ui)
        waitForEditor(ui) { ui.window.attachedSheet == nil }
        try ui.press("書き出し…")
        XCTAssertEqual(try Data(contentsOf: exported), Data((bindings + "Composition\tF3\tCommit\n").utf8))
        XCTAssertEqual(list.numberOfSelectedRows, 1)
        try ui.press("削除")
        try ui.press("決定")
        XCTAssertEqual(store.keymapData(), Data(bindings.utf8))
    }

    @MainActor private func checkQtRomanTableCases(_ session: MKTestSession) throws {
        let store = SettingsStore()
        let bom = "\u{feff}ka\tか\r\n# memo\r\nki\tき\t\t"
        XCTAssertNil(store.client.romanError(bom + "\nka\tカ", personal: true))
        XCTAssertTrue(store.client.romanConflicts(bom + "\nka\tカ"))
        var draft = RomanTableDraft(store: store)
        try draft.importTable(bom, store: store)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable(bom))
        draft = RomanTableDraft(store: store)
        XCTAssertEqual(draft.rows.count, 2)
        XCTAssertEqual(draft.rows[0].cells[0], "ka")
        draft.rows[0].cells[1] = "カ"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable("\u{feff}ka\tカ\r\n# memo\r\nki\tき\t\t"))

        let literal = "# memo\r\nka\t\u{feff}か\t\t\r"
        draft.load(literal, preset: "custom")
        XCTAssertEqual(Data(draft.rows[0].cells[1].utf8), Data("\u{feff}か".utf8))
        draft.rows[0].cells[0] = "ki"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable("# memo\r\nki\t\u{feff}か\t\t\r"))

        let prefix = "# my mappings\r\na\tあ\t\t\r\n\r\n"
        draft.load(prefix + "ka\tか", preset: "custom")
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable(prefix + "ka\tか"))
        draft.rows[1].cells[1] = "カ"
        draft.modified = true
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), encodeTable(prefix + "ka\tカ"))
        store.set("roman_table_preset_id", "simplified_azik")
        store.set("custom_roman_table", "")
        draft = RomanTableDraft(store: store)
        XCTAssertEqual(draft.preset, "default")
        XCTAssertEqual(Data(draft.document.utf8), Data(store.client.romanTable("").utf8))
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertEqual(store.string("custom_roman_table"), "")
        XCTAssertEqual(store.string("roman_table_preset_id"), "")
        // Qt 30 supplies an empty library and separate table and preset arguments.
        XCTAssertTrue(session.installEmptyProfile())
        store.reload()
        XCTAssertEqual(store.number("roman_editor_search_scope"), 0)
        XCTAssertTrue(store.rows("user_roman_table_presets").isEmpty)
        for text in ["ka\tか\r\n", store.client.romanTable("simplified_azik")] {
            store.set("roman_table_preset_id", "simplified_azik")
            store.set("custom_roman_table", encodeTable(text))
            draft = RomanTableDraft(store: store)
            XCTAssertEqual(Data(draft.document.utf8), Data(text.utf8))
            XCTAssertTrue(draft.personal.isEmpty)
            if text == "ka\tか\r\n" {
                let ui = SettingsWindow(store: store)
                defer { ui.window.close() }
                ui.window.contentView = NSHostingView(rootView: RomanPage(store: store).environment(\.accessibilityEnabled, true))
                ui.refresh()
                XCTAssertEqual(try XCTUnwrap(ui.controls(NSTableView.self).first).numberOfRows, 1)
                try editFirstRow(ui, from: "か", to: "仮")
                try editFirstRow(ui, from: "仮", to: "か")
                try ui.press("決定")
                XCTAssertEqual(store.string("custom_roman_table"), encodeTable(text))
                XCTAssertEqual(store.string("roman_table_preset_id"), "simplified_azik")
            }
            let old = draft.rows[0].cells[1]
            draft.rows[0].cells[1] = "仮"
            draft.modified = true
            XCTAssertEqual(draft.displayedPreset, "custom")
            draft.rows[0].cells[1] = old
            XCTAssertTrue(draft.stage(in: store))
            XCTAssertEqual(romanSelection(store), "simplified_azik")
            XCTAssertEqual(store.string("custom_roman_table"), encodeTable(text))
        }
        XCTAssertTrue(store.save())
        XCTAssertEqual(romanSelection(SettingsStore()), "simplified_azik")
    }

    @MainActor private func checkQtRomanScope(_ session: MKTestSession, file: URL) throws {
        XCTAssertTrue(session.installRomanSearchScopeProfile())
        let store = SettingsStore()
        let before = try Data(contentsOf: file)
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        for accept in [false, true] {
            for scroll in ui.controls(NSScrollView.self) {
                if let doc = scroll.documentView {
                    doc.scrollToVisible(NSRect(x: 0, y: doc.isFlipped ? doc.bounds.maxY - 2 : 0, width: 1, height: 2))
                }
            }
            ui.refresh()
            try pressEditor("ローマ字テーブルを編集", in: ui.window, ui: ui)
            let sheet = try editorSheet(of: ui.window, ui: ui)
            let root = try XCTUnwrap(sheet.contentView)
            func picker() throws -> NSObject {
                func match(_ item: AnyObject) -> NSObject? {
                    guard let object = item as? NSObject,
                          object.responds(to: NSSelectorFromString("accessibilityPerformPress")) else { return nil }
                    for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
                        if let text = accessibilityText(object, key), ["検索対象", "入力のみ", "出力のみ"].contains(text) {
                            return object
                        }
                    }
                    return nil
                }
                func search(_ item: AnyObject) -> NSObject? {
                    if let control = match(item) { return control }
                    for child in item.accessibilityChildren?() ?? [] {
                        if let control = search(child as AnyObject) { return control }
                    }
                    return nil
                }
                if let control = search(root) { return control }
                for y in stride(from: root.bounds.maxY - 6, through: 0, by: -12) {
                    for x in stride(from: 8, to: root.bounds.maxX, by: 16) {
                        let point = sheet.convertPoint(toScreen: root.convert(NSPoint(x: x, y: y), to: nil))
                        if let hit = root.accessibilityHitTest(point) as AnyObject?, let control = match(hit) { return control }
                    }
                }
                throw EditorInputError("検索対象の選択欄を取得できませんでした。")
            }
            XCTAssertEqual(accessibilityText(try picker(), "accessibilityValue"), "出力のみ")
            let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                                   object: nil, queue: nil) { note in
                guard let menu = note.object as? NSMenu else { return }
                RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                    let index = menu.indexOfItem(withTitle: "入力のみ")
                    XCTAssertGreaterThanOrEqual(index, 0)
                    if index >= 0 { menu.performActionForItem(at: index) }
                    menu.cancelTracking()
                }
            }
            XCTAssertEqual((try picker() as AnyObject).accessibilityPerformPress?(), true)
            ui.refresh()
            NotificationCenter.default.removeObserver(observer)
            XCTAssertEqual(accessibilityText(try picker(), "accessibilityValue"), "入力のみ")
            try pressEditor(accept ? "決定" : "キャンセル", in: sheet, ui: ui)
            waitForEditor(ui) { ui.window.attachedSheet == nil }
            XCTAssertEqual(store.number("roman_editor_search_scope"), accept ? 1 : 2)
            XCTAssertEqual(SettingsStore().number("roman_editor_search_scope"), 2)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
        try ui.press("適用")
        session.reloadProfile()
        let reopened = SettingsStore()
        XCTAssertEqual(reopened.number("roman_editor_search_scope"), 1)
        XCTAssertEqual(reopened.string("custom_roman_table"), encodeTable("ka\tか"))
    }

    @MainActor private func checkKeyHeaderSort(_ file: URL) throws {
        let store = SettingsStore()
        let bindings = "status\tkey\tcommand\nComposition\tF2\tCommit\nComposition\tF10\tCancel\nComposition\tF1\tCommit"
        store.set("session_keymap", 0)
        store.set("custom_keymap_table", encodeTable(bindings))
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        let original = ["F2", "F10", "F1"]
        for (clicks, ordered) in [(1, ["F1", "F10", "F2"]), (2, ["F2", "F10", "F1"])] {
            for (row, expectedKey) in ordered.enumerated() {
                ui.window.contentView = NSHostingView(rootView: KeymapPage(store: store).environment(\.accessibilityEnabled, true))
                ui.refresh()
                for _ in 0..<clicks { try ui.press("入力キー") }
                let table = try XCTUnwrap(ui.controls(NSTableView.self).first)
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                ui.refresh()
                try ui.press("削除")
                try ui.press("決定")
                let actual = KeymapTableDraft(store: store).rows.map { $0.cells[1] }
                XCTAssertEqual(actual, original.filter { $0 != expectedKey })
                XCTAssertEqual(try Data(contentsOf: file), before)
                store.reload()
            }
        }
        XCTAssertEqual(SettingsStore().table("custom_keymap_table"), bindings)
    }

    @MainActor private func checkRomanSearch(_ file: URL) throws {
        let store = SettingsStore()
        store.set("roman_table_preset_id", "")
        store.set("custom_roman_table", encodeTable("qa\tあ\nqb\tい\nqc\tあ"))
        store.set("roman_editor_search_scope", 0)
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        let ui = SettingsWindow(store: store)
        defer { ui.window.close() }
        ui.window.contentView = NSHostingView(rootView: RomanPage(store: store).environment(\.accessibilityEnabled, true))
        ui.refresh()
        let root = try XCTUnwrap(ui.window.contentView)
        let next = try XCTUnwrap(accessibilityControl("次へ", in: root))
        XCTAssertEqual(next.isAccessibilityEnabled?(), false)
        let field = try XCTUnwrap(ui.controls(NSTextField.self).first { $0.isEditable })
        let table = try XCTUnwrap(ui.controls(NSTableView.self).first)
        XCTAssertTrue(ui.window.makeFirstResponder(field))
        let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
        input.insertText("あ", replacementRange: input.selectedRange())
        ui.refresh()
        XCTAssertEqual(table.selectedRow, 0)
        try ui.press("次へ")
        XCTAssertEqual(table.selectedRow, 2)
        try ui.press("次へ")
        XCTAssertEqual(table.selectedRow, 0)
        try ui.press("前へ")
        XCTAssertEqual(table.selectedRow, 2)
        try ui.press("削除")
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(table.numberOfRows, 2)
        try ui.press("キャンセル")
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    @MainActor private func checkPresetLicenses(_ directory: URL) throws {
        let names = ["simplified_azik.LICENSE", "shingetsu.LICENSE", "seoto.LICENSE", "seoto.BSD-LICENSE"]
        XCTAssertThrowsError(try PresetNotices(directory: directory))
        for filename in names {
            try Data(("license " + filename).utf8).write(to: directory.appendingPathComponent(filename))
        }
        let notices = try PresetNotices(directory: directory)
        XCTAssertEqual(notices.text.components(separatedBy: "\n\n").filter { $0.hasPrefix("license ") }, names.map { "license " + $0 })
        let ui = SettingsWindow()
        defer { ui.window.close() }
        for _ in 0..<2 {
            ui.window.contentView = NSHostingView(rootView: PresetLicenses(notices: notices).environment(\.accessibilityEnabled, true))
            ui.refresh()
            try ui.press("詳細を表示")
            try ui.press("詳細を隠す")
            try ui.press("閉じる")
        }
    }

    @MainActor private func checkLegacyKeymapEdits() {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        func error(_ text: String) -> String? { page.validationError(RuleDocument(text, format: .keymap).rows) }
        let alias = "Direct\tCtrl F10\tInputModeHiragana"
        XCTAssertFalse(store.client.validKey("Ctrl F10\0x"))
        for key in ["\t", "\n", "\r", "\0", "Ctrl \t"] {
            XCTAssertFalse(store.client.visibleKey(key), key.debugDescription)
            XCTAssertNotNil(page.validationError([RuleRow(cells: ["Composition", key, "Commit"])]), key.debugDescription)
        }
        for key in ["Tab", "Enter", "Ctrl Tab"] {
            XCTAssertNil(page.validationError([RuleRow(cells: ["Composition", key, "Commit"])]), key)
        }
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
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), encodeTable(imported))
        let headerless = KeymapTableDraft(bindings.joined(separator: "\n") + "\n")
        XCTAssertNil(page.stageEdits(headerless))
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

    @MainActor private func checkStoredKeymapSeparators(_ session: MKTestSession) throws {
        let store = SettingsStore()
        XCTAssertTrue(applyRomanPreset("default", store))
        let page = KeymapPage(store: store)
        let binding = "Composition\t\tCtrl F12\tConvertToHiragana|Commit\t"
        let table = "status\tkey\tcommand\r\n" + binding + "\r\nComposition\tF2\tCancel"
        store.set("session_keymap", 0)
        store.set("custom_keymap_table", encodeTable(table))
        XCTAssertTrue(store.save())
        XCTAssertTrue(session.verifyHiraganaCommit(key: "Ctrl F12"))
        var draft = KeymapTableDraft(store: store)
        XCTAssertEqual(draft.rows.map(\.cells), [["Composition", "F2", "Cancel"]])
        let updated = table.replacingOccurrences(of: "F2", with: "F3")
        draft.rows[0].cells[1] = "F3"
        XCTAssertNil(page.stageEdits(draft))
        store.reload()
        XCTAssertEqual(store.table("custom_keymap_table"), table)
        draft = KeymapTableDraft(store: store)
        draft.rows[0].cells[1] = "F3"
        XCTAssertNil(page.stageEdits(draft))
        XCTAssertTrue(store.save())
        XCTAssertEqual(SettingsStore().table("custom_keymap_table"), table.replacingOccurrences(of: "F2", with: "F3"))
        XCTAssertTrue(session.verifyHiraganaCommit(key: "Ctrl F12"))
        // A new TSV file must still have exactly three columns per binding.
        XCTAssertNotNil(page.stageEdits(KeymapTableDraft(table)))
        draft = KeymapTableDraft(store: store)
        let exported = String(decoding: try XCTUnwrap(draft.exportData), as: UTF8.self)
        XCTAssertEqual(exported, updated)
        XCTAssertNotNil(page.validationError(KeymapTableDraft(exported).rows))
        // The editor checks overlaps among the bindings it can parse.
        draft.rows[0].cells[1] = "Ctrl F12"
        XCTAssertNil(page.stageEdits(draft))
        store.reload()
        XCTAssertFalse(store.dirty)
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

    private func checkEditingAfterSavingPreset(_ file: URL) throws {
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
            XCTAssertEqual(reopened.rows("user_roman_table_presets").last?["table"] as? String, encodeTable(updated))
        }
    }

    private func checkDeletingLegacyPreset(_ session: MKTestSession, file: URL) throws {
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

    @MainActor private func checkUndoingLegacyTableRepairs(_ session: MKTestSession, file: URL) throws {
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

    private func checkRestoringConflictingRomanRules(_ file: URL) throws {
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
