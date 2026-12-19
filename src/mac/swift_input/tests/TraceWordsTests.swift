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

    @Test func eachCompletionIsNamedByItsAnswer() {
        let host: [(HostAnswer, String)] = [
            (.settingsRefreshed(nil), "settingsRefreshed"), (.observed(.changed), "observed"),
            (.recovered(.ended(.absent)), "recovered"), (.checked(.unavailable), "checked"),
            (.readSelection(.normal, .absent), "readSelection"), (.externalDone, "externalDone"),
            (.presented(succeeded: true), "presented"), (.scheduled(ReservationID(1), succeeded: true), "scheduled")
        ]
        for (answer, word) in host {
            #expect(Trace.event(.completed(token, .host(answer))) == word)
        }
        #expect(Trace.event(.completed(token, .prepared(succeeded: true))) == "prepared")
        #expect(Trace.event(.completed(token, .server(RequestID(3), .cancelledBeforeCall))) == "cancelledBeforeCall")
        #expect(Trace.event(.key(token.owner, .character)) == "key")
    }

    @Test func eachWriteOutcomeIsNamedByItsCase() {
        let outcomes: [(WriteOutcome, String)] = [
            (.undo(UndoMarkResult()), "undo"), (.insertedAtEnd, "insertedAtEnd"),
            (.unlocatedPrefix, "unlocatedPrefix"), (.notAttempted, "notAttempted"),
            (.protectionChanged, "protectionChanged"), (.unproven, "unproven"), (.confirmed, "confirmed"),
            (.prefix(.unknown), "prefix(\(TitiqSplitOrigin.unknown.rawValue))"),
            (.targetChanged, "targetChanged"), (.unconfirmed, "unconfirmed")
        ]
        for (outcome, word) in outcomes {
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

    @Test func aRequestIsNamedByItsKind() {
        let settings = InputSettings(mode: .hiragana, liveConversion: false,
                                     correctionContext: true, yenAsBackslash: false)
        let context = RequestContext(settings: settings, capabilities: [], text: .protected, privateInput: nil)
        let request = Request(token: token, id: RequestID(4), kind: .submit, revision: 0, context: context)
        #expect(Trace.step(.perform(.send(request))) == "send id=4 kind=submit")
        #expect(Trace.step(.idle) == "idle")
    }
}
