// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsBridge
import SettingsTestSession

private final class LoginItemClient: MKSettingsClient {
    var actual = false
    var acceptsWrite = false
    var writes: [Bool] = []
    override func isLoginItemEnabled() -> Bool { actual }
    override func setLoginItemEnabled(_ enabled: Bool) -> Bool {
        writes.append(enabled)
        if acceptsWrite { actual = enabled }
        return acceptsWrite
    }
}

extension SettingsLifecycleTest {
    func checkQtPersistence(_ delegate: SettingsDelegate, file: URL) throws {
        XCTAssertTrue(MKInstallQtLegacyProfile())
        try checkInvalidDictionary(delegate, file: file)
        try checkLegacyAndCleanOK(delegate, file: file)
        try checkConcurrentRename(delegate, file: file)
        try checkCharacterForms(delegate, file: file)
        try checkTriggerMasks(delegate, file: file)
        try checkSecondApplyAfterReset(delegate, file: file)
        try checkExternalLoginChangeAndRetry()
    }

    // Qt 31. An initially invalid registration blocks only an edit that re-enables it.
    private func checkInvalidDictionary(_ delegate: SettingsDelegate, file: URL) throws {
        let before = try Data(contentsOf: file)
        let history = !SettingsStore().bool("use_history_suggest")
        let window = try normal(delegate)
        try press("入力履歴からのサジェスト自動表示を有効にする", in: window)
        try press("適用", in: window)
        XCTAssertNil(MKSettingsFileDifference(before, try Data(contentsOf: file), ["use_history_suggest": history]))
        try press("辞書", in: window)
        try press("外部 TSV 辞書を使用する", in: window)
        try press("適用", in: window)
        let disabled = try Data(contentsOf: file)
        try press("外部 TSV 辞書を使用する", in: window)
        try press("適用", in: window)
        try dismiss("閉じる", sheet: XCTUnwrap(window.attachedSheet))
        XCTAssertFalse(SettingsStore().bool("enable_external_dictionary"))
        XCTAssertEqual(try Data(contentsOf: file), disabled)
        try press("キャンセル", in: window)
    }

    // Qt 1 and 2. Use the same open window across Apply, conflict, revert, and clean OK.
    private func checkLegacyAndCleanOK(_ delegate: SettingsDelegate, file: URL) throws {
        XCTAssertTrue(MKInstallQtLegacyProfile())
        let seed = SettingsStore()
        seed.set("external_dictionary_path", "/legacy.tsv")
        XCTAssertTrue(seed.save())
        let before = try Data(contentsOf: file)
        let window = try normal(delegate)
        XCTAssertEqual(element("適用", in: window)?.isAccessibilityEnabled?(), false)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let toggle = "入力履歴からのサジェスト自動表示を有効にする"
        let history = !seed.bool("use_history_suggest")
        try press(toggle, in: window)
        try press("適用", in: window)
        XCTAssertNil(MKSettingsFileDifference(before, try Data(contentsOf: file), ["use_history_suggest": history]))
        let newer = SettingsStore()
        XCTAssertEqual(newer.number("suggestions_size"), 16)
        XCTAssertEqual(newer.string("zenz_live_correction_profile"), String(repeating: "a", count: 135))
        XCTAssertEqual(newer.string("external_dictionary_path"), "/legacy.tsv")
        XCTAssertEqual(newer.values["external_dictionary_paths"] as? [String], [])
        XCTAssertEqual(newer.string("ruby_window_font_name"), "Legacy font")
        newer.set("suggestions_size", 7)
        XCTAssertTrue(newer.save())
        let latest = try Data(contentsOf: file)
        try press(toggle, in: window)
        try press("適用", in: window)
        try dismiss("閉じる", sheet: XCTUnwrap(window.attachedSheet))
        try press(toggle, in: window)
        XCTAssertEqual(element("適用", in: window)?.isAccessibilityEnabled?(), false)
        try press("OK", in: window)
        XCTAssertNil(delegate.window)
        XCTAssertEqual(try Data(contentsOf: file), latest)
        XCTAssertEqual(SettingsStore().bool("use_history_suggest"), history)
    }

    // Qt 3. An enabled-only edit keeps a concurrent raw options row and the legacy path representation.
    private func checkConcurrentRename(_ delegate: SettingsDelegate, file: URL) throws {
        let seed = SettingsStore()
        seed.set("enable_external_dictionary", false)
        XCTAssertTrue(seed.save())
        let window = try external(delegate)
        try press("外部辞書を使用する", in: window)
        XCTAssertTrue(MKAddQtLegacySourceName("別の画面で変更"))
        let renamed = try Data(contentsOf: file)
        try press("決定", in: window)
        XCTAssertNil(delegate.externalWindow)
        XCTAssertNil(MKSettingsFileDifference(renamed, try Data(contentsOf: file),
                                              ["enable_external_dictionary": true]))
    }

    func openFormMenu(_ field: String, in window: NSWindow, select title: String?) throws {
        let opened = expectation(description: field)
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                              object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                if let title {
                    let index = menu.indexOfItem(withTitle: title)
                    XCTAssertGreaterThanOrEqual(index, 0)
                    if index >= 0 { menu.performActionForItem(at: index) }
                }
                menu.cancelTracking()
                opened.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try press("character_form.0." + field, in: window)
        wait(for: [opened], timeout: 2)
    }

