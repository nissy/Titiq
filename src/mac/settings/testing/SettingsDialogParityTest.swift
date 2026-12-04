// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

private struct KeymapSheet: View {
    let store: SettingsStore
    @State private var editing = false

    var body: some View {
        Color.clear.onAppear { editing = true }.sheet(isPresented: $editing) {
            EditorSheet(editor: .keys, store: store)
        }
    }
}

@MainActor
final class SettingsDialogParityTest: XCTestCase {
    func testSettingsDialogScenarios() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }
        let file = directory.appendingPathComponent("config1.db")
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        try checkKeymapLimit(window)
        try checkEquivalentBindings()
        try checkBuiltinKeymaps(window, file: file)
        try checkRomanSelection(session, file: file)
        try checkRemovingActivePersonalPreset(window: window, file: file)
        try checkEnglishRules(session, file: file)
        try checkDictionaryRename(session, file: file)
        try checkInheritedAppearance(session, window: window, file: file)
    }

    private func refresh(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func keymapWindow(_ window: NSWindow, _ store: SettingsStore) {
        window.contentView = NSHostingView(rootView: KeymapPage(store: store)
            .environment(\.accessibilityEnabled, true))
        window.orderBack(nil)
        refresh(window)
    }

    private func button(_ title: String, in window: NSWindow) throws -> AnyObject {
        func find(_ item: AnyObject) -> AnyObject? {
            if item.accessibilityRole?() == .button,
               item.accessibilityLabel?() == title || item.accessibilityTitle?() == title { return item }
            for child in item.accessibilityChildren?() ?? [] {
                if let match = find(child as AnyObject) { return match }
            }
            return nil
        }
        return try XCTUnwrap(window.contentView.flatMap(find), title)
    }

    private func checkKeymapLimit(_ window: NSWindow) throws {
        let store = SettingsStore()
        store.selectKeymap(0)
        let header = "status\tkey\tcommand\n"
        let hidden = "Composition\tF1\tEditInsert\n"
        let rows = "Composition\tF1\tInsertCharacter\nComposition\tF2\tCancel"
        let full = header + String(repeating: hidden, count: 9998) + rows
        store.set("custom_keymap_table", encodeTable(full))
        let page = KeymapPage(store: store)
        XCTAssertEqual(try page.importedTable(full).bindingCount, 10000)
        XCTAssertThrowsError(try page.importedTable(full + "\nComposition\tF3\tCommit"))
        keymapWindow(window, store)
        XCTAssertEqual(try button("追加…", in: window).isAccessibilityEnabled?(), false)
        store.set("custom_keymap_table", encodeTable(header + rows))
        keymapWindow(window, store)
        XCTAssertEqual(try button("追加…", in: window).isAccessibilityEnabled?(), true)
        XCTAssertNil(page.stageEdits(try page.importedTable(header + rows)))
    }

    private func checkEquivalentBindings() throws {
        let store = SettingsStore()
        let page = KeymapPage(store: store)
        let text = "status\tkey\tcommand\r\nDirect\tControl F1\tInputModeHiragana | Delay(20) | InputModeHiragana\r\n" +
            "DirectInput\tCtrl F1\tCompositionModeHiragana|Delay(20)|CompositionModeHiragana"
        let table = try page.importedTable(text)
        XCTAssertNil(page.stageEdits(table))
        XCTAssertTrue(store.save(), store.error ?? "")
        XCTAssertEqual(SettingsStore().string("custom_keymap_table"), encodeTable(text))
        XCTAssertThrowsError(try page.importedTable(text + "\nDirectInput\tCtrl F1\tReconvert"))
    }

    private func checkBuiltinKeymaps(_ window: NSWindow, file: URL) throws {
        let backup = encodeTable("status\tkey\tcommand\nComposition\tF1\tCancel")
        for preset in 1...5 {
            let store = SettingsStore()
            store.set("custom_keymap_table", backup)
            store.selectKeymap(preset)
            XCTAssertTrue(store.save(), store.error ?? "")
            let before = try Data(contentsOf: file)
            window.contentView = NSHostingView(rootView: KeymapSheet(store: store)
                .environment(\.accessibilityEnabled, true))
            refresh(window)
            let showDeadline = Date(timeIntervalSinceNow: 2)
            while window.attachedSheet == nil && Date() < showDeadline { refresh(window) }
            let sheet = try XCTUnwrap(window.attachedSheet, "preset \(preset)")
            _ = try button("決定", in: sheet).accessibilityPerformPress?()
            refresh(window)
            let closeDeadline = Date(timeIntervalSinceNow: 2)
            while window.attachedSheet != nil && Date() < closeDeadline { refresh(window) }
            XCTAssertNil(window.attachedSheet, "preset \(preset)")
            XCTAssertEqual(store.number("session_keymap"), preset)
            XCTAssertEqual(store.string("custom_keymap_table"), backup)
            XCTAssertFalse(store.dirty)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }
}

extension SettingsDialogParityTest {
    private func checkRomanSelection(_ session: MKTestSession, file: URL) throws {
        let store = SettingsStore()
        XCTAssertTrue(applyRomanPreset("default", store))
        XCTAssertTrue(store.save())
        let before = try Data(contentsOf: file)
        XCTAssertEqual(romanSelection(store), "default")
        XCTAssertTrue(applyRomanPreset("custom", store))
        let standard = store.client.romanTable("")
        XCTAssertFalse(standard.isEmpty)
        XCTAssertEqual(store.table("custom_roman_table"), standard)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.save())
        store.reload()
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertEqual(store.table("custom_roman_table"), standard)

        XCTAssertTrue(session.installLegacyRomanPreset(Data("ka\t\tka\n".utf8)))
        store.reload()
        XCTAssertTrue(applyRomanPreset("default", store))
        let selected = romanSelection(store)
        XCTAssertFalse(applyRomanPreset("user:legacy", store))
        XCTAssertNotNil(store.error)
        XCTAssertEqual(romanSelection(store), selected)
        XCTAssertTrue(store.table("custom_roman_table").isEmpty)
    }

    private func checkRemovingActivePersonalPreset(window: NSWindow, file: URL) throws {
        let store = SettingsStore()
        let edited = "# memo\r\nqa\t新\r\n"
        let names = ["Renamed", "が", "  予備  "]
        let ids = ["mine", "voiced", "legacy"]
        let rows = ids.indices.map { index in
            ["id": ids[index], "name": names[index], "table": encodeTable(index == 0 ? edited : "a\tあ")]
        }
        store.set("user_roman_table_presets", rows)
        XCTAssertTrue(applyRomanPreset("user:mine", store))
        XCTAssertTrue(store.save(), store.error ?? "")
        let before = try Data(contentsOf: file)
        for accept in [false, true] {
            var draft = RomanTableDraft(store: store)
            let manager = PersonalPresets(rows: draft.personal, active: draft.preset, store: store) { updated in
                draft.updatePersonalPresets(updated)
            }
            window.contentView = NSHostingView(rootView: manager.environment(\.accessibilityEnabled, true))
            refresh(window)
            try confirmRemoval(in: window)
            _ = try button(accept ? "決定" : "キャンセル", in: window).accessibilityPerformPress?()
            refresh(window)
            XCTAssertEqual(draft.personal.compactMap { $0["name"] as? String },
                           accept ? Array(names.dropFirst()) : names)
            XCTAssertTrue(draft.stage(in: store))
            XCTAssertEqual(try Data(contentsOf: file), before)
            if accept { XCTAssertTrue(store.save(), store.error ?? "") }
        }
        store.reload()
        XCTAssertEqual(store.rows("user_roman_table_presets").compactMap { $0["name"] as? String },
                       Array(names.dropFirst()))
        XCTAssertEqual(romanSelection(store), "custom")
        XCTAssertEqual(store.table("custom_roman_table"), edited)
    }

    private func confirmRemoval(in window: NSWindow) throws {
        var confirmed = false
        let timer = Timer(timeInterval: 0.03, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let dialog = NSApp.modalWindow else { return }
                func deleteButton(in view: NSView) -> NSButton? {
                    if let button = view as? NSButton, button.title == "削除" { return button }
                    return view.subviews.lazy.compactMap(deleteButton).first
                }
                guard let delete = dialog.contentView.flatMap(deleteButton) else {
                    NSApp.abortModal()
                    return
                }
                timer.invalidate()
                confirmed = true
                delete.performClick(nil)
            }
        }
        defer { timer.invalidate() }
        RunLoop.main.add(timer, forMode: .modalPanel)
        _ = try button("削除…", in: window).accessibilityPerformPress?()
        XCTAssertTrue(confirmed)
    }

    private func checkEnglishRules(_ session: MKTestSession, file: URL) throws {
        let store = SettingsStore()
        store.set("english_input_exceptions", [["input": "sample", "preferred": "Sample"]])
        XCTAssertTrue(store.save(), store.error ?? "")
        XCTAssertTrue(session.markEnglishRule("sample", value: 42))
        store.reload()
        var draft = EnglishDictionaryDraft(store: store)
        var row = try XCTUnwrap(draft.rules.first { $0.input == "sample" })
        row.preferred = "SAMPLE"
        draft.edit(row)
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save(), store.error ?? "")
        XCTAssertEqual(MKEnglishRuleMarks(try Data(contentsOf: file))?["sample"], 42)
        store.reload()
        XCTAssertEqual(EnglishDictionaryDraft(store: store).rules.first { $0.input == "sample" }?.preferred, "SAMPLE")

        draft = EnglishDictionaryDraft(store: store)
        draft.restoreRecommended(reset: true, all: true)
        let removed = try XCTUnwrap(draft.rules.first { !$0.origin.isEmpty })
        draft.rules.removeAll { $0.id == removed.id }
        XCTAssertNil(draft.stage(in: store))
        XCTAssertTrue(store.save(), store.error ?? "")
        store.reload()
        XCTAssertFalse(EnglishDictionaryDraft(store: store).rules.contains { $0.input == removed.input })
        XCTAssertTrue((store.values["suppressed_english_preset_ids"] as? [String])?.contains(removed.origin) == true)
    }

    private func checkInheritedAppearance(_ session: MKTestSession, window: NSWindow, file: URL) throws {
        XCTAssertTrue(session.installLegacyAppearanceStyle())
        let before = try Data(contentsOf: file)
        let store = SettingsStore()
        for key in ["candidate_window_font_name", "suggest_window_font_name", "ruby_window_font_name"] {
            XCTAssertEqual(store.string(key), "Inherited")
        }
        let page = NSHostingView(rootView: VStack { AppearancePage(store: store) }
            .fixedSize(horizontal: false, vertical: true).environment(\.accessibilityEnabled, true))
        window.contentView = page
        refresh(window)
        try DialogControls(window: window).menu("フォント", item: "既定（OS標準）")
        XCTAssertEqual(store.string("candidate_window_font_name"), "")

        func heightField(in view: NSView) -> NSTextField? {
            if let text = view as? NSTextField, text.placeholderString == "高さ" { return text }
            return view.subviews.lazy.compactMap(heightField).first
        }
        let height = try XCTUnwrap(heightField(in: page))
        XCTAssertTrue(window.makeFirstResponder(height))
        let editor = try XCTUnwrap(height.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("13", replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
        refresh(window)
        XCTAssertTrue(store.save(), store.error ?? "")
        let after = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(before, after, [
            "candidate_window_font_name": "", "candidate_ruby_font_name": NSNull(),
            "suggest_window_font_name": "Inherited", "ruby_window_font_name": "Inherited",
            "conversion_status_indicator_style.height": 13
        ]))
        store.reload()
        XCTAssertEqual(store.number("conversion_status_indicator_style.width"), 999)
    }

    private func checkDictionaryRename(_ session: MKTestSession, file: URL) throws {
        let store = SettingsStore()
        store.set("external_dictionary_source_options", [["path": "/legacy.tsv"], ["path": "/second.tsv"]])
        XCTAssertTrue(store.save(), store.error ?? "")
        XCTAssertTrue(session.markExternalSources())
        store.reload()
        var expected = try XCTUnwrap(MKExternalSourceState(try Data(contentsOf: file)))
        XCTAssertEqual(expected[0]["unknownMode"] as? Int, 42)
        var draft = ExternalDictionaryDraft(store: store)
        var rule = draft.files[0].rule
        rule.cells[1] = "New name"
        draft.edit(rule)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save(), store.error ?? "")
        expected[0]["name"] = "New name"
        let actual = try XCTUnwrap(MKExternalSourceState(try Data(contentsOf: file)))
        XCTAssertTrue((actual as NSArray).isEqual(to: expected))
    }

    func withQtProfile(_ number: Int, keymap: Int = 0, _ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { MKEndQtCase(); try? FileManager.default.removeItem(at: dir) }
        // This fixture reloads an empty private directory and installs Qt's local ConfigHandler client.
        XCTAssertTrue(MKBeginQtCase(29, dir.path))
        if number != 14 && number != 15 { XCTAssertTrue(MKInstallDialogProfile(number, keymap)) }
        _ = NSApplication.shared
        try body(dir)
    }
    func projection(_ store: SettingsStore) throws -> Data { try XCTUnwrap(store.projectedConfig()) }
}
