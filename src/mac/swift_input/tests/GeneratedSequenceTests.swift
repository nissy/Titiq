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

private enum Stroke: String, CaseIterable {
    case kana, emoji, enter, escape, delete
}

private struct Mismatch: Equatable {
    enum Reason { case answer, writes, document, mark, caret }
    let reason: Reason
    let editing: Bool
    let stroke: Stroke
}

@MainActor
struct GeneratedSequenceTests {
    @Test(arguments: [false, true], [UInt64(139), 174, 20261216])
    func shortEditingSequences(live: Bool, seed: UInt64) throws {
        var generator = SplitMix64(seed: seed)
        let keys = Stroke.allCases
        let strokes = (0..<64).map { _ in keys[Int(generator.next() % UInt64(keys.count))] }
        if let failure = try replay(strokes, live: live) {
            let short = try shrink(strokes, preserving: failure, live: live)
            let trace = short.map(\.rawValue).joined(separator: ",")
            Issue.record("SplitMix64 v1 seed=\(seed) live=\(live) \(failure) sequence=\(trace)")
        }
    }

    private func replay(_ strokes: [Stroke], live: Bool) throws -> Mismatch? {
        let rig = try CoreRig(live: live)
        var prefix = "前"
        var pending = ""
        for stroke in strokes {
            rig.clearLog()
            let editing = !pending.isEmpty
            let key: KeyKind
            var commit: String?
            switch stroke {
            case .kana, .emoji:
                key = .character
                pending += stroke == .kana ? "あ" : "😀"
            case .enter:
                key = .return
                if editing { commit = pending }
                prefix += editing ? pending : "\n"
                pending = ""
            case .escape:
                key = .escape
                pending = ""
            case .delete:
                key = .delete
                if editing { pending.removeLast() } else if !prefix.isEmpty { prefix.removeLast() }
            }
            let handled = editing || key == .character
            let reply = scriptedReply(pending.isEmpty ? nil : pending, commit: commit, consumed: handled)
            let answer = try rig.key(key, reply)
            let doc = rig.document
            let start = prefix.utf16.count
            let end = start + pending.utf16.count
            let mark: Range<Int>? = pending.isEmpty ? nil : start..<end
            func mismatch(_ reason: Mismatch.Reason) -> Mismatch {
                Mismatch(reason: reason, editing: editing, stroke: stroke)
            }
            if answer != (handled ? .consumed : .passThrough) { return mismatch(.answer) }
            if rig.writes.count != (handled ? 1 : 0) || rig.log.contains(.commit) != (commit != nil) {
                return mismatch(.writes)
            }
            if !doc.text.utf16.elementsEqual((prefix + pending + "後").utf16) { return mismatch(.document) }
            if doc.mark != mark { return mismatch(.mark) }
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
