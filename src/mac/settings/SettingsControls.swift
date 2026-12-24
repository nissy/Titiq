// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

struct Card<Content: View>: View {
    let title: String
    let spacing: CGFloat
    let content: Content
    init(_ title: String, spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
        self.title = title
        self.spacing = spacing
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: spacing) { content }
                .padding(13).frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
        }
    }
}
struct SettingRow<Content: View>: View {
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        HStack(spacing: 12) { Text(title); Spacer(minLength: 6); content }
    }
}
struct NumberRow: View {
    let label: String, unit: String
    let range: ClosedRange<Int>
    @Binding var value: Int
    init(_ label: String, _ value: Binding<Int>, _ range: ClosedRange<Int>, _ unit: String = "") {
        self.label = label; self._value = value; self.range = range; self.unit = unit
    }
    var body: some View {
        SettingRow(label) {
            TextField(label, value: Binding(get: { value }, set: {
                value = min(range.upperBound, max(range.lowerBound, $0))
            }), format: .number)
                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 66)
            if !unit.isEmpty { Text(unit).foregroundStyle(.secondary) }
            Stepper(label, value: $value, in: range).labelsHidden()
        }
    }
}
struct ChoiceRow: View {
    let label: String, choices: [String]
    @Binding var value: Int
    init(_ label: String, _ choices: [String], _ value: Binding<Int>) {
        self.label = label; self.choices = choices; self._value = value
    }
    var body: some View {
        SettingRow(label) {
            let picker = Picker(label, selection: $value) {
                ForEach(choices.indices, id: \.self) { Text(choices[$0]).tag($0) }
            }.labelsHidden()
            if choices.count == 2 {
                picker.pickerStyle(.segmented).fixedSize()
            } else {
                picker.pickerStyle(.menu).frame(width: 174, alignment: .trailing)
            }
        }
    }
}

private struct DetailsOpenKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Every `Details` starts open: for drawing or checking the whole of a page.
    var detailsOpen: Bool {
        get { self[DetailsOpenKey.self] }
        set { self[DetailsOpenKey.self] = newValue }
    }
}

/// Fine tuning, folded away until it is asked for.
struct Details<Content: View>: View {
    let name: String
    let content: Content
    @Environment(\.detailsOpen) private var startsOpen
    @State private var toggled = false
    private var open: Bool { toggled != startsOpen }
    init(_ name: String, @ViewBuilder content: () -> Content) {
        self.name = name
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                if open { leaveInput(in: NSApp.keyWindow) }
                toggled.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption).frame(width: 10)
                    Text("詳細")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("詳細").accessibilityIdentifier("details." + name)
                .accessibilityValue(open ? "開いている" : "閉じている")
            if open { content }
        }
    }
}

/// Why the control above it cannot be used now, or what it brings with it.
struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
