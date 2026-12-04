// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import XCTest
import SettingsTestSession

extension EditorPersistenceTest {
    func checkEnglishRuleEdits(_ file: URL) throws {
        let store = SettingsStore()
        let first = ["input": "example", "preferred": "Example"]
        let second = ["input": "sample", "preferred": "Sample"]
        let explicit: [String: Any] = ["input": "swift", "preferred": "Swift", "behavior": 0, "enabled": true]
        store.set("auto_update_english_presets", false)
        store.set("english_input_exceptions", [first, second, explicit])
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        try checkRevertedEnglishNeighbors(store, before: before, file: file, first: first, explicit: explicit)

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
        XCTAssertTrue((reopened.rows("english_input_exceptions") as NSArray).isEqual(to: [disabled, second,
                                                                                          explicit]))
    }

    private func checkRevertedEnglishNeighbors(_ store: SettingsStore, before: Data, file: URL,
                                               first: [String: String], explicit: [String: Any]) throws {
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
        XCTAssertTrue((store.rows("english_input_exceptions") as NSArray).isEqual(to: [first, disabledNeighbor,
                                                                                       explicit]))
        draft = EnglishDictionaryDraft(store: store)
        neighbor = draft.rules[1]
        neighbor.enabled = true
        draft.edit(neighbor)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertFalse(store.dirty)
        XCTAssertTrue(store.save())
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    @MainActor func checkRenamedEnglishRuleMetadata(_ session: MKTestSession, file: URL) throws {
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

        try checkRestoredRuleMetadata(store, session: session, managed: managed, file: file)

        try checkDetachedRuleMetadata(store, session: session, managed: managed, file: file)
    }

    private func rename(_ from: String, _ replacement: String, in draft: inout EnglishDictionaryDraft) throws {
        var row = try XCTUnwrap(draft.rules.first { $0.input == from })
        row.input = replacement
        draft.edit(row)
    }

    @MainActor private func checkRestoredRuleMetadata(_ store: SettingsStore, session: MKTestSession,
                                                      managed: EnglishRule, file: URL) throws {
        for applyDeletion in [false, true] {
            for applyRestoration in [false, true] {
                var draft = EnglishDictionaryDraft(store: store)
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
    }

    @MainActor private func checkDetachedRuleMetadata(_ store: SettingsStore, session: MKTestSession,
                                                      managed: EnglishRule, file: URL) throws {
        XCTAssertTrue(session.markEnglishRule(managed.input, value: 44))
        store.reload()
        var draft = EnglishDictionaryDraft(store: store)
        try rename(managed.input, "detachedword", in: &draft)
        XCTAssertNil(draft.stage(in: store))
        draft = EnglishDictionaryDraft(store: store)
        draft.restoreRecommended(reset: false)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save())
        XCTAssertEqual(MKEnglishRuleMarks(try Data(contentsOf: file)), ["first": 22, "detachedword": 44])
    }

    func checkReplacingIdenticalEnglishRule(_ session: MKTestSession, directory: URL) throws {
        let store = SettingsStore()
        let alpha = ["input": "alpha", "preferred": "Alpha"]
        let beta = ["input": "beta", "preferred": "Beta"]
        let explicit: [String: Any] = ["input": "alpha", "preferred": "Alpha", "behavior": 0, "enabled": true]
        let database = directory.appendingPathComponent("config1.db")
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
                    let before = try Data(contentsOf: database)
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
                    XCTAssertEqual(try Data(contentsOf: database), before)
                    draft = EnglishDictionaryDraft(store: store)
                    XCTAssertNil(draft.stage(in: store))
                    XCTAssertTrue(store.save())
                    let after = try Data(contentsOf: database)
                    XCTAssertEqual(MKEnglishRuleMarks(after), replace ? [:] : ["beta": 22])
                    let expected = replace ? [explicit] : [explicit, beta]
                    XCTAssertTrue((SettingsStore().rows("english_input_exceptions") as NSArray)
                        .isEqual(to: expected))
                    draft = EnglishDictionaryDraft(store: store)
                    try draft.importRules(imported, replacing: replace)
                    XCTAssertNil(draft.stage(in: store))
                    XCTAssertFalse(store.dirty)
                    XCTAssertTrue(store.save())
                    XCTAssertEqual(try Data(contentsOf: database), after)
                }
            }
        }
    }

    func checkReopenedEnglishPreset(_ file: URL) throws {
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

    func checkEnglishEditsWithPresetRestore() {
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

    func checkDictionaryCapacity() throws {
        let store = SettingsStore()
        var draft = EnglishDictionaryDraft(store: store)
        draft.auto = false
        draft.rules = (0..<4095).map { index in
            let suffix = [index / 676, index / 26 % 26, index % 26].map { Character(UnicodeScalar(97 + $0)!) }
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
}
