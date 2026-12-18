// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// #237: a list stops authorizing its rows once its mark enters recovery
// (Core.enterRecovery), and its window is hidden before the operation ends.
@MainActor
struct CandidateDisplayTests {
    // A pending correction with two suggestion rows over the mark "はし"; the
    // second row "橋" is the one pressed.
    private func pendingPress(_ rig: CoreRig, live: Bool) throws -> (Token, CandidateAction) {
        try rig.key(.character, Reply(TitiqPendingSuggestion(1, 7, false, live)))
        let (token, list, page) = try #require(rig.page)
        try #require(page.rows.count == 2)
        let row = page.rows[1]
        try #require(row.value == "橋" && rig.document.markedText == "はし")
        rig.clearLog()
        return (token, CandidateAction(list: list, kind: .submit, category: .suggestion,
                                       id: try #require(row.id), value: row.value))
    }

    private func deliverPoll(_ rig: CoreRig, _ reply: Reply) throws {
        let pending = try #require(rig.reservation)
        rig.now = pending.2
        try rig.notify(.correctionDue(pending.0, pending.1), reply: reply)
        let request = try #require(rig.requests.first)
        guard case .correct(let callback) = request.kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(callback.commandData?.isEmpty == false)
        #expect(rig.requests.count == 1)
    }

    // The pressed row is released after the correction failed to restore,
    // with or without a redisplay in between: nothing is requested or
    // committed, and the mark stays for the next key.
    @Test(arguments: [false, true], [false, true])
    func failedCorrectionRetiresPressedRowsWithoutFinishingTheMark(live: Bool, redisplay: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let (token, pressed) = try pendingPress(rig, live: live)
        try deliverPoll(rig, scriptedReply(consumed: nil, sent: false, error: .restoreFailed))
        // Hidden once by the poll itself, with no further key.
        #expect(rig.log.filter { $0 == .hide }.count == 1)
        #expect(rig.page == nil && rig.writes.isEmpty)
        #expect(rig.core.currentReservation == nil)
        rig.clearLog()
        if redisplay {
            try rig.notify(.click(rig.owner))
            #expect(!rig.log.contains(.show))
        }
        try rig.notify(.candidate(token, pressed))
        #expect(rig.page == nil && rig.requests.isEmpty && rig.writes.isEmpty)
        #expect(!rig.log.contains(.candidate) && !rig.log.contains(.commit))
        #expect(rig.document.text == "前はし後" && rig.document.markedText == "はし")
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == "前はしい後" && rig.document.markedText == "い")
        try rig.press(.enter)
        #expect(rig.document.text == "前はしい後" && rig.document.mark == nil)
    }

    // The control: without the failure the same press is requested and
    // committed exactly once.
    @Test(arguments: [false, true])
    func pressedRowIsSelectedOnceWithoutAFailure(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let (token, pressed) = try pendingPress(rig, live: live)
        try rig.notify(.candidate(token, pressed), reply: scriptedReply(commit: pressed.value))
        #expect(rig.requests.count == 1 && rig.log.filter { $0 == .candidate }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.document.text == "前橋後" && rig.document.mark == nil)
        try rig.press(.text("い"), character: "i")
        try rig.press(.enter)
        #expect(rig.document.text == "前橋い後" && rig.document.mark == nil)
    }

    // A redraw keeps its prior phase and candidates (interruptionTarget), so
    // only enterRecovery retires the list and the reserved correction when
    // its write is unconfirmed.
    @Test(arguments: [false, true])
    func unconfirmedRedrawRetiresTheListAndItsCorrection(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let (token, pressed) = try pendingPress(rig, live: live)
        let pending = try #require(rig.reservation)
        rig.nextWriteOutcome = .unconfirmed
        try rig.notify(.cursor(rig.owner))
        guard case .recovering = rig.core.phase else { Issue.record("no recovery \(rig.log)"); return }
        #expect(rig.log.filter { $0 == .hide }.count == 1, "\(rig.log)")
        #expect(rig.page == nil)
        #expect(rig.core.currentReservation == nil)
        rig.clearLog()
        rig.now = pending.2
        try rig.notify(.correctionDue(pending.0, pending.1))
        try rig.notify(.candidate(token, pressed))
        #expect(rig.requests.isEmpty && rig.writes.isEmpty)
        #expect(!rig.log.contains(.candidate) && !rig.log.contains(.commit))
        #expect(rig.document.markedText == "はし")
    }

    // A mark that enters recovery from an unconfirmed write, not through
    // recover(), retires the list the same way.
    @Test(arguments: [false, true])
    func unconfirmedWriteRetiresTheShownList(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let (token, pressed) = try pendingPress(rig, live: live)
        rig.nextWriteOutcome = .unconfirmed
        try rig.key(.character, scriptedReply("はしい", live: live), character: "i")
        guard case .recovering = rig.core.phase else { Issue.record("no recovery \(rig.log)"); return }
        #expect(rig.page == nil)
        #expect(rig.core.currentReservation == nil)
        #expect(rig.log.filter { $0 == .hide }.count == 1, "\(rig.log)")
        rig.clearLog()
        try rig.notify(.candidate(token, pressed))
        #expect(rig.requests.isEmpty && rig.writes.isEmpty)
        #expect(!rig.log.contains(.candidate) && !rig.log.contains(.commit))
    }
}
