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
}

private struct Mismatch: Equatable {
    enum Reason { case answer, writes, document, mark, caret, session, otherField }
    let reason: Reason
    let editing: Bool
    let stroke: Stroke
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
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let original = rig.document
        let other = FakeDocument("別欄")
        var otherPrefix = "別"
        var prefix = "前"
        var pending = ""
        for stroke in strokes {
            rig.clearLog()
            let interrupted = stroke == .reactivateDuringCommit || stroke == .reactivateDuringSend ||
                stroke == .undoAfterModifier || stroke == .visitOtherField
            if interrupted && pending.isEmpty {
                try rig.press(.text("あ"))
                pending = "あ"
                rig.clearLog()
            }
            let editing = !pending.isEmpty
            func mismatch(_ reason: Mismatch.Reason) -> Mismatch {
                Mismatch(reason: reason, editing: editing, stroke: stroke)
            }
            let input: FakeSession.Input
            var commit: String?
            switch stroke {
            case .kana, .emoji:
                let value = stroke == .kana ? "あ" : "😀"
                input = .text(value)
                pending += value
            case .reactivateDuringCommit, .reactivateDuringSend, .enter:
                if stroke != .enter {
                    let interrupt: CoreRig.Hook = { driver in
                        try #require(driver.session.reading.isEmpty)
                        try #require(driver.document.markedText != nil)
                        try driver.activate(driver.document)
                    }
                    if stroke == .reactivateDuringSend {
                        rig.duringSend = interrupt
                    } else {
                        rig.duringWrite = interrupt
                    }
                }
                input = .enter
                if editing { commit = pending }
                prefix += editing ? pending : "\n"
                pending = ""
            case .escape:
                input = .escape
                pending = ""
            case .delete:
                input = .delete
                if editing { pending.removeLast() } else if !prefix.isEmpty { prefix.removeLast() }
            case .undoAfterModifier:
                let undoCount = rig.session.undos
                try rig.press(.enter)
                guard rig.session.reading.isEmpty, original.mark == nil else { return mismatch(.session) }
                try rig.press(.modifier)
                try rig.undoLastCommit()
                guard rig.session.undos == undoCount + 1, original.markedText == pending else {
                    return mismatch(.session)
                }
                rig.clearLog()
                input = .text("い")
                pending += "い"
            case .visitOtherField:
                let old = rig.owner
                try rig.activate(other)
                try rig.notify(.deactivate(old))
                guard rig.session.reading.isEmpty else { return mismatch(.session) }
                try rig.press(.text("う"))
                try rig.press(.enter)
                otherPrefix += "う"
                guard original.markedText == pending else { return mismatch(.otherField) }
                try rig.activate(original)
                prefix += pending
                pending = "い"
                input = .text("い")
                rig.clearLog()
            }
            let handled = editing || stroke == .kana || stroke == .emoji
            let answer = try rig.press(input)
            let doc = rig.document
            let start = prefix.utf16.count
            let end = start + pending.utf16.count
            let mark: Range<Int>? = pending.isEmpty ? nil : start..<end
            if answer != (handled ? .consumed : .passThrough) { return mismatch(.answer) }
            let finishes = rig.log.filter {
                if case .finish = $0 { return true }
                return false
            }
            if finishes.count != 1 { return mismatch(.answer) }
            let expectedCommits = commit != nil || stroke == .visitOtherField ? 1 : 0
            let expectedWrites = stroke == .visitOtherField ? 2 : (handled ? 1 : 0)
            if rig.writes.count != expectedWrites || rig.log.filter({ $0 == .commit }).count != expectedCommits {
                return mismatch(.writes)
            }
            if doc !== original || other.text != otherPrefix + "欄" || other.mark != nil {
                return mismatch(.otherField)
            }
            if !doc.text.utf16.elementsEqual((prefix + pending + "後").utf16) { return mismatch(.document) }
            if doc.mark != mark || rig.session.reading != pending { return mismatch(.mark) }
            if doc.selection != end..<end { return mismatch(.caret) }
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
