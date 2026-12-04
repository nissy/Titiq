// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

private struct InactiveDictionary: View {
    @ObservedObject var store: SettingsStore
    @State private var editor: Editor?

    var body: some View {
        VStack {
            SettingsView(store: store) {}.dictionary(openEditor: { editor = $0 })
        }
        .sheet(item: $editor) { EditorSheet(editor: $0, store: store) }
    }
}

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
            "conversion_status_indicator_style.height": 13,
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
}

@MainActor
private final class DialogControls {
    let window: NSWindow

    init(window: NSWindow) { self.window = window }
    init(_ store: SettingsStore) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 840),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host(SettingsView(store: store, window: window) { [weak window] in window?.close() })
    }

    func host<V: View>(_ view: V) {
        window.contentView = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        window.setContentSize(NSSize(width: 920, height: 840))
        window.makeKeyAndOrderFront(nil)
        settle()
    }
    var active: NSWindow {
        var current = window
        while let sheet = current.attachedSheet { current = sheet }
        return current
    }
    func settle(_ seconds: TimeInterval = 0.14) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
        active.contentView?.layoutSubtreeIfNeeded()
    }
    func views<T: NSView>(_ type: T.Type) -> [T] {
        func visit(_ view: NSView) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap(visit)
        }
        return active.contentView.map(visit) ?? []
    }
    static func strings(_ item: AnyObject) -> [String] {
        guard let object = item as? NSObject else { return [] }
        return ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityIdentifier"].compactMap { name in
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector), let value = object.perform(selector)?.takeUnretainedValue() else { return nil }
            return (value as? NSAttributedString)?.string ?? value as? String
        }
    }
    func items(in root: AnyObject) -> [AnyObject] {
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: AnyObject) -> [AnyObject] {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return [] }
            let children = node.accessibilityChildren?() ?? []
            return [node] + children.flatMap { visit($0 as AnyObject) } + ((node as? NSView)?.subviews.flatMap(visit) ?? [])
        }
        return visit(root)
    }
    func element(_ title: String, roles: [NSAccessibility.Role]) throws -> AnyObject {
        func find() -> AnyObject? {
            guard let root = active.contentView else { return nil }
            func matches(_ node: AnyObject) -> Bool {
                guard let role = node.accessibilityRole?(), roles.contains(role) else { return false }
                return Self.strings(node).contains(title)
            }
            if let result = items(in: root).first(where: matches) { return result }
            for y in stride(from: root.bounds.maxY - 8, through: 0, by: -12) {
                for x in stride(from: 8, to: root.bounds.maxX, by: 16) {
                    let point = active.convertPoint(toScreen: root.convert(NSPoint(x: x, y: y), to: nil))
                    if let hit = root.accessibilityHitTest(point) as AnyObject?, matches(hit) { return hit }
                }
            }
            return nil
        }
        if let found = find() { return found }
        for scroll in views(NSScrollView.self) {
            let clip = scroll.contentView
            let end = (scroll.documentView?.bounds.height ?? 0) - clip.bounds.height
            if end > 0 {
                for y in stride(from: CGFloat(0), through: end + 150, by: 150) {
                    clip.scroll(to: NSPoint(x: 0, y: min(y, end)))
                    scroll.reflectScrolledClipView(clip)
                    settle(0.03)
                    if let found = find() { return found }
                }
            }
        }
        return try XCTUnwrap(find(), title)
    }
    func press(_ title: String) throws {
        let button = try element(title, roles: [.button])
        XCTAssertTrue(button.isAccessibilityEnabled?() == true, title)
        XCTAssertTrue(button.accessibilityPerformPress?() == true, title)
        settle(0.27)
    }
    func menu(_ title: String, item: String) throws {
        let control = try element(title, roles: [.menuButton, .popUpButton, .button])
        var choice: (NSMenu, NSMenuItem)?
        var opened: [String] = []
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                              object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                opened = menu.items.map(\.title)
                // A different XCTest process can end tracking as soon as the menu opens.
                // Capture the real item now and dispatch it once, after tracking ends.
                if let entry = menu.item(withTitle: item) { choice = (menu, entry) }
                RunLoop.main.perform(inModes: [.eventTracking, .common]) { menu.cancelTrackingWithoutAnimation() }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        _ = control.accessibilityPerformPress?()
        let until = Date(timeIntervalSinceNow: 3)
        while choice == nil && Date() < until { settle(0.02) }
        let (menu, entry) = try XCTUnwrap(choice, "\(title) → \(item), menu items \(opened)")
        let index = try XCTUnwrap(menu.items.firstIndex { $0 === entry }, item)
        menu.performActionForItem(at: index)
        settle(0.24)
    }
    func segment(_ last: String) throws -> NSSegmentedControl {
        try XCTUnwrap(views(NSSegmentedControl.self).first { $0.segmentCount > 0 && $0.label(forSegment: $0.segmentCount - 1) == last }, last)
    }
    func select(_ index: Int, in last: String) throws {
        let picker = try segment(last)
        picker.selectedSegment = index
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        settle()
    }
    func type(_ value: String, in field: NSTextField) throws {
        XCTAssertTrue(active.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(value, replacementRange: editor.selectedRange())
        active.makeFirstResponder(nil)
        settle()
    }
    func alerts(_ replies: [(String, String?)], while action: () throws -> Void) throws {
        var next = 0
        let deadline = Date(timeIntervalSinceNow: 8)
        let timer = Timer(timeInterval: 0.04, repeats: true) { _ in MainActor.assumeIsolated {
            if Date() > deadline, NSApp.modalWindow != nil { XCTFail("確認画面が応答しません"); NSApp.abortModal(); return }
            guard next < replies.count, let root = (NSApp.modalWindow ?? self.window.attachedSheet.map { _ in self.active })?.contentView else { return }
            func children<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
                (view as? T).map { [$0] } ?? view.subviews.flatMap { children($0, type) }
            }
            let (title, text) = replies[next]
            guard let button = children(root, NSButton.self).first(where: { $0.title == title }) else { return }
            if let text {
                guard let field = children(root, NSTextField.self).first(where: { $0.isEditable }) else { return }
                _ = field.window?.makeFirstResponder(field)
                guard let editor = field.currentEditor() as? NSTextView else { return }
                editor.selectAll(nil)
                editor.insertText(text, replacementRange: editor.selectedRange())
                _ = field.window?.makeFirstResponder(nil)
            }
            next += 1
            button.performClick(nil)
        } }
        for mode: RunLoop.Mode in [.common, .modalPanel, .eventTracking] { RunLoop.main.add(timer, forMode: mode) }
        defer { timer.invalidate() }
        try action()
        while next < replies.count && Date() < deadline { settle(0.03) }
        XCTAssertEqual(next, replies.count)
        settle()
    }
}

