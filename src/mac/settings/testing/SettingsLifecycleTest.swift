// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession
import SettingsBridge

private final class FailingActionClient: MKSettingsClient {
    var actions: [String] = []
    override func performAction(_ action: String) -> Bool {
        actions.append(action)
        return false
    }
}

@MainActor
private protocol AccessibleHost {
    func accessibleView() -> NSView
}

extension NSHostingView: AccessibleHost {
    fileprivate func accessibleView() -> NSView {
        NSHostingView<AnyView>(rootView: AnyView(rootView.environment(\.accessibilityEnabled, true)))
    }
}

@MainActor
final class SettingsLifecycleTest: XCTestCase {
    private let externalURL = URL(string: "mozcot-settings://external-dictionary")!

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
        try checkQtPersistence(delegate, file: file)
    }

    func settle() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.12)) }

    func element(_ title: String, in window: NSWindow) -> AnyObject? {
        func search(_ item: AnyObject) -> AnyObject? {
            if item.accessibilityLabel?() == title || item.accessibilityTitle?() == title || item.accessibilityIdentifier?() == title { return item }
            if item.accessibilityRole?() == .staticText,
               let text = (item as? NSObject)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String,
               text == title { return item }
            for child in item.accessibilityChildren?() ?? [] {
                if let match = search(child as AnyObject) { return match }
            }
            return nil
        }
        guard let root = window.contentView else { return nil }
        if let hit = search(root) { return hit }
        // A SwiftUI scroll area can expose a control by hit testing without listing it as an AX child.
        for y in stride(from: root.bounds.maxY - 8, through: 0, by: -12) {
            for x in stride(from: 8, to: root.bounds.maxX, by: 16) {
                let point = root.convert(NSPoint(x: x, y: y), to: nil)
                guard let hit = root.accessibilityHitTest(window.convertPoint(toScreen: point)) as AnyObject?,
                      hit.accessibilityLabel?() == title || hit.accessibilityTitle?() == title || hit.accessibilityIdentifier?() == title else { continue }
                return hit
            }
        }
        return nil
    }

    func press(_ title: String, in window: NSWindow) throws {
        let control = try XCTUnwrap(element(title, in: window), title)
        XCTAssertEqual(control.isAccessibilityEnabled?(), true, title)
        XCTAssertEqual(control.accessibilityPerformPress?(), true, title)
        settle()
    }

    func dismiss(_ title: String, sheet: NSWindow) throws {
        let parent = try XCTUnwrap(sheet.sheetParent)
        let control = try XCTUnwrap(element(title, in: sheet), title)
        XCTAssertEqual(control.isAccessibilityEnabled?(), true, title)
        _ = control.accessibilityPerformPress?()
        settle()
        XCTAssertFalse(parent.attachedSheet === sheet, title)
    }

    private func enableAccessibility(in window: NSWindow?) {
        if let host = window?.contentView as? AccessibleHost { window?.contentView = host.accessibleView() }
    }

    func external(_ delegate: SettingsDelegate) throws -> NSWindow {
        let fresh = delegate.externalWindow == nil
        delegate.application(NSApp, open: [externalURL])
        if fresh { enableAccessibility(in: delegate.externalWindow) }
        settle()
        return try XCTUnwrap(delegate.externalWindow)
    }

    func normal(_ delegate: SettingsDelegate) throws -> NSWindow {
        let fresh = delegate.window == nil
        XCTAssertTrue(delegate.applicationOpenUntitledFile(NSApp))
        if fresh { enableAccessibility(in: delegate.window) }
        settle()
        return try XCTUnwrap(delegate.window)
    }

    private func cancelWithKeys(_ label: String, in window: NSWindow) throws {
        for (characters, code) in [("\r", UInt16(36)), ("\u{1b}", UInt16(53))] {
            try press(label, in: window)
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(sheet.defaultButtonCell?.title, "キャンセル")
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code))
            NSApp.sendEvent(event)
            settle()
            XCTAssertNil(window.attachedSheet, label)
        }
    }

    private func checkStandaloneLaunch(_ delegate: SettingsDelegate, file: URL) throws {
        let before = try Data(contentsOf: file)
        delegate.application(NSApp, open: [URL(string: "mozcot-settings://unknown")!])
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
        XCTAssertNil(MKSettingsFileDifference(before, committed, ["enable_external_dictionary": true, "suggestions_size": 7]))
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
        try press("サジェスト", in: next)
        try press("キャンセル", in: next)
        XCTAssertEqual(try Data(contentsOf: file), applied)
        XCTAssertEqual(SettingsStore().number("settings_dialog_category"), Category.general.rawValue)
    }

    private func checkParentSheet(_ delegate: SettingsDelegate, file: URL) throws {
        let before = try Data(contentsOf: file)
        let parent = try normal(delegate)
        try press("辞書", in: parent)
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
        let editor = try external(delegate)
        XCTAssertTrue(parent.attachedSheet === confirmation)
        try press("キャンセル", in: editor)
        XCTAssertTrue(parent.attachedSheet === confirmation)
        try dismiss("キャンセル", sheet: confirmation)
        XCTAssertEqual(element("適用", in: parent)?.isAccessibilityEnabled?(), false)
        try press("初期値に戻す", in: parent)
        try dismiss("実行", sheet: XCTUnwrap(parent.attachedSheet))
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
        seed.set("settings_dialog_category", Category.other.rawValue)
        seed.set("verbose_level", 1)
        XCTAssertTrue(seed.save())
        let window = try normal(delegate)
        let label = "ログレベル（デバッグ）"
        #if MOZCOT_DEBUG_SETTINGS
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

    private func checkActionFailures(_ file: URL) throws {
        let before = try Data(contentsOf: file)
        let client = FailingActionClient()
        let store = SettingsStore(client: client)
        let draft = !store.bool("incognito_mode")
        store.set("incognito_mode", draft)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 624),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SettingsView(store: store, window: window) { [weak window] in
            window?.close()
        }.environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        settle()
        func scrollToBottom(_ view: NSView) {
            if let scroll = view as? NSScrollView, let document = scroll.documentView {
                document.scrollToVisible(NSRect(x: 0, y: document.isFlipped ? document.bounds.maxY - 2 : 0,
                                                width: 1, height: 2))
            } else { view.subviews.forEach(scrollToBottom) }
        }
        try press("辞書", in: window)
        try press("ユーザー辞書を編集…", in: window)
        XCTAssertEqual(client.actions, ["dictionary_tool"])
        XCTAssertNil(window.attachedSheet)
        for (label, action, message) in [
            ("学習履歴のクリア…", "clearHistory", "変換サーバーが応答しません。設定を反映できませんでした。"),
            ("辞書コスト検索（読み取り専用）…", "dictionary_cost_inspector", "辞書コスト検索を起動できませんでした。"),
            ("未使用の履歴を削除…", "clearUnused", "変換サーバーが応答しません。未使用の入力履歴を削除できませんでした。"),
            ("全入力履歴を削除…", "clearPrediction", "変換サーバーが応答しません。設定を反映できませんでした。"),
        ] {
            if action == "dictionary_cost_inspector" {
                scrollToBottom(try XCTUnwrap(window.contentView))
                settle()
            }
            if action == "clearUnused" { try press("サジェスト", in: window) }
            if action != "dictionary_cost_inspector" {
                let previous = client.actions
                try cancelWithKeys(label, in: window)
                XCTAssertEqual(client.actions, previous)
            }
            try press(label, in: window)
            if action != "dictionary_cost_inspector" {
                let confirmation = try XCTUnwrap(window.attachedSheet)
                XCTAssertEqual(confirmation.defaultButtonCell?.title, "キャンセル")
                try dismiss("実行", sheet: confirmation)
            }
            XCTAssertEqual(client.actions.last, action)
            let failure = try XCTUnwrap(window.attachedSheet, action)
            XCTAssertNotNil(element(message, in: failure), action)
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
        XCTAssertEqual(SettingsStore().rows("external_dictionary_source_options").first?["display_name"] as? String, "更新済")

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
