// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqSplitMark

// The words Trace.event writes, which trace_words.awk reads, as compiled
// (#362). An answer is named by its case, never by its value, and a reply
// states no lengths while protected or private.
struct TraceWordsTests {
    private let token = Token(owner: Owner(controller: ControllerID(1), field: FieldID(1),
                                           activation: ActivationID(1)),
                              operation: OperationID(1), edit: nil)

    private func reply(privateInput: Bool? = nil) -> Reply {
        let segment = Reply.Segment(highlighted: false, value: "あい", scalarCount: 2,
                                    key: nil, pendingRoman: nil, correctedReading: nil)
        let preedit = Reply.Preedit(cursor: 2, highlightedPosition: nil, toggleable: nil, segments: [segment])
        return Reply(sent: true, sessionID: 1, error: .success, consumed: true, privateInput: privateInput,
                     mode: nil, status: nil,
                     result: .init(text: "確定", key: nil, cursorOffset: nil, undoID: nil),
                     preedit: preedit, deletion: nil, candidates: nil, callback: nil,
                     live: .init(conversion: nil, pending: nil, reading: nil, correctionPending: false,
                                 precedingTextRequestLength: nil),
                     replayKeyAfterCommit: nil)
    }

    @Test func eachCompletionIsNamedByItsAnswer() throws {
        var request: CandidateRequest?
        _ = CandidateDisplay().request(token, ListID(1), reply()) { request = $0; return .idle }
        let host: [(HostAnswer, String)] = [
            (.settingsRefreshed(nil), "settingsRefreshed"), (.observed(.changed), "observed"),
            (.recovered(.ended(.absent)), "recovered"), (.checked(.unavailable), "checked"),
            (.readSelection(.normal, .absent), "readSelection"), (.externalDone, "externalDone"),
            (.presented(succeeded: true), "presented"),
            (.candidatesPresented(try #require(request).id, nil), "candidatesPresented"),
            (.scheduled(ReservationID(1), succeeded: true), "scheduled")
        ]
        for (answer, word) in host {
            #expect(Trace.event(.completed(token, .host(answer))) == word)
        }
        #expect(Trace.event(.completed(token, .prepared(succeeded: true))) == "prepared")
        #expect(Trace.event(.completed(token, .server(RequestID(3), .cancelledBeforeCall))) == "cancelledBeforeCall")
        let owner = token.owner
        let callback = Reply.Callback(action: .other, generation: 0, reading: nil, delayMilliseconds: 0)
        let timer = CallbackReservation().reserve(token, ReservationID(1), callback, due: 0, edit: nil)
        let notice = try #require(timer.notice)
        let events: [(Event.Kind, String)] = [
            (.focus(owner, .activate(live: [])), "activate"), (.focus(owner, .deactivate), "deactivate"),
            (.input(owner, .key(.character)), "key"), (.input(owner, .native(.character)), "key"),
            (.input(owner, .modifier(.kana)), "modifier"),
            (.input(owner, .mode(.hiragana)), "mode"), (.input(owner, .submit), "submit"),
            (.input(owner, .reedit), "reedit"), (.input(owner, .click), "click"), (.input(owner, .cursor), "cursor"),
            (.input(owner, .registerWord), "registerWord"), (.input(owner, .toolResult(reply())), "toolResult"),
            (.addressed(token, .correctionDue(notice)), "correctionDue"),
            (.addressed(token, .candidate(CandidateAction(list: ListID(1), kind: .select, category: .conversion,
                                                          id: 1, value: "候補"))), "candidate")
        ]
        for (event, word) in events { #expect(Trace.event(event) == word) }
    }

    @Test func eachWriteOutcomeIsNamedByItsCase() {
        let outcomes: [(WriteOutcome, String)] = [
            (.undo(UndoMarkResult()), "undo"), (.insertedAtEnd, "insertedAtEnd"),
            (.unlocatedPrefix, "unlocatedPrefix"), (.notAttempted, "notAttempted"),
            (.occupied(.protected(mark: .unavailable)), "occupied"),
            (.protectionChanged, "protectionChanged"), (.unproven, "unproven"), (.confirmed, "confirmed"),
            (.prefix(.unknown), "prefix(\(TitiqSplitOrigin.unknown.rawValue))"),
            (.targetChanged, "targetChanged"), (.unconfirmed, "unconfirmed")
        ]
        // trace_words.awk counts only writes that reached the host.
        let notAttempted = ["notAttempted", "occupied", "unproven", "protectionChanged"]
        for (outcome, word) in outcomes {
            #expect(outcome.attempted == !notAttempted.contains(word))
            #expect(Trace.event(.completed(token, .wrote(WriteOrdinal(2), outcome))) == "wrote id=2 outcome=\(word)")
        }
    }

    @Test func aReplyStatesLengthsOnlyOutsideProtection() {
        let summary = "replied id=3 sent=true consumed=true"
        let normal = ServerAnswer.replied(reply(), protection: .normal)
        #expect(Trace.event(.completed(token, .server(RequestID(3), normal))) == summary + " commit=2 preedit=2")
        for answer: ServerAnswer in [.replied(reply(), protection: .protected),
                                     .replied(reply(), protection: nil),
                                     .replied(reply(privateInput: true), protection: .normal)] {
            #expect(Trace.event(.completed(token, .server(RequestID(3), answer))) == summary)
        }
    }

    @Test func aRequestIsNamedByItsKind() throws {
        let settings = InputSettings(mode: .hiragana, liveConversion: false,
                                     correctionContext: true, yenAsBackslash: false)
        let context = RequestContext(settings: settings, capabilities: [], text: .protected, privateInput: nil)
        let callback = Reply.Callback(action: .other, generation: nil, reading: nil, delayMilliseconds: nil)
        let action = CandidateAction(list: ListID(1), kind: .select, category: .conversion, id: 1, value: "候補")
        let range = try #require(DocumentRange(location: 0, length: 2))
        let selection = try #require(SelectedText(range: range, text: "選択"))
        let kinds: [(Request.Kind, String)] = [
            (.testKey, "testKey"), (.key, "key"), (.submit, "submit"), (.resetContext, "resetContext"),
            (.toggleKana, "toggleKana"), (.commitRaw, "commitRaw"), (.turnOn(.hiragana), "turnOn"),
            (.turnOff, "turnOff"), (.mode(.fullKatakana), "mode"), (.correct(callback), "correct"),
            (.callback(callback), "callback"), (.candidate(action), "candidate"),
            (.reconvert(selection), "reconvert"), (.prepareUndo(7), "prepareUndo"), (.undo(7), "undo")
        ]
        #expect(kinds.count == 15)
        for (kind, word) in kinds {
            let request = Request(token: token, id: RequestID(4), kind: kind, revision: 0, context: context)
            #expect(Trace.step(.perform(.send(request))) == "send id=4 kind=\(word)")
        }
        #expect(Trace.step(.idle) == "idle")
    }
}
