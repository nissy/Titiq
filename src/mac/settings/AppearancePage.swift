// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import CoreText
import SettingsAppearancePreview

private struct PaletteField {
    let key: String, title: String
    let light: Int, dark: Int
    init(_ key: String, _ title: String, _ light: Int, _ dark: Int) {
        self.key = key; self.title = title; self.light = light; self.dark = dark
    }
}
private let palette = [
    PaletteField("background_color","背景色",0xffffff,0x181b20), PaletteField("text_color","文字色",0,0xe6edf3),
    PaletteField("selected_background_color","選択行の背景色",0xd1eaff,0x242b34), PaletteField("selected_border_color","選択行の枠線色",0x7facdd,0x3f4b59),
    PaletteField("border_color","枠線色",0x969696,0x323840), PaletteField("shortcut_text_color","ショートカットの文字色",0x777777,0x96a0aa),
    PaletteField("shortcut_background_color","ショートカットの背景色",0xf3f4ff,0x181b20), PaletteField("description_text_color","説明文の文字色",0x888888,0x8b949e),
    PaletteField("footer_text_color","フッターの文字色",0x4c4c4c,0xb7c0c9), PaletteField("footer_background_color","フッターの背景色",0xffffff,0x161a1f),
    PaletteField("footer_border_color","フッターの枠線色",0x606060,0x2a3037), PaletteField("scrollbar_background_color","スクロールバーの背景色",0xe0e0e0,0x1d2228),
    PaletteField("scrollbar_indicator_color","スクロールバーのつまみ色",0x7590b8,0x4b5766)]
private func rgb(_ n: Int) -> Color {
    Color(.sRGB, red: Double(n >> 16 & 255)/255, green: Double(n >> 8 & 255)/255, blue: Double(n & 255)/255)
}
private final class AppearanceColorPanel: NSColorPanel {
    @objc private func acceptColor() { NSApp.stopModal(withCode: .OK) }
    override func cancelOperation(_ sender: Any?) { NSApp.stopModal(withCode: .cancel) }
    override func close() {
        if NSApp.modalWindow === self { NSApp.stopModal(withCode: .cancel) }
        super.close()
    }

    func choose(_ initial: Color, title: String) -> Int? {
        self.title = title
        color = NSColor(initial)
        showsAlpha = false
        let cancel = NSButton(title: "キャンセル", target: self, action: #selector(cancelOperation(_:)))
        let accept = NSButton(title: "決定", target: self, action: #selector(acceptColor))
        cancel.keyEquivalent = "\u{1b}"
        accept.keyEquivalent = "\r"
        let buttons = NSStackView(views: [cancel, accept])
        buttons.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        buttons.frame.size = buttons.fittingSize
        accessoryView = buttons
        defer { orderOut(nil) }
        guard NSApp.runModal(for: self) == .OK, let rgb = color.usingColorSpace(.sRGB) else { return nil }
        return Int(round(rgb.redComponent * 255)) << 16 | Int(round(rgb.greenComponent * 255)) << 8
            | Int(round(rgb.blueComponent * 255))
    }
}

private func colorRow(_ label: String, _ key: String, _ store: SettingsStore) -> some View {
    let value = store.number(key)
    return SettingRow(label) {
        Button {
            // The first NSColorPanel allocated becomes AppKit's shared panel.
            // Keep the modal picker independent of other color wells.
            _ = NSColorPanel.shared
            if let chosen = AppearanceColorPanel().choose(rgb(value), title: label) { store.set(key, chosen) }
        } label: {
            HStack {
                RoundedRectangle(cornerRadius: 3).fill(rgb(value)).frame(width: 20, height: 14)
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.secondary, lineWidth: 0.5))
                Text(String(format: "#%06X", value & 0xffffff)).monospacedDigit()
            }
        }.accessibilityLabel(label).accessibilityIdentifier(key)
    }
}

