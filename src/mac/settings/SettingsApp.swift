// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

#if !MOZCOT_SETTINGS_TEST
@main
#endif
enum SettingsApplication {
    @MainActor static func main() {
        MKInitialize()
        let app = NSApplication.shared
        let delegate = SettingsDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class SettingsDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private(set) var window: NSWindow?
    private(set) var externalWindow: NSWindow?

    func applicationWillFinishLaunching(_ notification: Notification) {
        let bar = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "環境設定を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        bar.addItem(appItem)
        appItem.submenu = appMenu
        let edit = NSMenu(title: "編集")
        for (title, selector, key) in [("取り消す", "undo:", "z"), ("やり直す", "redo:", "Z"),
            ("カット", "cut:", "x"), ("コピー", "copy:", "c"), ("ペースト", "paste:", "v"), ("すべてを選択", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        let editItem = NSMenuItem()
        bar.addItem(editItem)
        editItem.submenu = edit
        appItem.submenu?.title = "Mozcot 環境設定"
        NSApp.mainMenu = bar
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Direct executable launches do not deliver the usual open-untitled event.
        let openedApplication = NSAppleEventManager.shared().currentAppleEvent?.eventID == kAEOpenApplication
        if openedApplication && window == nil && externalWindow == nil { showSettings() }
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        showSettings()
        return true
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        guard urls.contains(where: {
            $0.scheme == "mozcot-settings" && $0.host == "external-dictionary"
        }) else { return }
        if let externalWindow {
            present(externalWindow)
            return
        }
        let store = SettingsStore()
        let window = makeWindow("外部辞書の設定", size: NSSize(width: 800, height: 520))
        externalWindow = window
        window.contentView = NSHostingView(rootView: ExternalPage(store: store, close: { [weak window] in
            guard let window else { return }
            if let error = store.saveExternalDictionary() { self.showError(error, in: window) } else { window.close() }
        }).padding(20))
        present(window)
        if let error = store.error { showError(error, in: window) }
    }

    private func showError(_ message: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "閉じる")
        alert.beginSheetModal(for: window) { _ in window.close() }
    }

    private func showSettings() {
        if let window {
            present(window)
            return
        }
        let size = NSSize(width: 900, height: 624)
        let window = makeWindow("Mozcot 環境設定", size: size)
        self.window = window
        let settings = SettingsView(store: SettingsStore(), window: window, close: { [weak window] in
            window?.close()
        })
        window.contentView = NSHostingView(rootView: settings)
        window.setContentSize(size)
        window.contentMinSize = NSSize(width: 700, height: 400)
        present(window)
    }

    private func makeWindow(_ title: String, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    private func present(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        if closed === window { window = nil }
        if closed === externalWindow { externalWindow = nil }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }
}
