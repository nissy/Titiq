// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

@MainActor
struct ReceiverTests {
    enum Route: CaseIterable {
        case key, candidate, correction, kanaPair, eisuPair, submit

        // Kana twice redraws the mark; Eisu twice and a submit commit it.
        var commits: Bool { self == .eisuPair || self == .submit }
        var isKey: Bool { [.key, .kanaPair, .eisuPair].contains(self) }
    }
    enum Change: CaseIterable {
        case none, otherField, nestedKey, protected, protectionStarts, protectionEnds, markUnavailable
    }

    // Shows かり through the route, then returns the event that sends it.
    private func prepared(_ route: Route, live: Bool) throws -> (CoreRig, Event.Kind) {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        switch route {
        case .key:
            try rig.key(.character, scriptedReply("かり", live: live))
            return (rig, .key(rig.owner, .character))
        case .candidate:
            let page = CandidatePage(category: .suggestion, rows: [
                CandidateRow(index: 0, id: 1, value: "新", pinned: nil, pinEligible: nil)
            ], focusedIndex: nil, total: 1, pageSize: 9, position: 0)
            try rig.key(.character, scriptedReply("かり", candidates: page, live: live))
            let (token, list, _) = try #require(rig.page)
            let click = CandidateAction(list: list, kind: .submit, category: .suggestion, id: 1, value: "新")
            return (rig, .candidate(token, click))
        case .correction:
            let callback = try #require(Reply(TitiqCorrectionReply("かり")).callback)
            if !live { try rig.key(.character, scriptedReply("かり")) }
            try rig.key(live ? .character : .space, scriptedReply("かり", callback: callback))
            let pending = try #require(rig.reservation)
            rig.now = pending.2
            return (rig, .correctionDue(pending.0, pending.1))
        case .kanaPair, .eisuPair:
            try rig.key(.character, scriptedReply("かり", live: live))
            let key: KeyKind = route == .kanaPair ? .kana : .eisu
            try rig.key(key)
            return (rig, .key(rig.owner, key))
        case .submit:
            try rig.key(.character, scriptedReply("かり", live: live))
            return (rig, .submit(rig.owner))
        }
    }

    // EditingRoutesKeepTheSameActiveEditChecks: a key, a candidate click, a
    // correction, Kana or Eisu twice and a submit from the application follow
    // one rule when something happens during the send. Each writes its reply
    // under the protection it arrived with (decided on 2026-12-18, #257).
    @Test(arguments: [false, true], Route.allCases)
    func everyRouteKeepsTheSameChecksDuringItsSend(live: Bool, route: Route) throws {
        for change in Change.allCases {
            let (rig, event) = try prepared(route, live: live)
            let doc = rig.document
            let other = FakeDocument("別欄")
            if change == .protected || change == .protectionEnds { doc.secure = true }
            rig.clearLog()
            // Count the reads made once protection applies.
            var reads = doc.textReads
            var selections = doc.selectedRangeReads
            rig.duringSend = {
                try Self.interrupt($0, change, other)
                if change == .protectionStarts { (reads, selections) = (doc.textReads, doc.selectedRangeReads) }
            }
            let reply = route.commits ? scriptedReply(commit: "新") : scriptedReply("新")
            let answer = try rig.drive(event, reply: reply, then: nil)
            #expect(answer == (route.isKey ? .consumed : nil), "\(change)")
            let written = route.commits && ![.otherField, .nestedKey].contains(change)
            #expect(rig.log.contains(.commit) == written, "\(change)")
            switch change {
            case .otherField:
                #expect(doc.text == "前かり後" && other.text == "別欄" && other.mark == nil, "\(change)")
                #expect(rig.log.filter { $0 == .reset }.count == 1, "\(change)")
            case .nestedKey:
                #expect(doc.text == "前別後" && doc.mark == 1..<2, "\(change)")
            default:
                #expect(doc.text == "前新後" && doc.mark == (route.commits ? nil : 1..<2), "\(change)")
                #expect(!rig.log.contains(.reset), "\(change)")
            }
            if change == .protected || change == .protectionStarts {
                #expect(doc.textReads == reads && doc.selectedRangeReads == selections, "\(change)")
            }
        }
    }

