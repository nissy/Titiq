// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

struct InputPage: View {
    @ObservedObject var store: SettingsStore
    let feedback: () -> Void
    private func toggle(_ label: String, _ key: String) -> some View {
        Toggle(label, isOn: store.toggle(key))
    }
    private func marks(_ key: String, labels: [String]) -> some View {
        HStack {
            ForEach(labels.indices, id: \.self) { i in
                let bit = 1 << i
                Toggle(labels[i], isOn: Binding(get: { store.number(key) & bit != 0 }, set: { enabled in
                    let value = store.number(key)
                    store.set(key, enabled ? value | bit : value & ~bit)
                }))
            }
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
            marks("auto_conversion_key", labels: ["。","、","？","！"]).disabled(!store.bool("use_auto_conversion"))
            toggle("句読点・記号の単打確定を有効にする", "use_direct_commit")
            marks("direct_commit_key", labels: ["。","、","？","！","（","）","「","」","・"]).disabled(!store.bool("use_direct_commit"))
            Divider()
            ChoiceRow("シフトキーでの入力切替", ["無効","英数字","カタカナ"], store.integer("shift_key_mode_switch"))
            toggle("日本語入力では常に日本語キー配列を使う","use_japanese_layout")
            toggle("自動英数変換を有効にする","auto_switch_composition_mode")
            toggle("初回の変換操作で候補ウィンドウを開く（ライブ変換OFF時）","show_candidate_window_on_initial_conversion")
                .disabled(store.bool("use_live_conversion"))
        }
        Card("ライブ変換") {
            toggle("ライブ変換を有効にする","use_live_conversion")
            Group {
                NumberRow("ライブ変換の遅延",store.integer("live_conversion_delay_msec"),0...1000,"ms")
                NumberRow("ライブ変換開始の最小文字数",store.integer("live_conversion_min_key_length"),1...20,"文字")
                toggle("ライブ変換中にルビ表示を出す","show_live_conversion_ruby_window")
            }.disabled(!store.bool("use_live_conversion"))
        }
        Card("Zenz ライブ補正") {
            toggle("Zenz ライブ補正を有効にする","use_zenz_live_correction").disabled(!store.bool("use_live_conversion"))
            Group {
                NumberRow("Zenz 補正開始の遅延",store.integer("zenz_live_correction_delay_msec"),0...5000,"ms")
                NumberRow("Zenz 補正開始の最小文字数",store.integer("zenz_live_correction_min_key_length"),2...20,"文字")
                toggle("Zenz 補正結果が返るまでライブ変換結果（Mozc）を表示しない","defer_live_conversion_display_until_zenz_result")
                NumberRow("Zenz 補正開始後の最大待機時間",store.integer("zenz_deferred_presentation_timeout_msec"),50...3000,"ms")
                    .disabled(!store.bool("defer_live_conversion_display_until_zenz_result"))
            }.disabled(!store.bool("use_live_conversion") || !store.bool("use_zenz_live_correction"))
        }
        Card("Zenz 補正結果の採用条件") {
            toggle("厳密な読み保持（実験的）","use_zenz_strict_reading_preservation")
            Toggle("Zenz による絵文字変換を抑制する", isOn: store.toggle("allow_zenz_emoji_changes", inverted: true))
        }
        Card("Zenz 条件フィールド") {
            ForEach([("プロファイル","profile"),("トピック","topic"),("スタイル","style"),("設定","settings")], id: \.1) { label, field in
                let key = "zenz_live_correction_" + field
                SettingRow("Zenz " + label) {
                    TextField(label, text: store.zenzCondition(key)).frame(maxWidth: 240)
                }
            }
            toggle("Zenz 右文脈を使用する","use_zenz_live_correction_right_context")
            NumberRow("Zenz 右文脈長",store.integer("zenz_live_correction_right_context_length"),0...128,"文字")
                .disabled(!store.bool("use_zenz_live_correction_right_context"))
        }
        Card("Zenz 学習（Mozc変換履歴）") {
            toggle("確定した Zenz 補正を Mozc の変換履歴に追加学習する","use_zenz_mozc_history_learning")
        }
        Card("Zenz 学習（補正フィードバック）") {
            toggle("Zenz 補正の採用・却下を記録する","use_zenz_feedback_recording")
            toggle("記録したフィードバックを変換に自動利用する","use_zenz_feedback_reuse")
            Group {
                toggle("Zenz 補正と異なる結果で確定した場合、その補正を自動ブロックする","use_zenz_auto_block_rejected_correction")
                NumberRow("自動ブロックの最低拒否回数",store.integer("zenz_auto_block_reject_threshold"),1...999,"回")
                    .disabled(!store.bool("use_zenz_auto_block_rejected_correction"))
                NumberRow("自動ブロックの最低拒否割合",store.integer("zenz_auto_block_minimum_reject_percentage"),1...100,"% 以上")
                    .disabled(!store.bool("use_zenz_auto_block_rejected_correction"))
                toggle("短い読みでは Zenz feedback を自動適用しない","use_zenz_feedback_min_key_length")
                NumberRow("フィードバックを適用する最小読み文字数",store.integer("zenz_feedback_min_key_length"),1...20,"文字以上")
                    .disabled(!store.bool("use_zenz_feedback_min_key_length"))
            }.disabled(!store.bool("use_zenz_feedback_reuse"))
            SettingRow("フィードバック学習データ") { Button("管理…", action: feedback) }
        }
        Card("半角・全角") {
            HStack { Text("文字グループ"); Spacer(); Text("入力中").frame(width: 100); Text("変換中").frame(width: 100) }.font(.caption)
            ForEach(Array(store.rows("character_form_rules").enumerated()), id: \.offset) { i, row in
                let group = row["group"] as? String ?? ""
                SettingRow(["ア":"カタカナ","0":"数字","A":"アルファベット"][group] ?? group) {
                    ForEach(["preedit_character_form","conversion_character_form"], id: \.self) { field in
                        Picker(field == "preedit_character_form" ? "入力中" : "変換中", selection: Binding(get: {
                            row[field] as? Int ?? 1
                        }, set: { value in
                            setCharacterForm(value, row: i, field: field)
                        })) { Text("全角").tag(1); Text("半角").tag(0); Text("前回の値").tag(2) }
                        .labelsHidden().frame(width: 100).disabled(group == "ア" && field == "preedit_character_form")
                    }
                }
            }
        }
    }
}