extension SettingsDialogParityTest {
    private func withQtProfile(_ number: Int, keymap: Int = 0, _ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { MKEndQtCase(); try? FileManager.default.removeItem(at: dir) }
        // This fixture reloads an empty private directory and installs Qt's local ConfigHandler client.
        XCTAssertTrue(MKBeginQtCase(29, dir.path))
        if number != 14 && number != 15 { XCTAssertTrue(MKInstallDialogProfile(number, keymap)) }
        _ = NSApplication.shared
        try body(dir)
    }
    private func projection(_ store: SettingsStore) throws -> Data { try XCTUnwrap(store.projectedConfig()) }

    func testQt04AppearanceWindowIsSavedOnlyOnApply() throws {
        try withQtProfile(4) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            try ui.press("入力外観")
            XCTAssertEqual(try ui.segment("ルビウィンドウ").selectedSegment, 1)
            try ui.select(2, in: "ルビウィンドウ")
            XCTAssertEqual(MKDialogAppearanceWindow(MKQtConfig()), 1)
            try ui.press("適用")
            try ui.select(0, in: "ルビウィンドウ")
            ui.window.close()
            MKReloadQtConfig()
            let reopened = SettingsStore()
            let second = DialogControls(reopened)
            defer { second.window.close() }
            XCTAssertEqual(try second.segment("ルビウィンドウ").selectedSegment, 2)
            XCTAssertEqual(reopened.number("settings_dialog_category"), Category.appearance.rawValue)
        }
    }

    func testQt15EquivalentKeymapCommandSpellingsRoundTrip() throws {
        try withQtProfile(15) { _ in
            let store = SettingsStore()
            let page = KeymapPage(store: store)
            let text = "status\tkey\tcommand\r\nDirect\tControl F1\tInputModeHiragana | Delay(20) | InputModeHiragana\r\n" +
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
            let ui = DialogControls(store)
            let picker = try ui.element("ローマ字テーブル", roles: [.popUpButton])
            XCTAssertTrue(DialogControls.strings(picker).contains("標準"))
            try ui.menu("ローマ字テーブル", item: "カスタム")
            XCTAssertTrue(DialogControls.strings(try ui.element("ローマ字テーブル", roles: [.popUpButton])).contains("カスタム"))
            let staged = try XCTUnwrap(MKDialogRoman(projection(store))["table"] as? String)
            XCTAssertFalse(staged.isEmpty)
            XCTAssertEqual(Data(staged.utf8), Data(store.client.romanTable("").utf8))
            XCTAssertEqual(MKDialogRoman(MKQtConfig())["table"] as? String, "")
            try ui.press("適用")
            MKReloadQtConfig()
            let reopened = SettingsStore()
            let second = DialogControls(reopened)
            defer { second.window.close(); ui.window.close() }
            let selected = try second.element("ローマ字テーブル", roles: [.popUpButton])
            XCTAssertTrue(DialogControls.strings(selected).contains("カスタム"))
            XCTAssertEqual(try MKDialogRoman(projection(reopened))["table"] as? String, staged)
        }
    }

    func testQt17AcceptingBuiltinKeymapKeepsPresetAndCustomBackup() throws {
        for (offset, title) in ["ATOK", "MS-IME", "ことえり", "モバイル", "ChromeOS"].enumerated() {
            let preset = offset + 1
            try withQtProfile(17, keymap: preset) { _ in
                let store = SettingsStore()
                let ui = DialogControls(store)
                defer { ui.window.close() }
                let picker = try ui.element("キー設定の選択", roles: [.popUpButton])
                XCTAssertTrue(DialogControls.strings(picker).contains(title))
                try ui.press("キー設定を編集")
                XCTAssertNotNil(ui.window.attachedSheet)
                try ui.press("決定")
                XCTAssertTrue(MKDialogMatchesKeymap(try projection(store), preset))
            }
        }
    }

    func testQt18InvalidPersonalRomanPresetLeavesSelectionAndTableIntact() throws {
        try withQtProfile(18) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            let selected = DialogControls.strings(try ui.element("ローマ字テーブル", roles: [.popUpButton]))
            try ui.menu("ローマ字テーブル", item: "Invalid")
            XCTAssertNotNil(ui.window.attachedSheet)
            let close = try XCTUnwrap(ui.views(NSButton.self).first { $0.title == "閉じる" })
            close.performClick(nil)
            ui.settle(0.3)
            XCTAssertNil(ui.window.attachedSheet)
            XCTAssertEqual(DialogControls.strings(try ui.element("ローマ字テーブル", roles: [.popUpButton])), selected)
            XCTAssertEqual(try MKDialogRoman(projection(store))["table"] as? String, "")
        }
    }

    func testQt24NestedEditsPreserveInheritedFontsAndStyleFields() throws {
        try withQtProfile(24) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            ui.host(VStack { AppearancePage(store: store) }.fixedSize(horizontal: false, vertical: true))
            try ui.menu("フォント", item: "既定（OS標準）")
            XCTAssertTrue(MKDialogMatchesFontEdit(try projection(store), false))
            let height = try XCTUnwrap(ui.views(NSTextField.self).first { $0.placeholderString == "高さ" })
            try ui.type("13", in: height)
            XCTAssertTrue(MKDialogMatchesFontEdit(try projection(store), true))
            XCTAssertTrue(store.save(), store.error ?? "")
            XCTAssertEqual(try projection(store), MKQtConfig())
        }
    }

    func testQt25ExplicitCustomIndicatorSurvivesReopening() throws {
        try withQtProfile(25) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            @MainActor func appearance(_ store: SettingsStore) {
                ui.host(VStack { AppearancePage(store: store) }.fixedSize(horizontal: false, vertical: true))
            }
            appearance(store)
            try ui.select(1, in: "詳細")
            try ui.press("プリセットを適用")
            try ui.select(0, in: "詳細")
            XCTAssertTrue(store.save(), store.error ?? "")
            MKReloadQtConfig()
            let reopened = SettingsStore()
            appearance(reopened)
            XCTAssertEqual(try ui.segment("詳細").selectedSegment, 0)
            XCTAssertTrue(MKDialogExplicitIndicator(try projection(reopened)))
            try ui.select(2, in: "詳細")
            try ui.press("プリセットを適用")
            XCTAssertFalse(MKDialogExplicitIndicator(try projection(reopened)))
        }
    }
}

