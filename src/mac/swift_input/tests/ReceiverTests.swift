// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

@MainActor
struct ReceiverTests {
    enum Route: CaseIterable {
        case key, candidate, conversion, correction, resume, kanaPair, eisuPair, submit, turnOff

        // Kana twice redraws the mark; Eisu twice, a submit and turning
        // input off commit it.
        var commits: Bool { [.eisuPair, .submit, .turnOff].contains(self) }
        var isKey: Bool { [.key, .kanaPair, .eisuPair].contains(self) }
    }
    enum Change: CaseIterable {
        case none, otherField, nestedKey, protected, protectionStarts, protectionEnds, markUnavailable
    }

    // Shows かり through the route, then returns the event that sends it.
    func prepared(_ route: Route, live: Bool) throws -> (CoreRig, Event.Kind) {
        let rig = try CoreRig(live: live)
        switch route {
        case .key:
            try rig.key(.character, scriptedReply("かり", live: live))
            return (rig, .key(rig.owner, .character))
        case .candidate, .conversion:
            let category: CandidateCategory = route == .conversion ? .conversion : .suggestion
            let page = CandidatePage(category: category, rows: [
                CandidateRow(index: 0, id: 1, value: "新", pinned: nil, pinEligible: nil)
            ], focusedIndex: route == .conversion ? 0 : nil, total: 1, pageSize: 9, position: 0)
            try rig.key(.character, scriptedReply("かり", candidates: page, live: live))
            let displayed = try #require(rig.display.page)
            let click = CandidateAction(list: displayed.list, kind: route == .conversion ? .select : .submit,
                                        category: category, id: 1, value: "新")
            return (rig, .candidate(displayed.token, click))
        case .correction:
            let callback = try #require(Reply(TitiqCorrectionReply("かり")).callback)
            if !live { try rig.key(.character, scriptedReply("かり")) }
            try rig.key(live ? .character : .space, scriptedReply("かり", callback: callback))
            let pending = try #require(rig.timer.reservation)
            rig.clock = pending.due
            return (rig, .correctionDue(pending.notice))
        case .resume:
            // A delayed command sequence from the key settings resumes the edit.
            let resume = Reply.Callback(action: .other, generation: 0, reading: "かり", delayMilliseconds: 45)
            try rig.key(.character, scriptedReply("かり", live: live))
            try rig.key(.other, scriptedReply("かり", callback: resume, live: live))
            try #require(rig.document.mark == 1..<3)
            let pending = try #require(rig.timer.reservation)
            rig.clock = pending.due
            return (rig, .correctionDue(pending.notice))
        case .kanaPair, .eisuPair:
            try rig.key(.character, scriptedReply("かり", live: live))
            let key: KeyKind = route == .kanaPair ? .kana : .eisu
            try rig.key(key)
            return (rig, .key(rig.owner, key))
        case .submit:
            try rig.key(.character, scriptedReply("かり", live: live))
            return (rig, .submit(rig.owner))
        case .turnOff:
            try rig.key(.character, scriptedReply("かり", live: live))
            return (rig, .mode(rig.owner, .direct))
        }
    }

    // EditingRoutesKeepTheSameActiveEditChecks: a key, a candidate click, a
    // correction, a resumed command sequence, Kana or Eisu twice, and a
    // submit or turning input off from the application follow one rule when
    // something happens during the send. Each writes its reply under the
    // protection it arrived with (decided on 2026-12-18, #257).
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
            let answer: Disposition?
            if route == .turnOff {
                rig.converter.nextModeReply = scriptedReply(commit: "新", mode: nil, consumed: nil)
                answer = try rig.drive(event, reply: nil, then: nil)
            } else {
                answer = try rig.drive(event, reply: reply, then: nil)
            }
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

