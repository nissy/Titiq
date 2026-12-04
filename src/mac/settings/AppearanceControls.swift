// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import CoreText

private func rgb(_ value: Int) -> Color {
    Color(.sRGB, red: Double(value >> 16 & 255)/255, green: Double(value >> 8 & 255)/255, blue: Double(value & 255)/255)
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

func colorRow(_ label: String, _ key: String, _ store: SettingsStore) -> some View {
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

func fontRow(_ key: String, _ store: SettingsStore, japanese: Bool = true) -> some View {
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
