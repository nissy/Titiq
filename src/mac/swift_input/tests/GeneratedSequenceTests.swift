// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Generated input is synthetic. Keep one Core and document for the full run.
// The reference keeps committed and pending text independently of host ranges.
private struct SplitMix64 {
    var seed: UInt64

    mutating func next() -> UInt64 {
        seed &+= 0x9e3779b97f4a7c15
        var word = seed
        word = (word ^ (word >> 30)) &* 0xbf58476d1ce4e5b9
        word = (word ^ (word >> 27)) &* 0x94d049bb133111eb
        return word ^ (word >> 31)
    }
}

private enum Stroke: String {
    case kana, emoji, enter, escape, delete
    case reactivateDuringCommit, undoAfterModifier, visitOtherField, reactivateDuringSend

    // Needs something being edited to interrupt.
    var interrupts: Bool {
        switch self {
        case .reactivateDuringCommit, .undoAfterModifier, .visitOtherField, .reactivateDuringSend: true
        case .kana, .emoji, .enter, .escape, .delete: false
        }
    }

    var ends: Bool { [.enter, .reactivateDuringCommit, .reactivateDuringSend].contains(self) }
}

private struct Mismatch: Equatable {
    enum Reason: Error { case answer, writes, document, mark, caret, session, otherField }
    let reason: Reason
    let editing: Bool
    let stroke: Stroke
}

// One run of strokes: the rig, and what its two fields must hold, kept from
// the strokes alone. A check that fails throws its reason.
@MainActor
private struct Replay {
    let rig: CoreRig
    let original: FakeDocument
    let other = FakeDocument("別欄")
    var prefix = "前"
    var pending = ""
    var otherPrefix = "別"

    init(live: Bool) throws {
        rig = try CoreRig(live: live)
        original = rig.document
    }

    mutating func play(_ stroke: Stroke) throws -> Mismatch? {
        rig.clearLog()
        if stroke.interrupts && pending.isEmpty {
            try rig.press(type("あ"))
            rig.clearLog()
        }
        let editing = !pending.isEmpty
        do {
            let answer = try rig.press(try input(for: stroke))
            try checkCalls(stroke, editing: editing, answer: answer)
            try checkFields()
        } catch let reason as Mismatch.Reason {
            return Mismatch(reason: reason, editing: editing, stroke: stroke)
        }
        return nil
    }

    // Does what comes before the stroke's own key, and expects that key.
    private mutating func input(for stroke: Stroke) throws -> FakeSession.Input {
        switch stroke {
        case .kana: return type("あ")
        case .emoji: return type("😀")
        case .enter: break
        case .reactivateDuringCommit: rig.duringWrite = Self.reactivate
        case .reactivateDuringSend: rig.duringSend = Self.reactivate
        case .escape:
            pending = ""
            return .escape
        case .delete:
            _ = pending.popLast() ?? prefix.popLast()
            return .delete
        case .undoAfterModifier:
            try undoAfterModifier()
            return type("い")
        case .visitOtherField:
            try visitOtherField()
            return type("い")
        }
        prefix += pending.isEmpty ? "\n" : pending
        pending = ""
        return .enter
    }

    private mutating func type(_ text: String) -> FakeSession.Input {
        pending += text
        return .text(text)
    }

    private static let reactivate: CoreRig.Hook = { driver in
        try #require(driver.session.reading.isEmpty)
        try #require(driver.document.markedText != nil)
        try driver.activate(driver.document)
    }

    private func undoAfterModifier() throws {
        let undoCount = rig.session.undos
        try rig.press(.enter)
        guard rig.session.reading.isEmpty, original.mark == nil else { throw Mismatch.Reason.session }
        try rig.press(.modifier)
        try rig.undoLastCommit()
        guard rig.session.undos == undoCount + 1, original.markedText == pending else {
            throw Mismatch.Reason.session
        }
        rig.clearLog()
    }

    private mutating func visitOtherField() throws {
        let old = rig.owner
        try rig.activate(other)
        try rig.notify(.deactivate(old))
        guard rig.session.reading.isEmpty else { throw Mismatch.Reason.session }
        try rig.press(.text("う"))
        try rig.press(.enter)
        otherPrefix += "う"
        guard original.markedText == pending else { throw Mismatch.Reason.otherField }
        try rig.activate(original)
        prefix += pending
        pending = ""
        rig.clearLog()
    }

