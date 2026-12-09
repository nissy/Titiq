// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// Zenz: the correction of what live conversion made, and what comes with it.
struct ZenzPage: View {
    @ObservedObject var store: SettingsStore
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
    }

    @ViewBuilder private var tuning: some View {
        rows.number("Zenz 補正開始の最小文字数", "zenz_live_correction_min_key_length", 2...20, "文字")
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
}
