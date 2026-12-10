// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// Zenz: the correction of the conversion, and what comes with it. Live
/// conversion only decides when Zenz checks: while typing, or on Space.
struct ZenzPage: View {
    @ObservedObject var store: SettingsStore
    private var rows: InputRows { InputRows(store: store) }
    private var live: Bool { store.bool("use_live_conversion") }

    var body: some View {
        Card("Zenz 補正") {
            if live {
                Note("入力しながら Zenz が文脈に合わせて確かめ、確かなところだけ直します。直した変換は Ctrl+Delete で元に戻せます。戻した直しは、次からしません。")
            } else {
                Note("スペースで変換すると、Zenz が文脈に合わせて確かめてから出します。直した変換は Ctrl+Delete で元に戻せます。戻した直しは、次からしません。")
            }
            Details("zenz") { tuning }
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
        Note("入力する文に合わない内容を書くと、変換の精度が下がります。")
    }
}
