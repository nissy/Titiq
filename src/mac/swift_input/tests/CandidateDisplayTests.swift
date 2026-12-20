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
    fileprivate func pendingPress(_ rig: CoreRig, live: Bool) throws -> (Token, CandidateAction) {
        try rig.key(.character, Reply(TitiqPendingSuggestion(1, 7, false, live)))
        let displayed = try #require(rig.display.page)
        try #require(displayed.candidates.rows.count == 2)
        let row = displayed.candidates.rows[1]
        try #require(row.value == "橋" && rig.document.markedText == "はし")
        rig.clearLog()
        return (displayed.token, CandidateAction(list: displayed.list, kind: .submit, category: .suggestion,
                                       id: try #require(row.id), value: row.value))
    }

    fileprivate func deliverPoll(_ rig: CoreRig, _ reply: Reply) throws {
        let pending = try #require(rig.timer.reservation)
        rig.clock = pending.due
        try rig.fireTimer(reply)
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
        let (token, pressed) = try pendingPress(rig, live: live)
        try deliverPoll(rig, scriptedReply(consumed: nil, sent: false, error: .restoreFailed))
        // Hidden once by the poll itself, with no further key.
        #expect(rig.log.filter { $0 == .hide }.count == 1)
        #expect(rig.display.page == nil && rig.writes.isEmpty)
        #expect(rig.core.currentReservation == nil)
        rig.clearLog()
        if redisplay {
            try rig.notify(.click(rig.owner))
            #expect(!rig.log.contains(.show))
        }
        try rig.notify(.candidate(token, pressed))
        #expect(rig.display.page == nil && rig.requests.isEmpty && rig.writes.isEmpty)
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
        let (token, pressed) = try pendingPress(rig, live: live)
        let pending = try #require(rig.timer.reservation)
        rig.nextWriteUnconfirmed = true
        try rig.notify(.cursor(rig.owner))
        guard case .recovering = rig.core.phase else { Issue.record("no recovery \(rig.log)"); return }
        #expect(rig.log.filter { $0 == .hide }.count == 1, "\(rig.log)")
        #expect(rig.display.page == nil)
        #expect(rig.core.currentReservation == nil)
        rig.clearLog()
        rig.clock = pending.due
        try rig.notify(.correctionDue(pending.notice))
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
        let (token, pressed) = try pendingPress(rig, live: live)
        rig.nextWriteUnconfirmed = true
        try rig.key(.character, scriptedReply("はしい", live: live), character: "i")
        guard case .recovering = rig.core.phase else { Issue.record("no recovery \(rig.log)"); return }
        #expect(rig.display.page == nil)
        #expect(rig.core.currentReservation == nil)
        #expect(rig.log.filter { $0 == .hide }.count == 1, "\(rig.log)")
        rig.clearLog()
        try rig.notify(.candidate(token, pressed))
        #expect(rig.requests.isEmpty && rig.writes.isEmpty)
        #expect(!rig.log.contains(.candidate) && !rig.log.contains(.commit))
    }
}

// #238: a list keeps its identity, and a pressed row, only while the same
// list is presented again (Core.showCandidates, RendererBridge show:).
extension CandidateDisplayTests {
    enum CandidateDisplayChange: CaseIterable {
        case none, redisplay, newList, newEdit, otherField, reactivation

        var preservesAction: Bool { self == .none || self == .redisplay }
    }

    // CoreRig records the real presentation effect. This test does not
    // generate pointer events or supply renderer session UUIDs.
    @Test(arguments: [false, true], CandidateDisplayChange.allCases)
    func onlyRedisplayingTheSameCandidateListKeepsItsAction(live: Bool, change: CandidateDisplayChange) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        let page = samplePage(.conversion, ["今日"], focus: 0)
        try showCandidatePage(page, in: rig, live: live)
        let displayed = try #require(rig.display.page)
        let selected = try #require(displayed.candidates.rows.first)
        let category = try #require(displayed.candidates.category)
        let pressed = CandidateAction(list: displayed.list, kind: .select, category: category,
                                      id: try #require(selected.id), value: selected.value)
        let edit = try #require(rig.core.phase.mark?.version.edit)
        rig.clearLog()

        try changeCandidateDisplay(change, in: rig, page: page, live: live)
        let latest = try #require(rig.display.page)
        let row = try #require(latest.candidates.rows.first)
        try #require(latest.candidates.category == pressed.category && row.id == pressed.id &&
                     row.value == pressed.value)
        #expect(rig.log.filter { $0 == .show }.count == (change == .none ? 0 : 1))
        #expect((latest.token.operation == displayed.token.operation) == (change == .none))
        #expect((latest.token.owner == displayed.token.owner) == (change != .otherField && change != .reactivation))
        if change == .reactivation {
            #expect(latest.token.owner.field == displayed.token.owner.field)
            #expect(latest.token.owner.activation != displayed.token.owner.activation)
        }
        #expect((rig.core.phase.mark?.version.edit == edit) == (change != .newEdit && change != .otherField))
        if change.preservesAction {
            #expect(rig.requests.isEmpty && rig.writes.isEmpty)
        }
        let prefix = change == .newEdit ? "前今日" : "前"
        try #require(rig.document.text == prefix + "きょう後")
        rig.clearLog()

        #expect((latest.list == pressed.list) == change.preservesAction)
        let action: CandidateAction
        if change.preservesAction {
            action = pressed
        } else {
            if latest.token.owner != displayed.token.owner { try rig.notify(.candidate(displayed.token, pressed)) }
            try rig.notify(.candidate(latest.token, pressed))
            #expect(rig.log.isEmpty && rig.requests.isEmpty && rig.writes.isEmpty)
            #expect(rig.document.text == prefix + "きょう後")
            #expect(rig.core.candidate?.0 == latest.list)
            action = CandidateAction(list: latest.list, kind: pressed.kind, category: pressed.category,
                                     id: pressed.id, value: pressed.value)
        }
        try selectDisplayedCandidate(action, token: latest.token, in: rig, text: prefix + "今日後")
        if change == .otherField { #expect(first.text == "前きょう後" && first.mark == 1..<4) }
    }

    private func changeCandidateDisplay(_ change: CandidateDisplayChange, in rig: CoreRig,
                                        page: CandidatePage, live: Bool) throws {
        switch change {
        case .none: break
        case .redisplay:
            // A host event requests another presentation of the cached
            // reply; it is not the renderer's candidate press.
            try rig.notify(.click(rig.owner))
        case .newList:
            try rig.key(.space, scriptedReply("きょう", candidates: page, live: live))
        case .newEdit:
            try rig.key(.return, scriptedReply(commit: "今日", live: live))
            try showCandidatePage(page, in: rig, live: live)
        case .otherField:
            try rig.activate(FakeDocument())
            try showCandidatePage(page, in: rig, live: live)
        case .reactivation:
            try rig.deactivate()
            try rig.activate(rig.document)
        }
    }

    // A redisplay answered with a real receipt of another request, the
    // list's earlier one or one of another record for this very operation
    // and list, shows nothing: a receipt fits only its own request. Its own
    // receipt, the control, shows the next one (#370).
    @Test(arguments: [false, true])
    func anotherRequestsReceiptShowsNothing(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try showCandidatePage(samplePage(.conversion, ["今日"], focus: 0), in: rig, live: live)
        func redisplay() throws -> (Token, Presentation) {
            guard case .perform(.present(let token, let shown)) = rig.step(.click(rig.owner))
            else { throw CoreRig.Failure.unexpectedCommand }
            return (token, shown)
        }
        func request(_ shown: Presentation) throws -> CandidateRequest {
            guard case .showCandidates(let request, _, _, _) = shown else { throw CoreRig.Failure.unexpectedCommand }
            return request
        }
        func receipt(_ token: Token, _ shown: Presentation) throws -> CandidateReceipt {
            let answer = rig.presentationAnswer(token, shown)
            guard case .completed(_, .host(.candidatesPresented(_, let receipt?))) = answer
            else { throw CoreRig.Failure.unexpectedCommand }
            return receipt
        }
        let (first, shown) = try redisplay()
        let earlier = try receipt(first, shown)
        _ = rig.step(.host(first, .candidatesPresented(try request(shown).id, nil)))
        for another in [false, true] {
            let (token, later) = try redisplay()
            let awaited = try request(later)
            var stale = earlier
            if another {
                var other: CandidateRequest?
                _ = CandidateDisplay().request(token, awaited.list, awaited.reply) { other = $0; return .idle }
                stale = try receipt(token, .showCandidates(try #require(other), live: live, edit: nil, held: 0))
            }
            #expect(stale.request != awaited.id)
            _ = rig.step(.host(token, .candidatesPresented(awaited.id, stale)))
            #expect(rig.core.candidateTarget == nil && rig.core.candidate != nil)
        }
        let (last, again) = try redisplay()
        _ = rig.step(rig.presentationAnswer(last, again))
        #expect(rig.core.candidateTarget != nil, "its own receipt shows it")
    }

    // The executor shows a list only for the operation that presents it: a
    // request of another operation gets no receipt. The same list for the
    // presenting operation, the control, gets one (#370).
    @Test func aRequestOfAnotherOperationGetsNoReceipt() throws {
        let rig = try CoreRig()
        try showCandidatePage(samplePage(.conversion, ["今日"], focus: 0), in: rig, live: false)
        guard case .perform(.present(let token, .showCandidates(let awaited, _, _, _))) = rig.step(.click(rig.owner))
        else { throw CoreRig.Failure.unexpectedCommand }
        let other = Token(owner: token.owner, operation: OperationID(token.operation.rawValue + 100), edit: token.edit)
        func receipt(for owner: Token) throws -> CandidateReceipt? {
            var made: CandidateRequest?
            _ = CandidateDisplay().request(owner, awaited.list, awaited.reply) { made = $0; return .idle }
            let shown = Presentation.showCandidates(try #require(made), live: false, edit: nil, held: 0)
            guard case .completed(_, .host(.candidatesPresented(_, let receipt))) = rig.presentationAnswer(token, shown)
            else { throw CoreRig.Failure.unexpectedCommand }
            return receipt
        }
        #expect(try receipt(for: other) == nil)
        #expect(try receipt(for: token) != nil, "the presenting operation's own request is shown")
    }

    @Test(arguments: [false, true])
    func failedCandidateRedisplayRetiresTheOldAction(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try showCandidatePage(samplePage(.conversion, ["今日"], focus: 0), in: rig, live: live)
        let displayed = try #require(rig.display.page)
        let row = try #require(displayed.candidates.rows.first)
        let category = try #require(displayed.candidates.category)
        let id = try #require(row.id)
        let old = CandidateAction(list: displayed.list, kind: .select, category: category, id: id, value: row.value)
        rig.clearLog()

        let clicked = rig.step(.click(rig.owner))
        guard case .perform(.present(let token, .showCandidates(let request, _, _, _))) = clicked
        else { throw CoreRig.Failure.unexpectedCommand }
        #expect(request.list == displayed.list)
        try rig.notify(.candidate(token, old))
        #expect(rig.requests.isEmpty && rig.writes.isEmpty)
        try rig.notify(.host(token, .candidatesPresented(request.id, nil)))
        try rig.notify(.candidate(token, old))
        #expect(rig.log.isEmpty && rig.requests.isEmpty && rig.writes.isEmpty)
        #expect(rig.document.text == "前きょう後" && rig.document.mark == 1..<4)

        try rig.notify(.click(rig.owner))
        let page = try #require(rig.display.page)
        #expect(rig.log.filter { $0 == .show }.count == 1)
        #expect(page.list != displayed.list)
        rig.clearLog()
        try rig.notify(.candidate(page.token, old))
        #expect(rig.log.isEmpty && rig.requests.isEmpty && rig.writes.isEmpty)
        let fresh = CandidateAction(list: page.list, kind: .select, category: category, id: id, value: row.value)
        try selectDisplayedCandidate(fresh, token: page.token, in: rig, text: "前今日後")
    }

    private func showCandidatePage(_ page: CandidatePage, in rig: CoreRig, live: Bool) throws {
        try rig.key(.character, scriptedReply("きょう", candidates: page, live: live))
    }

    private func selectDisplayedCandidate(_ action: CandidateAction, token: Token,
                                          in rig: CoreRig, text: String) throws {
        // An ignored action has no reply to consume. Expose the dispatch
        // count rather than reporting a failure of the reply fixture.
        do {
            try rig.notify(.candidate(token, action), reply: scriptedReply(action.value))
        } catch CoreRig.Failure.unusedReply {
            Issue.record("Expected one candidate request; the reply was unused (\(rig.requests.count) requests).")
            return
        }
        #expect(rig.log.filter { $0 == .candidate }.count == 1)
        let request = try #require(rig.requests.first)
        guard case .candidate(let sent) = request.kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(rig.requests.count == 1 && request.token.owner == token.owner)
        #expect(sent.list == action.list && sent.id == action.id && sent.category == action.category)
        #expect(rig.writes.count == 1)
        #expect(rig.document.text == text && rig.document.markedText == action.value)
        #expect(!rig.log.contains(.commit))
    }

    // Leaving the field retires a shown list in the Core itself, before any
    // redisplay: an activation that has not presented the list again does
    // not let the old ID or press through.
    @Test(arguments: [false, true])
    func leavingRetiresTheShownListBeforeTheFieldReturns(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try showCandidatePage(samplePage(.conversion, ["今日"], focus: 0), in: rig, live: live)
        let page = try #require(rig.display.page)
        #expect(rig.core.shownCandidates(for: page.token)?.0 == page.list)
        try rig.deactivate()
        let back = Owner(controller: rig.owner.controller, field: rig.owner.field,
                         activation: ActivationID(99))
        // The activation starts but has not presented anything yet.
        guard case .perform = rig.step(.activate(back, live: rig.liveFields)) else {
            Issue.record("activation did not start")
            return
        }
        let token = Token(owner: back, operation: OperationID(0), edit: nil)
        #expect(rig.core.shownCandidates(for: token) == nil)
        #expect(rig.core.candidate?.0 == page.list)
    }

    enum PollChange: CaseIterable { case none, otherRow, session, generation, missingDisplay }

    @Test(arguments: [false, true], PollChange.allCases)
    func onlyTheSamePendingSuggestionKeepsThePress(live: Bool, change: PollChange) throws {
        let rig = try CoreRig(live: live)
        let (_, pressed) = try pendingPress(rig, live: live)
        var reply = Reply(TitiqPendingSuggestion(change == .session ? 2 : 1,
                                                 change == .generation ? 8 : 7, change == .otherRow, live))
        if change == .missingDisplay { reply.renderData = nil }
        try deliverPoll(rig, reply)
        let displayed = try #require(rig.display.page)
        #expect((displayed.list == pressed.list) == (change == .none))
        #expect(!rig.log.contains(.commit) && rig.document.markedText == "はし")
        rig.clearLog()
        if change != .none {
            try rig.notify(.candidate(displayed.token, pressed))
            #expect(rig.log.isEmpty && rig.requests.isEmpty && rig.writes.isEmpty)
            #expect(rig.document.text == "前はし後" && rig.document.markedText == "はし")
            return
        }
        try rig.notify(.candidate(displayed.token, pressed), reply: scriptedReply(commit: pressed.value))
        #expect(rig.requests.count == 1 && rig.log.filter { $0 == .candidate }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.document.text == "前橋後" && rig.document.mark == nil)
        try rig.press(.text("い"), character: "i")
        try rig.press(.enter)
        #expect(rig.document.text == "前橋い後" && rig.document.mark == nil)
    }
}
