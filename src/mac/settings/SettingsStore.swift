// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

final class SettingsStore: ObservableObject {
    @Published var requestsExternalDictionary = false
    let client = MKSettingsClient()
    @Published private(set) var values: [String: Any] = [:]
    @Published var error: String?
    private var baseline: [String: Any] = [:]
    private var resetPending = false
    @Published private(set) var loaded = false

    init() { reload() }

    func reload() {
        guard let current = client.load() else {
            loaded = false
            error = "設定サーバーから読み込めませんでした。"
            return
        }
        accept(current)
    }
    private func accept(_ current: [String: Any]) {
        baseline = current
        values = current
        resetPending = false
        loaded = true
        error = nil
    }
    func reset() {
        baseline = client.defaults()
        values = baseline
        resetPending = true
    }
    private var changes: [String: Any] {
        values.filter { key, value in
            guard let previous = baseline[key] as? NSObject else { return true }
            return !previous.isEqual(value)
        }
    }
    var dirty: Bool { resetPending || !changes.isEmpty }
    @discardableResult func save() -> Bool {
        guard loaded else { return false }
        guard dirty else { return true }
        var patch = changes
        if patch["use_auto_conversion"] != nil && bool("use_auto_conversion") { patch["direct_commit_key"] = 0 }
        if patch["use_direct_commit"] != nil && bool("use_direct_commit") { patch["auto_conversion_key"] = 0 }
        if let failure = client.save(patch, reset: resetPending) {
            error = failure
            return false
        }
        accept(client.values())
        return true
    }
    func set(_ key: String, _ value: Any) {
        values[key] = value
        if value as? Bool == true {
            switch key {
            case "use_live_conversion": values["use_auto_conversion"] = false
            case "use_direct_commit":
                values["use_auto_conversion"] = false
            case "use_auto_conversion":
                values["use_live_conversion"] = false
                values["use_direct_commit"] = false
            default: break
            }
        }
    }
    func bool(_ key: String) -> Bool { (values[key] as? NSNumber)?.boolValue ?? false }
    func number(_ key: String) -> Int { (values[key] as? NSNumber)?.intValue ?? 0 }
    func string(_ key: String) -> String { values[key] as? String ?? "" }
    func rows(_ key: String) -> [[String: Any]] { values[key] as? [[String: Any]] ?? [] }
    func table(_ key: String) -> String { decodeTable(string(key)) }
    func toggle(_ key: String, inverted: Bool = false) -> Binding<Bool> {
        Binding(get: { self.bool(key) != inverted }, set: { self.set(key, $0 != inverted) })
    }
    func integer(_ key: String) -> Binding<Int> {
        Binding(get: { self.number(key) }, set: { self.set(key, $0) })
    }
    func text(_ key: String) -> Binding<String> {
        Binding(get: { self.string(key) }, set: { self.set(key, $0) })
    }
    func zenzCondition(_ key: String) -> Binding<String> {
        Binding(get: { self.string(key) }, set: { text in
            // Match the existing 128 UTF-16 unit limit without splitting a surrogate pair.
            var units = text.utf16.prefix(128)
            if let last = units.last, UTF16.isLeadSurrogate(last) { units = units.dropLast() }
            self.set(key, String(decoding: units, as: UTF16.self))
        })
    }
    func action(_ name: String) {
        if !client.performAction(name) { error = "操作を完了できませんでした。" }
    }
}

func decodeTable(_ encoded: String) -> String {
    Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) } ?? ""
}
func encodeTable(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
