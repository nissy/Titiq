// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqBridge
@testable import TitiqInput

// The answer a Core-only rig gives a presentation: the executor's own,
// with the receipt of a list the host accepts (Executor.present, #370).
// The host keeps what it was shown (page and the like), but the log keeps
// only the steps the rig drives, as before the executor answered here.
extension CoreRig {
    func presentationAnswer(_ token: Token, _ presentation: Presentation) -> Event.Kind {
        let logged = log.count
        defer { log.removeSubrange(logged...) }
        return executor.present(presentation, token, executor.client ?? client(document))
    }
}

// A request no Core awaits, for answers that must answer nothing.
func strayCandidateRequest() -> CandidateRequest {
    var made: CandidateRequest?
    let token = Token(owner: Owner(controller: ControllerID(9), field: FieldID(9), activation: ActivationID(9)),
                      operation: OperationID(9), edit: nil)
    _ = CandidateDisplay().request(token, ListID(9), scriptedReply()) { made = $0; return .idle }
    guard let made else { preconditionFailure("CandidateDisplay.request makes its request") }
    return made
}

// A notice no Core awaits, for timers that must deliver nothing.
func strayDueNotice() -> DueNotice {
    let token = Token(owner: Owner(controller: ControllerID(9), field: FieldID(9), activation: ActivationID(9)),
                      operation: OperationID(9), edit: nil)
    let callback = Reply.Callback(action: .other, generation: 0, reading: nil, delayMilliseconds: 0)
    guard let notice = CallbackReservation().reserve(token, ReservationID(9), callback, due: 0, edit: nil).notice
    else { preconditionFailure("reserve gives the timer its notice") }
    return notice
}

// The transitions of CandidateDisplay that need no receipt (#238, #370).
// Only the executor makes a receipt, so a list shown by one is tested
// through it (CandidateDisplayTests, OwnershipTests).
@MainActor
struct CandidateTransitionTests {
    private let reply = scriptedReply("はし")
    private let token = Token(owner: Owner(controller: ControllerID(1), field: FieldID(1),
                                           activation: ActivationID(1)),
                              operation: OperationID(1), edit: nil)

    // Present a list as Core does, returning the request it was issued.
    private func present(_ display: CandidateDisplay, _ list: ListID, made: Bool = true) -> CandidateRequest? {
        var issued: CandidateRequest?
        _ = display.request(token, list, reply) { request in
            issued = request
            return made ? .perform(.observe(token)) : .idle
        }
        return issued
    }

    @Test func aRefusedOrForeignAnswerShowsNothing() throws {
        let display = CandidateDisplay()
        let first = try #require(present(display, ListID(1)))
        #expect(display.shown == nil && display.offered?.0 == ListID(1))
        let second = try #require(present(display, ListID(2)))
        #expect(second.id != first.id, "each request is its own")
        display.answer(first.id, nil)
        #expect(display.shown == nil && display.offered?.0 == ListID(2), "an answer to an earlier request")
        display.answer(second.id, nil)
        #expect(display.shown == nil && display.offered?.0 == ListID(2) && display.list == ListID(2))
    }

    @Test func aCallNotMadeAwaitsNothing() throws {
        let display = CandidateDisplay()
        let request = try #require(present(display, ListID(1), made: false))
        #expect(display.isEmpty)
        display.answer(request.id, nil)
        #expect(display.isEmpty)
    }

    @Test func leavingEndsTheWaitAndKeepsTheListToRedraw() {
        let display = CandidateDisplay()
        _ = present(display, ListID(1))
        display.leave()
        #expect(display.shown == nil && display.offered?.0 == ListID(1), "kept for a redisplay")
        #expect(display.withdraw() == ListID(1))
        #expect(display.isEmpty && display.shown == nil && display.list == nil)
    }

    @Test func aStagedListKeepsOnlyThePreviousToWithdraw() throws {
        let display = CandidateDisplay()
        let request = try #require(present(display, ListID(1)))
        display.stage(nil)
        #expect(display.awaitsWithdrawal && display.list == ListID(1) && display.offered == nil)
        display.answer(request.id, nil)
        #expect(display.awaitsWithdrawal, "a staged list awaits no answer")
    }
}

// #226, old 2614–2750. With no drawing data, a visible page cannot be
// issued. A suppressed page still has to reach the bridge to withdraw an
// earlier one. Refuse ownership there so no renderer process can start.
// RendererBridge_test checks the commands, including the reading alone.
extension CandidateTransitionTests {
    private final class Sink: NSObject, TitiqRendererSink {
        func receiveCandidate(_ action: TitiqCandidateAction, client: Any) {}
        func receiveToolResult(_ reply: TitiqKeyReply, client: Any) {}
    }

    enum Page: CaseIterable { case suggestion, reading, converted, focused, tab, down }

    @Test(arguments: [false, true])
    func onlyAnUnfocusedSuggestionWithoutAReadingWithdraws(live: Bool) throws {
        let link = MozcLink(sink: Sink())
        let client = NSObject()
        link.renderer.owner = { _ in true }
        try #require(link.renderer.bind(client, japaneseLayout: false))
        defer { link.renderer.deactivate(client) }
        for page in Page.allCases {
            var reachedBridge = false
            link.renderer.owner = { _ in reachedBridge = true; return false }
            var request: CandidateRequest?
            _ = CandidateDisplay().request(token, ListID(1), displayReply(page)) { request = $0; return .idle }
            let effect = Presentation.showCandidates(try #require(request), live: live, edit: nil, held: 0)
            #expect(!link.present(effect, client: client))
            #expect(reachedBridge == (live && page == .suggestion), "\(page)")
        }
    }

    private func displayReply(_ page: Page) -> Reply {
        let category: CandidateCategory = switch page {
        case .tab, .down: .prediction
        case .focused: .conversion
        case .suggestion, .reading, .converted: .suggestion
        }
        let focus: UInt32? = switch page {
        case .tab, .focused: 0
        case .down: 1
        default: nil
        }
        let rows = samplePage(category, ["ありがとう", "明日"], focus: 0).rows
        let candidates = CandidatePage(category: category, rows: rows, focusedIndex: focus,
                                       total: 2, pageSize: 9, position: 0)
        return Reply(sent: true, sessionID: 1, error: .success, consumed: true, privateInput: nil,
                     mode: .hiragana, status: nil, result: nil, preedit: page == .reading ? reply.preedit : nil,
                     deletion: nil, candidates: candidates, callback: nil,
                     live: .init(conversion: page == .converted, pending: nil, reading: page == .reading,
                                 correctionPending: nil, precedingTextRequestLength: nil),
                     replayKeyAfterCommit: nil)
    }
}
