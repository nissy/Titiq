// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import UniformTypeIdentifiers
import XCTest
import SettingsTestSession

final class FeedbackPageParityTest: XCTestCase {
    @MainActor func testFeedbackManagement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try XCTUnwrap(MKTestSession(directory: directory.path))
        defer { session.shutdown() }

        let store = SettingsStore()
        store.set("use_zenz_feedback_min_key_length", true)
        store.set("zenz_feedback_min_key_length", 7)
        store.set("use_zenz_auto_block_rejected_correction", true)
        store.set("zenz_auto_block_reject_threshold", 2)
        store.set("zenz_auto_block_minimum_reject_percentage", 60)
        XCTAssertTrue(store.save(), store.error ?? "")
        store.set("use_zenz_feedback_min_key_length", false)
        store.set("use_zenz_auto_block_rejected_correction", false)
        let settingsFile = directory.appendingPathComponent("config1.db")
        let before = try Data(contentsOf: settingsFile)
        let history = directory.appendingPathComponent("zenz_feedback.tsv")
        let source = directory.appendingPathComponent("input.tsv")
        let exported = directory.appendingPathComponent("export.tsv")
        let sample = try installSample(in: store, source: source)

        _ = NSApplication.shared
        let page = FeedbackWindow(store: store)
        defer { page.window.close() }
        page.openPage()
        page.window.orderBack(nil)
        page.refresh()
        let editor = try FeedbackTable(page: page)
        try editor.checkSearch()
        try editor.checkFileActions(source: source, exported: exported, history: history, sample: sample)
        try editor.checkConcurrentRecord(source: source, settingsFile: settingsFile, before: before)
    }

    @MainActor private func installSample(in store: SettingsStore, source: URL) throws -> Data {
        let sample = Data(([
            "v2\taccepted\tかな\tempty\t仮名\t",
            "v2\trejected\tみじかい\tjapanese_only\t短い\tspace_revert",
            "v2\trejected\tみじかい\tjapanese_only\t短い\tspace_revert",
            "v2\taccepted\tながいよみですよ\tmixed_japanese_ascii\t長い ABC\t",
            "v2\trejected\tながいよみですよ\tmixed_japanese_ascii\t長い ABC\tspace_revert",
            "v2\trejected\tながいよみですよ\tmixed_japanese_ascii\t長い ABC\tspace_revert",
            "v2\trejected\tまにゅある\tjapanese_only\t手動\tmanual_hard_reject"
        ].joined(separator: "\n") + "\n").utf8)
        try sample.write(to: source)
        XCTAssertTrue(store.client.feedbackAction("replace", row: [:], path: source.path))
        return sample
    }
}

@MainActor
private final class FeedbackWindow {
    let store: SettingsStore
    let window: NSWindow
    var chosenFile: URL?

    init(store: SettingsStore) {
        self.store = store
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }

    func refresh() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func controls<T: NSView>(_ type: T.Type) -> [T] {
        func descendants(_ view: NSView) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap(descendants)
        }
        return window.contentView.map(descendants) ?? []
    }

    func openPage() {
        let page = FeedbackPage(store: store) { [weak self] panel in
            if !(panel is NSOpenPanel) { XCTAssertEqual(panel.nameFieldStringValue, "zenz_feedback.tsv") }
            XCTAssertEqual(panel.allowedContentTypes, [.tabSeparatedText])
            if let filter = panel.accessoryView as? NSPopUpButton {
                filter.selectItem(at: 1)
                XCTAssertTrue(filter.sendAction(filter.action, to: filter.target))
                XCTAssertTrue(panel.allowedContentTypes.isEmpty)
            } else { XCTFail("ファイルの種類を選択できません") }
            return self?.chosenFile
        }
        window.contentView = NSHostingView(rootView: page.environment(\.accessibilityEnabled, true))
        refresh()
    }

    func nodes(_ item: AnyObject) -> [AnyObject] {
        [item] + (item.accessibilityChildren?() ?? []).flatMap { nodes($0 as AnyObject) }
    }

    func text(_ item: AnyObject) -> String? {
        guard item.accessibilityRole?() == .staticText else { return nil }
        return item.accessibilityValue?()
    }

    func enabled(_ label: String) throws -> Bool {
        let root = try XCTUnwrap(window.contentView)
        let button = try XCTUnwrap(nodes(root).first {
            $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == label
        }, label)
        return button.isAccessibilityEnabled?() == true
    }

    func summary() throws -> String {
        let texts = nodes(try XCTUnwrap(window.contentView)).compactMap(text)
        return try XCTUnwrap(texts.first { $0.hasPrefix("表示 ") })
    }

    // Answer the actual modal alerts by button title, including consecutive
    // confirmation and result alerts. File choices point at this profile.
    func press(_ label: String, answers: [String] = []) throws {
        var remaining = answers[...]
        let limit = Date(timeIntervalSinceNow: 5)
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow else { return }
                func buttons(_ view: NSView) -> [NSButton] {
                    if let button = view as? NSButton { return [button] }
                    return view.subviews.flatMap(buttons)
                }
                if let answer = remaining.first, let content = window.contentView,
                   let button = buttons(content).first(where: { $0.title == answer }) {
                    let titles = buttons(content).map(\.title)
                    let expectedDefault = titles.contains("追加") ? "追加" : titles.contains("キャンセル") ? "キャンセル" : "OK"
                    XCTAssertEqual(window.defaultButtonCell?.title, expectedDefault)
                    remaining.removeFirst()
                    if answer == "キャンセル", let escape = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                        NSApp.sendEvent(escape)
                    } else {
                        button.performClick(nil)
                    }
                } else if Date() > limit {
                    XCTFail("予期しないダイアログ: \(label), 残り \(remaining)")
                    NSApp.stopModal(withCode: .cancel)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let button = try XCTUnwrap(nodes(try XCTUnwrap(window.contentView)).first {
            $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == label
        }, label)
        XCTAssertEqual(button.isAccessibilityEnabled?(), true, label)
        XCTAssertEqual(button.accessibilityPerformPress?(), true, label)
        refresh()
        XCTAssertTrue(remaining.isEmpty, "\(label) / \(remaining)")
    }
}

@MainActor
private struct FeedbackTable {
    let page: FeedbackWindow
    let table: NSTableView
    let field: NSTextField

    init(page: FeedbackWindow) throws {
        self.page = page
        table = try XCTUnwrap(page.controls(NSTableView.self).first)
        field = try XCTUnwrap(page.controls(NSTextField.self).first { $0.isEditable })
    }

    func search(_ text: String) throws {
        XCTAssertTrue(page.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        if text.isEmpty {
            editor.deleteBackward(nil)
        } else {
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        page.refresh()
    }

    func select(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        page.refresh()
    }

    func cells(_ row: Int) throws -> [String] {
        try table.tableColumns.indices.map { column in
            let view = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true))
            return try XCTUnwrap(page.nodes(view).compactMap(page.text).first)
        }
    }

    func checkSearch() throws {
        XCTAssertEqual(try page.summary(), "表示 4 件 / 全 4 件 / 自動ブロック条件 最低拒否 2 回 / 60 % / 自動feedback 7文字以上")
        XCTAssertEqual(try cells(0), ["かな", "仮名", "empty", "1", "0", "0 %", "優先スコアあり", "対象外（記録のみ）"])
        XCTAssertEqual(try cells(1), ["ながいよみですよ", "長い ABC", "mixed_japanese_ascii", "1", "2", "66 %", "自動ブロック中", "有効"])
        XCTAssertEqual(try cells(2).suffix(3), ["-", "手動ブロック中", "手動ブロック有効"])
        XCTAssertEqual(try cells(3).suffix(3), ["100 %", "自動ブロック条件成立", "対象外（記録のみ）"])
        select(2)
        XCTAssertFalse(try page.enabled("ブロック済み"))
        XCTAssertTrue(try page.enabled("選択項目を削除"))
        try search("MIXED")
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(table.selectedRow, -1)
        select(0)
        try search("ABC")
        XCTAssertEqual(table.selectedRow, -1)
        XCTAssertFalse(try page.enabled("この補正をブロック"))
        try search("かな 仮名")
        XCTAssertEqual(table.numberOfRows, 0)
        XCTAssertTrue(try page.enabled("エクスポート…"))
        XCTAssertTrue(try page.enabled("すべて削除"))
        try search("仮")
        select(0)
    }