extension SettingsDialogParityTest {
    func testQt14HiddenBindingsCountTowardTheEditorLimit() throws {
        try withQtProfile(14) { directory in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            let file = directory.appendingPathComponent("keymap.txt")
            var imports = 0
            ui.host(KeymapPage(store: store, maxEntrySize: 2, chooseImportFile: {
                imports += 1
                return file
            }))
            let text = "status\tkey\tcommand\nComposition\tF1\tInsertCharacter\nComposition\tF2\tCancel"
            @MainActor func load(_ contents: String, rejected: Bool = false) throws {
                try Data(contents.utf8).write(to: file)
                try ui.alerts([("上書き", nil)] + (rejected ? [("閉じる", nil)] : [])) {
                    try ui.menu("読み込み", item: "ファイルから…")
                }
            }
            try load(text)
            XCTAssertEqual(try ui.element("追加…", roles: [.button]).isAccessibilityEnabled?(), false)
            try load(text + "\nComposition\tF3\tCommit", rejected: true)
            XCTAssertEqual(try ui.element("追加…", roles: [.button]).isAccessibilityEnabled?(), false)
            try load("Composition\tF2\tCancel")
            XCTAssertEqual(try ui.element("追加…", roles: [.button]).isAccessibilityEnabled?(), true)
            try ui.press("決定")
            XCTAssertEqual(imports, 3)
            XCTAssertEqual(store.table("custom_keymap_table"), "status\tkey\tcommand\nComposition\tF2\tCancel")
        }
    }