enum AppearanceFonts {
    static let families: (japanese: [String], all: [String]) = {
        let available = CTFontCollectionCreateFromAvailableFonts(nil)
        var fonts = CTFontCollectionCreateMatchingFontDescriptors(available) as? [CTFontDescriptor] ?? []
        if let system = CTFontCreateUIFontForLanguage(.system, 12, nil) {
            fonts += CTFontCopyDefaultCascadeListForLanguages(system, nil) as? [CTFontDescriptor] ?? []
            fonts.append(CTFontCopyFontDescriptor(system))
        }
        let supplemental: Set<String> = ["BIZ UDPGothic", "BIZ UDGothic", "Meiryo", "Meiryo UI", "MS Gothic",
                                         "MS PGothic", "Noto Sans CJK JP", "Noto Sans JP", "Yu Gothic", "Yu Gothic UI"]
        var all = Set<String>(), japanese = Set<String>()
        for font in fonts {
            guard let name = CTFontDescriptorCopyAttribute(font, kCTFontFamilyNameAttribute) as? String,
                  !name.hasPrefix("@") else { continue }
            all.insert(name)
            guard !japanese.contains(name) else { continue }
            let languages = CTFontDescriptorCopyAttribute(font, kCTFontLanguagesAttribute) as? [String] ?? []
            if languages.contains("ja") || supplemental.contains(name) {
                japanese.insert(name)
            } else {
                // Some Japanese faces advertise Shift-JIS in the OpenType OS/2
                // code-page range without including Japanese in Core Text's languages.
                let face = CTFontCreateWithFontDescriptor(font, 12, nil)
                if let os2 = CTFontCopyTable(face, 0x4f532f32, []) as Data?, os2.count >= 82, os2[79] & 2 != 0 {
                    japanese.insert(name)
                }
            }
        }
        func sorted(_ names: Set<String>) -> [String] {
            names.sorted { $0.caseInsensitiveCompare($1) == .orderedAscending }
        }
        return (sorted(japanese), sorted(all))
    }()
}

private func fontRow(_ key: String, _ store: SettingsStore, japanese: Bool = true) -> some View {
    var families = japanese ? AppearanceFonts.families.japanese : AppearanceFonts.families.all
    for name in [store.baselineString(key), store.string(key)] where !name.isEmpty {
        if !families.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { families.append(name) }
    }
    let selected = families.first { $0.caseInsensitiveCompare(store.string(key)) == .orderedSame } ?? ""
    return SettingRow("フォント") {
        Picker("フォント", selection: Binding(get: { selected }, set: { name in
            let saved = store.baselineString(key)
            store.set(key, name.caseInsensitiveCompare(saved) == .orderedSame ? saved : name)
        })) {
            Text("既定（OS標準）").tag("")
            ForEach(families, id: \.self) { Text($0).tag($0) }
        }.labelsHidden().frame(maxWidth: 220)
    }
}

struct RendererPreview: NSViewRepresentable {
    let values: [String: Any]
    let kind: String
    var state = "reading"
    @Environment(\.colorScheme) private var scheme

    init(store: SettingsStore, kind: String, state: String = "reading") {
        self.kind = kind
        self.state = state
        values = store.values.filter { key, _ in
            if key.hasPrefix(SettingsStore.indicatorStylePrefix) { return true }
            if kind == "statusSample" { return false }
            return key.hasPrefix("candidate_window_") || key.hasPrefix("suggest_window_") || key.hasPrefix("ruby_window_") ||
            ["show_live_conversion_ruby_window", "show_conversion_status_indicator", "selection_shortcut"].contains(key)
        }
    }

    func makeNSView(context: Context) -> MKAppearancePreview { MKAppearancePreview(frame: .zero) }
    func updateNSView(_ view: MKAppearancePreview, context: Context) {
        view.update(withValues: values, kind: kind, state: state, dark: scheme == .dark)
    }
}

