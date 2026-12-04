// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest

extension EditorPersistenceTest {
    @MainActor func checkEnglishMenuActions(_ file: URL) throws {
        let store = SettingsStore()
        store.set("auto_update_english_presets", false)
        store.set("english_input_exceptions", ["alpha", "bravo"].map { ["input": $0, "preferred": $0] })
        XCTAssertTrue(store.save(), store.error ?? "")
        let before = try Data(contentsOf: file)
        let harness = SettingsWindow(store: store)
        defer { harness.window.close() }

        openEnglishEditor(harness, store: store)
        let table = try XCTUnwrap(harness.controls(NSTableView.self).first)
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        harness.refresh()
        let menu = try contextMenu(table, at: 0, harness: harness)
        XCTAssertTrue(menu.items.contains { $0.title == "この行の上に追加" })
        XCTAssertTrue(menu.items.contains { $0.title == "この行の下に追加" })
        XCTAssertTrue(menu.items.contains { $0.title == "選択した2行を削除" })
        try withAlert("選択した2行を削除しますか？", pressing: "いいえ") { try harness.press("削除") }
        XCTAssertEqual(table.numberOfRows, 2)
        try withAlert("選択した2行を削除しますか？", pressing: "はい") {
            try choose("選択した2行を削除", in: contextMenu(table, at: 1, harness: harness), harness: harness)
        }
        XCTAssertEqual(table.numberOfRows, 0)
        try harness.press("キャンセル")
        XCTAssertEqual(try Data(contentsOf: file), before)
        openEnglishEditor(harness, store: store)
        try checkInsertedEnglishRows(harness)

        let inputs = ["alpha", "middle", "bravo", "example"]
        XCTAssertEqual(store.rows("english_input_exceptions").compactMap { $0["input"] as? String }, inputs)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.save(), store.error ?? "")
        store.reload()
        XCTAssertEqual(store.rows("english_input_exceptions").compactMap { $0["input"] as? String }, inputs)
        openEnglishEditor(harness, store: store)
        let catalog = store.client.recommendedEnglish()
        let count = catalog.filter { !inputs.contains($0["input"] as? String ?? "") }.count
        for expected in [count, 0] {
            try withAlert("推奨語彙を\(expected)件追加しました。", pressing: "OK") {
                try chooseMenu("推奨語彙", item: "推奨語彙を追加", in: harness)
            }
        }
        try harness.press("キャンセル")
        XCTAssertEqual(SettingsStore().rows("english_input_exceptions").compactMap { $0["input"] as? String },
                       inputs)
    }

    @MainActor private func openEnglishEditor(_ harness: SettingsWindow, store: SettingsStore) {
        harness.window
            .contentView = NSHostingView(rootView: EnglishPage(store: store).environment(\.accessibilityEnabled,
                                                                                         true))
        harness.window.orderBack(nil)
        harness.refresh()
    }

    @MainActor private func contextMenu(_ table: NSTableView, at row: Int,
                                        harness: SettingsWindow) throws -> NSMenu {
        let vertical = row < table.numberOfRows ? table.rect(ofRow: row).midY : table.rect(ofRow: row - 1).maxY + 6
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown,
                                                     location: table.convert(NSPoint(x: 30, y: vertical), to: nil),
                                                     modifierFlags: [],
                                                     timestamp: 0, windowNumber: harness.window.windowNumber,
                                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(table.menu(for: event))
        menu.update()
        return menu
    }

    @MainActor private func choose(_ title: String, in menu: NSMenu, harness: SettingsWindow) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title), "\(title) / \(menu.items.map(\.title))")
        menu.performActionForItem(at: menu.index(of: item))
        harness.refresh()
    }

    @MainActor private func withAlert(_ text: String, pressing title: String, perform: () throws -> Void) throws {
        var seen = false
        let deadline = Date(timeIntervalSinceNow: 4)
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let modal = NSApp.modalWindow else { return }
                guard let root = modal.contentView, let button = accessibilityControl(title, in: root) else {
                    if Date() >= deadline { XCTFail(text); NSApp.abortModal() }
                    return
                }
                XCTAssertTrue(containsEditorText(text, root), text)
                seen = true
                _ = button.accessibilityPerformPress?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        try perform()
        XCTAssertTrue(seen, text)
    }

    @MainActor private func checkInsertedEnglishRows(_ harness: SettingsWindow) throws {
        let newTable = try XCTUnwrap(harness.controls(NSTableView.self).first)
        let blank = try contextMenu(newTable, at: newTable.numberOfRows, harness: harness)
        XCTAssertEqual(blank.items.map(\.title), ["末尾に追加"])
        newTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        harness.refresh()
        try choose("この行の上に追加", in: contextMenu(newTable, at: 1, harness: harness), harness: harness)
        let edit = try XCTUnwrap(harness.window.firstResponder as? NSTextView)
        XCTAssertTrue(edit.isFieldEditor)
        XCTAssertEqual(edit.string, "example")
        edit.selectAll(nil)
        edit.insertText("middle", replacementRange: edit.selectedRange())
        edit.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        harness.refresh()
        XCTAssertEqual(newTable.numberOfRows, 3)
        try choose("この行の下に追加", in: contextMenu(newTable, at: 2, harness: harness), harness: harness)
        let second = try XCTUnwrap(harness.window.firstResponder as? NSTextView)
        XCTAssertTrue(second.isFieldEditor)
        XCTAssertEqual(second.string, "example")
        second.selectAll(nil)
        second.insertText("discardme", replacementRange: second.selectedRange())
        second.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        harness.refresh()
        try harness.press("決定")
    }
}
