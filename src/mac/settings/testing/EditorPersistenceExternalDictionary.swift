// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import XCTest
import SettingsTestSession

extension EditorPersistenceTest {
    @MainActor func checkExternalDictionaryEdits(_ session: MKTestSession, file: URL) throws {
        let directory = file.deletingLastPathComponent()
        let paths = ["first.tsv", "second.tsv"].map { directory.appendingPathComponent($0) }
        for url in paths { try Data("a\tb\n".utf8).write(to: url) }
        let symlink = directory.appendingPathComponent("first-link.tsv")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: paths[0])

        let files = SourceFiles(paths: paths, symlink: symlink)
        for operation in SourceOperation.allCases {
            for decision in SourceDecision.allCases {
                try checkExternalDecision(decision, operation: operation, session: session,
                                          files: files, file: file)
            }
        }

        try checkExternalLinks(paths, directory: directory, symlink: symlink, session: session, file: file)

        try checkExternalCapacity(directory, paths: paths)

        let store = SettingsStore()
        try checkExternalWindowEdits(paths, store: store, file: file)
    }

    private struct SourceFiles {
        let paths: [URL]
        let symlink: URL
    }

    private enum SourceOperation: CaseIterable { case duplicate, editAndRestore, reregister, removeAll }
    private enum SourceDecision: CaseIterable { case cancelSheet, cancelParent, apply }

    @MainActor private func applySourceOperation(_ operation: SourceOperation, draft: inout ExternalDictionaryDraft,
                                                 store: SettingsStore, files: SourceFiles,
                                                 original: [[String: Any]]) -> [[String: Any]] {
        let originalIds = draft.files.map(\.id)
        var expected = original
        switch operation {
        case .duplicate:
            XCTAssertTrue(draft.add([files.paths[0], files.symlink]))
            XCTAssertEqual(draft.files.map(\.id), originalIds)
            draft.move(by: 1)
            XCTAssertEqual(draft.selected, 1)
            draft.move(by: -1)
            XCTAssertEqual(draft.files.map(\.id), originalIds)
        case .editAndRestore:
            var edited = draft.files[0].rule
            edited.cells[1] = "  仮  "
            edited.cells[2] = "1"
            draft.edit(edited)
            XCTAssertEqual(draft.files[0].name, "仮")
            XCTAssertTrue(draft.stage(in: store))
            draft = ExternalDictionaryDraft(store: store)
            edited = draft.files[0].rule
            edited.cells[1] = " "
            edited.cells[2] = "0"
            draft.edit(edited)
            expected[0]["name"] = ""
            expected[0]["mode"] = 0
            expected[0].removeValue(forKey: "unknownMode")
        case .reregister:
            draft.remove(draft.selection)
            XCTAssertEqual(draft.selected, 0)
            XCTAssertTrue(draft.add([files.paths[0]]))
            XCTAssertEqual(draft.files.map(\.path), [files.paths[1].path, files.paths[0].path])
            draft.move(by: 1)
            XCTAssertEqual(draft.selected, 1)
            expected[0] = ["path": files.paths[0].path]
        case .removeAll:
            draft.select(Set(originalIds))
            XCTAssertNil(draft.selected)
            draft.move(by: 1)
            XCTAssertEqual(draft.files.map(\.id), originalIds)
            draft.remove(draft.selection)
            XCTAssertFalse(draft.stage(in: store))
            draft.enabled = false
            expected = []
        }
        return expected
    }

    @MainActor private func checkExternalDecision(_ decision: SourceDecision, operation: SourceOperation,
                                                  session: MKTestSession, files: SourceFiles, file: URL) throws {
        let store = SettingsStore()
        store.set("enable_external_dictionary", true)
        store.set("external_dictionary_source_options", files.paths.map { ["path": $0.path] })
        XCTAssertTrue(store.save())
        XCTAssertTrue(session.markExternalSources())
        store.reload()
        let before = try Data(contentsOf: file)
        let original = try XCTUnwrap(MKExternalSourceState(before))
        var draft = ExternalDictionaryDraft(store: store)
        XCTAssertEqual(draft.selected, 0)
        let expected = applySourceOperation(operation, draft: &draft, store: store,
                                            files: files, original: original)

        XCTAssertEqual(try Data(contentsOf: file), before)
        if decision == .cancelSheet {
            // For the split edit, only the already-confirmed sheet remains staged.
            if operation == .editAndRestore {
                let current = ExternalDictionaryDraft(store: store)
                XCTAssertEqual(current.files.first?.name, "仮")
                XCTAssertEqual(current.files.first?.mode, 1)
            } else { XCTAssertFalse(store.dirty) }
            store.reload()
        } else {
            XCTAssertTrue(draft.stage(in: store))
            XCTAssertEqual(try Data(contentsOf: file), before)
            if decision == .apply { XCTAssertTrue(store.save(), store.error ?? "") } else { store.reload() }
        }
        let after = try Data(contentsOf: file)
        let state = try XCTUnwrap(MKExternalSourceState(after))
        XCTAssertTrue((state as NSArray).isEqual(to: decision == .apply ? expected : original))
        let reopened = ExternalDictionaryDraft(store: SettingsStore())
        XCTAssertEqual(reopened.enabled, decision != .apply || operation != .removeAll)
        XCTAssertEqual(reopened.files.map(\.path), state.compactMap { $0["path"] as? String })
        if decision != .apply || operation == .duplicate { XCTAssertEqual(after, before) }
        XCTAssertTrue(files.paths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor private func checkExternalLinks(_ paths: [URL], directory: URL, symlink: URL, session: MKTestSession,
                                               file: URL) throws {
        let hardLink = directory.appendingPathComponent("first-hardlink.tsv")
        try FileManager.default.linkItem(at: paths[0], to: hardLink)
        for apply in [false, true] {
            let store = SettingsStore()
            store.set("enable_external_dictionary", true)
            store.set("external_dictionary_source_options", paths.map { ["path": $0.path] })
            XCTAssertTrue(store.save())
            XCTAssertTrue(session.markExternalSources())
            store.reload()
            let before = try Data(contentsOf: file)
            let original = try XCTUnwrap(MKExternalSourceState(before))
            var draft = ExternalDictionaryDraft(store: store)
            draft.remove(draft.selection)
            XCTAssertTrue(draft.stage(in: store))
            draft = ExternalDictionaryDraft(store: store)
            XCTAssertTrue(draft.add([paths[0], symlink, hardLink, paths[0]]))
            let expectedPaths = [paths[1].path, paths[0].path, hardLink.path]
            XCTAssertEqual(draft.files.map(\.path), expectedPaths)
            XCTAssertTrue(draft.stage(in: store))
            XCTAssertEqual(try Data(contentsOf: file), before)
            if apply { XCTAssertTrue(store.save()) } else { store.reload() }
            let actual = try XCTUnwrap(MKExternalSourceState(Data(contentsOf: file)))
            let expected = [original[1], ["path": paths[0].path], ["path": hardLink.path]]
            XCTAssertTrue((actual as NSArray).isEqual(to: apply ? expected : original))
        }
    }

    @MainActor private func checkExternalCapacity(_ directory: URL, paths: [URL]) throws {
        let full = SettingsStore()
        let fillers = (1..<31).map { directory.appendingPathComponent("missing-\($0).tsv").path }
        full.set("external_dictionary_source_options", ([paths[0].path] + fillers).map { ["path": $0] })
        XCTAssertTrue(full.save())
        let extra = directory.appendingPathComponent("overflow.tsv")
        try Data().write(to: extra)
        var limit = ExternalDictionaryDraft(store: full)
        XCTAssertFalse(limit.add([directory, paths[0], paths[1], extra]))
        XCTAssertEqual(limit.files.count, 32)
        XCTAssertEqual(limit.files.last?.path, paths[1].path)
        XCTAssertEqual(limit.selected, 0)
        XCTAssertTrue(limit.add([paths[1]]))
        XCTAssertTrue(limit.stage(in: full))
        XCTAssertTrue(full.save())
        XCTAssertEqual(ExternalDictionaryDraft(store: SettingsStore()).files.map(\.path), limit.files.map(\.path))
    }

    @MainActor private func checkExternalWindowEdits(_ paths: [URL], store: SettingsStore, file: URL) throws {
        store.set("external_dictionary_source_options",
                  [["path": paths[0].path, "display_name": "  辞書名  "], ["path": paths[1].path]])
        XCTAssertTrue(store.save())
        let bytes = try Data(contentsOf: file)
        let window = SettingsWindow(store: store)
        defer { window.window.close() }
        func openExternalEditor() {
            window.window.contentView = NSHostingView(rootView: ExternalPage(store: store)
                .environment(\.accessibilityEnabled, true))
            window.refresh()
        }
        openExternalEditor()
        try window.press("下へ")
        try window.press("削除")
        try window.press("キャンセル")
        XCTAssertFalse(store.dirty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        openExternalEditor()
        try window.press("下へ")
        try window.press("削除")
        try window.press("決定")
        XCTAssertEqual(store.rows("external_dictionary_source_options").compactMap { $0["path"] as? String },
                       [paths[1].path])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        store.reload()
        try checkConcurrentSourceEdits(store, paths: paths, file: file)
    }

    private func checkConcurrentSourceEdits(_ store: SettingsStore, paths: [URL], file: URL) throws {
        let stale = SettingsStore()
        var draft = ExternalDictionaryDraft(store: store)
        var row = draft.files[0].rule
        row.cells[2] = "1"
        draft.edit(row)
        draft.move(by: 1)
        XCTAssertTrue(draft.stage(in: store))
        XCTAssertTrue(store.save())
        let applied = try Data(contentsOf: file)
        let reopened = ExternalDictionaryDraft(store: SettingsStore())
        XCTAssertEqual(reopened.files.map(\.path), [paths[1].path, paths[0].path])
        XCTAssertEqual(reopened.files.last?.name, "  辞書名  ")
        XCTAssertEqual(reopened.files.last?.mode, 1)
        XCTAssertNil(reopened.files.first?.fields["match_mode"])
        stale.set("suggestions_size", 8)
        XCTAssertFalse(stale.save())
        XCTAssertEqual(try Data(contentsOf: file), applied)
        stale.reload()
        XCTAssertEqual(ExternalDictionaryDraft(store: stale).files.map(\.path), reopened.files.map(\.path))
    }
}
