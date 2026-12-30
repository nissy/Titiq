// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import SettingsAppearancePreview

/// The input panel's three settings. The theme and the font are the candidate
/// window's fields: the renderer gives their values, and the font size, to
/// everything it draws (renderer::ApplyInputPanelDesign). They are saved as
/// soon as they are chosen.
enum PanelAppearance {
    static let theme = "candidate_window_color_theme"
    static let fontSize = "input_panel_font_size"
    static let font = "candidate_window_font_name"
    /// RendererWindowColorTheme: automatic, light, dark.
    static let themes = [(4, "自動（システムに合わせる）"), (0, "ライト"), (1, "ダーク")]
    /// Points: kInputPanelFontSizes of renderer/renderer_style_config.h.
    static let fontSizes = [11, 12, 13, 14, 16, 18, 20, 24]

    /// The theme a stored value is shown as: a custom or inherited theme is automatic.
    static func theme(_ stored: Int) -> Int { stored == 0 || stored == 1 ? stored : 4 }
    /// The nearest size, the larger one of two equally near: SnapInputPanelFontSize.
    static func fontSize(_ stored: Int) -> Int {
        fontSizes.reversed().min { abs($0 - stored) < abs($1 - stored) } ?? 14
    }
}

/// The input panel as the renderer draws it with the settings being edited.
struct PanelPreview: NSViewRepresentable {
    let values: [String: Any]
    @Environment(\.colorScheme) private var scheme

    init(store: SettingsStore) {
        // Every setting that changes what the panel shows in the examples.
        let keys = [PanelAppearance.theme, PanelAppearance.fontSize, PanelAppearance.font, "use_live_conversion",
                    "show_reading_only_panel", "use_spelling_correction", "selection_shortcut",
                    "use_history_suggest", "auto_history_suggest", "history_learning_level",
                    "incognito_mode", "presentation_mode", "use_dictionary_suggest", "use_realtime_conversion",
                    "suggestions_size"]
        values = store.values.filter { keys.contains($0.key) }
    }

    func makeNSView(context: Context) -> MKAppearancePreview { MKAppearancePreview(frame: .zero) }
    func updateNSView(_ view: MKAppearancePreview, context: Context) {
        view.update(withValues: values, dark: scheme == .dark)
    }
}

struct AppearancePage: View {
    @ObservedObject var store: SettingsStore
    /// Shows a stored value as |display| makes it, keeps the stored one when
    /// the choice is the one it is shown as, and saves the choice at once.
    private func control(_ key: String, display: @escaping (Int) -> Int) -> Binding<Int> {
        let saved = store.baselineNumber(key)
        return Binding(get: { display(store.number(key)) }, set: { value in
            store.set(key, value == display(saved) ? saved : value)
            store.save(only: [key])
        })
    }
    private var fontSize: Binding<Int> { control(PanelAppearance.fontSize, display: PanelAppearance.fontSize) }

    var body: some View {
        Card("プレビュー") {
            PanelPreview(store: store)
                // Room for the examples, which grow with the text.
                .frame(height: 50 + CGFloat(fontSize.wrappedValue) * 150 / 14)
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .accessibilityLabel("入力パネルのプレビュー")
        }
        Card("見た目") {
            SettingRow("配色") {
                Picker("配色", selection: control(PanelAppearance.theme, display: PanelAppearance.theme)) {
                    ForEach(PanelAppearance.themes, id: \.0) { Text($0.1).tag($0.0) }
                }.labelsHidden().fixedSize().accessibilityIdentifier(PanelAppearance.theme)
            }
            fontRow(PanelAppearance.font, store, chosen: { store.save(only: [PanelAppearance.font]) }, trailing: {
                Picker("文字の大きさ", selection: fontSize) {
                    ForEach(PanelAppearance.fontSizes, id: \.self) { Text("\($0) pt").tag($0) }
                }.labelsHidden().fixedSize().accessibilityIdentifier(PanelAppearance.fontSize)
            })
            Note("ルビ、訂正内容、候補のすべてに使います。番号キーは、OS 標準のフォントで出します。選ぶとすぐ入力パネルに反映されます。")
        }
    }
}
