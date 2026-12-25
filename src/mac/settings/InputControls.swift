// Copyright 2026 Titiq contributors.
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
                _ unit: String = "") -> some View {
        SettingsNumberRow(owner: store, label: label, value: store.boundedInteger(key, in: range),
                          range: range, unit: unit)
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
    let owner: InputOwner
    let label: String
    let value: Binding<Int>
    let range: ClosedRange<Int>
    var unit = ""

    /// The number in |text|, which a Japanese input method may give in full width.
    private func number(_ text: String) -> Int? {
        let halfWidth = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        return Int(halfWidth.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { range.contains($0) ? $0 : nil }
    }

    var body: some View {
        SettingRow(label) {
            InputField(owner: owner, label: label, text: Binding(get: { String(value.wrappedValue) }, set: {
                if let number = number($0) { value.wrappedValue = number }
            }), isNumber: true, problem: {
                number($0) == nil ? "「\(label)」は、\(range.lowerBound)〜\(range.upperBound)の整数で入力してください。" : nil
            }).frame(width: 66)
            if !unit.isEmpty {
                Text(unit).foregroundStyle(.secondary)
            }
            Stepper(label, value: value, in: range).labelsHidden()
        }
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

struct ConditionField: View {
    let store: SettingsStore
    let label: String
    let key: String
    var body: some View {
        InputField(owner: store, label: label, text: store.zenzCondition(key), formatter: ConditionFormatter())
    }
}

/// A text field of the settings, in the window or in a sheet with values of its own.
///
/// - Text that can be saved becomes the value as it is typed.
/// - For text |problem| refuses, the value is the one from before the edit:
///   the "1" on the way from "15" to "" is nobody's choice.
/// - Text an input method has not committed changes nothing yet.
/// - The owner knows of text that is not the value. `finishInput` settles it
///   before anything is saved.
/// - The field goes back to the value when it is left with refused text, when
///   the owner replaces its values, and when it is disabled.
struct InputField: NSViewRepresentable {
    @ObservedObject var owner: InputOwner
    let label: String
    /// The value as the field shows it.
    @Binding var text: String
    var isNumber = false
    var formatter: Formatter?
    /// Why a text cannot be saved.
    var problem: (String) -> String? = { _ in nil }

    final class Field: NSTextField {
        var isComposing: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() == true }
        /// Shows |text|, also in place of another spelling of the same characters.
        func show(_ text: String) {
            if !stringValue.utf8.elementsEqual(text.utf8) { stringValue = text }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InputField
        /// The value as the field last had it.
        private var agreed: String
        /// The value to go back to from refused text.
        private var before: String
        /// Why the text the field was last left with could not be saved.
        private var refusal: String?
        private var generation: Int
        private weak var edited: Field?
        init(_ parent: InputField) {
            self.parent = parent
            agreed = parent.text
            before = agreed
            generation = parent.owner.generation
        }

        /// Makes committed |text| the value.
        private func take(_ text: String) {
            refusal = parent.problem(text)
            let value = refusal == nil ? text : before
            if !value.utf8.elementsEqual(agreed.utf8) {
                parent.text = value
                agreed = parent.text
            }
            wait(refusal != nil)
        }
        private func wait(_ unfinished: Bool) {
            if parent.owner.hasUnfinishedInput != unfinished { parent.owner.hasUnfinishedInput = unfinished }
        }
        private func takeEdited() {
            guard let editor = edited?.currentEditor() as? NSTextView else { return }
            if editor.hasMarkedText() { wait(true) } else { take(editor.string) }
        }

        /// Settles the text of |editor| before saving. Why it cannot be saved, or nil.
        func finish(_ editor: NSTextView, in window: NSWindow) -> String? {
            if let problem = parent.problem(editor.string) { return problem }
            guard editor.hasMarkedText() else {
                before = parent.text
                return nil
            }
            // Leaving the field commits the text of the input method, which may
            // change it. The field is not entered again: a late commit would add
            // the text a second time.
            window.makeFirstResponder(nil)
            return refusal
        }

        /// The value, the owner or the page has changed.
        func update(_ field: Field, enabled: Bool) {
            let replaced = generation != parent.owner.generation
            generation = parent.owner.generation
            let text = parent.text
            let changed = replaced || !text.utf8.elementsEqual(agreed.utf8)
            if edited != nil && (!enabled || replaced && field.isComposing) {
                // Drops the text without an end of editing, which would save it.
                field.abortEditing()
                stopWatching()
                // Not while SwiftUI is updating its views.
                DispatchQueue.main.async { self.wait(false) }
            }
            field.isEnabled = enabled
            if changed { (agreed, before) = (text, text) }
            // While it is edited, only another value replaces the text: "" on
            // the way to another number stays.
            if !field.isComposing && (changed || field.currentEditor() == nil) { field.show(text) }
        }

        private func stopWatching() {
            NotificationCenter.default.removeObserver(self, name: NSTextStorage.didProcessEditingNotification,
                                                      object: nil)
            edited = nil
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? Field,
                  let storage = (field.currentEditor() as? NSTextView)?.textStorage else { return }
            edited = field
            before = parent.text
            // The field itself says nothing of text an input method composes or takes back.
            NotificationCenter.default.addObserver(self, selector: #selector(textChanged),
                                                   name: NSTextStorage.didProcessEditingNotification, object: storage)
        }

        @objc private func textChanged() {
            // The input method is in the middle of its change.
            DispatchQueue.main.async { [weak self] in self?.takeEdited() }
        }

        func controlTextDidChange(_ notification: Notification) { takeEdited() }

        /// Return ends the editing before it presses OK: refused text stops it here.
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            command == #selector(NSResponder.insertNewline) && !finishInput(in: control.window)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? Field else { return }
            stopWatching()
            take(field.stringValue)
            field.show(parent.text)
            wait(false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.stringValue = text
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        if isNumber {
            field.alignment = .right
            field.usesSingleLineMode = true
            field.cell?.wraps = false
            field.cell?.isScrollable = true
        }
        field.formatter = formatter
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update(field, enabled: context.environment.isEnabled)
    }
}

@MainActor private func editedInput(in window: NSWindow?) -> (NSTextView, InputField.Coordinator)? {
    guard let editor = window?.firstResponder as? NSTextView,
          let field = editor.delegate as AnyObject? as? InputField.Field,
          let input = field.delegate as? InputField.Coordinator else { return nil }
    return (editor, input)
}

/// Leaves the field being edited in |window|. For before the field goes away:
/// SwiftUI would end the editing while it is updating its views.
@MainActor func leaveInput(in window: NSWindow?) {
    if editedInput(in: window) != nil { window?.makeFirstResponder(nil) }
}

/// Settles the text being typed in |window|, so that what the window shows is
/// what is saved. If it cannot be saved, the reason is shown: false.
@MainActor func finishInput(in window: NSWindow?) -> Bool {
    guard let window, let (editor, input) = editedInput(in: window),
          let problem = input.finish(editor, in: window) else { return true }
    return editorError(problem, in: window)
}
