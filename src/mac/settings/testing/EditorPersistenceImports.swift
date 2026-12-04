// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import XCTest

extension EditorPersistenceTest {
    @MainActor func checkTableByteOrderMark(_ directory: URL) throws {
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
        XCTAssertEqual(
            saved.string("custom_keymap_table"),
            encodeTable("\u{feff}" + keys.replacingOccurrences(of: "F2", with: "F3"))
        )
        XCTAssertEqual(
            saved.string("custom_roman_table"),
            encodeTable("\u{feff}" + roman.replacingOccurrences(of: "か", with: "カ"))
        )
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

    @MainActor func checkImportValidation(_ directory: URL) throws {
        let store = SettingsStore()
        let oldTable = store.string("custom_roman_table")
        let file = directory.appendingPathComponent("rules.tsv")
        try checkImportFiles(directory, file: file, store: store)

        for preset in ["", "simplified_azik", "shingetsu", "seoto", "seoto_plus"] {
            XCTAssertNil(store.client.romanError(store.client.romanTable(preset), personal: false), preset)
        }
        let page = KeymapPage(store: store)
        XCTAssertNotNil(page.validationError(Array(
            repeating: RuleRow(cells: ["Direct", "Ctrl F10", "Reconvert"]),
            count: 10001
        )))
        try checkPresetNames()
        for (personal, limit) in [(true, 4000), (false, 10000)] {
            let full = String(repeating: "aa\tあ\n", count: limit)
            XCTAssertNil(store.client.romanError(full, personal: personal))
            XCTAssertNotNil(store.client.romanError(full + "bb\tび\n", personal: personal))
        }

        try checkEnglishImportValidation(directory, file: file, store: store)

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

    private func checkPresetNames() throws {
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
    }

    @MainActor private func checkImportFiles(_ directory: URL, file: URL, store: SettingsStore) throws {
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
    }

    @MainActor private func checkEnglishImportValidation(_ directory: URL, file: URL, store: SettingsStore) throws {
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
        let duplicate = #"{"schema_version":0,"schema_version":1,"rules":["#
            + #"{"input":"alpha","input":"beta","preferred":"B,}","mode":"auto","enabled":true}]}"#
        let hidden = directory.appendingPathComponent(".json")
        try Data(duplicate.utf8).write(to: hidden)
        XCTAssertEqual(
            try EnglishDictionaryDraft.importedRules(hidden).first?.fields,
            ["beta", "B,}", "auto", "true"]
        )
        for bytes in [duplicate.data(using: .utf16)!, duplicate.data(using: .utf32)!,
                      Data(duplicate.replacingOccurrences(of: "true}", with: "true,}").utf8),
                      Data(duplicate.replacingOccurrences(of: "}]", with: "}, ]").utf8)] {
            try bytes.write(to: hidden)
            XCTAssertThrowsError(try EnglishDictionaryDraft.importedRules(hidden))
        }
        try (Data([0xef, 0xbb, 0xbf]) + Data(duplicate.utf8)).write(to: hidden)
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
    }

    @MainActor func checkEnglishExportFormats(_ directory: URL) throws {
        try checkDictionaryPanelFormats()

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
        XCTAssertEqual(
            try Data(contentsOf: tsv),
            Data("input\tpreferred\tmode\tenabled\nalpha\tAlpha\tauto\ttrue\n".utf8)
        )
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(tsv).map(\.fields), [rule.fields])
        try exportEnglishRules([], to: json)
        XCTAssertEqual(
            try Data(contentsOf: json),
            Data("{\n    \"rules\": [\n    ],\n    \"schema_version\": 1\n}\n".utf8)
        )
        let escaped = EnglishRule(["input": "path", "preferred": #"A/"B\"#])
        try exportEnglishRules([escaped], to: json)
        XCTAssertEqual(try EnglishDictionaryDraft.importedRules(json).map(\.fields), [escaped.fields])
    }

    @MainActor private func checkDictionaryPanelFormats() throws {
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
        XCTAssertEqual(
            open.directoryURL?.standardizedFileURL,
            FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        )
        let all = try XCTUnwrap(open.accessoryView as? NSPopUpButton)
        all.selectItem(at: 1)
        XCTAssertTrue(all.sendAction(all.action, to: all.target))
        XCTAssertTrue(open.allowedContentTypes.isEmpty)
    }

    @MainActor func checkUnreadableTableExports(_ file: URL) throws {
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
}