    func checkFileActions(source: URL, exported: URL, history: URL, sample: Data) throws {
        try page.press("インポート…")
        try page.press("エクスポート…")
        page.chosenFile = source
        try page.press("インポート…", answers: ["キャンセル"])
        XCTAssertEqual(try Data(contentsOf: history), sample)
        page.chosenFile = exported
        try page.press("エクスポート…", answers: ["OK"])
        XCTAssertEqual(try Data(contentsOf: exported), sample)
        XCTAssertEqual(table.selectedRow, 0)

        try Data("壊れた行\n".utf8).write(to: source)
        page.chosenFile = source
        try page.press("インポート…", answers: ["置き換え", "OK"])
        XCTAssertEqual(try Data(contentsOf: history), sample)
        XCTAssertEqual(table.selectedRow, 0)
        try page.press("この補正をブロック", answers: ["キャンセル"])
        XCTAssertEqual(try Data(contentsOf: history), sample)
        XCTAssertEqual(table.selectedRow, 0)
        try page.press("この補正をブロック", answers: ["ブロック", "OK"])
        XCTAssertEqual(table.selectedRow, -1)
        XCTAssertEqual(try cells(0).suffix(3), ["-", "手動ブロック中", "手動ブロック有効"])
        select(0)
        let blocked = try Data(contentsOf: history)
        try page.press("選択項目を削除", answers: ["キャンセル"])
        XCTAssertEqual(try Data(contentsOf: history), blocked)
        XCTAssertEqual(table.selectedRow, 0)
        try page.press("選択項目を削除", answers: ["削除"])
        XCTAssertEqual(table.numberOfRows, 0)
        XCTAssertTrue(try page.enabled("すべて削除"))
        let deleted = try Data(contentsOf: history)
        try page.press("すべて削除", answers: ["キャンセル"])
        XCTAssertEqual(try Data(contentsOf: history), deleted)
        try page.press("すべて削除", answers: ["すべて削除"])
        XCTAssertFalse(try page.enabled("すべて削除"))
        XCTAssertFalse(try page.enabled("エクスポート…"))
        page.chosenFile = exported
        try page.press("インポート…", answers: ["置き換え", "OK"])
        XCTAssertEqual(try Data(contentsOf: history), sample)
        select(0)
        try page.press("インポート…", answers: ["追加", "OK"])
        XCTAssertEqual(try Data(contentsOf: history), sample + sample)
        XCTAssertEqual(table.selectedRow, -1)
        XCTAssertEqual(try cells(0)[3], "2")
    }

    func checkConcurrentRecord(source: URL, settingsFile: URL, before: Data) throws {
        // A conversion in another session can add a record while this sheet is open.
        try Data("v2\taccepted\t別\tempty\tStraße は\u{3099}\t\n".utf8).write(to: source)
        XCTAssertTrue(page.store.client.feedbackAction("append", row: [:], path: source.path))
        for (query, count) in [("STRASSE", 0), ("STRAẞE", 1), ("ば", 0), ("は\u{3099}", 1)] {
            try search(query)
            XCTAssertEqual(table.numberOfRows, count, query)
        }
        XCTAssertEqual(try Data(contentsOf: settingsFile), before)
        XCTAssertTrue(page.store.save(), page.store.error ?? "")
        page.openPage()
        XCTAssertEqual(try page.summary(), "表示 5 件 / 全 5 件 / 自動ブロック OFF / 読み文字数制限 OFF")
        let reopened = try XCTUnwrap(page.controls(NSTableView.self).first)
        XCTAssertEqual(reopened.numberOfRows, 5)
    }
}
