// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

final class SettingsStore: ObservableObject {
    @Published var requestsExternalDictionary = false
    let client: MKSettingsClient
    @Published private(set) var values: [String: Any] = [:]
    @Published var error: String?
    private var baseline: [String: Any] = [:]
    // Keyed by the current spelling while an edited system rule awaits Apply.
    var pendingEnglishPresetSources: [String: [String: Any]] = [:]
    private var resetPending = false
    @Published private(set) var loaded = false

    init(client: MKSettingsClient = MKSettingsClient()) {
        self.client = client
        reload()
    }

    func reload() {
        guard let current = client.load() else {
            loaded = false
            error = "設定サーバーから読み込めませんでした。"
            return
        }
        accept(current)
    }
    private func accept(_ current: [String: Any]) {
        pendingEnglishPresetSources.removeAll()
        baseline = current
        values = current
        resetPending = false
        loaded = true
        error = nil
    }
    func reset() {
        pendingEnglishPresetSources.removeAll()
        let personal = rows("user_roman_table_presets")
        baseline = client.defaults()
        values = baseline
        set("user_roman_table_presets", personal)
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
        let edits = changes
        if let failure = client.save(edits, reset: resetPending) {
            if client.lastSaveCommittedConfig, let startup = edits["startup"] {
                accept(client.values())
                set("startup", startup)
            }
            error = failure
            return false
        }
        accept(client.values())
        return true
    }
    func set(_ key: String, _ value: Any) {
        if key == "english_input_exceptions" { pendingEnglishPresetSources.removeAll() }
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
    func baselineRows(_ key: String) -> [[String: Any]] { baseline[key] as? [[String: Any]] ?? [] }
    func setSuppressedEnglishPresets(_ ids: Set<String>) {
        let key = "suppressed_english_preset_ids"
        let saved = (baseline[key] as? [String] ?? []).filter(ids.contains)
        set(key, saved + ids.subtracting(saved).sorted())
    }
    func table(_ key: String) -> String { decodeTable(string(key)) }
    var usesRomanInput: Bool { number("preedit_method") == 0 }
    func keymapTable(_ preset: Int) -> String {
        if preset == 0 && !string("custom_keymap_table").isEmpty { return table("custom_keymap_table") }
        return client.keymap(preset <= 0 ? 3 : preset)
    }
    func selectKeymap(_ preset: Int) {
        if preset == 0 && string("custom_keymap_table").isEmpty {
            let table = keymapTable(number("session_keymap"))
            guard !table.isEmpty else { error = "現在のキー設定を読み込めませんでした。"; return }
            set("custom_keymap_table", encodeTable(table))
        }
        set("session_keymap", preset)
    }
    func toggle(_ key: String, inverted: Bool = false) -> Binding<Bool> {
        Binding(get: { self.bool(key) != inverted }, set: { self.set(key, $0 != inverted) })
    }
    func integer(_ key: String) -> Binding<Int> {
        Binding(get: { self.number(key) }, set: { self.set(key, $0) })
    }
    func text(_ key: String) -> Binding<String> {
        Binding(get: { self.string(key) }, set: { self.set(key, $0) })
    }
    static let indicatorStylePrefix = "conversion_status_indicator_style."
    private lazy var indicatorPresets: [[String: NSObject]] = {
        let prefix = Self.indicatorStylePrefix
        let defaults = client.appearanceDefaults().filter { $0.key.hasPrefix(prefix) }
            .compactMapValues { $0 as? NSObject }
        let overrides = [[:], ["shape":1,"label":2,"height":14,"opacity_percent":90,
                               "shadow_size":0,"shadow_opacity_percent":0,"shadow_distance":0],
                         ["width":84,"height":27,"font_size":13]]
        return overrides.map { fields in
            var preset = defaults
            for (key, value) in fields { preset[prefix + key] = NSNumber(value: value) }
            return preset
        }
    }()
    var indicatorPreset: Int {
        get {
            if bool("indicator_preset_explicitly_custom") { return -1 }
            let style = values.filter { $0.key.hasPrefix(Self.indicatorStylePrefix) }
                .compactMapValues { $0 as? NSObject }
            return indicatorPresets.firstIndex(of: style) ?? -1
        }
        set {
            if indicatorPresets.indices.contains(newValue) {
                values.merge(indicatorPresets[newValue]) { _, presetValue in presetValue }
            }
            set("indicator_preset_explicitly_custom", newValue == -1)
        }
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

func decodeTableBytes(_ data: Data) -> String? {
    // Preserve the file signature and reject malformed UTF-8 on all supported macOS versions.
    let text = String(decoding: data, as: UTF8.self)
    return text.utf8.elementsEqual(data) ? text : nil
}

func decodeTable(_ encoded: String) -> String {
    Data(base64Encoded: encoded).flatMap(decodeTableBytes) ?? ""
}
func encodeTable(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
