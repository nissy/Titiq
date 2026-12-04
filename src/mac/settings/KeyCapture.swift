// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI
import SettingsBridge

// Preserve imported bindings that require both physical sides of a modifier.
struct ModifierSideBinding {
    enum Side: Int { case either, left, right, both }
    private let names: [String]
    private let tokens: [String]
    private let indices: [Int]
    let side: Side?

    init(_ key: String, modifier: String) {
        names = [modifier, "Left" + modifier, "Right" + modifier]
        tokens = key.split(separator: " ").map(String.init)
        let spellings = names.map { $0.lowercased() }
        let matches = tokens.enumerated().compactMap { index, token -> (Int, Int)? in
            let name = token.lowercased()
            if let side = spellings.firstIndex(of: name) { return (index, side) }
            return modifier == "Ctrl" && name == "control" ? (index, 0) : nil
        }
        indices = matches.map { $0.0 }
        let sides = Set(matches.map { $0.1 })
        side = sides.contains(Side.left.rawValue) && sides.contains(Side.right.rawValue)
            ? .both : sides.max().flatMap(Side.init(rawValue:))
    }

    func setting(_ value: Side) -> String? {
        guard let first = indices.first, side != .both, value != .both else { return nil }
        var updated = tokens
        for index in indices.dropFirst().reversed() { updated.remove(at: index) }
        updated[first] = names[value.rawValue]
        return updated.joined(separator: " ")
    }
}

struct KeyCapture: View {
    let distinguish: Bool
    let save: (String) -> Void
    @State private var candidate: String
    @State private var canAccept: Bool

    init(initial: String, distinguish: Bool, save: @escaping (String) -> Void) {
        self.distinguish = distinguish
        self.save = save
        _candidate = State(initialValue: initial)
        _canAccept = State(initialValue: !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text("割り当てるキーを押してください")
            Text(candidate).frame(minHeight: 24)
            KeyRecorder(distinguish: distinguish) { key, valid in
                candidate = key
                canAccept = valid
            }.frame(height: 1)
            EditorFooter(canSave: canAccept) { save(candidate); return true }
        }.padding(18).frame(width: 330)
    }
}

struct KeyRecorder: NSViewRepresentable {
    let distinguish: Bool
    let captured: (String, Bool) -> Void
    func makeNSView(context: Context) -> Recorder {
        let view = Recorder(); view.distinguish = distinguish; view.captured = captured; return view
    }
    func updateNSView(_ view: Recorder, context: Context) { view.distinguish = distinguish }
    final class Recorder: NSView {
        var captured: ((String, Bool) -> Void)?
        var distinguish = false
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
            keyDown(with: event); return true
        }
        private let mapping = MKKeyRecorder()
        private var heldFlags: NSEvent.ModifierFlags = []
        override func flagsChanged(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
            let pressed = !flags.subtracting(heldFlags).isEmpty
            heldFlags = flags
            if let key = mapping.binding(for: event, distinguishSides: distinguish) {
                captured?(key, mapping.canAccept)
            } else if pressed {
                let names: [(NSEvent.ModifierFlags, String)] = [
                    (.control, "Ctrl"), (.shift, "Shift"), (.option, "Option")
                ]
                captured?(names.compactMap { flags.contains($0.0) ? $0.1 : nil }.joined(separator: " "), false)
            }
        }
        override func keyDown(with event: NSEvent) {
            guard !event.isARepeat else { return }
            let key = mapping.binding(for: event, distinguishSides: distinguish)
            captured?(key ?? "", mapping.canAccept)
        }
    }
}
