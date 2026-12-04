// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation
import XCTest
import SettingsTestSession

// Each transaction uses the same model as the window. An independent protobuf
// reader compares the whole file, then a fresh client reads the committed values.
private final class FileAudit {
    private(set) var store = SettingsStore()
    let file: URL
    private(set) var fields = Set<String>()
    private(set) var saves = 0
    init(_ directory: URL) { file = directory.appendingPathComponent("config1.db") }

    func edit(_ edits: [String: Any], also: [String: Any] = [:],
              stage: (() -> Void)? = nil, source: StaticString = #filePath, line: UInt = #line) throws {
        let before = try Data(contentsOf: file)
        var expected = edits.filter { !(store.values[$0.key] as? NSObject ?? NSNull()).isEqual($0.value) }
        expected.merge(also) { _, derived in derived }
        if let stage { stage() } else { for (key, value) in edits { store.set(key, value) } }
        guard store.save() else {
            XCTFail("\(edits.keys.sorted()): \(store.error ?? "save failed")", file: source, line: line)
            return
        }
        let after = try Data(contentsOf: file)
        if let diff = MKSettingsFileDifference(before, after, expected) {
            XCTFail("\(edits.keys.sorted()): \(diff)", file: source, line: line)
        }
        store = SettingsStore()
        XCTAssertTrue(store.loaded, file: source, line: line)
        for (key, value) in edits {
            XCTAssertTrue((store.values[key] as? NSObject)?.isEqual(value) == true, key, file: source, line: line)
        }
        if before != after {
            fields.formUnion(edits.keys)
            saves += 1
        }
    }

    func values(_ key: String, _ values: [Any]) throws {
        for value in values { try edit([key: value]) }
    }
    func switches(_ keys: [String]) throws {
        for key in keys { try values(key, [!store.bool(key), store.bool(key)]) }
    }
    func rejected(_ key: String, _ value: Any) throws {
        let before = try Data(contentsOf: file)
        store.set(key, value)
        XCTAssertFalse(store.save(), key)
        XCTAssertNotNil(store.error, key)
        XCTAssertEqual(try Data(contentsOf: file), before, key)
        store.reload()
    }
}