    func testQt19PersonalPresetChangesCommitOnlyOnApply() throws {
        try withQtProfile(19) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            let old = "# memo\r\nqa\t旧\r\n", edited = "# memo\r\nqa\t新\r\n"
            try ui.menu("ローマ字テーブル", item: "Original")
            try ui.press("適用")
            @MainActor func rows(_ data: Data) throws -> [[String: String]] {
                try XCTUnwrap(MKDialogRoman(data)["presets"] as? [[String: String]])
            }
            @MainActor func openManager() throws {
                try ui.press("ローマ字テーブルを編集")
                try ui.menu("個人プリセット", item: "管理…")
            }
            for duplicate in ["か\u{3099}", "予備"] {
                try openManager()
                try ui.alerts([("決定", duplicate), ("閉じる", nil)]) { try ui.press("名前を変更…") }
                try ui.press("決定")
                try ui.press("決定")
                XCTAssertEqual(try rows(projection(store)).first?["name"], "Original")
            }
            for accept in [false, true] {
                try openManager()
                try ui.alerts([("決定", "Renamed")]) { try ui.press("名前を変更…") }
                try ui.press("決定")
                let table = try XCTUnwrap(ui.views(NSTableView.self).first)
                table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                ui.settle()
                try ui.press("編集…")
                let field = try XCTUnwrap(ui.views(NSTextField.self).first { $0.placeholderString == "出力" || $0.stringValue == "旧" })
                try ui.type("新", in: field)
                try ui.press("決定")
                try ui.alerts([("上書き", nil)]) { try ui.menu("個人プリセット", item: "上書き保存…") }
                try ui.press(accept ? "決定" : "キャンセル")
                if accept {
                    XCTAssertEqual(MKDialogRoman(MKQtConfig())["table"] as? String, old)
                } else {
                    let staged = try projection(store)
                    XCTAssertEqual(try rows(staged).first?["name"], "Original")
                    XCTAssertEqual(MKDialogRoman(staged)["table"] as? String, old)
                }
            }
            try ui.press("適用")
            MKReloadQtConfig()
            let saved = MKQtConfig()
            XCTAssertEqual(MKDialogRoman(saved)["id"] as? String, "user:mine")
            XCTAssertEqual(try rows(saved).first?["name"], "Renamed")
            XCTAssertEqual(try rows(saved).first?["table"], edited)
            XCTAssertEqual(MKDialogRoman(saved)["table"] as? String, edited)
            for accept in [false, true] {
                try openManager()
                try ui.alerts([("削除", nil)]) { try ui.press("削除…") }
                try ui.press(accept ? "決定" : "キャンセル")
                try ui.press("決定")
                if !accept { XCTAssertEqual(try rows(projection(store)).count, 3) }
            }
            try ui.press("適用")
            MKReloadQtConfig()
            let reopened = SettingsStore()
            let second = DialogControls(reopened)
            defer { second.window.close() }
            let detached = try projection(reopened)
            XCTAssertEqual(try rows(detached).count, 2)
            XCTAssertEqual(try rows(detached).compactMap { $0["name"] }, ["が", "  予備  "])
            XCTAssertEqual(MKDialogRoman(detached)["id"] as? String, "")
            XCTAssertEqual(MKDialogRoman(detached)["table"] as? String, edited)
        }
    }

    private func assertGeneralCategory(_ config: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(MKQtHasField(config, "settings_dialog_category"), file: file, line: line)
        XCTAssertEqual(MKDialogSettingsCategory(config), Category.general.rawValue, file: file, line: line)
    }

    private func doubleClickTextCell(_ table: NSTableView, row: Int, title: String,
                                     in ui: DialogControls) throws -> NSTextView {
        let column = try XCTUnwrap(table.tableColumns.firstIndex { $0.title == title })
        table.scrollRowToVisible(row)
        ui.settle()
        let field = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)
        let window = ui.active
        let frame = table.frameOfCell(atColumn: column, row: row)
        let point = table.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        for count in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                NSApp.postEvent(event, atStart: false)
            }
            let until = Date(timeIntervalSinceNow: 0.12)
            while let event = NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
                if Date() >= until { break }
            }
        }
        XCTAssertNil(window.attachedSheet)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "Expected the \(title) cell's own field editor")
        XCTAssertTrue(window.firstResponder === editor)
        return editor
    }

    private func pressEditingKey(_ code: UInt16, _ characters: String, in ui: DialogControls) throws {
        let window = ui.active
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        window.sendEvent(event)
        ui.settle()
    }

    func testQt20EnglishEditorPreservesRowMetadata() throws {
        try withQtProfile(20) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            assertGeneralCategory(MKQtConfig())
            ui.host(InactiveDictionary(store: store))
            assertGeneralCategory(try projection(store))
            try ui.press("表記辞書を管理…")
            let table = try XCTUnwrap(ui.views(NSTableView.self).first)
            var matches: [Int] = []
            for row in 0..<table.numberOfRows {
                if !NSLocationInRange(row, table.rows(in: table.visibleRect)) {
                    table.scrollRowToVisible(row)
                    ui.settle(0.02)
                }
                for column in 0..<table.numberOfColumns {
                    let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true))
                    if ui.items(in: cell).contains(where: { DialogControls.strings($0).contains("sample") }) {
                        matches.append(row)
                    }
                }
            }
            XCTAssertEqual(matches.count, 1)
            let row = try XCTUnwrap(matches.first)
            let editor = try doubleClickTextCell(table, row: row, title: "優先表記", in: ui)
            XCTAssertEqual(editor.string, "Sample")
            editor.selectAll(nil)
            editor.insertText("SAMPLE", replacementRange: editor.selectedRange())
            try pressEditingKey(36, "\r", in: ui)
            try ui.press("決定")
            let staged = try projection(store)
            XCTAssertTrue(MKDialogMatchesEnglishEdit(staged))
            assertGeneralCategory(staged)
            assertGeneralCategory(MKQtConfig())
        }
    }

    func testCancellingEnglishCellEditKeepsCurrentRow() throws {
        try withQtProfile(20) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            ui.host(InactiveDictionary(store: store))
            try ui.press("表記辞書を管理…")
            let table = try XCTUnwrap(ui.views(NSTableView.self).first)
            let row = try XCTUnwrap(store.rows("english_input_exceptions").firstIndex { $0["input"] as? String == "sample" })
            let original = try projection(store)
            let editor = try doubleClickTextCell(table, row: row, title: "入力", in: ui)
            XCTAssertEqual(editor.string, "sample")
            editor.selectAll(nil)
            editor.insertText("discardme", replacementRange: editor.selectedRange())
            try pressEditingKey(53, "\u{1b}", in: ui)
            let field = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTextField)
            XCTAssertEqual(field.stringValue, "sample")
            XCTAssertNil(field.currentEditor())
            try ui.press("決定")
            XCTAssertEqual(try projection(store), original)
        }
    }

    func testEnglishBehaviorAndEnabledControlsEditTheSelectedRule() throws {
        try withQtProfile(20) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            ui.host(InactiveDictionary(store: store))
            try ui.press("表記辞書を管理…")
            let table = try XCTUnwrap(ui.views(NSTableView.self).first)
            let rows = store.rows("english_input_exceptions")
            let index = try XCTUnwrap(rows.firstIndex { $0["input"] as? String == "sample" })
            table.scrollRowToVisible(index)
            ui.settle()
            let mode = try XCTUnwrap(table.view(atColumn: 2, row: index, makeIfNecessary: true) as? NSPopUpButton)
            mode.selectItem(at: 1)
            XCTAssertTrue(mode.sendAction(mode.action, to: mode.target))
            ui.settle()
            let enabled = try XCTUnwrap(table.view(atColumn: 3, row: index, makeIfNecessary: true) as? NSButton)
            XCTAssertEqual(enabled.state, .on)
            enabled.performClick(nil)
            ui.settle()
            try ui.press("決定")
            let updated = store.rows("english_input_exceptions")
            XCTAssertEqual(updated[index]["behavior"] as? Int, 1)
            XCTAssertEqual(updated[index]["enabled"] as? Bool, false)
            XCTAssertEqual(updated[index]["preferred"] as? String, "Sample")
            XCTAssertEqual(updated.count, rows.count)
            for i in rows.indices where i != index {
                XCTAssertEqual(updated[i] as NSDictionary, rows[i] as NSDictionary)
            }
        }
    }

    func testQt21ResetEnglishPresetsThenDeleteKeepsEntrySuppressed() throws {
        try withQtProfile(21) { _ in
            let store = SettingsStore()
            let parent = DialogControls(store)
            defer { parent.window.close() }
            let ui = DialogControls(store)
            defer { ui.window.close() }
            assertGeneralCategory(MKQtConfig())
            ui.host(InactiveDictionary(store: store))
            assertGeneralCategory(try projection(store))
            try ui.press("表記辞書を管理…")
            try ui.alerts([("初期化", nil)]) { try ui.menu("推奨語彙", item: "英字表記辞書を完全に初期化…") }
            let table = try XCTUnwrap(ui.views(NSTableView.self).first)
            XCTAssertGreaterThan(table.numberOfRows, 0)
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let strings = ui.items(in: cell).flatMap(DialogControls.strings)
            XCTAssertTrue(strings.contains("acer"), "Qt's first reset row is acer: \(strings)")
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            ui.settle()
            try ui.press("削除")
            try ui.press("決定")
            assertGeneralCategory(try projection(store))
            try parent.press("適用")
            MKReloadQtConfig()
            let saved = MKQtConfig()
            XCTAssertTrue(MKDialogSuppressesEnglishInput(saved, "acer"))
            assertGeneralCategory(saved)
        }
    }

    func testQt27ExternalDictionaryNameEditKeepsUnknownMatchMode() throws {
        try withQtProfile(27) { _ in
            let store = SettingsStore()
            let ui = DialogControls(store)
            defer { ui.window.close() }
            assertGeneralCategory(MKQtConfig())
            ui.host(InactiveDictionary(store: store))
            assertGeneralCategory(try projection(store))
            try ui.press("外部辞書の設定…")
            try ui.press("編集…")
            let field = try XCTUnwrap(ui.views(NSTextField.self).first { $0.placeholderString == "辞書名（任意）" })
            try ui.type("New name", in: field)
            try ui.press("決定")
            try ui.press("決定")
            let staged = try projection(store)
            XCTAssertTrue(MKDialogMatchesSourceRename(staged))
            assertGeneralCategory(staged)
            assertGeneralCategory(MKQtConfig())
        }
    }
}
