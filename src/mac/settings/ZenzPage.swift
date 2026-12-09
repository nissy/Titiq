// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// Zenz: the correction of what live conversion made, and what comes with it.
struct ZenzPage: View {
    @ObservedObject var store: SettingsStore
    /// Opens the editor of the feedback data.
    let feedback: () -> Void
    private var rows: InputRows { InputRows(store: store) }
    private var live: Bool { store.bool("use_live_conversion") }
    private var zenz: Bool { live && store.bool("use_zenz_live_correction") }
    private var continuation: Bool { zenz && store.bool("use_zenz_continuation_prediction") }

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

    var body: some View {
        Card("Zenz 補正") {
            rows.toggle("Zenz 補正を有効にする", "use_zenz_live_correction").disabled(!live)
            if live {
                Note("ライブ変換の結果を Zenz が文脈に合わせて直します。オンの間、入力パネルの読みの右に変換の状態を出します。")
            } else {
                Note("ライブ変換がオフのため使えません。「変換」でライブ変換をオンにしてください。")
            }
            Details("zenz") { tuning.disabled(!zenz) }
        }
        Card("続きの予測") {
            rows.toggle("確定後に文の続きを予測して出す（Tab か → で入力）", "use_zenz_continuation_prediction")
                .disabled(!zenz)
            if !zenz { Note("Zenz 補正がオフのため使えません。") }
            Group {
                SettingRow("Tab を渡さないアプリ（Zed、ターミナルなど）でも Tab で入力する") {
                    Button("許可を設定…", action: requestContinuationKeyAccess)
                        .accessibilityIdentifier("continuation_key_access")
                }
                Note("Mozcot にアクセシビリティの許可が要ります。許可しなくても、→ ではどのアプリでも入力できます。")
            }.disabled(!continuation)
        }
        Card("学習") {
            rows.toggle("確定した Zenz 補正を Mozc の変換履歴に追加学習する", "use_zenz_mozc_history_learning")
            rows.toggle("Zenz 補正の採用・却下を記録する", "use_zenz_feedback_recording")
            rows.toggle("記録したフィードバックを変換に自動利用する", "use_zenz_feedback_reuse")
            SettingRow("フィードバック学習データ") { Button("管理…", action: feedback) }
            Details("zenz_learning") { feedbackTuning.disabled(!store.bool("use_zenz_feedback_reuse")) }
        }
    }

    @ViewBuilder private var tuning: some View {
        rows.number("Zenz 補正開始の遅延", "zenz_live_correction_delay_msec", 0...5000, "ms", zeroText: "即時")
        rows.number("Zenz 補正開始の最小文字数", "zenz_live_correction_min_key_length", 2...20, "文字")
        rows.toggle("Zenz 補正結果が返るまでライブ変換結果（Mozc）を表示しない",
                    "defer_live_conversion_display_until_zenz_result")
        SettingsNumberRow(label: "Zenz 補正開始後の最大待機時間", value: store.deferredTimeout,
                          range: 0...3000, unit: "ms", step: 50)
            .disabled(!store.bool("defer_live_conversion_display_until_zenz_result"))
        Divider(); Text("採用条件").font(.headline)
        rows.toggle("厳密な読み保持（実験的）", "use_zenz_strict_reading_preservation")
        Toggle("Zenz による絵文字変換を抑制する", isOn: store.toggle("allow_zenz_emoji_changes", inverted: true))
        Divider(); Text("条件フィールド").font(.headline)
        ForEach([("プロファイル", "profile"), ("トピック", "topic"), ("スタイル", "style"), ("設定", "settings")],
                id: \.1) { label, field in
            SettingRow("Zenz " + label) {
                ConditionField(label: label, text: store.zenzCondition("zenz_live_correction_" + field))
                    .frame(maxWidth: 240)
            }
        }
        rows.toggle("Zenz 右文脈を使用する", "use_zenz_live_correction_right_context")
        rows.number("Zenz 右文脈長", "zenz_live_correction_right_context_length", 0...128, "文字", zeroText: "使わない")
            .disabled(!store.bool("use_zenz_live_correction_right_context"))
    }

    @ViewBuilder private var feedbackTuning: some View {
        rows.toggle("Zenz 補正と異なる結果で確定した場合、その補正を自動ブロックする", "use_zenz_auto_block_rejected_correction")
        rows.number("自動ブロックの最低拒否回数", "zenz_auto_block_reject_threshold", 1...999, "回")
            .disabled(!store.bool("use_zenz_auto_block_rejected_correction"))
        rows.number("自動ブロックの最低拒否割合", "zenz_auto_block_minimum_reject_percentage", 1...100, "% 以上")
            .disabled(!store.bool("use_zenz_auto_block_rejected_correction"))
        rows.toggle("短い読みでは Zenz feedback を自動適用しない", "use_zenz_feedback_min_key_length")
        rows.number("フィードバックを適用する最小読み文字数", "zenz_feedback_min_key_length", 1...20, "文字以上")
            .disabled(!store.bool("use_zenz_feedback_min_key_length"))
    }
}