    private static func interrupt(_ driver: CoreRig, _ change: Change, _ other: FakeDocument) throws {
        let doc = driver.document
        switch change {
        case .none, .protected: break
        case .otherField: try driver.activate(other, deactivateFirst: false)
        case .nestedKey: try driver.key(.character, scriptedReply("別"))
        case .protectionStarts: doc.secure = true
        case .protectionEnds: doc.secure = false
        case .markUnavailable: doc.reportedMark = .unavailable
        }
    }

    // A failed restoration whose reply arrives after protection changed
    // writes nothing from the old evidence; the mark waits for its owner (#257).
    @Test(arguments: [false, true], [Route.candidate, .correction])
    func failedRestorationAfterAProtectionChangeWritesNothing(live: Bool, route: Route) throws {
        for change in [Change.protectionStarts, .protectionEnds] {
            let (rig, event) = try prepared(route, live: live)
            let doc = rig.document
            if change == .protectionEnds { doc.secure = true }
            rig.clearLog()
            rig.duringSend = { try Self.interrupt($0, change, FakeDocument()) }
            _ = try rig.drive(event, reply: scriptedReply("新", error: .restoreFailed), then: nil)
            #expect(doc.text == "前かり後" && doc.mark == 1..<3, "\(change)")
            #expect(!rig.log.contains(.commit) && !rig.log.contains(.mark), "\(change)")
            #expect(rig.core.phase.mark?.text == "かり", "\(change)")
        }
    }

    // IgnoredCorrectionDoesNotRedrawOrReplaceTheTimer: an unused reply leaves
    // the mark and the pending correction alone.
    @Test(arguments: [false, true])
    func unusedReplyKeepsThePendingCorrection(live: Bool) throws {
        let (rig, due) = try prepared(.correction, live: live)
        let pending = try #require(rig.reservation)
        rig.clearLog()
        let answer = try rig.drive(.key(rig.owner, .arrow), reply: scriptedReply(consumed: false), then: nil)
        #expect(answer == .passThrough)
        #expect(rig.writes.isEmpty && rig.document.text == "前かり後" && rig.document.mark == 1..<3)
        #expect(!rig.log.contains(.cancel) && !rig.log.contains(.reserve))
        #expect(rig.reservation?.1 == pending.1)
        try rig.notify(due, reply: scriptedReply("仮"))
        #expect(rig.document.text == "前仮後" && rig.document.mark == 1..<2)
        #expect(!rig.log.contains(.commit))
    }

    // ReturningToAnEndedMarkCannotSubmitTheOldEdit: the application ended
    // the mark of きょう while another field was active. Returning resets
    // once, and no later press commits 今日. An end during the Enter itself
    // is enterCommitsOnlyWhileTheMarkLasts.
    enum Press: CaseIterable { case enter, direct, character, submitWhileAway }