struct AppearancePage: View {
    @ObservedObject var store: SettingsStore
    private var windowSelection: Binding<Int> { store.integer("appearance_editor_window") }
    private var window: String {
        switch windowSelection.wrappedValue {
        case 1: return "suggest"
        case 2: return "ruby"
        default: return "candidate"
        }
    }
    private var prefix: String { window + "_window_" }
    private func control(_ key: String, display: @escaping (Int) -> Int) -> Binding<Int> {
        let saved = store.baselineNumber(key)
        return Binding(get: { display(store.number(key)) }, set: { value in
            store.set(key, value == display(saved) ? saved : value)
        })
    }
    func fontWeight(_ key: String) -> Binding<Int> {
        control(key) { (min(900, max(100, $0)) + 50) / 100 * 100 }
    }
    private var theme: Binding<Int> {
        control(prefix + "color_theme") { window == "candidate" && $0 == 3 ? 4 : $0 }
    }
    private func number(_ key: String, _ range: ClosedRange<Int>) -> Binding<Int> {
        control(key) { raw in
            let value = key.hasSuffix("_window_shadow_angle_degrees") ? raw % 360 : Int(Int32(truncatingIfNeeded: raw))
            return min(range.upperBound, max(range.lowerBound, value))
        }
    }
    private func numberRow(_ label: String, _ key: String, _ range: ClosedRange<Int>, _ unit: String) -> some View {
        NumberRow(label, number(key, range), range, unit)
    }
    private var ruby: Bool { window == "ruby" }
    private var fields: [PaletteField] { ruby ? [palette[0],palette[1],palette[4]] : palette }
    private let status = SettingsStore.indicatorStylePrefix
    private let states = [("reading", "入力中"), ("mozc", "Mozc"), ("pending", "Zenz処理中"), ("zenz", "Zenz適用済み")]
    private var indicatorPreview: String {
        let index = store.number("indicator_preview_state")
        return states.indices.contains(index) ? states[index].0 : "reading"
    }
    func copyCandidatePalette() {
        for field in fields {
            let key = "custom_color_palette." + field.key
            store.set(prefix + key, store.number("candidate_window_" + key))
        }
    }
    var body: some View {
        Card("候補・サジェスト・ルビウィンドウの外観") {
            HStack { Spacer(); Button("初期化") {
                let defaults = store.client.appearanceDefaults()
                for (key,value) in defaults where ["candidate_window_","suggest_window_","ruby_window_"].contains(where: key.hasPrefix) { store.set(key,value) }
            }}
            Picker("ウィンドウ", selection: windowSelection) {
                Text("候補ウィンドウ").tag(0)
                Text("サジェストウィンドウ").tag(1)
                Text("ルビウィンドウ").tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            Text(ruby && store.number("ruby_window_placement_mode") == 1
                 ? "プレビュー（枠内を画面に見立てた固定位置）" : "プレビュー（横書きの表示例）").font(.caption)
            if window == "suggest" {
                Picker("表示例の状態", selection: store.toggle("suggest_preview_candidate_selected")) {
                    Text("入力中").tag(false)
                    Text("候補選択中").tag(true)
                }.pickerStyle(.segmented)
            }
            RendererPreview(store: store, kind: window, state: store.bool("suggest_preview_candidate_selected") ? "prediction" : "input")
                .frame(height: max(170, CGFloat(store.number(prefix + "size_percent")) * (ruby ? 0.7 : 1.45)))
                .background(Color(nsColor: .textBackgroundColor))
                .accessibilityLabel("横書きの" + (ruby ? "ルビ" : window == "suggest" ? "サジェスト" : "候補") + "のプレビュー")
            Divider()
            windowControls.id(window)
        }
        indicator
    }
    private var windowControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("外観").font(.headline)
            SettingRow("配色テーマ") {
                Picker("配色テーマ", selection: theme) {
                    if window != "candidate" { Text("候補ウィンドウに合わせる").tag(3) }
                    Text("自動（システムテーマに合わせる）").tag(4); Text("ライト").tag(0); Text("ダーク").tag(1); Text("カスタム").tag(2)
                }.labelsHidden().fixedSize()
            }
            Group {
                numberRow("表示サイズ",prefix+"size_percent",80...300,"%")
                numberRow("角丸",prefix+"custom_corner_radius",0...24,"px")
                numberRow("透明度",prefix+"opacity_percent",20...100,"%")
                fontRow(prefix+"font_name",store)
                SettingRow("フォントの太さ") {
                    Picker("フォントの太さ", selection: fontWeight(prefix+"font_weight")) {
                        ForEach(1...9,id: \.self) { Text(["Thin","Extra Light","Light","Regular","Medium","Semi Bold","Bold","Extra Bold","Black"][$0-1]+" (\($0*100))").tag($0*100) }
                    }.labelsHidden()
                }
            }
            shadow
            if ruby { rubyPlacement }
            customPalette
        }
    }
    @ViewBuilder private var shadow: some View {
        let distance = number(prefix + "shadow_distance", 0...96)
        let angle = number(prefix + "shadow_angle_degrees", 0...359)
        Divider(); Text("影").font(.headline)
        numberRow("広がり",prefix+"shadow_size",0...96,"px")
        numberRow("濃さ",prefix+"shadow_opacity_percent",0...100,"%")
        NumberRow("角度", angle, 0...359, "°").disabled(distance.wrappedValue == 0)
        NumberRow("距離", distance, 0...96, "px")
        SettingRow("方向") {
            ForEach(Array(["↖","↑","↗","←","●","→","↙","↓","↘"].enumerated()),id: \.offset) { index,label in
                Button(label) {
                    if index == 4 { distance.wrappedValue = 0 }
                    else {
                        angle.wrappedValue = [225,270,315,180,0,0,135,90,45][index]
                        if distance.wrappedValue == 0 { distance.wrappedValue = ruby ? 3 : 6 }
                    }
                }.controlSize(.small)
            }
        }
    }
    @ViewBuilder private var rubyPlacement: some View {
        Divider(); Text("ルビの余白").font(.headline)
        numberRow("左右の余白","ruby_window_horizontal_padding",0...40,"px")
        numberRow("上下の余白","ruby_window_vertical_padding",0...24,"px")
        numberRow("入力文字との間隔","ruby_window_composition_gap",0...32,"px")
        Divider(); Text("ルビウィンドウの位置").font(.headline)
        ChoiceRow("表示方式",["入力文字に追従","入力中の画面に固定"],store.integer("ruby_window_placement_mode"))
        Group {
            numberRow("横方向の中心","ruby_window_fixed_x_percent",0...100,"%")
            numberRow("縦方向の中心","ruby_window_fixed_y_percent",0...100,"%")
            numberRow("横方向の微調整","ruby_window_fixed_offset_x",-400...400,"px")
            numberRow("縦方向の微調整","ruby_window_fixed_offset_y",-400...400,"px")
            SettingRow("定位置") { ForEach([("中央上",20),("中央",50),("中央下",70)], id: \.1) { name,y in
                Button(name) { store.set("ruby_window_fixed_x_percent",50); store.set("ruby_window_fixed_y_percent",y)
                    store.set("ruby_window_fixed_offset_x",0); store.set("ruby_window_fixed_offset_y",0) }
            }}
            numberRow("ルビの最大幅","ruby_window_fixed_wrap_width_percent",40...100,"%")
        }.disabled(store.number("ruby_window_placement_mode")==0)
    }
    private var customPalette: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider(); Text("カスタム配色").font(.headline)
            ForEach(fields, id: \.key) { field in colorRow(field.title,prefix+"custom_color_palette."+field.key,store) }
            HStack {
                Button("ライト配色を読み込む") { for f in fields { store.set(prefix+"custom_color_palette."+f.key,f.light) } }
                Button("ダーク配色を読み込む") { for f in fields { store.set(prefix+"custom_color_palette."+f.key,f.dark) } }
                if window != "candidate" { Button("候補の配色を読み込む", action: copyCandidatePalette) }
            }
        }.disabled(store.number(prefix+"color_theme") != 2)
    }
    private let statusColors = [("Mozc","mozc_color"),("Zenz処理中","zenz_pending_color"),("Zenz適用済み","zenz_color"),("入力中","reading_color"),("文字","text_color"),("枠線","border_color")]
    private let geometry: [(String,String,ClosedRange<Int>,String)] = [
        ("最小幅","width",12...240,"px"),("高さ","height",12...100,"px"),("文字サイズ","font_size",8...24,"pt"),
        ("透明度","opacity_percent",20...100,"%"),("角丸","corner_radius",0...50,"px"),("枠線の太さ","border_width",0...5,"px")]
    private let detail: [(String,String,ClosedRange<Int>,String)] = [
        ("影のぼかし","shadow_size",0...24,"px"),("影の濃さ","shadow_opacity_percent",0...100,"%"),("影の方向","shadow_angle_degrees",0...359,"°"),
        ("影の距離","shadow_distance",0...24,"px"),("水平方向の補正","offset_x",-100...100,"px"),("垂直方向の補正","offset_y",-100...100,"px"),("文字との間隔","gap",0...60,"px")]
    private var indicator: some View {
        let preset = Binding(get: { store.pendingIndicatorPreset ?? store.indicatorPreset }, set: { choice in
            if choice == -1 {
                store.pendingIndicatorPreset = nil
                store.indicatorPreset = -1
            } else { store.pendingIndicatorPreset = choice }
        })
        return Card("変換状態インジケータ") {
            Toggle("未確定文字の近くに表示する",isOn: store.toggle("show_conversion_status_indicator"))
            Text("状態別のプレビュー").font(.caption)
            HStack {
                ForEach(states, id: \.0) { state, title in
                    VStack {
                        Text(title).font(.caption)
                        RendererPreview(store: store, kind: "statusSample", state: state).frame(height: 58)
                    }
                }
            }
            Picker("表示例の状態", selection: store.integer("indicator_preview_state")) {
                ForEach(states.indices, id: \.self) { i in Text(states[i].1).tag(i) }
            }.pickerStyle(.segmented)
            RendererPreview(store: store, kind: "status", state: indicatorPreview)
                .frame(height: 180)
                .background(Color(nsColor: .textBackgroundColor))
                .accessibilityLabel("変換状態のプレビュー")
            VStack(alignment: .leading,spacing: 10) {
                Divider(); Text("基本").font(.headline)
                SettingRow("プリセット") {
                    Picker("プリセット", selection: preset) {
                        Text("カスタム").tag(-1); Text("標準").tag(0); Text("ミニマル").tag(1); Text("詳細").tag(2)
                    }.labelsHidden().pickerStyle(.segmented)
                    Button("適用") {
                        store.indicatorPreset = preset.wrappedValue
                        store.pendingIndicatorPreset = nil
                    }.disabled(preset.wrappedValue < 0).accessibilityLabel("プリセットを適用")
                }
                ChoiceRow("形状",["カプセル","円形","角丸四角形"],store.integer(status+"shape"))
                ChoiceRow("ラベル",["名称を表示","記号のみ","色のみ"],store.integer(status+"label"))
                ChoiceRow("表示位置",["自動（重なりを回避）","ルビの横","ルビの上","未確定文字の上","未確定文字の下"],store.integer(status+"placement"))
                fontRow(status+"font_family",store, japanese: false)
                Group {
                    Divider(); Text("状態別の色").font(.headline)
                    ForEach(statusColors,id: \.1) { name,key in colorRow(name,status+key,store) }
                    Divider(); Text("サイズと外観").font(.headline)
                    ForEach(geometry,id: \.1) { label,key,range,unit in numberRow(label,status+key,range,unit) }
                    Divider(); Text("影と位置の微調整").font(.headline)
                    ForEach(detail,id: \.1) { label,key,range,unit in numberRow(label,status+key,range,unit) }
                }
            }.disabled(!store.bool("show_conversion_status_indicator"))
        }
        .onChange(of: store.values.filter { $0.key.hasPrefix(status) }.compactMapValues { $0 as? NSObject }) { _ in
            store.pendingIndicatorPreset = nil
        }
        .onChange(of: store.bool("show_conversion_status_indicator")) { _ in store.pendingIndicatorPreset = nil }
    }
}
