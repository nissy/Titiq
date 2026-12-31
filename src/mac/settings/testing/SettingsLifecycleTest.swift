// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession
import SettingsBridge

private struct FailedClear {
    let label: String
    let action: String
    let result: MKActionResult
    let message: String
}

private final class FailingActionClient: MKSettingsClient {
    var actions: [String] = []
    var result = MKActionResult.noAnswer
    override func performAction(_ action: String) -> MKActionResult {
        actions.append(action)
        return result
    }
}

@MainActor
final class SettingsLifecycleTest: XCTestCase {
    func testLaunchRequestsAndConcurrentClients() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }
        let file = directory.appendingPathComponent("config1.db")
        let seed = SettingsStore()
        seed.set("settings_dialog_category", Category.privacy.rawValue)
        seed.set("suggestions_size", 8)
        seed.set("external_dictionary_path", "/legacy.tsv")
        seed.set("enable_external_dictionary", false)
        XCTAssertTrue(seed.save(), seed.error ?? "")
        _ = NSApplication.shared
        let delegate = SettingsDelegate()
        defer { delegate.externalWindow?.close(); delegate.window?.close() }
        try checkStandaloneLaunch(delegate, file: file)
        try checkParentClose(delegate, file: file)
        try checkParentAndExternal(delegate, file: file)
        try checkParentSheet(delegate, file: file)
        try checkResetAndConflict(delegate, file: file)
        try checkDebugControls(delegate)
        try checkActionFailures(file)
        try checkConcurrentSources()
        try checkFailedExternalSave(delegate, file: file)
        try checkQtPersistence(delegate, file: file)
        try checkShownInputIsSaved(delegate)
        try checkLearningLevels(delegate)
    }
}

extension SettingsLifecycleTest {
    private func checkStandaloneLaunch(_ delegate: SettingsDelegate, file: URL) throws {
        let before = try Data(contentsOf: file)
        delegate.application(NSApp, open: [URL(string: "titiq-settings://unknown")!])
        XCTAssertNil(delegate.externalWindow)
        let window = try external(delegate)
        XCTAssertNil(delegate.window)
        try press("外部辞書を使用する", in: window)
        try press("使い方・活用例…", in: window)
        let help = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(try external(delegate) === window)
        XCTAssertTrue(window.attachedSheet === help)
        try dismiss("閉じる", sheet: help)
        try press("キャンセル", in: window)
        XCTAssertNil(delegate.externalWindow)
        XCTAssertEqual(try Data(contentsOf: file), before)
        try press("決定", in: external(delegate))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(delegate.externalWindow)
    }

    private func checkParentClose(_ delegate: SettingsDelegate, file: URL) throws {
        let before = try Data(contentsOf: file)
        for escape in [false, true] {
            let parent = try normal(delegate)
            try press("一般", in: parent)
            if escape {
                let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber,
                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                    isARepeat: false, keyCode: 53))
                parent.sendEvent(key)
            } else {
                parent.performClose(nil)
            }
            settle()
            XCTAssertNil(delegate.window)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    private func checkParentAndExternal(_ delegate: SettingsDelegate, file: URL) throws {
        let parent = try normal(delegate)
        try press("一般", in: parent)
        _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
        XCTAssertTrue(try normal(delegate) === parent)
        let before = try Data(contentsOf: file)
        let editor = try external(delegate)
        try press("外部辞書を使用する", in: editor)
        let concurrent = SettingsStore()
        concurrent.set("suggestions_size", 7)
        XCTAssertTrue(concurrent.save())
        let latest = try Data(contentsOf: file)
        try press("決定", in: editor)
        XCTAssertNil(delegate.externalWindow)
        let committed = try Data(contentsOf: file)
        XCTAssertNil(MKSettingsFileDifference(latest, committed, ["enable_external_dictionary": true]))
        XCTAssertNil(MKSettingsFileDifference(before, committed, [
            "enable_external_dictionary": true, "suggestions_size": 7
        ]))
        XCTAssertTrue(parent.isVisible)
        try press("適用", in: parent)
        let error = try XCTUnwrap(parent.attachedSheet)
        try dismiss("閉じる", sheet: error)
        XCTAssertTrue(parent.isVisible)
        XCTAssertEqual(try Data(contentsOf: file), committed)
        try press("プライバシー", in: parent)
        XCTAssertEqual(element("適用", in: parent)?.isAccessibilityEnabled?(), false)
        try press("OK", in: parent)
        XCTAssertNil(delegate.window)
        XCTAssertEqual(try Data(contentsOf: file), committed)

        let next = try normal(delegate)
        XCTAssertFalse(next === parent)
        try press("一般", in: next)
        try press("決定", in: external(delegate))
        next.miniaturize(nil)
        settle()
        XCTAssertTrue(next.isMiniaturized)
        XCTAssertTrue(try normal(delegate) === next)
        XCTAssertFalse(next.isMiniaturized)
        try press("適用", in: next)
        let applied = try Data(contentsOf: file)
        try press("変換", in: next)
        try press("キャンセル", in: next)
        XCTAssertEqual(try Data(contentsOf: file), applied)
        XCTAssertEqual(SettingsStore().number("settings_dialog_category"), Category.general.rawValue)
    }