    @Test(arguments: [false, true], Press.allCases)
    func returningToAnEndedMarkCannotCommitTheOldEdit(live: Bool, press: Press) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let first = rig.document
        try rig.key(.character, scriptedReply("きょう", candidates: samplePage(.conversion, ["今日"], focus: 0), live: live))
        let away = rig.owner
        try rig.activate(FakeDocument("別"))
        if press == .submitWhileAway { try rig.notify(.submit(away)) }
        first.mark = nil
        first.selection = 4..<4
        rig.clearLog()
        try rig.activate(first)
        switch press {
        case .enter, .direct:
            let key: KeyKind = press == .enter ? .return : .directCommand
            let unused = scriptedReply(consumed: false)
            #expect(try rig.drive(.key(rig.owner, key), reply: unused, then: nil) == .passThrough)
        case .character, .submitWhileAway: try rig.key(.character, scriptedReply("い", live: live))
        }
        #expect(!rig.log.contains(.commit) && !first.text.contains("今日"), "\(first.text)")
        #expect(rig.log.filter { $0 == .reset }.count == 1, "\(rig.log)")
        if press == .character || press == .submitWhileAway {
            #expect(first.text == "前きょうい後" && first.mark == 4..<5)
        } else {
            #expect(first.text == "前きょう後" && first.mark == nil)
        }
    }

    // SameFieldCommitChecksTheMarkAgainAfterTheReply: Enter commits この箸
    // once, but not after the application ended the mark meanwhile.
    enum End: CaseIterable { case never, duringTheReply, atTheWriteCheck }

    @Test(arguments: [false, true], End.allCases)
    func enterCommitsOnlyWhileTheMarkLasts(live: Bool, end: End) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply("この箸", live: live))
        let doc = rig.document
        rig.clearLog()
        switch end {
        case .never: break
        case .duringTheReply: rig.duringSend = { _ in doc.mark = nil }
        case .atTheWriteCheck: rig.beforeWrite = { _ in doc.onMarkRead = { doc.onMarkRead = nil; doc.mark = nil } }
        }
        #expect(try rig.key(.return, scriptedReply(commit: "この箸")) == .consumed)
        doc.onMarkRead = nil
        #expect(doc.text == "前この箸後" && doc.mark == nil && doc.selection == 4..<4)
        #expect(rig.log.filter { $0 == .commit }.count == (end == .never ? 1 : 0), "\(rig.log)")
        #expect(rig.log.filter { $0 == .reset }.count == (end == .never ? 0 : 1), "\(rig.log)")
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == "前この箸い後" && doc.mark == 4..<5)
    }

    // NewPreeditDuringCommitSurvivesTheOldResponse. A key nested in the
    // commit goes to the application and the session is reset. Before the
    // write the word is lost, as in the old test, and the key is not
    // converted. A known limit until the virtual Mac shows it can happen (#258).
    @Test(arguments: [false, true], [false, true])
    func keyNestedInACommitGoesToTheApplication(live: Bool, afterWrite: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply("この箸", live: live))
        let doc = rig.document
        rig.clearLog()
        var inner: Disposition?
        let nested: CoreRig.Hook = { inner = try $0.key(.character, character: "a") }
        if afterWrite { rig.afterWrite = nested } else { rig.beforeWrite = nested }
        #expect(try rig.key(.return, scriptedReply(commit: "この箸")) == .consumed)
        #expect(inner == .passThrough)
        #expect(rig.log.filter { $0 == .commit }.count == (afterWrite ? 1 : 0))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(doc.text == (afterWrite ? "前この箸a後" : "前a後") && doc.mark == nil)
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == (afterWrite ? "前この箸aい後" : "前aい後") && doc.markedText == "い")
    }

    // ScriptSwitchCannotReplaceANewerEdit: a new key during the query or the
    // send of a kana pair wins. The pair is sent only if it started.
    @Test(arguments: [false, true], [false, true])
    func newKeyDuringAScriptSwitchWins(live: Bool, protected: Bool) throws {
        for atQuery in [true, false] {
            let rig = try CoreRig(live: live)
            let doc = rig.document
            doc.secure = protected
            try rig.key(.character, scriptedReply("あ", live: live))
            try rig.key(.kana)
            rig.clearLog()
            var failure: Error?
            let nested = { do { try rig.key(.character, scriptedReply("い", live: live)) } catch { failure = error } }
            if !atQuery {
                rig.duringSend = { _ in nested() }
            } else if protected {
                doc.onMarkRead = { doc.onMarkRead = nil; nested() }
            } else {
                doc.onSelectedRangeRead = { doc.onSelectedRangeRead = nil; nested() }
            }
            try rig.key(.kana, atQuery ? nil : scriptedReply("ア", live: live))
            doc.onMarkRead = nil
            doc.onSelectedRangeRead = nil
            #expect(failure == nil)
            #expect(rig.log.filter { $0 == .toggle }.count == (atQuery ? 0 : 1), "\(atQuery)")
            #expect(doc.text == "前い後" && doc.mark == 1..<2, "\(atQuery)")
        }
    }

    // UndoCannotConfirmOrReplaceANewerEdit while the preview is verified.
    // Here the new key first restores the verified 日本, so it is kept; the
    // old test expected only 東京.
    @Test(arguments: [false, true])
    func newKeyWhileTheUndoPreviewIsVerifiedKeepsTheWord(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply(commit: "日本", undoID: 42, live: live))
        rig.clearLog()
        let doc = rig.document
        var inner: Disposition?
        var failure: Error?
        rig.afterWrite = { driver in
            doc.onMarkRead = {
                doc.onMarkRead = nil
                do { inner = try driver.key(.character, scriptedReply("東京", live: live)) } catch { failure = error }
            }
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("よみ", deletion: .init(offset: -2, length: 2)))
        doc.onMarkRead = nil
        #expect(failure == nil && inner == .consumed)
        #expect(!rig.log.contains(.undo(42)))
        #expect(doc.text == "日本東京" && doc.mark == 2..<4)
    }

}

