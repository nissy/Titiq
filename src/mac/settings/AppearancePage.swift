// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI
import SettingsAppearancePreview

/// The input panel's three settings. The fields are the candidate window's:
/// the renderer gives their values to everything it draws
/// (renderer::ApplyInputPanelDesign).
enum PanelAppearance {
    static let theme = "candidate_window_color_theme"
    static let size = "candidate_window_size_percent"
    static let font = "candidate_window_font_name"
    /// RendererWindowColorTheme: automatic, light, dark.
    static let themes = [(4, "自動（システムに合わせる）"), (0, "ライト"), (1, "ダーク")]
    /// kInputPanelSizePercents of renderer/renderer_style_config.h.
    static let sizes = [(85, "小"), (100, "標準"), (125, "大")]

    /// The theme a stored value is shown as: a custom or inherited theme is automatic.
    static func theme(_ stored: Int) -> Int { stored == 0 || stored == 1 ? stored : 4 }
    /// The nearest size, the larger one of two equally near: SnapInputPanelSizePercent.
    static func size(_ stored: Int) -> Int {
        sizes.map(\.0).reversed().min { abs($0 - stored) < abs($1 - stored) } ?? 100
    }
}

/// The input panel as the renderer draws it with the settings being edited.
struct PanelPreview: NSViewRepresentable {
    let values: [String: Any]
    @Environment(\.colorScheme) private var scheme

    init(store: SettingsStore) {
        let keys = [PanelAppearance.theme, PanelAppearance.size, PanelAppearance.font, "use_live_conversion",
                    "use_zenz_live_correction", "use_spelling_correction", "selection_shortcut",
                    "use_history_suggest", "use_dictionary_suggest", "use_realtime_conversion"]
        values = store.values.filter { keys.contains($0.key) }
    }

    func makeNSView(context: Context) -> MKAppearancePreview { MKAppearancePreview(frame: .zero) }
    func updateNSView(_ view: MKAppearancePreview, context: Context) {
        view.update(withValues: values, dark: scheme == .dark)
    }
}

struct AppearancePage: View {
    @ObservedObject var store: SettingsStore
    /// Shows a stored value as |display| makes it, and keeps the stored one
    /// when the choice is the one it is shown as.
    private func control(_ key: String, display: @escaping (Int) -> Int) -> Binding<Int> {
        let saved = store.baselineNumber(key)
        return Binding(get: { display(store.number(key)) }, set: { value in
            store.set(key, value == display(saved) ? saved : value)
        })
    }
    private var size: Binding<Int> { control(PanelAppearance.size, display: PanelAppearance.size) }

    var body: some View {
        Card("プレビュー") {
            PanelPreview(store: store)
                .frame(height: 50 + CGFloat(size.wrappedValue) * 1.5)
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
            SettingRow("表示サイズ") {
                Picker("表示サイズ", selection: size) {
                    ForEach(PanelAppearance.sizes, id: \.0) { Text($0.1).tag($0.0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .accessibilityIdentifier(PanelAppearance.size)
            }
            fontRow(PanelAppearance.font, store)
            Note("読み、訂正内容、候補、続きの予測のすべてに使います。番号キーと変換の状態は、OS 標準のフォントで出します。")
        }
    }
}