    private func checkCalls(_ stroke: Stroke, editing: Bool, answer: Disposition) throws {
        let handled = editing || stroke == .kana || stroke == .emoji
        guard answer == (handled ? .consumed : .passThrough) else { throw Mismatch.Reason.answer }
        let finishes = rig.log.filter { if case .finish = $0 { true } else { false } }
        guard finishes.count == 1 else { throw Mismatch.Reason.answer }
        // The first key in the original field commits its old mark there.
        let returns = stroke == .visitOtherField
        let commits = returns || (editing && stroke.ends) ? 1 : 0
        let writes = returns ? 2 : (handled ? 1 : 0)
        guard rig.writes.count == writes, rig.log.filter({ $0 == .commit }).count == commits else {
            throw Mismatch.Reason.writes
        }
    }

    private func checkFields() throws {
        let start = prefix.utf16.count
        let end = start + pending.utf16.count
        guard rig.document === original, other.text == otherPrefix + "欄", other.mark == nil else {
            throw Mismatch.Reason.otherField
        }
        guard original.text.utf16.elementsEqual((prefix + pending + "後").utf16) else { throw Mismatch.Reason.document }
        guard original.mark == (pending.isEmpty ? nil : start..<end), rig.session.reading == pending else {
            throw Mismatch.Reason.mark
        }
        guard original.selection == end..<end else { throw Mismatch.Reason.caret }
    }
}

@MainActor
struct GeneratedSequenceTests {
    @Test(arguments: [false, true], [UInt64(139), 174, 20261216])
    func shortEditingSequences(live: Bool, seed: UInt64) throws {
        var generator = SplitMix64(seed: seed)
        let keys: [Stroke] = [.kana, .emoji, .enter, .escape, .delete]
        let strokes = (0..<64).map { _ in keys[Int(generator.next() % UInt64(keys.count))] }
        if let failure = try replay(strokes, live: live) {
            let short = try shrink(strokes, preserving: failure, live: live)
            let trace = short.map(\.rawValue).joined(separator: ",")
            Issue.record("SplitMix64 v1 seed=\(seed) live=\(live) \(failure) sequence=\(trace)")
        }
    }

    @Test(arguments: [false, true], [UInt64(119), 133, 20261217])
    func interruptedEditingSequences(live: Bool, seed: UInt64) throws {
        try checkInterruptions(live: live, seed: seed, duringSend: false)
    }

    fileprivate func checkInterruptions(live: Bool, seed: UInt64, duringSend: Bool) throws {
        var generator = SplitMix64(seed: seed)
        // Each block exercises all interruptions, in a different context.
        var strokes: [Stroke] = []
        for _ in 0..<4 {
            var block: [Stroke] = [.kana, .emoji, .enter, .escape, .delete,
                                   duringSend ? .reactivateDuringSend : .reactivateDuringCommit,
                                   .undoAfterModifier, .visitOtherField]
            while !block.isEmpty {
                let index = Int(generator.next() % UInt64(block.count))
                strokes.append(block.remove(at: index))
            }
        }
        if let failure = try replay(strokes, live: live) {
            let short = try shrink(strokes, preserving: failure, live: live)
            let trace = short.map(\.rawValue).joined(separator: ",")
            Issue.record("SplitMix64 v2 seed=\(seed) live=\(live) \(failure) sequence=\(trace)")
        }
    }

    private func replay(_ strokes: [Stroke], live: Bool) throws -> Mismatch? {
        var run = try Replay(live: live)
        for stroke in strokes {
            if let mismatch = try run.play(stroke) { return mismatch }
        }
        return nil
    }

    // ddmin on contiguous groups, then individual strokes. Reject a shorter
    // sequence if it only triggers an unrelated failure or a different phase.
    private func shrink(_ trace: [Stroke], preserving failure: Mismatch, live: Bool) throws -> [Stroke] {
        var result = trace
        var divisions = 2
        while result.count > 1 {
            let size = (result.count + divisions - 1) / divisions
            var reduced = false
            for start in stride(from: 0, to: result.count, by: size) {
                var shorter = result
                shorter.removeSubrange(start..<min(start + size, result.count))
                if try replay(shorter, live: live) == failure {
                    result = shorter
                    divisions = max(2, divisions - 1)
                    reduced = true
                    break
                }
            }
            if reduced { continue }
            if divisions >= result.count { break }
            divisions = min(result.count, divisions * 2)
        }
        return result
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true], [UInt64(119), 133, 20261217])
    func editingSequencesWithInjectedActivation(live: Bool, seed: UInt64) throws {
        try GeneratedSequenceTests().checkInterruptions(live: live, seed: seed, duringSend: true)
    }
}
