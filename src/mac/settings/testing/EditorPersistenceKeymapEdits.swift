// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import XCTest
import SettingsTestSession

extension EditorPersistenceTest {
    @MainActor func checkRevertedKeymapEdit(_ file: URL) throws {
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

    @MainActor func checkKeymapRowRoundTrips(_ file: URL) throws {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        for newline in ["\n", "\r\n"] {
            for header in ["", "\u{feff}status\tkey\tcommand" + newline] {
                for ending in ["", newline] {
                    let rows = ["Composition\tF4\tCommit", "# memo", "Composition\tF5\tCancel"]
                        .joined(separator: newline)
                    let text = header + rows + ending
                    for add in [true, false] {
                        store.set("session_keymap", 0)
                        store.set("custom_keymap_table", encodeTable(text))
                        XCTAssertTrue(store.save())
                        let before = try Data(contentsOf: file)
                        var draft = KeymapTableDraft(store: store)
                        let last = try XCTUnwrap(draft.rows.last).cells
                        if add {
                            draft.insert(RuleRow(cells: ["Composition", "F6", "Commit"]))
                        } else {
                            draft.rows.removeLast()
                        }
                        XCTAssertNil(page.stageEdits(draft))
                        XCTAssertTrue(store.dirty)
                        draft = KeymapTableDraft(store: store)
                        if add { draft.rows.removeLast() } else { draft.insert(RuleRow(cells: last)) }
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
        checkInsertedKeymapRowPositions(store, page: page)
    }

    @MainActor private func checkInsertedKeymapRowPositions(_ store: SettingsStore, page: KeymapPage) {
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
            XCTAssertEqual(SettingsStore().table("custom_keymap_table"),
                           header + first + (below ? added + memo : memo + added) + last)
        }
    }

    @MainActor func checkImportingBuiltinKeymap(_ file: URL) throws {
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

    @MainActor func checkEditingIndividualTableRows() {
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
            "Conversion\tCtrl Delete\tDeleteSelectedCandidate\n" +
            "ZenzConversion\tCtrl Delete\tBlockVisibleZenzCorrection\n\n# last"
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

    @MainActor func checkDeletedBindingsAndConcurrentEdit(_ file: URL) throws {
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

    @MainActor func checkLegacyKeymapEdits() {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        func error(_ text: String) -> String? { page.validationError(RuleDocument(text, format: .keymap).rows) }
        let alias = "Direct\tCtrl F10\tInputModeHiragana"
        checkControlKeys(store, page: page)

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
        XCTAssertNil(error(SettingsStore().table("custom_keymap_table").components(separatedBy: "\n").dropFirst()
                .joined(separator: "\n")))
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

    @MainActor private func checkControlKeys(_ store: SettingsStore, page: KeymapPage) {
        XCTAssertFalse(store.client.validKey("Ctrl F10\0x"))
        for key in ["\t", "\n", "\r", "\0", "Ctrl \t"] {
            XCTAssertFalse(store.client.visibleKey(key), key.debugDescription)
            XCTAssertNotNil(page.validationError([RuleRow(cells: ["Composition", key, "Commit"])]),
                            key.debugDescription)
        }
        for key in ["Tab", "Enter", "Ctrl Tab"] {
            XCTAssertNil(page.validationError([RuleRow(cells: ["Composition", key, "Commit"])]), key)
        }
    }

    @MainActor func checkStoredKeymapSeparators(_ session: MKTestSession) throws {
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
        XCTAssertEqual(SettingsStore().table("custom_keymap_table"),
                       table.replacingOccurrences(of: "F2", with: "F3"))
        XCTAssertTrue(session.verifyHiraganaCommit(key: "Ctrl F12"))
        // A new TSV file must still have exactly three columns per binding.
        XCTAssertNotNil(page.stageEdits(KeymapTableDraft(table)))
        draft = KeymapTableDraft(store: store)
        let exported = try XCTUnwrap(String(data: XCTUnwrap(draft.exportData), encoding: .utf8))
        XCTAssertEqual(exported, updated)
        XCTAssertNotNil(page.validationError(KeymapTableDraft(exported).rows))
        // The editor checks overlaps among the bindings it can parse.
        draft.rows[0].cells[1] = "Ctrl F12"
        XCTAssertNil(page.stageEdits(draft))
        store.reload()
        XCTAssertFalse(store.dirty)
    }
}