final class SettingsFileTest: XCTestCase {
    func testMacSettings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try XCTUnwrap(MKTestSession(directory: dir.path))
        defer { session.shutdown() }
        let audit = FileAudit(dir)
        XCTAssertTrue(audit.store.loaded)
        try general(audit)
        try dictionary(audit, in: dir)
        try input(audit)
        try appearance(audit)
        try audit.switches(["use_history_suggest", "use_dictionary_suggest", "use_realtime_conversion",
                            "incognito_mode", "presentation_mode"])
        try audit.values("suggestions_size", [1, 9])
        #if MOZCOT_DEBUG_SETTINGS
        try audit.values("verbose_level", [0, 1, 2])
        XCTAssertEqual(audit.fields.count, 172)
        #else
        XCTAssertEqual(audit.fields.count, 171)
        #endif
        FileHandle.standardError.write(Data("Edited \(audit.fields.count) settings in \(audit.saves) file comparisons\n".utf8))
        let fields = audit.fields.sorted()
        for i in stride(from: 0, to: fields.count, by: 8) {
            let names = fields[i..<min(i + 8, fields.count)].joined(separator: " ")
            FileHandle.standardError.write(Data("SETTINGS_FIELDS \(names)\n".utf8))
        }
        try feedbackAndHistory(audit, in: dir)
        try englishEditor(audit)
        try reset(audit)
    }

    private func general(_ a: FileAudit) throws {
        try a.values("settings_dialog_category", Array(1...6) + [0])
        try a.values("roman_editor_search_scope", [2, 1, 0])
        try a.switches(["key_editor_distinguish_modifier_sides"])
        for (key, highest) in [("preedit_method", 1), ("punctuation_method", 3), ("symbol_method", 3),
                               ("yen_sign_character", 1), ("space_character_form", 2),
                               ("selection_shortcut", 2), ("numpad_character_form", 3)] {
            try a.values(key, Array(0...highest))
        }
        try a.rejected("session_keymap", 0)
        try a.edit(["session_keymap": 1])
        let firstCustom = encodeTable(a.store.client.keymap(1))
        try a.edit(["session_keymap": 0, "custom_keymap_table": firstCustom],
                   also: ["custom_keymap_migration_version": 1]) {
            a.store.selectKeymap(0)
            a.store.set("custom_keymap_table", firstCustom)
        }
        let keymap = a.store.client.keymap(3) + "Composition\tCtrl F12\tConvertToHiragana|Commit\n"
        try a.edit(["custom_keymap_table": encodeTable(keymap), "session_keymap": 0])
        try a.values("session_keymap", [1, 2, 3, 4, 5, 0])
        a.store.selectKeymap(2)
        a.store.selectKeymap(0)
        XCTAssertFalse(a.store.dirty)
        XCTAssertEqual(a.store.table("custom_keymap_table"), keymap)

        let personal = ["id": "test", "name": "確認用", "table": encodeTable("qa\tきゅあ\n")]
        try a.edit(["user_roman_table_presets": [personal]])
        for id in ["simplified_azik", "shingetsu", "seoto", "seoto_plus", "user:test"] {
            let text = id == "user:test" ? decodeTable(personal["table"]!) : a.store.client.romanTable(id)
            XCTAssertFalse(text.isEmpty, id)
            try a.edit(["roman_table_preset_id": id, "custom_roman_table": encodeTable(text)],
                       also: ["roman_table_preset_snapshot_hash": MKTableFingerprint(Data(text.utf8))])
        }
        try a.edit(["roman_table_preset_id": "", "custom_roman_table": encodeTable("xy\tえ\n")],
                   also: ["roman_table_preset_snapshot_hash": NSNull()])
        try a.edit(["custom_roman_table": ""])
        try a.edit(["user_roman_table_presets": []])
    }

    private func dictionary(_ a: FileAudit, in dir: URL) throws {
        try a.values("history_learning_level", [0, 1, 2, 0])
        for selected in [true, false] {
            try a.edit(["preserve_learning_on_commit_undo": !selected]) {
                a.store.toggle("preserve_learning_on_commit_undo", inverted: true).wrappedValue = selected
            }
        }
        try a.switches(["enable_english_input_exceptions", "information_list_config.use_local_usage_dictionary",
                        "use_single_kanji_conversion", "use_emoji_conversion", "use_symbol_conversion",
                        "use_date_conversion", "use_emoticon_conversion", "use_number_conversion",
                        "use_t13n_conversion", "use_calculator", "use_zip_code_conversion",
                        "use_spelling_correction", "learn_typing_corrections"])
        try a.rejected("enable_external_dictionary", true)
        let first = dir.appendingPathComponent("一.tsv"), second = dir.appendingPathComponent("二.tsv")
        for url in [first, second] { try Data("よみ\t読み\n".utf8).write(to: url) }
        let exact: [String: Any] = ["path": first.path, "display_name": "一", "match_mode": 0]
        let prefix: [String: Any] = ["path": second.path, "display_name": "二", "match_mode": 1]
        for rows in [[exact, prefix], [prefix, exact], [exact]] {
            let paths = rows.map { $0["path"] as! String }
            try a.edit(["external_dictionary_source_options": rows],
                       also: ["external_dictionary_paths": paths, "external_dictionary_path": paths[0]])
        }
        try a.switches(["enable_external_dictionary"])
        try a.edit(["external_dictionary_source_options": []],
                   also: ["external_dictionary_paths": [], "external_dictionary_path": NSNull()])

        let catalog = a.store.rows("english_input_exceptions")
        let preset = try XCTUnwrap(catalog.first)
        let id = try XCTUnwrap(preset["system_preset_id"] as? String)
        try a.edit(["auto_update_english_presets": false])
        let auto: [String: Any] = ["input": "sample", "preferred": "Sample", "behavior": 0, "enabled": true]
        let candidate: [String: Any] = ["input": "example", "preferred": "Example", "behavior": 1, "enabled": false]
        try a.edit(["suppressed_english_preset_ids": [id]])
        try a.values("english_input_exceptions", [[auto, candidate], [candidate, auto], [auto], []] as [[[String: Any]]])
        try a.edit(["suppressed_english_preset_ids": []])
        try a.edit(["auto_update_english_presets": true], also: ["english_input_exceptions": catalog])
    }

    private func input(_ a: FileAudit) throws {
        try a.edit(["use_live_conversion": true])
        try a.edit(["use_auto_conversion": true], also: ["use_live_conversion": false])
        for i in 0..<4 { try a.edit(["auto_conversion_key": 1 << i]) }
        try a.edit(["auto_conversion_key": 5])
        try a.edit(["use_direct_commit": true], also: ["use_auto_conversion": false])
        XCTAssertEqual(a.store.number("auto_conversion_key"), 5)
        for i in 0..<9 { try a.edit(["direct_commit_key": 1 << i]) }
        try a.edit(["direct_commit_key": 257])
        try a.edit(["use_auto_conversion": true], also: ["use_direct_commit": false])
        XCTAssertEqual(a.store.number("direct_commit_key"), 257)
        XCTAssertEqual(a.store.number("auto_conversion_key"), 5)
        try a.edit(["use_live_conversion": true], also: ["use_auto_conversion": false])
        try a.values("shift_key_mode_switch", [0, 1, 2])
        try a.switches(["use_japanese_layout", "auto_switch_composition_mode", "show_candidate_window_on_initial_conversion",
                        "show_live_conversion_ruby_window", "use_zenz_live_correction", "defer_live_conversion_display_until_zenz_result",
                        "use_zenz_strict_reading_preservation", "use_zenz_live_correction_right_context",
                        "use_zenz_mozc_history_learning", "use_zenz_feedback_recording", "use_zenz_feedback_reuse",
                        "use_zenz_auto_block_rejected_correction", "use_zenz_feedback_min_key_length"])
        for selected in [false, true] {
            try a.edit(["allow_zenz_emoji_changes": !selected]) {
                a.store.toggle("allow_zenz_emoji_changes", inverted: true).wrappedValue = selected
            }
        }
        for (key, min, max) in [("live_conversion_delay_msec", 0, 1000), ("live_conversion_min_key_length", 1, 20),
                                ("zenz_live_correction_delay_msec", 0, 5000), ("zenz_live_correction_min_key_length", 2, 20),
                                ("zenz_deferred_presentation_timeout_msec", 50, 3000), ("zenz_live_correction_right_context_length", 0, 128),
                                ("zenz_feedback_min_key_length", 1, 20), ("zenz_auto_block_reject_threshold", 1, 999),
                                ("zenz_auto_block_minimum_reject_percentage", 1, 100)] {
            try a.values(key, [min, max])
        }
        try a.rejected("zenz_deferred_presentation_timeout_msec", 49)
        try a.rejected("zenz_deferred_presentation_timeout_msec", 3001)
        for suffix in ["profile", "topic", "style", "settings"] {
            let key = "zenz_live_correction_" + suffix
            let kana = String(repeating: "あ", count: 127)
            let emoji = String(repeating: "🍎", count: 64)
            for (typed, saved) in [(kana + "い", kana + "い"), (emoji + "🍎", emoji), (kana + "🍎", kana), ("", "")] {
                try a.edit([key: saved]) { a.store.zenzCondition(key).wrappedValue = typed }
            }
        }
        let key = "character_form_rules"
        var rows = a.store.rows(key)
        XCTAssertFalse(rows.isEmpty)
        for i in rows.indices {
            let fields = rows[i]["group"] as? String == "ア" ? ["conversion_character_form"] :
                ["preedit_character_form", "conversion_character_form"]
            for field in fields {
                for form in [0, 1, 2] {
                    rows[i][field] = form
                    try a.edit([key: rows])
                }
            }
        }
    }

    private func feedbackAndHistory(_ a: FileAudit, in directory: URL) throws {
        let before = try Data(contentsOf: a.file)
        let client = a.store.client
        func rows() throws -> [[String: Any]] {
            try XCTUnwrap(client.feedback(a.store.values) as? [[String: Any]])
        }
        let input = directory.appendingPathComponent("import.tsv")
        let exported = directory.appendingPathComponent("export.tsv")
        try Data("v2\taccepted\tかな\tempty\t仮名\t\n".utf8).write(to: input)
        XCTAssertTrue(try rows().isEmpty)
        XCTAssertTrue(client.feedbackAction("append", row: [:], path: input.path))
        let row = try XCTUnwrap(try rows().first)
        XCTAssertEqual(row["value"] as? String, "仮名")
        XCTAssertEqual(row["accepted"] as? Int, 1)
        XCTAssertTrue(client.feedbackAction("export", row: [:], path: exported.path))
        XCTAssertTrue(client.feedbackAction("block", row: row, path: ""))
        XCTAssertEqual(try rows().first?["blocked"] as? Bool, true)
        XCTAssertTrue(client.feedbackAction("delete", row: row, path: ""))
        XCTAssertTrue(try rows().isEmpty)
        XCTAssertTrue(client.feedbackAction("replace", row: [:], path: exported.path))
        XCTAssertTrue(try (rows() as NSArray).isEqual(to: [row]))
        XCTAssertTrue(client.feedbackAction("clear", row: [:], path: ""))
        XCTAssertTrue(try rows().isEmpty)
        for action in ["clearHistory", "clearUnused", "clearPrediction"] {
            XCTAssertTrue(client.performAction(action), action)
        }
        XCTAssertEqual(try Data(contentsOf: a.file), before)
    }

    private func englishEditor(_ a: FileAudit) throws {
        let store = a.store
        let row = try XCTUnwrap(EnglishDictionaryDraft(store: store).rules.first { !$0.origin.isEmpty })
        store.set("enable_english_input_exceptions", false)
        store.set("suppressed_english_preset_ids", ["old-catalog-id"])
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: a.file)
        var draft = EnglishDictionaryDraft(store: store)
        draft.restoreRecommended(reset: true)
        draft.rules.removeAll { $0.input == row.input }
        XCTAssertNil(draft.stage(in: store))
        XCTAssertEqual(try Data(contentsOf: a.file), before)
        XCTAssertTrue(store.save())
        let reopened = SettingsStore()
        XCTAssertFalse(EnglishDictionaryDraft(store: reopened).rules.contains { $0.input == row.input })
        XCTAssertEqual(Set(reopened.values["suppressed_english_preset_ids"] as? [String] ?? []),
                       [row.origin, "old-catalog-id"])
        XCTAssertFalse(reopened.bool("enable_english_input_exceptions"))

        draft = EnglishDictionaryDraft(store: reopened)
        draft.restoreRecommended(reset: false)
        var renamed = try XCTUnwrap(draft.rules.first { $0.origin == row.origin })
        renamed.input = "renamedforuitest"
        draft.edit(renamed)
        draft.restoreRecommended(reset: false)
        XCTAssertEqual(Set(draft.rules.map(\.id)).count, draft.rules.count)
        draft.restoreRecommended(reset: true, all: true)
        XCTAssertNil(draft.stage(in: reopened))
        XCTAssertTrue(reopened.save())
        store.reload()
        XCTAssertTrue(store.bool("enable_english_input_exceptions"))
        XCTAssertTrue(EnglishDictionaryDraft(store: store).rules.contains { $0.origin == row.origin })
        XCTAssertEqual(store.values["suppressed_english_preset_ids"] as? [String], [])
    }

    private func reset(_ a: FileAudit) throws {
        let preset = ["id": "kept", "name": "保存済み", "table": encodeTable("qa\tきゅあ\n")]
        try a.edit(["user_roman_table_presets": [preset]])
        let before = try Data(contentsOf: a.file)
        let defaults = a.store.client.defaults()
        a.store.reset()
        XCTAssertEqual(try Data(contentsOf: a.file), before)
        XCTAssertTrue(a.store.save(), a.store.error ?? "reset")
        XCTAssertNotEqual(try Data(contentsOf: a.file), before)
        let reopened = SettingsStore()
        XCTAssertTrue(reopened.loaded)
        for key in a.fields {
            XCTAssertTrue((defaults[key] as? NSObject)?.isEqual(reopened.values[key]) == true, key)
        }
        XCTAssertTrue((reopened.rows("user_roman_table_presets") as NSArray).isEqual(to: [preset]))
        let added = ["id": "new", "name": "追加済み", "table": encodeTable("xa\tぁ\n")]
        reopened.set("user_roman_table_presets", [added])
        reopened.reset()
        XCTAssertTrue((SettingsStore().rows("user_roman_table_presets") as NSArray).isEqual(to: [preset]))
        XCTAssertTrue(reopened.save())
        XCTAssertTrue((SettingsStore().rows("user_roman_table_presets") as NSArray).isEqual(to: [added]))
    }

    private func appearance(_ a: FileAudit) throws {
        try a.values("appearance_editor_window", [2, 1, 0])
        try a.switches(["suggest_preview_candidate_selected", "indicator_preset_explicitly_custom"])
        try a.values("indicator_preview_state", [1, 2, 3, 0])
        for window in ["candidate", "suggest", "ruby"] {
            let prefix = window + "_window_"
            let themes = window == "candidate" ? [0, 1, 2, 4] : [0, 1, 2, 3, 4]
            for theme in themes {
                let compat: [String: Any] = window == "candidate" ? ["use_dark_mode_candidate_window": theme == 1] : [:]
                try a.edit([prefix + "color_theme": theme], also: compat)
            }
            let pinned: [String: Any] = window == "candidate" ?
                ["candidate_ruby_font_name": "Menlo", "suggest_window_font_name": "", "ruby_window_font_name": ""] : [:]
            try a.edit([prefix + "font_name": "Menlo"], also: pinned)
            try a.edit([prefix + "font_name": ""], also: window == "candidate" ? ["candidate_ruby_font_name": NSNull()] : [:])
            try a.values(prefix + "font_weight", stride(from: 100, through: 900, by: 100).map { $0 })
            for (key, min, max) in [("size_percent", 80, 300), ("custom_corner_radius", 0, 24), ("opacity_percent", 20, 100),
                                    ("shadow_size", 0, 96), ("shadow_opacity_percent", 0, 100), ("shadow_angle_degrees", 0, 359),
                                    ("shadow_distance", 0, 96)] {
                try a.values(prefix + key, [min, max])
            }
            var colors = ["background_color", "text_color", "border_color"]
            if window != "ruby" {
                colors += ["selected_background_color", "selected_border_color", "shortcut_text_color",
                           "shortcut_background_color", "description_text_color", "footer_text_color",
                           "footer_background_color", "footer_border_color", "scrollbar_background_color", "scrollbar_indicator_color"]
            }
            for color in colors { try a.values(prefix + "custom_color_palette." + color, [0x123456, 0xabcdef]) }
        }
        try a.values("ruby_window_placement_mode", [1, 0])
        for (key, min, max) in [("horizontal_padding", 0, 40), ("vertical_padding", 0, 24), ("composition_gap", 0, 32),
                                ("fixed_x_percent", 0, 100), ("fixed_y_percent", 0, 100), ("fixed_offset_x", -400, 400),
                                ("fixed_offset_y", -400, 400), ("fixed_wrap_width_percent", 40, 100)] {
            try a.values("ruby_window_" + key, [min, max])
        }
        try a.switches(["show_conversion_status_indicator"])
        let status = "conversion_status_indicator_style."
        try a.values(status + "shape", [0, 1, 2])
        try a.values(status + "label", [0, 1, 2])
        try a.values(status + "placement", [0, 1, 2, 3, 4])
        try a.values(status + "font_family", ["Menlo", ""])
        for color in ["mozc_color", "zenz_pending_color", "zenz_color", "reading_color", "text_color", "border_color"] {
            try a.values(status + color, [0x13579b, 0x2468ac])
        }
        for (key, min, max) in [("width", 12, 240), ("height", 12, 100), ("font_size", 8, 24), ("opacity_percent", 20, 100),
                                ("corner_radius", 0, 50), ("border_width", 0, 5), ("shadow_size", 0, 24), ("shadow_opacity_percent", 0, 100),
                                ("shadow_angle_degrees", 0, 359), ("shadow_distance", 0, 24), ("offset_x", -100, 100),
                                ("offset_y", -100, 100), ("gap", 0, 60)] {
            try a.values(status + key, [min, max])
        }
    }
}
