// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// The key settings to choose from, with their Config.SessionKeymap numbers.
/// モバイル (4) and ChromeOS (5) are for other devices: they are shown only
/// while one of them is the saved or the chosen one, so that choice is still
/// shown as it is, and can be chosen again before saving.
func keymapChoices(saved: Int, selected: Int) -> [(tag: Int, title: String)] {
    let choices = [(0, "カスタム"), (1, "ATOK"), (2, "MS-IME"), (3, "ことえり"), (4, "モバイル"),
                   (5, "ChromeOS"), (6, "macOS")]
    return choices.filter { ![4, 5].contains($0.0) || $0.0 == saved || $0.0 == selected }
        .map { (tag: $0.0, title: $0.1) }
}

/// How keys become characters.
extension SettingsView {
    private var rows: InputRows { InputRows(store: store) }

    @ViewBuilder var general: some View {
        Card("入力方式とキー", spacing: 5) {
            ChoiceRow("ローマ字入力・かな入力", ["ローマ字入力", "かな入力"], store.integer("preedit_method"))
            Divider()
            SettingRow("キー設定の選択") {
                let preset = store.number("session_keymap")
                let choices = keymapChoices(saved: store.baselineNumber("session_keymap"), selected: preset)
                Picker("キー設定の選択", selection: Binding<Int>(get: {
                    preset < 0 ? 3 : preset
                }, set: store.selectKeymap)) {
                    ForEach(choices, id: \.tag) { Text($0.title).tag($0.tag) }
                }.labelsHidden().fixedSize()
                Button("編集…") { editor = .keys }.accessibilityLabel("キー設定を編集")
            }
            Divider()
            SettingRow("ローマ字テーブル") {
                Picker("ローマ字テーブル", selection: Binding(get: { romanSelection(store) }, set: { id in
                    if id == "custom" { applyRomanPreset(id, store); return }
                    if romanSelection(store) == "custom" &&
                        !confirmChange("カスタムのローマ字テーブルを切り替えますか？", "切り替える") { return }
                    applyRomanPreset(id, store)
                })) {
                    ForEach(romanOptions(store), id: \.id) { Text($0.name).tag($0.id) }
                }.labelsHidden().fixedSize()
                Button("編集…") { editor = romanEditor() }.accessibilityLabel("ローマ字テーブルを編集")
            }.disabled(!store.usesRomanInput)
            Divider()
            ChoiceRow("シフトキーでの入力切替", ["無効", "英数字", "カタカナ"], store.integer("shift_key_mode_switch"))
            Divider()
            rows.toggle("日本語入力では常に日本語キー配列を使う", "use_japanese_layout")
        }
        Card("文字と記号", spacing: 5) {
            ChoiceRow("句読点", ["、。", "，．", "、．", "，。"], store.integer("punctuation_method"))
            Divider()
            ChoiceRow("記号", ["「」・", "[]／", "「」／", "[]・"], store.integer("symbol_method"))
            Divider()
            ChoiceRow("¥キーで入力する文字", ["円記号 (¥)", "バックスラッシュ"], store.integer("yen_sign_character"))
            Divider()
            ChoiceRow("スペースの入力", ["入力モードに従う", "全角", "半角"], store.integer("space_character_form"))
            Divider()
            ChoiceRow("テンキーからの入力", ["入力モードに従う", "全角", "半角", "直接入力"],
                      store.integer("numpad_character_form"))
            Divider()
            CharacterFormTable(store: store)
        }
        Card("入力の補助") {
            rows.toggle("句読点変換を有効にする", "use_auto_conversion")
            rows.marks("auto_conversion_key", labels: ["。", "、", "？", "！"])
                .disabled(!store.bool("use_auto_conversion"))
            rows.toggle("句読点・記号の単打確定を有効にする", "use_direct_commit")
            rows.marks("direct_commit_key", labels: ["。", "、", "？", "！", "（", "）", "「", "」", "・"])
                .disabled(!store.bool("use_direct_commit"))
            Note("句読点変換は、ライブ変換や単打確定と同時には使えません。オンにすると、その 2 つはオフになります。")
            Divider()
            rows.toggle("自動英数変換を有効にする", "auto_switch_composition_mode")
        }
        startup
    }

    @ViewBuilder var startup: some View {
        Card("起動") {
            Toggle("ログイン時に準備しておく（最初の入力を速くする）", isOn: store.toggle("startup"))
            #if TITIQ_DEBUG_SETTINGS
            ChoiceRow("ログレベル（デバッグ）", ["0", "1", "2"], store.integer("verbose_level"))
            #endif
        }
    }
}
