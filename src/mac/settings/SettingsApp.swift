// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

@main
enum SettingsApplication {
    static func main() {
        MKInitialize()
        let app = NSApplication.shared
        let delegate = SettingsDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        delegate.showWindow()
        withExtendedLifetime(delegate) { app.run() }
    }
}

private final class SettingsDelegate: NSObject, NSApplicationDelegate {
    private lazy var store = SettingsStore()
    private var pendingExternalDictionary = false
    private var window: NSWindow?
    func application(_ sender: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme == "mozcot-settings" && $0.host == "external-dictionary" }) else { return }
        pendingExternalDictionary = true
        if let window { store.requestsExternalDictionary = true; pendingExternalDictionary = false; window.makeKeyAndOrderFront(nil) }
    }
    func showWindow() {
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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 624),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Mozcot 環境設定"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(store: store, close: { [weak window] in window?.close() }))
        window.setContentSize(NSSize(width: 900, height: 624))
        window.contentMinSize = NSSize(width: 700, height: 400)
        window.center()
        self.window = window
        if pendingExternalDictionary { store.requestsExternalDictionary = true; pendingExternalDictionary = false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        return true
    }
}
