// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import XCTest
import SettingsBridge

private final class UnreadableClient: MKSettingsClient {
    override func load() -> [String: Any]? { nil }
}

/// What 決定 does in the window of the external dictionaries.
///
/// | 決定                                      | after 閉じる of the error | 決定 again     | キャンセル    |
/// |-------------------------------------------|---------------------------|----------------|---------------|
/// | the settings cannot be written            | the edits are still there | saves          | saves nothing |
/// | its list and the saved one were changed   | the edits are still there | the same error | saves nothing |
/// | only its check box and the saved list were| saves, no error           | —              | —             |
/// | the settings were not read (when opened)  | closes                    | —              | —             |
extension SettingsLifecycleTest {
    private static let use = "外部辞書を使用する"
    private static let sources = "external_dictionary_source_options"

    func checkFailedExternalSave(_ delegate: SettingsDelegate, file: URL) throws {
        try checkUnwritableSettings(delegate, file: file)
        try checkSourcesChangedMeanwhile(delegate, file: file)

        delegate.openStore = { SettingsStore(client: UnreadableClient()) }
        defer { delegate.openStore = { SettingsStore() } }
        let unread = try external(delegate)
        try dismiss("閉じる", sheet: XCTUnwrap(unread.attachedSheet))
        XCTAssertNil(delegate.externalWindow)
    }

    private func checkUnwritableSettings(_ delegate: SettingsDelegate, file: URL) throws {
        let directory = file.deletingLastPathComponent().path
        func allowWriting(_ allowed: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o700 : 0o500], ofItemAtPath: directory)
        }
        defer { try? allowWriting(true) }
        for retry in [true, false] {
            let window = try opened(delegate)
            try press(Self.use, in: window)
            try press("下へ", in: window)
            let saved = try Data(contentsOf: file)
            try allowWriting(false)
            _ = try refuse(window, delegate)
            XCTAssertEqual(try Data(contentsOf: file), saved)
            try allowWriting(true)
            try press(retry ? "決定" : "キャンセル", in: window)
            XCTAssertNil(delegate.externalWindow)
            XCTAssertEqual(SettingsStore().bool("enable_external_dictionary"), retry)
            XCTAssertEqual(paths(), retry ? ["/b.tsv", "/a.tsv"] : ["/a.tsv", "/b.tsv"])
            if !retry { XCTAssertEqual(try Data(contentsOf: file), saved) }
        }
    }

    private func checkSourcesChangedMeanwhile(_ delegate: SettingsDelegate, file: URL) throws {
        for editsList in [true, false] {
            let window = try opened(delegate)
            try press(editsList ? "下へ" : Self.use, in: window)
            let other = SettingsStore()
            other.set(Self.sources, [["path": "/other.tsv"]])
            XCTAssertTrue(other.save())
            let changed = try Data(contentsOf: file)
            if editsList {
                for _ in 0..<2 {
                    XCTAssertTrue(try refuse(window, delegate).contains("キャンセルで閉じてから、もう一度開いて"))
                    // The row moved down is still the second.
                    XCTAssertEqual(element("下へ", in: window)?.isAccessibilityEnabled?(), false)
                }
                try press("キャンセル", in: window)
                XCTAssertEqual(try Data(contentsOf: file), changed)
            } else {
                try press("決定", in: window)
                XCTAssertTrue(SettingsStore().bool("enable_external_dictionary"))
            }
            XCTAssertNil(delegate.externalWindow)
            XCTAssertEqual(paths(), ["/other.tsv"])
        }
    }

    private func paths() -> [String] { SettingsStore().rows(Self.sources).compactMap { $0["path"] as? String } }

    /// The window on two dictionaries that are not used, the first selected.
    private func opened(_ delegate: SettingsDelegate) throws -> NSWindow {
        let store = SettingsStore()
        store.set("enable_external_dictionary", false)
        store.set(Self.sources, [["path": "/a.tsv"], ["path": "/b.tsv"]])
        XCTAssertTrue(store.save(), store.error ?? "")
        return try external(delegate)
    }

    /// 決定 shows an error, and closing it leaves the window. Returns the error.
    private func refuse(_ window: NSWindow, _ delegate: SettingsDelegate) throws -> String {
        func texts(_ view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
        }
        try press("決定", in: window)
        let alert = try XCTUnwrap(window.attachedSheet)
        let message = texts(try XCTUnwrap(alert.contentView)).joined(separator: "\n")
        try dismiss("閉じる", sheet: alert)
        XCTAssertTrue(delegate.externalWindow === window)
        XCTAssertTrue(window.isVisible)
        return message
    }
}
