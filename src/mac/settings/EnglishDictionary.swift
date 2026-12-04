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
    var fields: [String] { [input, preferred, mode, String(enabled)] }
    mutating func trimEditedText() {
        input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        preferred = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var valid: Bool {
        (2...64).contains(input.utf8.count) && input.utf8.allSatisfy { (97...122).contains($0) } &&
        (1...128).contains(preferred.utf8.count) && preferred.utf8.allSatisfy { (33...126).contains($0) } &&
        ["auto", "candidate"].contains(mode)
    }
}

// JSONSerialization accepts a comma before a closing bracket or brace. Ignore commas inside strings.
private func hasTrailingJSONComma(_ data: Data) -> Bool {
    var inString = false
    var escaped = false
    var followsComma = false
    for byte in data {
        if inString {
            if escaped {
                escaped = false
            } else if byte == 0x5c {
                escaped = true
            } else if byte == 0x22 {
                inString = false
            }
        } else {
            switch byte {
            case 0x09, 0x0a, 0x0d, 0x20: continue
            case 0x5d, 0x7d: if followsComma { return true }
            case 0x22: inString = true
            default: break
            }
            followsComma = byte == 0x2c
        }
    }
    return false
}

struct EnglishDictionaryDraft {
    static let maxRules = 4096
    var rules: [EnglishRule]
    var auto: Bool
    private var suppressed: Set<String>
    private var originalRules: [UUID: EnglishRule]
    private let savedInputs: [UUID: String]
    private let catalog: [EnglishRule]
    private var resetAll = false

    init(store: SettingsStore) {
        rules = store.rows("english_input_exceptions").map(EnglishRule.init)
        let applied = store.baselineRows("english_input_exceptions")
        let sources = store.englishRuleSourceInputs ?? applied.reduce(into: [String: String]()) { names, row in
            if let input = row["input"] as? String { names[input] = input }
        }
        savedInputs = rules.reduce(into: [:]) { $0[$1.id] = sources[$1.input] }
        originalRules = Dictionary(uniqueKeysWithValues: rules.map { rule in
            let original = store.pendingEnglishRuleSources[rule.input].map(EnglishRule.init) ?? rule
            return (rule.id, original)
        })
        auto = store.bool("auto_update_english_presets")
        suppressed = Set(store.values["suppressed_english_preset_ids"] as? [String] ?? [])
        catalog = store.client.recommendedEnglish().map(EnglishRule.init)
    }

    static func validationError(_ proposed: [EnglishRule]) -> String? {
        guard proposed.count <= maxRules else { return "規則は4096件まで登録できます。" }
        var seen: Set<String> = []
        for rule in proposed {
            if !rule.valid { return "「\(rule.input)」の入力または優先表記が無効です。" }
            if !seen.insert(rule.input).inserted { return "入力「\(rule.input)」が重複しています。" }
        }
        return nil
    }

    static func importedRules(_ url: URL) throws -> [EnglishRule] {
        let data = try EditorImport.englishDictionary.read(url)
        func imported(_ input: String, _ preferred: String, _ mode: String, _ enabled: Bool) throws -> EnglishRule {
            guard mode == "auto" || mode == "candidate" else { throw EditorInputError("不明な動作モードです。") }
            return EnglishRule(["input": input, "preferred": preferred,
                                "behavior": mode == "candidate" ? 1 : 0, "enabled": enabled])
        }
        let rules: [EnglishRule]
        if url.lastPathComponent.lowercased().hasSuffix(".json") {
            // Foundation also accepts UTF-16/32 and trailing commas. The dictionary format uses strict UTF-8 JSON.
            guard !data.contains(0), String(data: data, encoding: .utf8) != nil, !hasTrailingJSONComma(data),
                  let root = try JSONSerialization.jsonObject(with: data, options: .mutableContainers)
                    as? [String: Any],
                  let version = root["schema_version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
                  version.doubleValue == 1, let entries = root["rules"] as? [[String: Any]] else {
                throw EditorInputError("JSONの形式、必須項目、スキーマのバージョンを確認してください。")
            }
            // Mutable dictionaries retain the last occurrence of each property, as QJsonObject does.
            rules = try entries.map { entry in
                guard let input = entry["input"] as? String, let preferred = entry["preferred"] as? String,
                      let mode = entry["mode"] as? String, let enabled = entry["enabled"] as? NSNumber,
                      CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
                    throw EditorInputError("JSONの規則に必須項目がありません。")
                }
                return try imported(input, preferred, mode, enabled.boolValue)
            }
        } else {
            guard var text = String(data: data, encoding: .utf8) else { throw EditorInputError("UTF-8のTSVを選択してください。") }
            if text.first == "\u{feff}" { text.removeFirst() }
            let lines = text.components(separatedBy: "\n")
            let header = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard header == "input\tpreferred\tmode\tenabled" else {
                throw EditorInputError("TSVの見出しを確認してください。")
            }
            rules = try lines.dropFirst().enumerated().compactMap { index, raw in
                let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
                guard !line.isEmpty else { return nil }
                let cells = line.components(separatedBy: "\t")
                guard cells.count == 4, let enabled = Bool(cells[3]) else {
                    throw EditorInputError("TSVの\(index + 2)行目の列または有効値を確認してください。")
                }
                return try imported(cells[0], cells[1], cells[2], enabled)
            }
        }
        if let error = validationError(rules) { throw EditorInputError(error) }
        return rules
    }

