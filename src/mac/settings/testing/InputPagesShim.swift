// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import SwiftUI

/// The pages that hold the input settings (general, conversion and Zenz) in
/// one view, with every "詳細" open: the tests operate controls of several
/// pages together, also the ones that are folded away or off the screen.
struct InputPage: View {
    @ObservedObject var store: SettingsStore
    let feedback: () -> Void

    func setCharacterForm(_ value: Int, row index: Int, field: String) {
        store.setCharacterForm(value, row: index, field: field)
    }

    var body: some View {
        Group {
            SettingsView(store: store) {}.general
            ConversionPage(store: store, confirm: { _ in })
            ZenzPage(store: store, feedback: feedback)
        }.environment(\.detailsOpen, true)
    }
}
