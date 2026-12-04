// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

struct EnglishRule: Identifiable {
    let id = UUID()
    private let source: [String: Any]
    var input: String, preferred: String, mode: String, enabled: Bool, origin: String
    init(_ proto: [String: Any] = [:]) {
        source = proto
        input = proto["input"] as? String ?? ""; preferred = proto["preferred"] as? String ?? ""
        mode = proto["behavior"] as? Int == 1 ? "candidate" : "auto"
        enabled = proto["enabled"] as? Bool ?? true; origin = proto["system_preset_id"] as? String ?? ""
    }
    var proto: [String: Any] { encoded(preserving: source) }
    func encoded(preserving original: [String: Any]) -> [String: Any] {
        var dict = original
        dict["input"] = input
        dict["preferred"] = preferred
        let behavior = mode == "candidate" ? 1 : 0
        if behavior != (original["behavior"] as? Int ?? 0) { dict["behavior"] = behavior }
        if enabled != (original["enabled"] as? Bool ?? true) { dict["enabled"] = enabled }
        if origin != (original["system_preset_id"] as? String ?? "") {
            dict["system_preset_id"] = origin.isEmpty ? nil : origin
        }
        return dict
    }
    var behaviorLabel: String { mode == "auto" ? "自動英字化" : "候補のみ" }
    var enabledLabel: String { enabled ? "オン" : "オフ" }
    var originLabel: String { origin.isEmpty ? "カスタム" : "システム" }
    var fields: [String] { [input,preferred,mode,String(enabled)] }
    mutating func trimEditedText() {
        input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        preferred = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var valid: Bool {
        (2...64).contains(input.utf8.count) && input.utf8.allSatisfy { (97...122).contains($0) } &&
        (1...128).contains(preferred.utf8.count) && preferred.utf8.allSatisfy { (33...126).contains($0) } &&
        ["auto","candidate"].contains(mode)
    }
}

struct EnglishDictionaryDraft {
    static let maxRules = 4096
    var rules: [EnglishRule]
    var auto: Bool
    private var suppressed: Set<String>
    private var originalRules: [UUID: EnglishRule]
    private let catalog: [EnglishRule]
    private var resetAll = false

    init(store: SettingsStore) {
        rules = store.rows("english_input_exceptions").map(EnglishRule.init)
        originalRules = Dictionary(uniqueKeysWithValues: rules.map { rule in
            let original = store.pendingEnglishPresetSources[rule.input].map(EnglishRule.init) ?? rule
            return (rule.id, original)
        })
        auto = store.bool("auto_update_english_presets")
        suppressed = Set(store.values["suppressed_english_preset_ids"] as? [String] ?? [])
        catalog = store.client.recommendedEnglish().map(EnglishRule.init)
    }

    static func validationError(_ proposed: [EnglishRule]) -> String? {
        guard proposed.count <= maxRules else { return "規則は4096件まで登録できます。" }
        var seen: Set<String> = []
        for r in proposed {
            if !r.valid { return "「\(r.input)」の入力または優先表記が無効です。" }
            if !seen.insert(r.input).inserted { return "入力「\(r.input)」が重複しています。" }
        }
        return nil
    }

