// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

@MainActor
final class DialogControls {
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
        let names = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityIdentifier"]
        return names.compactMap { name in
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector),
                  let value = object.perform(selector)?.takeUnretainedValue() else { return nil }
            return (value as? NSAttributedString)?.string ?? value as? String
        }
    }
    func items(in root: AnyObject) -> [AnyObject] {
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: AnyObject) -> [AnyObject] {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return [] }
            let children = node.accessibilityChildren?() ?? []
            let accessible = children.flatMap { visit($0 as AnyObject) }
            let subviews = (node as? NSView)?.subviews.flatMap(visit) ?? []
            return [node] + accessible + subviews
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
            for vertical in stride(from: root.bounds.maxY - 8, through: 0, by: -12) {
                for horizontal in stride(from: 8, to: root.bounds.maxX, by: 16) {
                    let local = root.convert(NSPoint(x: horizontal, y: vertical), to: nil)
                    let point = active.convertPoint(toScreen: local)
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
                for vertical in stride(from: CGFloat(0), through: end + 150, by: 150) {
                    clip.scroll(to: NSPoint(x: 0, y: min(vertical, end)))
                    scroll.reflectScrolledClipView(clip)
                    settle(0.03)
                    if let found = find() { return found }
                }
            }
        }
        return try XCTUnwrap(find(), "\(title), available controls \(controlNames())")
    }
    private func controlNames() -> [String] {
        guard let root = active.contentView else { return [] }
        return items(in: root).compactMap { node in
            guard let role = node.accessibilityRole?(),
                  [NSAccessibility.Role.button, .menuButton, .popUpButton].contains(role) else { return nil }
            return "\(role.rawValue) \(Self.strings(node))"
        }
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
        try XCTUnwrap(views(NSSegmentedControl.self).first {
            $0.segmentCount > 0 && $0.label(forSegment: $0.segmentCount - 1) == last
        }, last)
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
            guard next < replies.count else { return }
            let dialog = NSApp.modalWindow ?? self.window.attachedSheet.map { _ in self.active }
            guard let root = dialog?.contentView else { return }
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
