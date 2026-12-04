// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import XCTest
import SettingsBridge
import SettingsTestSession

private final class UnavailableLoginItemClient: MKSettingsClient {
    override func isLoginItemEnabled() -> Bool { false }
    override func setLoginItemEnabled(_ enabled: Bool) -> Bool { false }
}

final class EditorPersistenceTest: XCTestCase {
    @MainActor func testSettingsTransactions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }
        let file = directory.appendingPathComponent("config1.db")
        checkApplyAfterLoginItemFailure()
        try checkRomanAndKeyEditors()
        checkLegacyKeymapEdits()
        try checkRecordedKeys(session)
        try checkCommandEditor()
        try checkPersonalManager(directory)
        try checkPresetLicenses(directory)
        try checkRomanSearch(file)
        try checkKeyHeaderSort(file)
        try checkStoredKeymapSeparators(session)
        checkRomanImportAndPresetSwitch()
        try checkRestoringConflictingRomanRules(file)
        try checkPersonalPresetChanges(directory)
        try checkEditingAfterSavingPreset(file)
        try checkDeletingLegacyPreset(session, file: file)
        try checkUndoingLegacyTableRepairs(session, file: file)
        try checkImportValidation(directory)
        try checkEnglishExportFormats(directory)
        try checkEnglishMenuActions(file)
        try checkTableByteOrderMark(directory)
        try checkUnreadableTableExports(file)
        try checkDictionaryCapacity()
        try checkExternalDictionaryEdits(session, file: file)
        checkEditingIndividualTableRows()
        try checkDeletedBindingsAndConcurrentEdit(file)
        checkUnavailableRomanPreset()
        try checkCopyingCandidatePalette(file)
        checkKanaMode()
        checkFilteredSelection()
        try checkReopenedEditors(session, directory: directory, file: file)
    }

    @MainActor private func checkReopenedEditors(_ session: MKTestSession, directory: URL, file: URL) throws {
        try checkRevertedKeymapEdit(file)
        try checkKeymapRowRoundTrips(file)
        try checkImportingBuiltinKeymap(file)
        try checkReopenedPresetEdits(file)
        try checkEnglishRuleEdits(file)
        try checkRenamedEnglishRuleMetadata(session, file: file)
        checkEnglishEditsWithPresetRestore()
        try checkReopenedEnglishPreset(file)
        try checkRevertedCharacterForm(file)
        try checkResetAfterConcurrentSave(file)
        try checkReplacingIdenticalEnglishRule(session, directory: directory)
        try checkEnglishHeaderSort(file)
        try checkSettingsWindow(file)
        try checkQtCaptureSequence()
        try checkQtKeyTableCases()
        try checkKeyCapacityControls()
        try checkQtRomanTableCases(session)
        try checkQtRomanScope(session, file: file)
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
}