    static func interrupt(_ driver: CoreRig, _ change: Change, _ other: FakeDocument) throws {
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

    // IgnoredCorrectionDoesNotRedrawOrReplaceTheTimer: an unused reply leaves
    // the mark and the pending correction alone.
    @Test(arguments: [false, true], [false, true])
    func unusedReplyKeepsThePendingCorrection(live: Bool, reading: Bool) throws {
        let (rig, due) = try prepared(.correction, live: live)
        let pending = try #require(rig.timer.reservation)
        rig.clearLog()
        let reply = scriptedReply(reading ? "かり" : nil, consumed: false)
        let answer = try rig.drive(.key(rig.owner, .arrow), reply: reply, then: nil)
        #expect(answer == .passThrough)
        #expect(rig.writes.isEmpty && rig.document.text == "前かり後" && rig.document.mark == 1..<3)
        #expect(!rig.log.contains(.cancel) && !rig.log.contains(.reserve))
        #expect(rig.timer.reservation?.notice == pending.notice)
        try rig.notify(due, reply: scriptedReply("仮"))
        #expect(rig.document.text == "前仮後" && rig.document.mark == 1..<2)
        #expect(!rig.log.contains(.commit))
    }

    // ReturningToAnEndedMarkCannotSubmitTheOldEdit: the application ended
    // the mark of きょう while another field was active. Returning resets
    // once, and no later press commits 今日. An end during the Enter itself
    // is enterCommitsOnlyWhileTheMarkLasts.
    enum Press: CaseIterable { case enter, direct, character, submitWhileAway, submitOnReturn }

    @Test(arguments: [false, true], Press.allCases)
    func returningToAnEndedMarkCannotCommitTheOldEdit(live: Bool, press: Press) throws {
        let rig = try CoreRig(live: live)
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
        case .submitOnReturn: try rig.notify(.submit(rig.owner))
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
    enum End: CaseIterable { case never, reportedAtEnd, duringTheReply, atTheWriteCheck }

    @Test(arguments: [false, true], End.allCases)
    func enterCommitsOnlyWhileTheMarkLasts(live: Bool, end: End) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("この箸", live: live))
        let doc = rig.document
        rig.clearLog()
        switch end {
        case .never: break
        case .reportedAtEnd:
            try rig.notify(.click(rig.owner))
            doc.reportedMark = .reportedMark(location: 4, length: 3)
            doc.onReplaced = { [weak doc] _, _ in doc?.reportedMark = nil }
        case .duringTheReply: rig.duringSend = { _ in doc.mark = nil }
        case .atTheWriteCheck:
            rig.beforeWrite = { [unowned doc] _ in
                doc.onMarkRead = { [unowned doc] in doc.onMarkRead = nil; doc.mark = nil }
            }
        }
        #expect(try rig.key(.return, scriptedReply(commit: "この箸")) == .consumed)
        doc.onMarkRead = nil
        #expect(doc.text == "前この箸後" && doc.mark == nil && doc.selection == 4..<4)
        let survives = end == .never || end == .reportedAtEnd
        #expect(rig.log.filter { $0 == .commit }.count == (survives ? 1 : 0), "\(rig.log)")
        #expect(rig.log.filter { $0 == .reset }.count == (survives ? 0 : 1), "\(rig.log)")
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == "前この箸い後" && doc.mark == 4..<5)
    }

    // NewPreeditDuringCommitSurvivesTheOldResponse. A key nested in the
    // commit's own call goes to the application. One nested before the write
    // follows the word, which the old controller lost (#258). The session is
    // reset once in both.
    @Test(arguments: [false, true], [false, true])
    func aKeyNestedInACommitKeepsTheWord(live: Bool, afterWrite: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("この箸", live: live))
        let doc = rig.document
        rig.clearLog()
        var inner: Disposition?
        let nested: CoreRig.Hook = {
            inner = try $0.key(.character, afterWrite ? nil : scriptedReply("あ", live: live), character: "a")
        }
        if afterWrite { rig.afterWrite = nested } else { rig.beforeWrite = nested }
        #expect(try rig.key(.return, scriptedReply(commit: "この箸")) == .consumed)
        #expect(inner == (afterWrite ? .passThrough : .consumed))
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(doc.text == (afterWrite ? "前この箸a後" : "前この箸あ後") && doc.markedText == (afterWrite ? nil : "あ"))
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == (afterWrite ? "前この箸aい後" : "前この箸い後") && doc.markedText == "い")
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
            let nested = { [unowned rig] in
                do { try rig.key(.character, scriptedReply("い", live: live)) } catch { failure = error }
            }
            if !atQuery {
                rig.duringSend = { _ in nested() }
            } else if protected {
                doc.onMarkRead = { [unowned doc] in doc.onMarkRead = nil; nested() }
            } else {
                doc.onSelectedRangeRead = { [unowned doc] in doc.onSelectedRangeRead = nil; nested() }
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
        try rig.key(.character, scriptedReply(commit: "日本", undoID: 42, live: live))
        rig.clearLog()
        let doc = rig.document
        var inner: Disposition?
        var failure: Error?
        rig.afterWrite = { [unowned doc] driver in
            doc.onMarkRead = { [unowned doc, unowned driver] in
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
    // While UNDO is being confirmed, a nested key must not replace the
    // preview or be replayed. The user can type it again after UNDO (#258).
    enum Confirmation: CaseIterable { case before, sending, disconnected }

    @Test(arguments: [false, true], Confirmation.allCases)
    func newKeyWhileUndoIsSentPreservesThePreview(live: Bool, confirmation: Confirmation) throws {
        let beforeSend = confirmation == .before
        let rig = try CoreRig(FakeDocument("前後", selection: 1..<1), live: live)
        try rig.key(.character, scriptedReply(commit: "日本", undoID: 42, live: live))
        rig.clearLog()
        let doc = rig.document
        var inner: Disposition?
        rig.duringSend = { preparing in
            try #require(preparing.log.last == .prepareUndo(42))
            let interrupt: CoreRig.Hook = { confirming in
                try #require(confirming.log.contains(.undo(42)) == !beforeSend)
                try #require(confirming.document.markedText == "にほん")
                inner = try confirming.key(.character, character: "t")
            }
            if beforeSend { preparing.beforeSend = interrupt } else { preparing.duringSend = interrupt }
        }
        let preview = scriptedReply("にほん", deletion: .init(offset: -2, length: 2), live: live)
        try rig.notify(.reedit(rig.owner), reply: preview, then: confirmation == .disconnected
                       ? scriptedReply(sent: false) : preview)
        #expect(inner == .consumed)
        #expect(rig.log.filter { $0 == .undo(42) }.count == 1)
        if confirmation == .disconnected {
            #expect(rig.log.contains(.reset) && !rig.log.contains(.delegate) && !rig.log.contains(.key))
            try #require(doc.text == "前日本後" && doc.mark == nil && doc.selection == 3..<3)
            try rig.key(.character, scriptedReply("t", live: live), character: "t")
            #expect(doc.text == "前日本t後" && doc.mark == 3..<4)
            return
        }
        #expect(!rig.log.contains(.reset))
        #expect(!rig.log.contains(.delegate))
        #expect(!rig.log.contains(.key))
        #expect(doc.text == "前にほん後" && doc.mark == 1..<4)
        let retry = try rig.key(.character, scriptedReply("にほんt", live: live), character: "t")
        #expect(retry == .consumed)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(doc.text == "前にほんt後" && doc.mark == 1..<5)
    }

    // undoNeverGuessesBetweenIdenticalSpans, protection starting while the
    // mark of the first 日本 is reported and ending after the insert: no text
    // is read, and neither identical 日本 is offered for Undo.
    @Test(arguments: [false, true])
    func protectionAtTheMarkReportLeavesIdenticalWordsAlone(live: Bool) throws {
        let doc = FakeDocument("日本", selection: 0..<0)
        let rig = try CoreRig(doc, live: live)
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

extension ReceiverTests {
    enum Late: CaseIterable { case submit, cursor, correction }

    @Test(arguments: [false, true], Late.allCases)
    func anEndedWordCannotReplaceTheNewSelection(live: Bool, late: Late) throws {
        for click in [false, true] {
            for secure in [false, true] {
                for zero in [false, true] {
                    let (rig, due) = try prepared(late == .correction ? .correction : .candidate, live: live)
                    let doc = rig.document
                    doc.secure = secure
                    let reads = (doc.textReads, doc.selectedRangeReads)
                    rig.clearLog()
                    if click { try rig.notify(.click(rig.owner)) }
                    doc.mark = nil
                    doc.selection = 3..<4
                    doc.reportedMark = zero ? .reportedMark(location: 3, length: 0) : .absent
                    switch late {
                    case .submit: try rig.notify(.submit(rig.owner))
                    case .cursor: try rig.notify(.cursor(rig.owner))
                    case .correction: try rig.notify(due)
                    }
                    #expect(doc.text == "前かり後" && doc.mark == nil && doc.selection == 3..<4)
                    #expect(rig.writes.isEmpty && !rig.log.contains(.submit))
                    if secure { #expect(doc.textReads == reads.0 && doc.selectedRangeReads == reads.1) }
                }
            }
        }
    }
}
