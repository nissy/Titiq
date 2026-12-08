// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

struct InputPage: View {
    @ObservedObject var store: SettingsStore
    let feedback: () -> Void
    private func toggle(_ label: String, _ key: String) -> some View {
        Toggle(label, isOn: store.toggle(key)).accessibilityIdentifier(key)
    }
    private func marks(_ key: String, labels: [String]) -> some View {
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
    private func numberRow(_ label: String, _ key: String, _ range: ClosedRange<Int>,
                           _ unit: String, zeroText: String? = nil) -> some View {
        SettingsNumberRow(label: label, value: store.boundedInteger(key, in: range),
                          range: range, unit: unit, zeroText: zeroText)
    }

    // The input method asks macOS for the permission itself: only then is it
    // listed under Accessibility. The name is kMozcContinuationKeyAccessRequest
    // of mac/continuation_key_tap.h.
    private func requestContinuationKeyAccess() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("org.mozc.inputmethod.Japanese.ContinuationKeyAccessRequest"),
            object: nil, userInfo: nil, deliverImmediately: true)
        if let url = URL(string:
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func setCharacterForm(_ value: Int, row index: Int, field: String) {
        let key = "character_form_rules"
        var rows = store.rows(key)
        guard rows.indices.contains(index) else { return }
        let saved = store.baselineRows(key)
        if saved.indices.contains(index),
           saved[index]["group"] as? String == rows[index]["group"] as? String,
           value == (saved[index][field] as? Int ?? 1) {
            rows[index][field] = saved[index][field]
        } else {
            rows[index][field] = value
        }
        store.set(key, rows)
    }
    var body: some View {
        Card("入力補助") {
            toggle("句読点変換を有効にする", "use_auto_conversion")
            marks("auto_conversion_key", labels: ["。", "、", "？", "！"]).disabled(!store.bool("use_auto_conversion"))
            toggle("句読点・記号の単打確定を有効にする", "use_direct_commit")
            marks("direct_commit_key", labels: ["。", "、", "？", "！", "（", "）", "「", "」", "・"])
                .disabled(!store.bool("use_direct_commit"))
            Divider()
            ChoiceRow("シフトキーでの入力切替", ["無効", "英数字", "カタカナ"], store.integer("shift_key_mode_switch"))
            toggle("日本語入力では常に日本語キー配列を使う", "use_japanese_layout")
            toggle("自動英数変換を有効にする", "auto_switch_composition_mode")
            toggle("初回の変換操作で候補ウィンドウを開く（ライブ変換OFF時）", "show_candidate_window_on_initial_conversion")
                .disabled(store.bool("use_live_conversion"))
        }
        Card("ライブ変換") {
            toggle("ライブ変換を有効にする", "use_live_conversion")
            Group {
                numberRow("ライブ変換の遅延", "live_conversion_delay_msec", 0...1000, "ms", zeroText: "即時")
                numberRow("ライブ変換開始の最小文字数", "live_conversion_min_key_length", 1...20, "文字")
                toggle("ライブ変換中にルビ表示を出す", "show_live_conversion_ruby_window")
                toggle("自動で訂正したとき、入力の下に訂正内容を出す", "show_live_correction_window")
            }.disabled(!store.bool("use_live_conversion"))
        }
        Card("Zenz ライブ補正") {
            toggle("Zenz ライブ補正を有効にする", "use_zenz_live_correction").disabled(!store.bool("use_live_conversion"))
            Group {
                numberRow("Zenz 補正開始の遅延", "zenz_live_correction_delay_msec", 0...5000, "ms", zeroText: "即時")
                numberRow("Zenz 補正開始の最小文字数", "zenz_live_correction_min_key_length", 2...20, "文字")
                toggle("Zenz 補正結果が返るまでライブ変換結果（Mozc）を表示しない", "defer_live_conversion_display_until_zenz_result")
                SettingsNumberRow(label: "Zenz 補正開始後の最大待機時間", value: store.deferredTimeout,
                                  range: 0...3000, unit: "ms", step: 50)
                    .disabled(!store.bool("defer_live_conversion_display_until_zenz_result"))
                toggle("確定後に文の続きを予測して出す（Tab か → で入力）", "use_zenz_continuation_prediction")
                Group {
                    SettingRow("Tab を渡さないアプリ（Zed、ターミナルなど）でも Tab で入力する") {
                        Button("許可を設定…", action: requestContinuationKeyAccess)
                            .accessibilityIdentifier("continuation_key_access")
                    }
                    Text("Mozcot にアクセシビリティの許可が要ります。許可しなくても、→ ではどのアプリでも入力できます。")
                        .font(.caption).foregroundStyle(.secondary)
                }.disabled(!store.bool("use_zenz_continuation_prediction"))
            }.disabled(!store.bool("use_live_conversion") || !store.bool("use_zenz_live_correction"))
        }
        Card("Zenz 補正結果の採用条件") {
            toggle("厳密な読み保持（実験的）", "use_zenz_strict_reading_preservation")
            Toggle("Zenz による絵文字変換を抑制する", isOn: store.toggle("allow_zenz_emoji_changes", inverted: true))
        }
        Card("Zenz 条件フィールド") {
            ForEach([("プロファイル", "profile"), ("トピック", "topic"), ("スタイル", "style"), ("設定", "settings")],
                    id: \.1) { label, field in
                let key = "zenz_live_correction_" + field
                SettingRow("Zenz " + label) {
                    ConditionField(label: label, text: store.zenzCondition(key)).frame(maxWidth: 240)
                }
            }
            toggle("Zenz 右文脈を使用する", "use_zenz_live_correction_right_context")
            numberRow("Zenz 右文脈長", "zenz_live_correction_right_context_length", 0...128, "文字", zeroText: "使わない")
                .disabled(!store.bool("use_zenz_live_correction_right_context"))
        }
        Card("Zenz 学習（Mozc変換履歴）") {
            toggle("確定した Zenz 補正を Mozc の変換履歴に追加学習する", "use_zenz_mozc_history_learning")
        }
        Card("Zenz 学習（補正フィードバック）") {
            toggle("Zenz 補正の採用・却下を記録する", "use_zenz_feedback_recording")
            toggle("記録したフィードバックを変換に自動利用する", "use_zenz_feedback_reuse")
            Group {
                toggle("Zenz 補正と異なる結果で確定した場合、その補正を自動ブロックする", "use_zenz_auto_block_rejected_correction")
                numberRow("自動ブロックの最低拒否回数", "zenz_auto_block_reject_threshold", 1...999, "回")
                    .disabled(!store.bool("use_zenz_auto_block_rejected_correction"))
                numberRow("自動ブロックの最低拒否割合", "zenz_auto_block_minimum_reject_percentage", 1...100, "% 以上")
                    .disabled(!store.bool("use_zenz_auto_block_rejected_correction"))
                toggle("短い読みでは Zenz feedback を自動適用しない", "use_zenz_feedback_min_key_length")
                numberRow("フィードバックを適用する最小読み文字数", "zenz_feedback_min_key_length", 1...20, "文字以上")
                    .disabled(!store.bool("use_zenz_feedback_min_key_length"))
            }.disabled(!store.bool("use_zenz_feedback_reuse"))
            SettingRow("フィードバック学習データ") { Button("管理…", action: feedback) }
        }
        Card("半角・全角") {
            HStack {
                Text("文字グループ")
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
                            setCharacterForm(value, row: index, field: field)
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

private struct ConditionField: NSViewRepresentable {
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