    mutating func importRules(_ imported: [EnglishRule], replacing: Bool) throws {
        var proposed = replacing ? [] : rules
        if let error = Self.validationError(proposed) { throw EditorInputError(error) }
        let indices = Dictionary(uniqueKeysWithValues: proposed.indices.map { (proposed[$0].input, $0) })
        for rule in imported {
            if let index = indices[rule.input] { proposed[index] = rule } else { proposed.append(rule) }
        }
        if let error = Self.validationError(proposed) { throw EditorInputError(error) }
        rules = proposed
    }

    mutating func insertExample(at index: Int) -> EnglishRule {
        let row = EnglishRule(["input": "example", "preferred": "Example"])
        rules.insert(row, at: index)
        return row
    }

    mutating func restoreRecommended(reset: Bool, all: Bool = false) {
        if all { rules = []; auto = true; resetAll = true }
        if reset {
            rules.removeAll { !$0.origin.isEmpty }
            originalRules = Dictionary(uniqueKeysWithValues: rules.map { rule in
                if let original = originalRules[rule.id], original.origin.isEmpty { return (rule.id, original) }
                return (rule.id, rule)
            })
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
        if let index = rules.firstIndex(where: { $0.id == edited.id }) {
            if let original = originalRules[edited.id], !original.origin.isEmpty,
               original.fields == edited.fields || catalog.contains(where: {
                   $0.origin == original.origin && $0.fields == edited.fields
               }) {
                rule.origin = original.origin
            } else if rules[index].fields != edited.fields { rule.origin = "" }
            rules[index] = rule
        } else { rules.append(rule) }
    }

    func stage(in store: SettingsStore) -> String? {
        let originalSuppressed = Set(store.values["suppressed_english_preset_ids"] as? [String] ?? [])
        var removed = suppressed
        let kept = Set(rules.map(\.origin).filter { !$0.isEmpty })
        let inputs = Set(rules.map(\.input))
        let official = Set(catalog.map(\.origin))
        for old in originalRules.values {
            if !old.origin.isEmpty && !kept.contains(old.origin) { removed.insert(old.origin) }
            if old.origin.isEmpty && official.contains(old.input) && !inputs.contains(old.input) {
                removed.insert(old.input)
            }
        }
        removed.subtract(kept)
        if let error = Self.validationError(rules) { return error }
        let entries = rules.map { rule in
            guard let original = originalRules[rule.id] else { return rule.proto }
            return rule.encoded(preserving: original.proto)
        }
        if !(store.rows("english_input_exceptions") as NSArray).isEqual(to: entries) {
            store.set("english_input_exceptions", entries)
        }
        var sources: [String: [String: Any]] = [:]
        for rule in rules {
            if let original = originalRules[rule.id], original.fields != rule.fields || original.origin != rule.origin {
                sources[rule.input] = original.proto
            }
        }
        store.pendingEnglishRuleSources = sources
        store.englishRuleSourceInputs = rules.reduce(into: [:]) { $0[$1.input] = savedInputs[$1.id] }
        if originalSuppressed != removed { store.setSuppressedEnglishPresets(removed) }
        if resetAll { store.set("enable_english_input_exceptions", true) }
        store.set("auto_update_english_presets", auto)
        return nil
    }
}
