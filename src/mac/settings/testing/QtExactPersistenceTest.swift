// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsBridge
import SettingsTestSession

private final class ExactLoginClient: MKSettingsClient {
    var actual = false
    var accept = false
    var calls = [Bool]()
    override func isLoginItemEnabled() -> Bool { actual }
    override func setLoginItemEnabled(_ enabled: Bool) -> Bool {
        calls.append(enabled)
        if accept { actual = enabled }
        return accept
    }
}

private struct InactivePage: View {
    @ObservedObject var store: SettingsStore
    let category: Category

    @ViewBuilder var body: some View {
        let view = SettingsView(store: store) {}
        switch category {
        case .dictionary: view.dictionary
        case .general: view.startup
        default: ConversionPage(store: store)
        }
    }
}

extension SettingsLifecycleTest {
    private func qtCase(_ number: Int, broken: Bool = false, _ run: () throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { MKEndQtCase(); try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(MKBeginQtCase(number, dir.path))
        if broken {
            try Data().write(to: dir.appendingPathComponent("config1.db"))
            MKReloadQtConfig()
        }
        _ = NSApplication.shared
        try run()
    }

    // Qt can address widgets on an inactive tab. Host the very same Swift page separately
    // to operate it without changing settings_dialog_category or the parent dialog's baseline.
    private func pageWindow<V: View>(_ view: V, height: CGFloat = 800) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: height),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        window.setContentSize(NSSize(width: 920, height: height))
        window.orderBack(nil)
        settle()
        return window
    }

    private func parentWindow(_ store: SettingsStore, shown: Bool = true) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 624),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(store: store, window: window) { [weak window] in
            window?.close()
        }.environment(\.accessibilityEnabled, true))
        if shown { window.makeKeyAndOrderFront(nil) } else { window.contentView?.layoutSubtreeIfNeeded() }
        settle()
        return window
    }

    private var historyLabel: String { "入力履歴からのサジェスト自動表示を有効にする" }

    private func readControls(_ store: SettingsStore) throws -> Data {
        try XCTUnwrap(store.projectedConfig())
    }

    private func checked(_ label: String, in window: NSWindow) throws -> Bool {
        let control = try XCTUnwrap(element(label, in: window) as? NSObject)
        let value = control.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue()
        return try XCTUnwrap(value as? NSNumber).boolValue
    }

    func testLegacyHistoryNeedsSeparateConfirmation() throws {
        try qtCase(158) {
            let store = SettingsStore()
            let window = parentWindow(store)
            defer { window.close() }
            let before = MKQtConfig()
            let button = "学習機能に統一…"
            try press(button, in: window)
            try dismiss("キャンセル", sheet: XCTUnwrap(window.attachedSheet))
            XCTAssertEqual(MKQtConfig(), before)
            XCTAssertTrue(store.historyPending)
            store.reset()
            store.set("settings_dialog_category", Category.dictionary.rawValue)
            XCTAssertTrue(store.historyPending)
            XCTAssertTrue(store.save())
            XCTAssertTrue(SettingsStore().historyPending)
            store.set("history_learning_level", 2)
            XCTAssertTrue(store.save())
            XCTAssertFalse(store.canUnifyHistory)
            store.set("history_learning_level", 1)
            XCTAssertFalse(store.canUnifyHistory)
            XCTAssertTrue(store.save())
            settle()
            XCTAssertTrue(store.historyPending)
            try press(button, in: window)
            try dismiss("実行", sheet: XCTUnwrap(window.attachedSheet))
            MKReloadQtConfig()
            let reopened = SettingsStore()
            XCTAssertFalse(reopened.historyPending)
            XCTAssertFalse(reopened.bool("auto_history_suggest"))
            XCTAssertEqual(reopened.number("history_learning_level"), 1)
        }
    }

    func testBrokenSettingsRequireConfirmationAndKeepHistoryPending() throws {
        try qtCase(158, broken: true) {
            let store = SettingsStore()
            let window = parentWindow(store)
            defer { window.close() }
            XCTAssertTrue(store.needsRecovery)
            XCTAssertFalse(store.canUnifyHistory)
            try press("初期値に戻す…", in: window)
            try dismiss("キャンセル", sheet: XCTUnwrap(window.attachedSheet))
            XCTAssertTrue(store.needsRecovery)
            try press("初期値に戻す…", in: window)
            try dismiss("実行", sheet: XCTUnwrap(window.attachedSheet))
            XCTAssertFalse(store.needsRecovery)
            MKReloadQtConfig()
            let reopened = SettingsStore()
            XCTAssertFalse(reopened.needsRecovery)
            XCTAssertTrue(reopened.historyPending)
        }
    }

    func testQt01UnrelatedApplyPreservesLegacyValuesAndPresence() throws {
        try qtCase(1) {
            let expected = MKQtConfig()
            let store = SettingsStore()
            XCTAssertEqual(try readControls(store), expected)
            let page = pageWindow(InactivePage(store: store, category: .conversion))
            defer { page.close() }
            try press(historyLabel, in: page)
            let history = try checked(historyLabel, in: page)
            XCTAssertEqual(try readControls(store), MKQtWithHistoryDisplay(expected, history))
            XCTAssertTrue(store.save())
            MKReloadQtConfig()
            let reopened = SettingsStore()
            let saved = try readControls(reopened)
            let fields = try XCTUnwrap(MKQtObservedFields(saved))
            XCTAssertEqual(fields["suggestions_size"] as? Int, 16)
            XCTAssertEqual(fields["zenz_live_correction_profile"] as? String, String(repeating: "a", count: 135))
            XCTAssertEqual(fields["external_dictionary_path"] as? String, "/legacy.tsv")
            XCTAssertEqual(fields["external_dictionary_paths_size"] as? Int, 0)
            XCTAssertFalse(MKQtHasField(saved, "ruby_window_font_name"))
            XCTAssertEqual(fields["auto_history_suggest"] as? Bool, history)
        }
    }

    func testQt02CleanOkAfterApplyKeepsNewerSettings() throws {
        try qtCase(2) {
            let store = SettingsStore()
            let page = pageWindow(InactivePage(store: store, category: .conversion))
            let parent = parentWindow(store, shown: false)
            defer { page.close(); parent.close() }
            XCTAssertFalse(parent.isVisible)
            try press(historyLabel, in: page)
            XCTAssertTrue(store.save())
            XCTAssertTrue(MKQtSetSuggestionCount(7))
            try press(historyLabel, in: page)
            XCTAssertFalse(store.save())
            settle()
            try dismiss("閉じる", sheet: XCTUnwrap(parent.attachedSheet))
            try press(historyLabel, in: page)
            XCTAssertEqual(element("適用", in: parent)?.isAccessibilityEnabled?(), false)
            parent.makeKeyAndOrderFront(nil)
            settle()
            try press("OK", in: parent)
            XCTAssertFalse(parent.isVisible)
            XCTAssertNil(parent.attachedSheet)
            MKReloadQtConfig()
            let saved = SettingsStore()
            XCTAssertEqual(saved.number("suggestions_size"), 7)
            XCTAssertEqual(saved.bool("auto_history_suggest"), try checked(historyLabel, in: page))
        }
    }

    private func editExternal(_ delegate: SettingsDelegate, accept: Bool = true, warning: Bool = false,
                              _ change: (NSWindow) throws -> Void) throws {
        let window = try external(delegate)
        try change(window)
        try press(accept ? "決定" : "キャンセル", in: window)
        if warning {
            // The window keeps the edits that were not saved (#482).
            try dismiss("閉じる", sheet: XCTUnwrap(window.attachedSheet))
            XCTAssertTrue(delegate.externalWindow === window)
            try press("キャンセル", in: window)
        }
        XCTAssertNil(delegate.externalWindow)
    }

    func testQt03DictionaryToolOnlySavesEditedSettings() throws {
        try qtCase(3) {
            let before = MKQtConfig()
            let parent = SettingsStore()
            let page = pageWindow(InactivePage(store: parent, category: .conversion))
            defer { page.close() }
            let delegate = SettingsDelegate()
            try editExternal(delegate) { _ in }
            MKReloadQtConfig()
            XCTAssertEqual(MKQtConfig(), before)
            try press(historyLabel, in: page)
            XCTAssertTrue(parent.save())
            try editExternal(delegate) { window in
                try press("外部辞書を使用する", in: window)
                XCTAssertTrue(MKAddQtLegacySourceName("別の画面で変更"))
            }
            MKReloadQtConfig()
            let saved = MKQtConfig()
            let enabled = SettingsStore()
            XCTAssertTrue(enabled.bool("enable_external_dictionary"))
            XCTAssertEqual(enabled.values["external_dictionary_paths"] as? [String], [])
            XCTAssertEqual(enabled.rows("external_dictionary_source_options").count, 1)
            XCTAssertEqual(enabled.rows("external_dictionary_source_options")[0]["display_name"] as? String, "別の画面で変更")
            try editExternal(delegate, accept: false) { try press("外部辞書を使用する", in: $0) }
            XCTAssertEqual(MKQtConfig(), saved)
            try editExternal(delegate, warning: true) { window in
                try press("外部辞書を使用する", in: window)
                @MainActor func table(in view: NSView) -> NSTableView? {
                    if let table = view as? NSTableView { return table }
                    return view.subviews.lazy.compactMap { table(in: $0) }.first
                }
                let list = try XCTUnwrap(table(in: XCTUnwrap(window.contentView)))
                list.selectRowIndexes([0], byExtendingSelection: false)
                XCTAssertEqual(list.selectedRow, 0)
                try press("削除", in: window)
                XCTAssertTrue(MKQtRenameFirstSource("更新済"))
            }
            MKReloadQtConfig()
            let renamed = SettingsStore()
            XCTAssertEqual(renamed.rows("external_dictionary_source_options").count, 1)
            XCTAssertEqual(renamed.rows("external_dictionary_source_options")[0]["display_name"] as? String, "更新済")
            XCTAssertTrue(renamed.bool("enable_external_dictionary"))
            XCTAssertTrue(MKQtSetExternalEnabled(false))
            try editExternal(delegate, warning: true) { window in
                try press("外部辞書を使用する", in: window)
                XCTAssertTrue(MKQtRemoveLegacySources())
            }
            MKReloadQtConfig()
            XCTAssertFalse(SettingsStore().bool("enable_external_dictionary"))
            XCTAssertFalse(MKQtHasField(MKQtConfig(), "external_dictionary_path"))
        }
    }

    func testQt05CharacterFormEditPreservesOtherFieldsAndGroups() throws {
        try qtCase(5) {
            let store = SettingsStore()
            let page = pageWindow(InputPage(store: store), height: 2400)
            let parent = parentWindow(store)
            defer { page.close(); parent.close() }
            XCTAssertNotNil(element("character_form.0.preedit_character_form", in: page))
            XCTAssertNil(element("character_form.1.preedit_character_form", in: page))
            XCTAssertEqual(store.rows("character_form_rules").count, 1)
            try openFormMenu("conversion_character_form", in: page, select: "半角")
            XCTAssertEqual(element("適用", in: parent)?.isAccessibilityEnabled?(), true)
            XCTAssertTrue(MKQtCharacterFormMatches(try readControls(store), true))
        }
    }

    func testQt23LeavingUnknownFormWithoutSelection() throws {
        try qtCase(23) {
            let store = SettingsStore()
            let page = pageWindow(InputPage(store: store), height: 2400)
            defer { page.close() }
            try openFormMenu("preedit_character_form", in: page, select: nil)
            XCTAssertEqual(store.rows("character_form_rules").first?["preedit_character_form"] as? Int, 3)
            XCTAssertEqual(try readControls(store), MKQtConfig())
        }
    }

    func testQt26GlobalResetAndSecondApplyUseNewBaseline() throws {
        try qtCase(26) {
            let store = SettingsStore()
            let parent = parentWindow(store)
            let suggestions = pageWindow(InactivePage(store: store, category: .conversion))
            defer { parent.close(); suggestions.close() }
            try press("初期値に戻す", in: parent)
            try dismiss("実行", sheet: XCTUnwrap(parent.attachedSheet))
            XCTAssertEqual(SettingsStore().number("suggestions_size"), 20)
            let defaults = store.client.defaults()
            let observed = try XCTUnwrap(MKQtObservedFields(readControls(store)))
            XCTAssertEqual(observed["suggestions_size"] as? Int, defaults["suggestions_size"] as? Int)
            XCTAssertTrue(store.save())
            try press(historyLabel, in: suggestions)
            XCTAssertTrue(store.save())
            MKReloadQtConfig()
            let saved = SettingsStore()
            XCTAssertEqual(saved.number("suggestions_size"), defaults["suggestions_size"] as? Int)
            XCTAssertEqual(saved.number("appearance_editor_window"), 0)
            XCTAssertEqual(saved.bool("auto_history_suggest"), try checked(historyLabel, in: suggestions))
            XCTAssertEqual(saved.rows("user_roman_table_presets").count, 1)
            XCTAssertEqual(saved.rows("user_roman_table_presets")[0]["id"] as? String, "saved")
        }
    }

    func testQt31InvalidLegacyDictionaryDoesNotBlockUnrelatedApply() throws {
        try qtCase(31) {
            let store = SettingsStore()
            let parent = parentWindow(store)
            let suggestions = pageWindow(InactivePage(store: store, category: .conversion))
            let dictionary = pageWindow(InactivePage(store: store, category: .dictionary))
            defer { parent.close(); suggestions.close(); dictionary.close() }
            try press(historyLabel, in: suggestions)
            XCTAssertTrue(store.save())
            XCTAssertEqual(SettingsStore().bool("auto_history_suggest"), try checked(historyLabel, in: suggestions))
            try press("外部 TSV 辞書を使用する", in: dictionary)
            XCTAssertTrue(store.save())
            try press("外部 TSV 辞書を使用する", in: dictionary)
            XCTAssertFalse(store.save())
            settle()
            try dismiss("閉じる", sheet: XCTUnwrap(parent.attachedSheet))
            XCTAssertFalse(SettingsStore().bool("enable_external_dictionary"))
        }
    }

    func testQt32ModeSwitchKeepsBothSetsOfTriggerKeys() throws {
        try qtCase(32) {
            let store = SettingsStore()
            let input = pageWindow(InputPage(store: store), height: 2400)
            defer { input.close() }
            let auto = (1 << 24) | 4, direct = (1 << 24) | 256
            let before = try XCTUnwrap(MKQtObservedFields(readControls(store)))
            XCTAssertEqual(before["auto_conversion_key"] as? Int, auto)
            XCTAssertEqual(before["direct_commit_key"] as? Int, direct)
            try press("use_direct_commit", in: input)
            let switched = try readControls(store)
            let fields = try XCTUnwrap(MKQtObservedFields(switched))
            XCTAssertEqual(fields["use_direct_commit"] as? Bool, true)
            XCTAssertEqual(fields["use_auto_conversion"] as? Bool, false)
            XCTAssertEqual(fields["auto_conversion_key"] as? Int, auto)
            XCTAssertEqual(fields["direct_commit_key"] as? Int, direct)
            XCTAssertTrue(MKStoreQtConfig(switched))
            MKReloadQtConfig()
            let saved = try XCTUnwrap(MKQtObservedFields(readControls(SettingsStore())))
            XCTAssertEqual(saved["auto_conversion_key"] as? Int, auto)
            XCTAssertEqual(saved["direct_commit_key"] as? Int, direct)
        }
    }

    func testQt29SystemCheckboxKeepsExternalChangesAndRetriesFailedWrites() throws {
        try qtCase(29) {
            let client = ExactLoginClient()
            let store = SettingsStore(client: client)
            let page = pageWindow(InactivePage(store: store, category: .general))
            defer { page.close() }
            let login = "ログイン時に準備しておく（最初の入力を速くする）"
            client.actual = true
            XCTAssertTrue(store.updateLoginItem())
            settle()
            XCTAssertTrue(try checked(login, in: page))
            XCTAssertEqual(client.calls, [])
            try press(login, in: page)
            XCTAssertFalse(store.updateLoginItem())
            client.accept = true
            XCTAssertTrue(store.updateLoginItem())
            XCTAssertEqual(client.calls, [false, false])
            client.actual = false
            XCTAssertTrue(store.updateLoginItem())
            XCTAssertEqual(client.calls, [false, false])
        }
    }

    func testQt33ExternalLoginItemChangeAndExplicitRetry() throws {
        try qtCase(33) {
            let client = ExactLoginClient()
            let store = SettingsStore(client: client)
            let page = pageWindow(InactivePage(store: store, category: .general))
            defer { page.close() }
            let login = "ログイン時に準備しておく（最初の入力を速くする）"
            XCTAssertFalse(try checked(login, in: page))
            client.actual = true
            XCTAssertTrue(store.updateLoginItem())
            settle()
            XCTAssertTrue(try checked(login, in: page))
            XCTAssertEqual(client.calls, [])
            // Taken in from the system, the shown value is the baseline.
            try press(login, in: page)
            XCTAssertFalse(store.updateLoginItem())
            XCTAssertFalse(try checked(login, in: page))
            XCTAssertEqual(client.calls, [false])
            client.accept = true
            XCTAssertTrue(store.updateLoginItem())
            XCTAssertEqual(client.calls, [false, false])
        }
    }
}