    private func checkParentSheet(_ delegate: SettingsDelegate, file: URL) throws {
        let before = try Data(contentsOf: file)
        let parent = try normal(delegate)
        try press("辞書と学習", in: parent)
        try press("外部辞書の設定…", in: parent)
        let sheet = try XCTUnwrap(parent.attachedSheet)
        try press("外部辞書を使用する", in: sheet)
        let standalone = try external(delegate)
        XCTAssertTrue(parent.attachedSheet === sheet)
        XCTAssertTrue(try external(delegate) === standalone)
        try press("キャンセル", in: standalone)
        XCTAssertTrue(parent.attachedSheet === sheet)
        try dismiss("決定", sheet: sheet)
        XCTAssertEqual(try Data(contentsOf: file), before)
        try press("キャンセル", in: parent)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    private func checkResetAndConflict(_ delegate: SettingsDelegate, file: URL) throws {
        let parent = try normal(delegate)
        let concurrent = SettingsStore()
        concurrent.set("suggestions_size", 6)
        XCTAssertTrue(concurrent.save())
        let before = try Data(contentsOf: file)
        try cancelWithKeys("初期値に戻す", in: parent)
        XCTAssertEqual(element("適用", in: parent)?.isAccessibilityEnabled?(), false)
        try press("初期値に戻す", in: parent)
        let confirmation = try XCTUnwrap(parent.attachedSheet)
        XCTAssertEqual(confirmation.defaultButtonCell?.title, "キャンセル")
        try checkWarning(confirmation, contains: ["シークレットモードとプレゼンテーションモードが解除",
                                                   "学習データと入力履歴は残ります", "「適用」または「OK」"])
        let editor = try external(delegate)
        XCTAssertTrue(parent.attachedSheet === confirmation)
        try press("キャンセル", in: editor)
        XCTAssertTrue(parent.attachedSheet === confirmation)
        try dismiss("キャンセル", sheet: confirmation)
        XCTAssertEqual(element("適用", in: parent)?.isAccessibilityEnabled?(), false)
        try press("初期値に戻す", in: parent)
        try dismiss("初期値に戻す", sheet: XCTUnwrap(parent.attachedSheet))
        XCTAssertEqual(try Data(contentsOf: file), before)
        try press("OK", in: parent)
        XCTAssertTrue(parent.isVisible)
        XCTAssertEqual(try Data(contentsOf: file), before)
        try dismiss("閉じる", sheet: XCTUnwrap(parent.attachedSheet))
        try press("キャンセル", in: parent)
        XCTAssertNil(delegate.window)
        XCTAssertEqual(SettingsStore().number("suggestions_size"), 6)
    }

    private func checkDebugControls(_ delegate: SettingsDelegate) throws {
        let seed = SettingsStore()
        seed.set("settings_dialog_category", Category.general.rawValue)
        seed.set("verbose_level", 1)
        XCTAssertTrue(seed.save())
        let window = try normal(delegate)
        let label = "ログレベル（デバッグ）"
        #if TITIQ_DEBUG_SETTINGS
        func selected(in window: NSWindow) throws -> String? {
            let picker = try XCTUnwrap(element(label, in: window) as? NSObject)
            return picker.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String
        }
        func select(_ title: String) throws {
            let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                                  object: nil, queue: nil) { note in
                guard let menu = note.object as? NSMenu else { return }
                RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                    XCTAssertEqual(menu.items.map(\.title), ["0", "1", "2"])
                    let index = menu.indexOfItem(withTitle: title)
                    if index >= 0 { menu.performActionForItem(at: index) }
                    menu.cancelTracking()
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            try press(label, in: window)
        }
        XCTAssertEqual(try selected(in: window), "1")
        try select("2")
        try press("適用", in: window)
        XCTAssertEqual(SettingsStore().number("verbose_level"), 2)
        try select("0")
        try press("キャンセル", in: window)
        let reopened = try normal(delegate)
        XCTAssertEqual(try selected(in: reopened), "2")
        reopened.performClose(nil)
        #else
        XCTAssertNil(element(label, in: window))
        window.performClose(nil)
        #endif
        XCTAssertNil(delegate.window)
    }

    /// Shows the end of the page, where the later groups are.
    func scrollToBottom(_ view: NSView) {
        if let scroll = view as? NSScrollView, let document = scroll.documentView {
            document.scrollToVisible(NSRect(x: 0, y: document.isFlipped ? document.bounds.maxY - 2 : 0,
                                            width: 1, height: 2))
        } else { view.subviews.forEach(scrollToBottom) }
    }

    func settingsWindow(_ store: SettingsStore) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 624),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(store: store, window: window) { [weak window] in
            window?.close()
        }.environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        settle()
        return window
    }

    private func checkLearningLevels(_ delegate: SettingsDelegate) throws {
        let store = SettingsStore()
        store.set("use_history_suggest", true)
        XCTAssertTrue(store.save())
        let window = try normal(delegate)
        let historyLabel = "入力履歴から表示する"
        for (choice, level) in [("学習結果を使わず、新たに記録しない", 2),
                                ("これまでの学習結果だけを使う", 1), ("学習する", 0)] {
            try press("辞書と学習", in: window)
            try press(choice, in: window)
            try press("変換", in: window)
            XCTAssertEqual(element(historyLabel, in: window)?.isAccessibilityEnabled?(), level != 2)
            XCTAssertEqual(try checked(historyLabel, in: window), level != 2)
            try press("適用", in: window)
            let saved = SettingsStore()
            XCTAssertEqual(saved.number("history_learning_level"), level)
            XCTAssertTrue(saved.bool("use_history_suggest"))
        }
        try press("キャンセル", in: window)
    }

    private func checkDeletionWarning(_ confirmation: NSWindow, action: String) throws {
        let scope = [
            "clearHistory": ["読み込める入力履歴とユーザー辞書は残ります", "破損して読めない入力履歴"],
            "clearUnused": ["使用回数が0回", "最近の履歴も含まれます"],
            "clearPrediction": ["すべての入力履歴", "打ち間違いの訂正を学習した記録"]
        ]
        try checkWarning(confirmation, contains: try XCTUnwrap(scope[action]) +
                         ["すぐに削除", "キャンセルしても元に戻せません"])
    }

    private func checkActionFailures(_ file: URL) throws {
        let before = try Data(contentsOf: file)
        let client = FailingActionClient()
        let store = SettingsStore(client: client)
        let draft = !store.bool("incognito_mode")
        store.set("incognito_mode", draft)
        let window = settingsWindow(store)
        defer { window.close() }
        try press("辞書と学習", in: window)
        try press("ユーザー辞書を編集…", in: window)
        XCTAssertEqual(client.actions, ["dictionary_tool"])
        XCTAssertNil(window.attachedSheet)
        // The dictionary cost inspector is a developer's tool, not in the settings.
        XCTAssertNil(element("辞書コスト検索（読み取り専用）…", in: window))
        // Both kinds of history are cleared on 辞書と学習, next to each other.
        for failed in [
            FailedClear(label: "変換の学習データを削除…", action: "clearHistory", result: .noAnswer,
                        message: "変換サーバーが応答しません。設定を反映できませんでした。"),
            FailedClear(label: "未使用の入力履歴を削除…", action: "clearUnused", result: .noAnswer,
                        message: "変換サーバーが応答しません。未使用の入力履歴を削除できませんでした。"),
            FailedClear(label: "すべての入力履歴を削除…", action: "clearPrediction", result: .noAnswer,
                        message: "変換サーバーが応答しません。設定を反映できませんでした。"),
            FailedClear(label: "変換の学習データを削除…", action: "clearHistory", result: .failed,
                        message: "変換の学習データを削除できませんでした。"),
            FailedClear(label: "未使用の入力履歴を削除…", action: "clearUnused", result: .failed,
                        message: "未使用の入力履歴を削除できませんでした。"),
            FailedClear(label: "すべての入力履歴を削除…", action: "clearPrediction", result: .failed,
                        message: "入力履歴を削除できませんでした。")
        ] {
            let (label, action) = (failed.label, failed.action)
            client.result = failed.result
            let previous = client.actions
            try cancelWithKeys(label, in: window)
            XCTAssertEqual(client.actions, previous)
            try press(label, in: window)
            let confirmation = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(confirmation.defaultButtonCell?.title, "キャンセル")
            try checkDeletionWarning(confirmation, action: action)
            try dismiss("削除", sheet: confirmation)
            XCTAssertEqual(client.actions.last, action)
            let failure = try XCTUnwrap(window.attachedSheet, action)
            XCTAssertNotNil(element(failed.message, in: failure), action)
            let left = element("一部の学習が残っている可能性があります。もう一度お試しください。", in: failure)
            XCTAssertEqual(left != nil, failed.result == .failed, action)
            XCTAssertNil(element("再読み込み", in: failure))
            try dismiss("閉じる", sheet: failure)
            XCTAssertNil(store.error)
            XCTAssertTrue(store.dirty)
            XCTAssertEqual(store.bool("incognito_mode"), draft)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    private func checkConcurrentSources() throws {
        let external = SettingsStore()
        var draft = ExternalDictionaryDraft(store: external)
        draft.enabled = false
        draft.remove(draft.selection)
        XCTAssertTrue(draft.stage(in: external))
        let other = SettingsStore()
        other.set("external_dictionary_source_options", [["path": "/legacy.tsv", "display_name": "更新済"]])
        XCTAssertTrue(other.save())
        XCTAssertNotNil(external.saveExternalDictionary())
        XCTAssertTrue(SettingsStore().bool("enable_external_dictionary"))
        let savedName = SettingsStore().rows("external_dictionary_source_options").first?["display_name"] as? String
        XCTAssertEqual(savedName, "更新済")

        let disabled = SettingsStore()
        disabled.set("enable_external_dictionary", false)
        XCTAssertTrue(disabled.save())
        let enabling = SettingsStore()
        var enabledDraft = ExternalDictionaryDraft(store: enabling)
        enabledDraft.enabled = true
        XCTAssertTrue(enabledDraft.stage(in: enabling))
        let removing = SettingsStore()
        removing.set("external_dictionary_source_options", [[String: Any]]())
        XCTAssertTrue(removing.save())
        XCTAssertNotNil(enabling.saveExternalDictionary())
        XCTAssertFalse(SettingsStore().bool("enable_external_dictionary"))
        XCTAssertTrue(SettingsStore().rows("external_dictionary_source_options").isEmpty)
    }
}
