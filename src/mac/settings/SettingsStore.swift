// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

final class SettingsStore: ObservableObject {
    @Published var pendingIndicatorPreset: Int?
    let client: MKSettingsClient
    @Published private(set) var values: [String: Any] = [:]
    @Published var error: String?
    private var baseline: [String: Any] = [:]
    // Original fields of edited rules, keyed by their current spelling until Apply.
    var pendingEnglishRuleSources: [String: [String: Any]] = [:]
    // Current spelling to applied spelling. New or imported rules have no source row.
    var englishRuleSourceInputs: [String: String]? {
        didSet {
            englishRuleMetadataChanged = !resetPending &&
                (englishRuleSourceInputs.map { client.englishRuleMetadataChanged(sources: $0) } ?? false)
        }
    }
    private var pendingExternalUnknownFields: [Data]?
    private var externalMetadataChanged = false

    private var englishRuleMetadataChanged = false
    private static let deferredTimeoutKey = "zenz_deferred_presentation_timeout_msec"
    // A typed value below 50 can equal the raw legacy value, whose display on load is 50.
    private var enteredShortTimeout: Int?
    private var appliedStartup = false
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
        pendingIndicatorPreset = nil
        accept(current)
    }
    private func clearStagedEditorState() {
        enteredShortTimeout = nil
        pendingEnglishRuleSources.removeAll()
        englishRuleSourceInputs = nil
        pendingExternalUnknownFields = nil
        externalMetadataChanged = false
    }
    private func accept(_ current: [String: Any]) {
        clearStagedEditorState()
        baseline = current
        values = current
        markLoginItemApplied()
        resetPending = false
        loaded = true
        error = nil
    }
    func reset() {
        pendingIndicatorPreset = nil
        clearStagedEditorState()
        let personal = rows("user_roman_table_presets")
        baseline = client.defaults()
        values = baseline
        set("user_roman_table_presets", personal)
        resetPending = true
    }
    private var changes: [String: Any] {
        values.filter { key, value in
            if key == "external_dictionary_source_options" && externalMetadataChanged { return true }
            if key == "english_input_exceptions" && englishRuleMetadataChanged { return true }
            guard let previous = baseline[key] as? NSObject else { return true }
            return !previous.isEqual(value)
        }
    }
    var dirty: Bool { resetPending || !changes.isEmpty }
    private var preparedChanges: [String: Any] {
        var edits = changes
        if let enteredShortTimeout { edits[Self.deferredTimeoutKey] = enteredShortTimeout }
        return edits
    }
    func projectedConfig() -> Data? {
        client.projectedConfig(preparedChanges, reset: resetPending, englishRuleSources: englishRuleSourceInputs,
                               externalSourceUnknownFields: pendingExternalUnknownFields)
    }
    @discardableResult func save() -> Bool {
        guard loaded else { return false }
        guard dirty else {
            pendingExternalUnknownFields = nil
            return true
        }
        var edits = preparedChanges
        edits.removeValue(forKey: "startup")
        if let failure = client.save(edits, reset: resetPending, englishRuleSources: englishRuleSourceInputs,
                                     externalSourceUnknownFields: pendingExternalUnknownFields) {
            error = failure
            return false
        }
        let requested = bool("startup")
        guard updateLoginItem() else {
            accept(client.values())
            set("startup", requested)
            error = "設定を保存しましたが、ログイン項目を変更できませんでした。"
            return false
        }
        accept(client.values())
        return true
    }
    func markLoginItemApplied() { appliedStartup = bool("startup") }
    func updateLoginItem() -> Bool { updateLoginItem(initial: appliedStartup) }

    func updateLoginItem(initial: Bool) -> Bool {
        let requested = bool("startup")
        let actual = client.isLoginItemEnabled()
        if requested == initial {
            if requested != actual { set("startup", actual) }
            return true
        }
        return requested == actual || client.setLoginItemEnabled(requested)
    }
    // The dictionary tool edits an independent copy while the main settings window may be open.
    func saveExternalDictionary() -> String? {
        let edits = changes.filter { key, _ in
            key == "enable_external_dictionary" || key == "external_dictionary_source_options"
        }
        guard !edits.isEmpty else { return nil }
        let latest = MKSettingsClient()
        guard latest.load() != nil else { return "現在の設定を再取得できませんでした。" }
        if edits["external_dictionary_source_options"] != nil && !client.hasSameExternalSources(as: latest) {
            return "編集中に外部辞書の設定が更新されました。もう一度開いて設定してください。"
        }
        return latest.save(edits, reset: false, englishRuleSources: nil,
                           externalSourceUnknownFields: pendingExternalUnknownFields)
    }
    func set(_ key: String, _ value: Any) {
        if key == "external_dictionary_source_options" {
            pendingExternalUnknownFields = nil
            externalMetadataChanged = false
        }
        if key == Self.deferredTimeoutKey { enteredShortTimeout = nil }
        if key == "english_input_exceptions" {
            pendingEnglishRuleSources.removeAll()
            englishRuleSourceInputs = nil
        }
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
    func baselineNumber(_ key: String) -> Int { (baseline[key] as? NSNumber)?.intValue ?? 0 }
    func baselineString(_ key: String) -> String { baseline[key] as? String ?? "" }
    func externalUnknownFields() -> [Data] {
        pendingExternalUnknownFields ?? (resetPending ? [] : client.externalSourceUnknownFields())
    }

    func stageExternalSources(_ rows: [[String: Any]], unknownFields: [Data]) {
        pendingExternalUnknownFields = unknownFields
        externalMetadataChanged = !resetPending && unknownFields != client.externalSourceUnknownFields()
        values["external_dictionary_source_options"] = rows
    }

    func setSuppressedEnglishPresets(_ ids: Set<String>) {
        let key = "suppressed_english_preset_ids"
        let saved = (baseline[key] as? [String] ?? []).filter(ids.contains)
        set(key, saved + ids.subtracting(saved).sorted())
    }
    func table(_ key: String) -> String { decodeTable(string(key)) }
    var usesRomanInput: Bool { number("preedit_method") == 0 }
    func keymapData() -> Data {
        let preset = number("session_keymap")
        if preset == 0 { return Data(base64Encoded: string("custom_keymap_table")) ?? Data() }
        return Data(client.keymap(preset < 0 ? 3 : preset).utf8)
    }
    func selectKeymap(_ preset: Int) { set("session_keymap", preset) }
    func toggle(_ key: String, inverted: Bool = false) -> Binding<Bool> {
        Binding(get: { self.bool(key) != inverted }, set: { self.set(key, $0 != inverted) })
    }
    func integer(_ key: String) -> Binding<Int> {
        Binding(get: { self.number(key) }, set: { self.set(key, $0) })
    }
    func boundedInteger(_ key: String, in range: ClosedRange<Int>) -> Binding<Int> {
        let saved = baselineNumber(key)
        // The Qt suggestions spin box converts its uint32 to int before applying its limits.
        let loaded = key == "suggestions_size" ? Int(Int32(truncatingIfNeeded: saved)) : saved
        let displayed = min(range.upperBound, max(range.lowerBound, loaded))
        return Binding(get: {
            let value = self.number(key)
            return value == saved ? displayed : value
        }, set: { value in
            self.set(key, value == displayed ? saved : value)
        })
    }
    var deferredTimeout: Binding<Int> {
        let key = Self.deferredTimeoutKey
        let valid = boundedInteger(key, in: 50...3000)
        return Binding(get: { self.enteredShortTimeout ?? valid.wrappedValue }, set: { value in
            if value < 50 {
                self.enteredShortTimeout = value
                self.values[key] = value
            } else {
                valid.wrappedValue = value
            }
        })
    }
    func text(_ key: String) -> Binding<String> {
        Binding(get: { self.string(key) }, set: { self.set(key, $0) })
    }
    static let indicatorStylePrefix = "conversion_status_indicator_style."
    private lazy var indicatorPresets: [[String: NSObject]] = {
        let prefix = Self.indicatorStylePrefix
        let defaults = client.appearanceDefaults().filter { $0.key.hasPrefix(prefix) }
            .compactMapValues { $0 as? NSObject }
        let overrides = [[:], ["shape": 1, "label": 2, "height": 14, "opacity_percent": 90,
                               "shadow_size": 0, "shadow_opacity_percent": 0, "shadow_distance": 0],
                         ["width": 84, "height": 27, "font_size": 13]]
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
        Binding(get: { conditionPrefix(self.string(key)) }, set: { text in
            let saved = self.baselineString(key)
            let edited = conditionPrefix(text)
            self.set(key, edited.utf8.elementsEqual(conditionPrefix(saved).utf8) ? saved : edited)
        })
    }
    func action(_ name: String) -> String? {
        guard !client.performAction(name) else { return nil }
        switch name {
        case "dictionary_cost_inspector": return "辞書コスト検索を起動できませんでした。"
        case "clearHistory", "clearPrediction": return "変換サーバーが応答しません。設定を反映できませんでした。"
        case "clearUnused": return "変換サーバーが応答しません。未使用の入力履歴を削除できませんでした。"
        default: return nil
        }
    }
}

func conditionPrefix(_ text: String, limit: Int = 128) -> String {
    var units = text.utf16.prefix(limit)
    if let last = units.last, UTF16.isLeadSurrogate(last) { units = units.dropLast() }
    return String(decoding: units, as: UTF16.self)
}

// Keep a leading BOM in the displayed text and replace malformed sequences with U+FFFD.
func tableText(repairingUTF8 data: Data) -> String {
    String(unsafeUninitializedCapacity: data.count) { data.copyBytes(to: $0) }
}

func decodeTableBytes(_ data: Data) -> String? {
    let text = tableText(repairingUTF8: data)
    return text.utf8.elementsEqual(data) ? text : nil
}

func decodeTable(_ encoded: String) -> String {
    Data(base64Encoded: encoded).flatMap(decodeTableBytes) ?? ""
}
func encodeTable(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
