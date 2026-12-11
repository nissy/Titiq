// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

extension SettingsDialogParityTest {
    func testQt15EquivalentKeymapCommandSpellingsRoundTrip() throws {
        try withQtProfile(15) { _ in
            let store = SettingsStore()
            let page = KeymapPage(store: store)
            let text = "status\tkey\tcommand\r\n" +
                "Direct\tControl F1\tInputModeHiragana | Delay(20) | InputModeHiragana\r\n" +
                "DirectInput\tCtrl F1\tCompositionModeHiragana|Delay(20)|CompositionModeHiragana"
            let table = try page.importedTable(text)
            XCTAssertNil(page.stageEdits(table))
            XCTAssertEqual(Data(store.table("custom_keymap_table").utf8), Data(text.utf8))
            XCTAssertThrowsError(try page.importedTable(text + "\nDirectInput\tCtrl F1\tReconvert"))
        }
    }

    func testQt16StandardRomanTableCanBecomeCustomFromSettings() throws {
        try withQtProfile(16) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            let picker = try dialog.element("ローマ字テーブル", roles: [.popUpButton])
            XCTAssertTrue(DialogControls.strings(picker).contains("標準"))
            try dialog.menu("ローマ字テーブル", item: "カスタム")
            let customPicker = try dialog.element("ローマ字テーブル", roles: [.popUpButton])
            XCTAssertTrue(DialogControls.strings(customPicker).contains("カスタム"))
            let staged = try XCTUnwrap(MKDialogRoman(projection(store))["table"] as? String)
            XCTAssertFalse(staged.isEmpty)
            XCTAssertEqual(Data(staged.utf8), Data(store.client.romanTable("").utf8))
            XCTAssertEqual(MKDialogRoman(MKQtConfig())["table"] as? String, "")
            try dialog.press("適用")
            MKReloadQtConfig()
            let reopened = SettingsStore()
            let second = DialogControls(reopened)
            defer { second.window.close(); dialog.window.close() }
            let selected = try second.element("ローマ字テーブル", roles: [.popUpButton])
            XCTAssertTrue(DialogControls.strings(selected).contains("カスタム"))
            XCTAssertEqual(try MKDialogRoman(projection(reopened))["table"] as? String, staged)
        }
    }

    func testQt17AcceptingBuiltinKeymapKeepsPresetAndCustomBackup() throws {
        for (offset, title) in ["ATOK", "MS-IME", "ことえり", "モバイル", "ChromeOS", "macOS"].enumerated() {
            let preset = offset + 1
            try withQtProfile(17, keymap: preset) { _ in
                let store = SettingsStore()
                let dialog = DialogControls(store)
                defer { dialog.window.close() }
                let picker = try dialog.element("キー設定の選択", roles: [.popUpButton])
                XCTAssertTrue(DialogControls.strings(picker).contains(title))
                try dialog.press("キー設定を編集")
                XCTAssertNotNil(dialog.window.attachedSheet)
                try dialog.press("決定")
                XCTAssertTrue(MKDialogMatchesKeymap(try projection(store), preset))
            }
        }
    }

    func testKeymapChoicesShowOtherDevicesOnlyWhenSaved() {
        let titles = { (saved: Int) in keymapChoices(saved: saved, selected: saved).map(\.title) }
        XCTAssertEqual(titles(1), ["カスタム", "ATOK", "MS-IME", "ことえり", "macOS"])
        XCTAssertEqual(titles(-1), titles(1))
        XCTAssertEqual(titles(4), ["カスタム", "ATOK", "MS-IME", "ことえり", "モバイル", "macOS"])
        XCTAssertEqual(titles(5), ["カスタム", "ATOK", "MS-IME", "ことえり", "ChromeOS", "macOS"])
        XCTAssertEqual(keymapChoices(saved: 6, selected: 6).map(\.tag), [0, 1, 2, 3, 6])
        // A saved モバイル can be chosen again after choosing another before saving.
        XCTAssertEqual(keymapChoices(saved: 4, selected: 1).map(\.tag), [0, 1, 2, 3, 4, 6])
    }

    func testQt18InvalidPersonalRomanPresetLeavesSelectionAndTableIntact() throws {
        try withQtProfile(18) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            let selected = DialogControls.strings(try dialog.element("ローマ字テーブル", roles: [.popUpButton]))
            try dialog.menu("ローマ字テーブル", item: "Invalid")
            XCTAssertNotNil(dialog.window.attachedSheet)
            let close = try XCTUnwrap(dialog.views(NSButton.self).first { $0.title == "閉じる" })
            close.performClick(nil)
            dialog.settle(0.3)
            XCTAssertNil(dialog.window.attachedSheet)
            XCTAssertEqual(DialogControls.strings(try dialog.element("ローマ字テーブル", roles: [.popUpButton])), selected)
            XCTAssertEqual(try MKDialogRoman(projection(store))["table"] as? String, "")
        }
    }

    func testQt24FontEditPreservesInheritedFontsAndStyleFields() throws {
        try withQtProfile(24) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            dialog.host(VStack { AppearancePage(store: store) }.fixedSize(horizontal: false, vertical: true))
            try dialog.menu("フォント", item: "OS 標準")
            XCTAssertTrue(MKDialogMatchesFontEdit(try projection(store)))
            XCTAssertTrue(store.save(), store.error ?? "")
            XCTAssertEqual(try projection(store), MKQtConfig())
        }
    }
}

