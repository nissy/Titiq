// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// Rows shared by the pages of input settings.
struct InputRows {
    let store: SettingsStore

    func toggle(_ label: String, _ key: String) -> some View {
        Toggle(label, isOn: store.toggle(key)).accessibilityIdentifier(key)
    }
    /// One check box for each bit of |key|.
    func marks(_ key: String, labels: [String]) -> some View {
        HStack {
            ForEach(labels.indices, id: \.self) { index in
                let bit = 1 << index
                Toggle(labels[index], isOn: Binding(get: { store.number(key) & bit != 0 }, set: { enabled in
                    let value = store.number(key)
                    store.set(key, enabled ? value | bit : value & ~bit)
                })).accessibilityIdentifier("\(key).\(index)")
            }
        }
    }
    func number(_ label: String, _ key: String, _ range: ClosedRange<Int>,
                _ unit: String, zeroText: String? = nil) -> some View {
        SettingsNumberRow(label: label, value: store.boundedInteger(key, in: range),
                          range: range, unit: unit, zeroText: zeroText)
    }
}

extension SettingsStore {
    func setCharacterForm(_ value: Int, row index: Int, field: String) {
        let key = "character_form_rules"
        var rows = rows(key)
        guard rows.indices.contains(index) else { return }
        let saved = baselineRows(key)
        if saved.indices.contains(index),
           saved[index]["group"] as? String == rows[index]["group"] as? String,
           value == (saved[index][field] as? Int ?? 1) {
            rows[index][field] = saved[index][field]
        } else {
            rows[index][field] = value
        }
        set(key, rows)
    }
}

/// Full or half width for each group of characters, while typing and after conversion.
struct CharacterFormTable: View {
    @ObservedObject var store: SettingsStore
    var body: some View {
        HStack {
            Text("半角・全角")
            Spacer()
            Text("入力中").frame(width: 100)
            Text("変換中").frame(width: 100)
        }.font(.caption)
        ForEach(Array(store.rows("character_form_rules").enumerated()), id: \.offset) { index, row in
            let group = row["group"] as? String ?? ""
            SettingRow(["ア": "カタカナ", "0": "数字", "A": "アルファベット"][group] ?? group) {
                ForEach(["preedit_character_form", "conversion_character_form"], id: \.self) { field in
                    let form = row[field] as? Int ?? 1
                    Picker(field == "preedit_character_form" ? "入力中" : "変換中", selection: Binding(get: {
                        form
                    }, set: { value in
                        store.setCharacterForm(value, row: index, field: field)
                    })) {
                        Text("全角").tag(1)
                        Text("半角").tag(0)
                        Text("学習").tag(2)
                        if !(0...2).contains(form) { Text("不明").tag(form).disabled(true) }
                    }
                    .accessibilityIdentifier("character_form.\(index).\(field)")
                    .labelsHidden().frame(width: 100).disabled(group == "ア" && field == "preedit_character_form")
                }
            }
        }
    }
}

struct SettingsNumberRow: View {
    let label: String
    let value: Binding<Int>
    let range: ClosedRange<Int>
    var unit = ""
    var step = 1
    var zeroText: String?

    var body: some View {
        SettingRow(label) {
            TextField(label, value: value, format: InputNumberFormat(range: range, zeroText: zeroText))
                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 66)
            if !unit.isEmpty && (value.wrappedValue != 0 || zeroText == nil) {
                Text(unit).foregroundStyle(.secondary)
            }
            Stepper(label, value: value, in: range, step: step).labelsHidden()
        }
    }
}

private struct InputNumberFormat: ParseableFormatStyle, ParseStrategy {
    let range: ClosedRange<Int>
    let zeroText: String?
    var parseStrategy: Self { self }

    func format(_ value: Int) -> String {
        if value == 0, let zeroText { return zeroText }
        return value.formatted(.number.grouping(.never))
    }

    func parse(_ text: String) throws -> Int {
        if text == zeroText { return 0 }
        var digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if range.upperBound >= 1000, let separator = Locale.current.groupingSeparator,
           !digits.contains(separator + separator) {
            digits = digits.replacingOccurrences(of: separator, with: "")
        }
        guard let value = Int(digits), range.contains(value) else { throw CocoaError(.formatting) }
        return value
    }
}

private final class ConditionFormatter: Formatter {
    override func string(for obj: Any?) -> String? { obj as? String }

    override func getObjectValue(_ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?,
                                 for string: String,
                                 errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        obj?.pointee = string as NSString
        return true
    }

    override func isPartialStringValid(_ proposed: AutoreleasingUnsafeMutablePointer<NSString>,
                                       proposedSelectedRange selection: NSRangePointer?,
                                       originalString original: String, originalSelectedRange replaced: NSRange,
                                       errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        guard proposed.pointee.length > 128 else { return true }
        // Limit the insertion, preserving the text to the right of the selection.
        let suffix = (original as NSString).substring(from: NSMaxRange(replaced))
        let prefix = conditionPrefix(proposed.pointee as String, limit: 128 - suffix.utf16.count)
        proposed.pointee = (prefix + suffix) as NSString
        selection?.pointee = NSRange(location: prefix.utf16.count, length: 0)
        return false
    }
}

struct ConditionField: NSViewRepresentable {
    let label: String
    @Binding var text: String

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            text.wrappedValue = field.stringValue
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = label
        field.setAccessibilityLabel("Zenz " + label)
        field.formatter = ConditionFormatter()
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        field.isEnabled = context.environment.isEnabled
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true && field.stringValue != text {
            field.stringValue = text
        }
    }
}
