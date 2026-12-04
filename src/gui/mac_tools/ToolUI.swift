// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import ToolRuntime

@MainActor public func runTool<V: View>(_ title: String, size: CGSize, @ViewBuilder content: () -> V) {
    guard MKStartTool() else { return }
    let app = NSApplication.shared
    let delegate = WindowDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    let menu = NSMenu()
    let main = NSMenu(title: title)
    main.addItem(withTitle: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let appItem = NSMenuItem()
    menu.addItem(appItem); appItem.submenu = main
    let edit = NSMenu(title: "編集")
    for (name, action, key) in [("取り消す", "undo:", "z"), ("やり直す", "redo:", "Z"), ("カット", "cut:", "x"),
                                ("コピー", "copy:", "c"), ("ペースト", "paste:", "v"), ("すべてを選択", "selectAll:", "a")] {
        edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
    }
    let editItem = NSMenuItem()
    menu.addItem(editItem); editItem.submenu = edit
    let windowMenu = NSMenu(title: "ウインドウ")
    windowMenu.addItem(withTitle: "閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    let windowItem = NSMenuItem()
    menu.addItem(windowItem); windowItem.submenu = windowMenu
    app.mainMenu = menu
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: content())
    window.setContentSize(size)
    window.center()
    delegate.window = window
    app.finishLaunching()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    withExtendedLifetime(delegate) { app.run() }
}
private final class WindowDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        return true
    }
}

@MainActor public func siblingTool(_ name: String, urls: [URL] = [],
                                   completion: @escaping @MainActor @Sendable (Error?) -> Void) {
    let bundle = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(name + ".app")
    let config = NSWorkspace.OpenConfiguration()
    let callback: @Sendable (NSRunningApplication?, Error?) -> Void = { _, error in
        DispatchQueue.main.async { completion(error) }
    }
    if urls.isEmpty {
        NSWorkspace.shared.openApplication(at: bundle, configuration: config, completionHandler: callback)
    } else {
        NSWorkspace.shared.open(urls, withApplicationAt: bundle, configuration: config, completionHandler: callback)
    }
}