    static func importedRules(_ url: URL) throws -> [EnglishRule] {
        let data = try EditorImport.englishDictionary.read(url)
        let rules: [EnglishRule]
        if url.pathExtension.lowercased() == "json" {
            struct Document: Decodable {
                struct Entry: Decodable {
                    let input, preferred, mode: String
                    let enabled: Bool
                }
                let schema_version: Int
                let rules: [Entry]
            }
            guard let document = try? JSONDecoder().decode(Document.self, from: data), document.schema_version == 1 else {
                throw EditorInputError("JSONの形式、必須項目、スキーマのバージョンを確認してください。")
            }
            rules = document.rules.map { entry in
                var rule = EnglishRule()
                rule.input = entry.input
                rule.preferred = entry.preferred
                rule.mode = entry.mode
                rule.enabled = entry.enabled
                return rule
            }
        } else {
            guard var text = String(data: data, encoding: .utf8) else { throw EditorInputError("UTF-8のTSVを選択してください。") }
            if text.first == "\u{feff}" { text.removeFirst() }
            let lines = text.components(separatedBy: "\n")
            guard lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "input\tpreferred\tmode\tenabled" else {
                throw EditorInputError("TSVの見出しを確認してください。")
            }
            rules = try lines.dropFirst().enumerated().compactMap { index, raw in
                let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
                guard !line.isEmpty else { return nil }
                let cells = line.components(separatedBy: "\t")
                guard cells.count == 4, let enabled = Bool(cells[3]) else {
                    throw EditorInputError("TSVの\(index + 2)行目の列または有効値を確認してください。")
                }
                var rule = EnglishRule()
                rule.input = cells[0]
                rule.preferred = cells[1]
                rule.mode = cells[2]
                rule.enabled = enabled
                return rule
            }
        }
        if let error = validationError(rules) { throw EditorInputError(error) }
        return rules
    }

    mutating func restoreRecommended(reset: Bool, all: Bool = false) {
        if all { rules = []; auto = true; resetAll = true }
        if reset {
            rules.removeAll { !$0.origin.isEmpty }
            originalRules = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
            if all { suppressed = [] } else { suppressed.subtract(catalog.map(\.origin)) }
        }
        var used = Set(rules.map(\.input))
        let added = catalog.filter { used.insert($0.input).inserted }
            .prefix(max(0, Self.maxRules - rules.count)).map { EnglishRule($0.proto) }
        rules.append(contentsOf: added)
        originalRules.merge(added.map { ($0.id, $0) }) { _, restored in restored }
        suppressed.subtract(added.map(\.origin))
    }

    mutating func edit(_ edited: EnglishRule) {
        var rule = edited
        if let i = rules.firstIndex(where: { $0.id == edited.id }) {
            if let original = originalRules[edited.id], !original.origin.isEmpty,
               original.fields == edited.fields || catalog.contains(where: { $0.origin == original.origin && $0.fields == edited.fields }) {
                rule.origin = original.origin
            } else if rules[i].fields != edited.fields { rule.origin = "" }
            rules[i] = rule
        } else { rules.append(rule) }
    }

    func stage(in store: SettingsStore) -> String? {
        let original = store.rows("english_input_exceptions").map(EnglishRule.init)
        let originalSuppressed = Set(store.values["suppressed_english_preset_ids"] as? [String] ?? [])
        var removed = suppressed
        let kept = Set(rules.map(\.origin).filter { !$0.isEmpty }), inputs = Set(rules.map(\.input)), official = Set(catalog.map(\.origin))
        for old in originalRules.values {
            if !old.origin.isEmpty && !kept.contains(old.origin) { removed.insert(old.origin) }
            if old.origin.isEmpty && official.contains(old.input) && !inputs.contains(old.input) { removed.insert(old.input) }
        }
        removed.subtract(kept)
        if original.map({ $0.fields + [$0.origin] }) != rules.map({ $0.fields + [$0.origin] }) {
            if let error = Self.validationError(rules) { return error }
            // A sheet can be reopened repeatedly before the parent window applies.
            // Reverting a field should also restore whether it was set in the profile.
            let saved = Dictionary(store.baselineRows("english_input_exceptions").map {
                ($0["input"] as? String ?? "", $0)
            }, uniquingKeysWith: { first, _ in first })
            store.set("english_input_exceptions", rules.map { rule in
                guard let input = originalRules[rule.id]?.input, let source = saved[input] else { return rule.proto }
                return rule.encoded(preserving: source)
            })
        }
        var sources: [String: [String: Any]] = [:]
        for rule in rules where rule.origin.isEmpty {
            if let original = originalRules[rule.id], !original.origin.isEmpty {
                sources[rule.input] = original.proto
            }
        }
        store.pendingEnglishPresetSources = sources
        if originalSuppressed != removed { store.setSuppressedEnglishPresets(removed) }
        if resetAll { store.set("enable_english_input_exceptions", true) }
        store.set("auto_update_english_presets", auto)
        return nil
    }
}