extension SettingsDialogParityTest {
    func testQt14HiddenBindingsCountTowardTheEditorLimit() throws {
        try withQtProfile(14) { directory in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            let file = directory.appendingPathComponent("keymap.txt")
            var imports = 0
            dialog.host(KeymapPage(store: store, maxEntrySize: 2, chooseImportFile: {
                imports += 1
                return file
            }))
            let text = "status\tkey\tcommand\nComposition\tF1\tInsertCharacter\nComposition\tF2\tCancel"
            @MainActor func load(_ contents: String, rejected: Bool = false) throws {
                try Data(contents.utf8).write(to: file)
                try dialog.alerts([("上書き", nil)] + (rejected ? [("閉じる", nil)] : [])) {
                    try dialog.menu("読み込み", item: "ファイルから…")
                }
            }
            try load(text)
            XCTAssertEqual(try dialog.element("追加…", roles: [.button]).isAccessibilityEnabled?(), false)
            try load(text + "\nComposition\tF3\tCommit", rejected: true)
            XCTAssertEqual(try dialog.element("追加…", roles: [.button]).isAccessibilityEnabled?(), false)
            try load("Composition\tF2\tCancel")
            XCTAssertEqual(try dialog.element("追加…", roles: [.button]).isAccessibilityEnabled?(), true)
            try dialog.press("決定")
            XCTAssertEqual(imports, 3)
            XCTAssertEqual(store.table("custom_keymap_table"), "status\tkey\tcommand\nComposition\tF2\tCancel")
        }
    }

    func testQt19PersonalPresetChangesCommitOnlyOnApply() throws {
        try withQtProfile(19) { _ in
            let store = SettingsStore()
            let dialog = DialogControls(store)
            defer { dialog.window.close() }
            let old = "# memo\r\nqa\t旧\r\n", edited = "# memo\r\nqa\t新\r\n"
            try dialog.menu("ローマ字テーブル", item: "Original")
            try dialog.press("適用")
            for duplicate in ["か\u{3099}", "予備"] {
                try openManager(in: dialog)
                try dialog.alerts([("決定", duplicate), ("閉じる", nil)]) { try dialog.press("名前を変更…") }
                try dialog.press("決定")
                try dialog.press("決定")
                XCTAssertEqual(try presetRows(projection(store)).first?["name"], "Original")
            }
            try checkPresetEdits(in: dialog, store: store, original: old)
            try dialog.press("適用")
            MKReloadQtConfig()
            let saved = MKQtConfig()
            XCTAssertEqual(MKDialogRoman(saved)["id"] as? String, "user:mine")
            XCTAssertEqual(try presetRows(saved).first?["name"], "Renamed")
            XCTAssertEqual(try presetRows(saved).first?["table"], edited)
            XCTAssertEqual(MKDialogRoman(saved)["table"] as? String, edited)
            for accept in [false, true] {
                try openManager(in: dialog)
                try dialog.alerts([("削除", nil)]) { try dialog.press("削除…") }
                try dialog.press(accept ? "決定" : "キャンセル")
                try dialog.press("決定")
                if !accept { XCTAssertEqual(try presetRows(projection(store)).count, 3) }
            }
            try dialog.press("適用")
            MKReloadQtConfig()
            let reopened = SettingsStore()
            let second = DialogControls(reopened)
            defer { second.window.close() }
            let detached = try projection(reopened)
            XCTAssertEqual(try presetRows(detached).count, 2)
            XCTAssertEqual(try presetRows(detached).compactMap { $0["name"] }, ["が", "  予備  "])
            XCTAssertEqual(MKDialogRoman(detached)["id"] as? String, "")
            XCTAssertEqual(MKDialogRoman(detached)["table"] as? String, edited)
        }
    }

    private func presetRows(_ data: Data) throws -> [[String: String]] {
        try XCTUnwrap(MKDialogRoman(data)["presets"] as? [[String: String]])
    }

    private func openManager(in dialog: DialogControls) throws {
        try dialog.press("ローマ字テーブルを編集")
        try dialog.menu("個人プリセット", item: "管理…")
    }

    private func checkPresetEdits(in dialog: DialogControls, store: SettingsStore, original: String) throws {
        for accept in [false, true] {
            try openManager(in: dialog)
            try dialog.alerts([("決定", "Renamed")]) { try dialog.press("名前を変更…") }
            try dialog.press("決定")
            let table = try XCTUnwrap(dialog.views(NSTableView.self).first)
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            dialog.settle()
            try dialog.press("編集…")
            let field = try XCTUnwrap(dialog.views(NSTextField.self).first {
                $0.placeholderString == "出力" || $0.stringValue == "旧"
            })
            try dialog.type("新", in: field)
            try dialog.press("決定")
            try dialog.alerts([("上書き", nil)]) { try dialog.menu("個人プリセット", item: "上書き保存…") }
            try dialog.press(accept ? "決定" : "キャンセル")
            if accept {
                XCTAssertEqual(MKDialogRoman(MKQtConfig())["table"] as? String, original)
            } else {
                let staged = try projection(store)
                XCTAssertEqual(try presetRows(staged).first?["name"], "Original")
                XCTAssertEqual(MKDialogRoman(staged)["table"] as? String, original)
            }
        }
    }
}
