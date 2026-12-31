// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

@MainActor
private protocol AccessibleHost {
    func accessibleView() -> NSView
}

extension NSHostingView: AccessibleHost {
    fileprivate func accessibleView() -> NSView {
        NSHostingView<AnyView>(rootView: AnyView(rootView.environment(\.accessibilityEnabled, true)))
    }
}

extension SettingsLifecycleTest {
    func settle() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.12)) }

    /// Finds a control by its title. A scrolling page shows only part of itself, so when the control
    /// is not on screen this scrolls through the page from the top until it is.
    func element(_ title: String, in window: NSWindow) -> AnyObject? {
        if let hit = visibleElement(title, in: window) { return hit }
        guard let root = window.contentView else { return nil }
        for scroll in scrollViews(in: root) {
            guard let document = scroll.documentView else { continue }
            let visible = scroll.contentView.bounds.height
            let step = max(visible - 40, 40)
            let range = max(document.bounds.height - visible, 0)
            var offset: CGFloat = 0
            while true {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? offset : range - offset))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle()
                if let hit = visibleElement(title, in: window) { return hit }
                if offset >= range { break }
                offset = min(offset + step, range)
            }
        }
        return nil
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView { return [scroll] }
        return view.subviews.flatMap(scrollViews)
    }

    private func visibleElement(_ title: String, in window: NSWindow) -> AnyObject? {
        func matches(_ item: AnyObject) -> Bool {
            item.accessibilityLabel?() == title || item.accessibilityTitle?() == title ||
                item.accessibilityIdentifier?() == title
        }
        func search(_ item: AnyObject) -> AnyObject? {
            if matches(item) { return item }
            if item.accessibilityRole?() == .staticText,
               let value = (item as? NSObject)?.perform(NSSelectorFromString("accessibilityValue")),
               value.takeUnretainedValue() as? String == title { return item }
            for child in item.accessibilityChildren?() ?? [] {
                if let match = search(child as AnyObject) { return match }
            }
            return nil
        }
        guard let root = window.contentView else { return nil }
        if let hit = search(root) { return hit }
        // A SwiftUI scroll area can expose a control by hit testing without listing it as an AX child.
        for vertical in stride(from: root.bounds.maxY - 8, through: 0, by: -12) {
            for horizontal in stride(from: 8, to: root.bounds.maxX, by: 16) {
                let point = root.convert(NSPoint(x: horizontal, y: vertical), to: nil)
                guard let hit = root.accessibilityHitTest(window.convertPoint(toScreen: point)) as AnyObject?,
                      matches(hit) else { continue }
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
        let externalURL = URL(string: "titiq-settings://external-dictionary")!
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

    func checked(_ label: String, in window: NSWindow) throws -> Bool {
        let control = try XCTUnwrap(element(label, in: window) as? NSObject)
        let value = control.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue()
        return try XCTUnwrap(value as? NSNumber).boolValue
    }

    func checkWarning(_ sheet: NSWindow, contains fragments: [String]) throws {
        func labels(_ view: NSView) -> [String] {
            if let field = view as? NSTextField { return [field.stringValue] }
            return view.subviews.flatMap(labels)
        }
        let message = labels(try XCTUnwrap(sheet.contentView)).joined(separator: "\n")
        for fragment in fragments { XCTAssertTrue(message.contains(fragment), "\(fragment): \(message)") }
    }

    func cancelWithKeys(_ label: String, in window: NSWindow) throws {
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
}