extension ReceiverTests {
    // A candidate click that commits its first segment (#257). Normally the
    // rest stays editable; once protection changed it has no proven place,
    // so all of it is committed without an Undo and the session is reset.
    @Test(arguments: [false, true], [Change.none, .protectionStarts, .protectionEnds])
    func candidateSegmentCommitKeepsTheRest(live: Bool, change: Change) throws {
        let (rig, event) = try prepared(.candidate, live: live)
        let doc = rig.document
        if change == .protectionEnds { doc.secure = true }
        rig.clearLog()
        rig.duringSend = { try Self.interrupt($0, change, FakeDocument()) }
        _ = try rig.drive(event, reply: scriptedReply("天気", commit: "今日は", undoID: 7), then: nil)
        doc.secure = false
        if change == .none {
            #expect(doc.text == "前今日は天気後" && doc.mark == 4..<6)
            #expect(!rig.log.contains(.reset))
        } else {
            #expect(doc.text == "前今日は天気後" && doc.mark == nil && doc.selection == 6..<6)
            #expect(rig.log.filter { $0 == .commit }.count == 1 && rig.log.filter { $0 == .reset }.count == 1)
            #expect(rig.core.phase.undoTarget == nil)
        }
    }

    // UndoCannotConfirmOrReplaceANewerEdit while Undo is sent: the new key
    // goes to the application and the session is reset. A known limit until
    // the virtual Mac shows it can happen (#258).
    @Test(arguments: [false, true])
    func newKeyWhileUndoIsSentGoesToTheApplication(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply(commit: "日本", undoID: 42, live: live))
        rig.clearLog()
        let doc = rig.document
        var inner: Disposition?
        rig.duringSend = { preparing in
            preparing.duringSend = { confirming in
                try #require(confirming.log.last == .undo(42))
                inner = try confirming.key(.character, character: "t")
            }
        }
        let preview = scriptedReply("よみ", deletion: .init(offset: -2, length: 2))
        try rig.notify(.reedit(rig.owner), reply: preview, then: preview)
        #expect(inner == .passThrough)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        // The key replaced the preview of 日本; the word is lost (#258).
        #expect(doc.text == "t" && doc.mark == nil)
    }

    // UndoNeverGuessesBetweenIdenticalSpans, protection starting while the
    // mark of the first 日本 is reported and ending after the insert: no text
    // is read, and neither identical 日本 is offered for Undo.
    @Test(arguments: [false, true])
    func protectionAtTheMarkReportLeavesIdenticalWordsAlone(live: Bool) throws {
        let doc = FakeDocument("日本", selection: 0..<0)
        let rig = try CoreRig(doc, live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply("日本", live: live))
        try #require(doc.text == "日本日本" && doc.mark == 0..<2)
        doc.onMarkRead = { [unowned doc] in
            doc.secure = true
            doc.reportedMark = DocumentRange(location: doc.selection.lowerBound, length: doc.mark?.count ?? 0)
                .map(ObservedRange.value)
        }
        rig.afterWrite = { _ in doc.secure = false }
        let reads = doc.textReads
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 42, live: live))
        doc.onMarkRead = nil
        doc.reportedMark = nil
        doc.secure = false
        #expect(doc.textReads == reads)
        try #require(doc.text == "日本日本" && doc.mark == nil)
        rig.clearLog()
        for caret in [2, 4] {
            doc.selection = caret..<caret
            try rig.notify(.reedit(rig.owner))
        }
        #expect(!rig.log.contains(.prepareUndo(42)))
        #expect(doc.text == "日本日本" && doc.mark == nil)
    }
}
