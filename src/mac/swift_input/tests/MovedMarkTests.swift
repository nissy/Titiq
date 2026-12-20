// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// Where a recovery reads a mark the application moved after an interruption:
// the original range first, the moved mark only when that range was read and
// differs, and never a text that neither place shows (#282, #360).
@MainActor
struct MovedMarkTests {
    // A field that became protected during the failed Return leaves the
    // anchored mark "日本" at 1..<3 for the next key to recover.
    private func interrupted(_ live: Bool) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.duringSend = { $0.document.secure = true }
        let failed = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
        try #require(try rig.key(.return, failed) == .consumed)
        try #require(rig.document.mark == 1..<3)
        rig.document.secure = false
        return rig
    }

    // What the next key's recovery finds in the field as it is now.
    private func recovery(_ rig: CoreRig) throws -> RecoveryResult {
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.recover(_, let query)) = rig.step(.host(token, .observed(rig.document.observation)))
        else { throw CoreRig.Failure.unexpectedCommand }
        return rig.resolve(query)
    }

    // #282: when the mark moved inside the original span, a contradicted
    // read of that span stops the recovery: the moved mark is not read and
    // committed instead.
    @Test(arguments: [false, true])
    func aContradictedOriginalDoesNotFallBackToTheMovedMark(live: Bool) throws {
        let rig = try interrupted(live)
        let doc = rig.document
        doc.mark = 2..<4
        doc.selection = 3..<3
        doc.answersRange = { span in
            span == DocumentRange(location: 1, length: 2) ? NSRange(location: 0, length: 2) : span.native
        }
        if case .commit = try recovery(rig) { Issue.record("committed a contradicted mark") }
    }

    // #360: an anchored mark whose original range cannot be read is not
    // looked for elsewhere, even where the moved mark shows the same text.
    @Test(arguments: [false, true])
    func anUnreadableAnchoredMarkIsNotReadWhereItMoved(live: Bool) throws {
        let rig = try interrupted(live)
        let doc = rig.document
        try doc.replace("日本", at: 3..<3)
        doc.mark = 3..<5
        doc.selection = 3..<3
        let original = try #require(DocumentRange(location: 1, length: 2))
        doc.onTextRead = { [unowned doc] in doc.readable = doc.readSpans.last != original }
        if case .commit = try recovery(rig) { Issue.record("committed the moved mark of an unread original") }
        #expect(doc.readSpans.contains(original))
        #expect(!doc.readSpans.contains { $0.location == 3 && $0.length == 2 })
    }

    // #360: when an interruption shifted the mark and neither the original
    // range nor the moved mark shows the text, nothing is committed.
    @Test(arguments: [false, true])
    func aShiftedMarkShowingOtherTextIsNotCommitted(live: Bool) throws {
        let rig = try interrupted(live)
        let doc = rig.document
        try doc.replace("東京西京", at: 1..<3)
        doc.mark = 3..<5
        doc.selection = 3..<3
        if case .commit = try recovery(rig) { Issue.record("committed a shifted mark showing other text") }
        #expect(doc.readSpans.contains { $0.location == 3 && $0.length == 2 })
    }
}