    // Qt 5 and 23. Operate the actual menu, including ending tracking without selecting an item.
    private func checkCharacterForms(_ delegate: SettingsDelegate, file: URL) throws {
        let seed = SettingsStore()
        seed.set("settings_dialog_category", Category.input.rawValue)
        XCTAssertTrue(seed.save())
        func scrollToForm(_ view: NSView) {
            if let scroll = view as? NSScrollView, let doc = scroll.documentView {
                doc.scrollToVisible(NSRect(x: 0, y: doc.isFlipped ? doc.bounds.maxY - 2 : 0, width: 1, height: 2))
            } else { view.subviews.forEach(scrollToForm) }
        }
        var window = try normal(delegate)
        scrollToForm(try XCTUnwrap(window.contentView))
        settle()
        XCTAssertTrue(MKQtCharacterFormMatches(try Data(contentsOf: file), false))
        try openFormMenu("conversion_character_form", in: window, select: "半角")
        try press("適用", in: window)
        XCTAssertTrue(MKQtCharacterFormMatches(try Data(contentsOf: file), true))
        try press("OK", in: window)
        seed.reload()
        seed.set("character_form_rules", [["group": "A", "preedit_character_form": 3]])
        XCTAssertTrue(seed.save())
        let before = try Data(contentsOf: file)
        window = try normal(delegate)
        scrollToForm(try XCTUnwrap(window.contentView))
        settle()
        try openFormMenu("preedit_character_form", in: window, select: nil)
        XCTAssertEqual(element("適用", in: window)?.isAccessibilityEnabled?(), false)
        try press("OK", in: window)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(SettingsStore().rows("character_form_rules").first?["preedit_character_form"] as? Int, 3)
    }

    // Qt 32. Switching modes leaves the inactive mask and both future bits intact.
    private func checkTriggerMasks(_ delegate: SettingsDelegate, file: URL) throws {
        let seed = SettingsStore()
        let autoKeys = (1 << 24) | 4
        let directKeys = (1 << 24) | 256
        seed.set("use_auto_conversion", true)
        seed.set("auto_conversion_key", autoKeys)
        seed.set("direct_commit_key", directKeys)
        XCTAssertTrue(seed.save())
        let before = try Data(contentsOf: file)
        let window = try normal(delegate)
        try press("use_direct_commit", in: window)
        try press("OK", in: window)
        XCTAssertNil(MKSettingsFileDifference(before, try Data(contentsOf: file),
                                              ["use_direct_commit": true, "use_auto_conversion": false]))
        let reopened = SettingsStore()
        XCTAssertEqual(reopened.number("auto_conversion_key"), autoKeys)
        XCTAssertEqual(reopened.number("direct_commit_key"), directKeys)
    }

    // Qt 26. Global reset stages product defaults and keeps personal presets through two commits.
    private func checkSecondApplyAfterReset(_ delegate: SettingsDelegate, file: URL) throws {
        let seed = SettingsStore()
        let preset = ["id": "saved", "name": "Saved", "table": encodeTable("ka\tか")]
        seed.set("user_roman_table_presets", [preset])
        seed.set("suggestions_size", 20)
        seed.set("appearance_editor_window", 2)
        XCTAssertTrue(seed.save())
        let before = try Data(contentsOf: file)
        let window = try normal(delegate)
        try press("初期値に戻す", in: window)
        try dismiss("実行", sheet: XCTUnwrap(window.attachedSheet))
        XCTAssertEqual(try Data(contentsOf: file), before)
        try press("適用", in: window)
        let defaults = seed.client.defaults()
        let desiredHistory = !(defaults["use_history_suggest"] as? Bool ?? false)
        try press("サジェスト", in: window)
        try press("入力履歴からのサジェスト自動表示を有効にする", in: window)
        try press("適用", in: window)
        try press("OK", in: window)
        let saved = SettingsStore()
        XCTAssertEqual(saved.number("suggestions_size"), defaults["suggestions_size"] as? Int)
        XCTAssertEqual(saved.number("appearance_editor_window"), 0)
        XCTAssertEqual(saved.bool("use_history_suggest"), desiredHistory)
        XCTAssertEqual(saved.rows("user_roman_table_presets") as NSArray, [preset] as NSArray)
    }
    // Qt 29 and 33. Only the operating-system getter and setter are replaced.
    private func checkExternalLoginChangeAndRetry() throws {
        let client = LoginItemClient()
        let store = SettingsStore(client: client)
        store.set("settings_dialog_category", Category.other.rawValue)
        XCTAssertTrue(store.save())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 624),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SettingsView(store: store, window: window) { [weak window] in
            window?.close()
        }.environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        settle()

        client.actual = true
        try press("一般", in: window)
        try press("適用", in: window)
        try press("その他", in: window)
        XCTAssertTrue(store.bool("startup"))
        XCTAssertEqual(client.writes, [])
        let toggle = "ログイン時に変換エンジンプログラムを起動する"
        try press(toggle, in: window)
        try press("適用", in: window)
        try dismiss("閉じる", sheet: XCTUnwrap(window.attachedSheet))
        XCTAssertEqual(client.writes, [false])
        XCTAssertFalse(store.bool("startup"))
        XCTAssertTrue(store.dirty)
        client.acceptsWrite = true
        try press("適用", in: window)
        XCTAssertEqual(client.writes, [false, false])
        XCTAssertFalse(client.actual)
        XCTAssertFalse(store.dirty)

        client.actual = true
        store.reload()
        settle()
        try press(toggle, in: window)
        client.actual = false
        try press("適用", in: window)
        XCTAssertEqual(client.writes, [false, false])
        XCTAssertFalse(store.bool("startup"))
        XCTAssertFalse(store.dirty)
    }

}
