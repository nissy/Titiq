// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import CoreText

enum AppearanceFonts {
    /// The families that have Japanese characters.
    static let families: [String] = {
        let available = CTFontCollectionCreateFromAvailableFonts(nil)
        var fonts = CTFontCollectionCreateMatchingFontDescriptors(available) as? [CTFontDescriptor] ?? []
        if let system = CTFontCreateUIFontForLanguage(.system, 12, nil) {
            fonts += CTFontCopyDefaultCascadeListForLanguages(system, nil) as? [CTFontDescriptor] ?? []
            fonts.append(CTFontCopyFontDescriptor(system))
        }
        let supplemental: Set<String> = ["BIZ UDPGothic", "BIZ UDGothic", "Meiryo", "Meiryo UI", "MS Gothic",
                                         "MS PGothic", "Noto Sans CJK JP", "Noto Sans JP", "Yu Gothic", "Yu Gothic UI"]
        var japanese = Set<String>()
        for font in fonts {
            guard let name = CTFontDescriptorCopyAttribute(font, kCTFontFamilyNameAttribute) as? String,
                  !name.hasPrefix("@"), !name.hasPrefix(".") else { continue }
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
        return japanese.sorted { $0.caseInsensitiveCompare($1) == .orderedAscending }
    }()
}

/// The font row: the family, and |trailing| beside it. |chosen| is called
/// after a family is chosen.
func fontRow<Trailing: View>(_ key: String, _ store: SettingsStore, chosen: @escaping () -> Void,
                             @ViewBuilder trailing: () -> Trailing) -> some View {
    var families = AppearanceFonts.families
    for name in [store.baselineString(key), store.string(key)] where !name.isEmpty {
        if !families.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { families.append(name) }
    }
    let selected = families.first { $0.caseInsensitiveCompare(store.string(key)) == .orderedSame } ?? ""
    let beside = trailing()
    return SettingRow("フォント") {
        Picker("フォント", selection: Binding(get: { selected }, set: { name in
            let saved = store.baselineString(key)
            store.set(key, name.caseInsensitiveCompare(saved) == .orderedSame ? saved : name)
            chosen()
        })) {
            Text("OS 標準").tag("")
            ForEach(families, id: \.self) { Text($0).tag($0) }
        }.labelsHidden().frame(maxWidth: 220).accessibilityIdentifier(key)
        beside
    }
}
