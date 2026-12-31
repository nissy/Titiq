// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

/// What the text fields of a window share: see `InputField`.
class InputOwner: ObservableObject {
    /// A field shows text that its value is not.
    @Published var hasUnfinishedInput = false
    /// Changes when edits are dropped: by loading or resetting.
    fileprivate(set) var generation = 0
}

final class SettingsStore: InputOwner {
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
    private var partialSaveError: String?
    private var resetPending = false
    @Published private(set) var loaded = false

    init(client: MKSettingsClient = MKSettingsClient()) {
        self.client = client
        super.init()
        reload()
    }

    func reload() {
        guard let current = client.load() else {
            loaded = false
            error = "設定サーバーから読み込めませんでした。"
            return
        }
        accept(current)
        generation += 1
    }
    private func clearStagedEditorState() {
        pendingEnglishRuleSources.removeAll()
        englishRuleSourceInputs = nil
        pendingExternalUnknownFields = nil
        externalMetadataChanged = false
    }
    private func accept(_ current: [String: Any]) {
        clearStagedEditorState()
        baseline = current
        values = current
        resetPending = false
        loaded = true
        error = nil
    }
    func reset() {
        clearStagedEditorState()
        let personal = rows("user_roman_table_presets")
        baseline = client.defaults()
        values = baseline
        set("user_roman_table_presets", personal)
        resetPending = true
        generation += 1
    }
    private var changes: [String: Any] {
        values.filter { key, value in
            if key == "external_dictionary_source_options" && externalMetadataChanged { return true }
            if key == "english_input_exceptions" && englishRuleMetadataChanged { return true }
            guard let previous = baseline[key] as? NSObject else { return true }
            return !previous.isEqual(value)
        }
    }
    /// The login item is the system's, not a config field: updateLoginItem
    /// alone writes it.
    private static func isConfigKey(_ key: String) -> Bool { key != "startup" }
    private var configChanges: [String: Any] { changes.filter { Self.isConfigKey($0.key) } }
    var dirty: Bool { resetPending || !changes.isEmpty }
    func projectedConfig() -> Data? {
        client.projectedConfig(configChanges, reset: resetPending, englishRuleSources: englishRuleSourceInputs,
                               externalSourceUnknownFields: pendingExternalUnknownFields)
    }
    @discardableResult func save() -> Bool {
        guard loaded else { return false }
        if let problem = profileProblem(string(Self.profileKey)) {
            error = problem
            return false
        }
        guard dirty else {
            pendingExternalUnknownFields = nil
            return true
        }
        if let failure = client.save(configChanges, reset: resetPending, englishRuleSources: englishRuleSourceInputs,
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
    /// Saves |keys| now as they are shown, and only them: every other edit
    /// stays as it is, to be saved or dropped with the rest. While a reset
    /// waits, the saved values stay edits against the defaults, so applying
    /// the reset keeps them.
    @discardableResult func save(only keys: Set<String>) -> Bool {
        guard loaded else { return false }
        if keys.contains(Self.profileKey), let problem = profileProblem(string(Self.profileKey)) {
            error = problem
            return false
        }
        let saved = client.values()
        let edits = values.filter { key, value in
            keys.contains(key) && Self.isConfigKey(key) && !(saved[key] as? NSObject ?? NSNull()).isEqual(value)
        }
        guard !edits.isEmpty else { return true }
        if let failure = client.save(edits, reset: false, englishRuleSources: nil,
                                     externalSourceUnknownFields: nil) {
            error = failure
            partialSaveError = failure
            return false
        }
        // Only an error of an earlier such save is over.
        if let shown = partialSaveError, error == shown { error = nil }
        partialSaveError = nil
        let committed = client.values()
        guard !resetPending else { return true }
        // The saved keys, and what saving them changed with them, as the
        // server keeps them; what has an edit keeps it.
        var current = values
        for key in Set(baseline.keys).union(committed.keys) {
            let unedited = (baseline[key] as? NSObject ?? NSNull()).isEqual(values[key] ?? NSNull())
            guard keys.contains(key) || unedited else { continue }
            baseline[key] = committed[key]
            current[key] = committed[key]
        }
        values = current
        return true
    }
    /// Applies the shown login item. The baseline is what the window last took
    /// from the system, by loading or by a save of other keys (#314): a value
    /// left as it is follows the system, taken in as both; an edited one is
    /// written.
    func updateLoginItem() -> Bool {
        let requested = bool("startup")
        let actual = client.isLoginItemEnabled()
        if requested == ((baseline["startup"] as? NSNumber)?.boolValue ?? false) {
            if requested != actual {
                baseline["startup"] = actual
                values["startup"] = actual
            }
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
            return "編集中に外部辞書の設定が更新されました。キャンセルで閉じてから、もう一度開いて設定してください。"
        }
        let failure = latest.save(edits, reset: false, englishRuleSources: nil,
                                  externalSourceUnknownFields: pendingExternalUnknownFields)
        // The next save reads the settings again: this window has no 再読み込み.
        return latest.lastSaveNeedsReload ? "保存できたことを確かめられませんでした。もう一度「決定」を押してください。" : failure
    }
    func set(_ key: String, _ value: Any) {
        if key == "external_dictionary_source_options" {
            pendingExternalUnknownFields = nil
            externalMetadataChanged = false
        }
        if key == "english_input_exceptions" {
            pendingEnglishRuleSources.removeAll()
            englishRuleSourceInputs = nil
        }
        switch (key, value as? Bool) {
        case ("use_auto_conversion", true): punctuationAction = .convert
        case ("use_direct_commit", true): punctuationAction = .commit
        case ("use_live_conversion", true) where punctuationAction == .convert:
            punctuationAction = .none
            values[key] = true
        default: values[key] = value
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
    func text(_ key: String) -> Binding<String> {
        Binding(get: { self.string(key) }, set: { self.set(key, $0) })
    }
    // What to show when the action failed.
    func action(_ name: String) -> (title: String, message: String)? {
        let left = "一部の学習が残っている可能性があります。もう一度お試しください。"
        switch (client.performAction(name), name) {
        case (.done, _): return nil
        case (.failed, "clearHistory"): return ("変換の学習データを削除できませんでした。", left)
        case (.failed, "clearUnused"): return ("未使用の入力履歴を削除できませんでした。", left)
        case (.failed, "clearPrediction"): return ("入力履歴を削除できませんでした。", left)
        case (_, "clearHistory"), (_, "clearPrediction"):
            return ("変換サーバーが応答しません。設定を反映できませんでした。", "")
        case (_, "clearUnused"):
            return ("変換サーバーが応答しません。未使用の入力履歴を削除できませんでした。", "")
        default: return nil
        }
    }
}

extension SettingsStore {
    var needsRecovery: Bool { bool("config_recovery_required") }
    var historyAvailable: Bool { number("history_learning_level") != 2 }

    func recoverConfig() {
        guard loaded && needsRecovery else { return }
        if let failure = client.recoverConfig() {
            if client.lastSaveNeedsReload { loaded = false }
            error = failure
            return
        }
        accept(client.values())
        generation += 1
    }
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

extension SettingsStore {
    enum PunctuationAction { case none, convert, commit }
    var punctuationAction: PunctuationAction {
        get {
            if bool("use_auto_conversion") { return .convert }
            return bool("use_direct_commit") ? .commit : .none
        }
        set {
            var updated = values
            updated["use_auto_conversion"] = newValue == .convert
            updated["use_direct_commit"] = newValue == .commit
            if newValue == .convert { updated["use_live_conversion"] = false }
            values = updated
        }
    }

    static let profileKey = "zenz_live_correction_profile"
    static let profileLimit = 64

    /// An untouched, longer profile can still be saved with unrelated edits.
    func profileProblem(_ text: String) -> String? {
        guard text.unicodeScalars.count > Self.profileLimit,
              !text.utf8.elementsEqual(baselineString(Self.profileKey).utf8) else { return nil }
        return "「よく使う分野」は、\(Self.profileLimit)文字（Unicode コードポイント）以内で入力してください。"
    }
}
