// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// Protection that starts or ends while a request is sent (#257).
extension ReceiverTests {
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

    enum OffReply: CaseIterable { case result, cancel, missing }

    // Turning input off from the application ends the mark the same way
    // when protection starts or ends during the send (#257): its result, an
    // empty mark for a cancel, or the shown text when nothing came back.
    @Test(arguments: [false, true], OffReply.allCases)
    func turningOffEndsTheMarkOnceAcrossAProtectionChange(live: Bool, off: OffReply) throws {
        for change in [Change.none, .protectionStarts, .protectionEnds] {
            let (rig, event) = try prepared(.turnOff, live: live)
            let doc = rig.document
            if change == .protectionEnds { doc.secure = true }
            rig.clearLog()
            rig.duringSend = { try Self.interrupt($0, change, FakeDocument()) }
            let expected: String
            switch off {
            case .result: expected = "新"
            case .cancel: expected = ""
            case .missing: expected = "かり"
            }
            rig.converter.nextModeReply = scriptedReply(commit: off == .result ? expected : nil, mode: nil,
                                              consumed: nil, sent: off != .missing, error: nil)
            _ = try rig.drive(event, reply: nil, then: nil)
            doc.secure = false
            #expect(rig.core.mode == .direct, "\(change)")
            #expect(doc.text == "前" + expected + "後" && doc.mark == nil, "\(change)")
            #expect(rig.writes.count == 1, "\(change)")
            #expect(rig.display.page == nil, "\(change)")
        }
    }

    enum Window: CaseIterable { case none, starts, ends, onlyDuringSend }

    // A candidate click that commits its first segment (#257). Normally the
    // rest stays editable; once protection changed it has no proven place,
    // so all of it is committed at once and the session is reset. The caret
    // and Undo of the reply belong to the first part, so neither is used.
    @Test(arguments: [false, true], Window.allCases)
    func candidateSegmentCommitKeepsTheRest(live: Bool, window: Window) throws {
        let (rig, event) = try prepared(.candidate, live: live)
        let doc = rig.document
        if window == .ends { doc.secure = true }
        rig.clearLog()
        var reads = (doc.textReads, doc.selectedRangeReads)
        rig.duringSend = { _ in
            switch window {
            case .none: break
            case .starts, .onlyDuringSend: doc.secure = true
            case .ends: doc.secure = false
            }
            reads = (doc.textReads, doc.selectedRangeReads)
        }
        if window == .onlyDuringSend { rig.beforeWrite = { _ in doc.secure = false } }
        let offset: Int32? = window == .none ? nil : -1
        _ = try rig.drive(event, reply: scriptedReply("天気", commit: "今日は", undoID: 7, cursorOffset: offset),
                          then: nil)
        switch window {
        case .none:
            #expect(doc.text == "前今日は天気後" && doc.mark == 4..<6)
            #expect(!rig.log.contains(.reset))
        case .starts, .ends, .onlyDuringSend:
            #expect(doc.text == "前今日は天気後" && doc.mark == nil && doc.selection == 6..<6)
            #expect(rig.log.filter { $0 == .commit }.count == 1 && rig.log.filter { $0 == .reset }.count == 1)
            #expect(rig.core.phase.undoTarget == nil)
            if window != .onlyDuringSend {
                #expect(doc.textReads == reads.0 && doc.selectedRangeReads == reads.1)
            } else {
                // Protection ended before the write: the commit follows the
                // field, but reads no text seen before the change.
                #expect(doc.textReads == reads.0)
            }
        }
    }

    // Protection that changes after the plan, just before the write, does
    // not cancel an ordinary write: it is planned once more under the new
    // protection, without an Undo (decided on 2026-12-18, #257). Nothing is
    // sent to the conversion again.
    @Test(arguments: [false, true], [Route.key, .candidate, .correction, .submit])
    func writeOvertakenByProtectionIsPlannedOnceMore(live: Bool, route: Route) throws {
        for starts in [true, false] {
            let (rig, event) = try prepared(route, live: live)
            let doc = rig.document
            doc.secure = !starts
            rig.clearLog()
            var reads = (doc.textReads, doc.selectedRangeReads)
            rig.beforeWrite = { _ in
                doc.secure = starts
                reads = (doc.textReads, doc.selectedRangeReads)
            }
            let reply = route.commits ? scriptedReply(commit: "新", undoID: 7) : scriptedReply("新")
            _ = try rig.drive(event, reply: reply, then: nil)
            let sends = rig.log.filter { [.key, .candidate, .correct, .submit].contains($0) }.count
            #expect(sends == 1, "\(starts)")
            #expect(doc.text == "前新後" && doc.mark == (route.commits ? nil : 1..<2), "\(starts)")
            #expect(!rig.log.contains(.reset), "\(starts)")
            #expect(rig.core.phase.undoTarget == nil, "\(starts)")
            if starts { #expect(doc.textReads == reads.0 && doc.selectedRangeReads == reads.1, "\(starts)") }
        }
    }

    // The write planned again keeps its place but none of what the field
    // showed before protection changed: not the text, or the cursor of the
    // reply (#257). Without a change the plan carries them.
    @Test(arguments: [false, true], [false, true])
    func theWritePlannedAgainCarriesNothingSeenBefore(live: Bool, changes: Bool) throws {
        let (rig, event) = try prepared(.key, live: live)
        let doc = rig.document
        rig.clearLog()
        if changes { rig.beforeWrite = { _ in doc.secure = true } }
        _ = try rig.drive(event, reply: scriptedReply(commit: "新しい", undoID: 7, cursorOffset: -1), then: nil)
        let anchor = try #require(rig.writes.first?.anchor)
        #expect(rig.writes.count == 1 && anchor.original.location == 1 && anchor.original.length == 2)
        #expect(anchor.priorText == (changes ? nil : "かり") && anchor.commitCursorOffset == (changes ? 0 : -1))
    }

    // With no mark yet the place of a write is the selection read for it: one
    // read before the change places nothing.
    @Test(arguments: [false, true], [false, true])
    func theFirstWritePlannedAgainDropsTheSelection(live: Bool, changes: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        if changes { rig.beforeWrite = { _ in doc.secure = true } }
        try rig.key(.character, scriptedReply("か", live: live))
        let plan = try #require(rig.writes.first)
        #expect(rig.writes.count == 1 && doc.text == "前か後")
        #expect(plan.anchor?.priorSelection == (changes ? nil : DocumentRange(location: 1, length: 0)))
        #expect((plan.anchor == nil) == changes)
    }

    // Protection that begins while UNDO is sent: a failed UNDO puts nothing
    // back, as that would read the protected text. The preview stays, to be
    // proven again. Without protection the word is put back.
    @Test(arguments: [false, true], [false, true])
    func aFailedUndoInAProtectedFieldReadsAndWritesNothing(live: Bool, sent: Bool) throws {
        for starts in [false, true] {
            let rig = try CoreRig(live: live)
            let doc = rig.document
            try rig.key(.character, scriptedReply("日本", live: live))
            try rig.key(.return, scriptedReply(commit: "日本", undoID: 7))
            rig.clearLog()
            rig.duringSend = { $0.duringSend = { _ in doc.secure = starts } }
            let preview = scriptedReply("にほん", deletion: .init(offset: -2, length: 2))
            try rig.notify(.reedit(rig.owner), reply: preview,
                           then: scriptedReply(consumed: false, sent: sent, error: sent ? .success : .failure))
            #expect(rig.log.contains(.undo(7)) && doc.protectedReads == 0)
            #expect(doc.text == (starts ? "前にほん後" : "前日本後"), "\(starts)")
            #expect(rig.log.filter { $0 == .commit }.count == (starts ? 0 : 1), "\(starts)")
            #expect(rig.core.phase.isRecovering == starts, "\(starts)")
        }
    }

    // A tool result follows the same rule, when protection changes while
    // the field is looked at or just before the write (#257).
    @Test(arguments: [false, true], [false, true])
    func toolResultIsWrittenAcrossAProtectionChange(live: Bool, duringObservation: Bool) throws {
        for (starts, click) in [(true, false), (false, false), (true, true)] {
            if click && !duringObservation { continue }
            let rig = try CoreRig(live: live)
            let doc = rig.document
            doc.secure = !starts
            try rig.key(.character, scriptedReply("かり", live: live))
            if click { try rig.notify(.click(rig.owner)) }
            rig.clearLog()
            var atFlip: (Int, Int)?
            let flip = { [unowned doc] in
                doc.onMarkRead = nil
                atFlip = (doc.textReads, doc.selectedRangeReads)
                doc.secure = starts
            }
            if duringObservation { doc.onMarkRead = flip } else { rig.beforeWrite = { _ in flip() } }
            let result = scriptedReply(commit: "新", consumed: nil, undoID: 7, cursorOffset: starts ? -1 : nil)
            try rig.notify(.toolResult(rig.owner, result))
            doc.onMarkRead = nil
            let counts = try #require(atFlip)
            if starts { #expect(doc.textReads == counts.0 && doc.selectedRangeReads == counts.1) }
            if click {
                #expect(doc.text == "前かり後" && doc.mark == 1..<3 && rig.writes.isEmpty)
                #expect(rig.core.phase.undoTarget == nil)
                continue
            }
            #expect(doc.text == "前新後" && doc.mark == nil, "\(starts)")
            #expect(rig.core.phase.undoTarget == nil, "\(starts)")
            // For the reading of the mark it replaced (#402).
            #expect(rig.log.filter { $0 == .reset }.count == 1, "\(starts)")
        }
    }

    // Every change of protection is followed: a reply that arrived under a
    // changed protection, then another change before the write, still writes
    // the reply under the field's protection. A write planned again is not
    // planned a third time.
    @Test(arguments: [false, true])
    func writeFollowsEachChangeButIsPlannedAgainOnce(live: Bool) throws {
        let (rig, event) = try prepared(.key, live: live)
        let doc = rig.document
        rig.clearLog()
        rig.duringSend = { _ in doc.secure = true }
        rig.beforeWrite = { _ in doc.secure = false }
        _ = try rig.drive(event, reply: scriptedReply("新"), then: nil)
        #expect(doc.text == "前新後" && doc.mark == 1..<2)
        #expect(!rig.log.contains(.reset))

        let (again, next) = try prepared(.key, live: live)
        let field = again.document
        again.clearLog()
        // Protection flips before the write and again before the write planned again.
        again.beforeWrite = { driver in
            field.secure.toggle()
            driver.beforeWrite = { _ in field.secure.toggle() }
        }
        _ = try again.drive(next, reply: scriptedReply("新"), then: nil)
        #expect(field.text == "前かり後")
        #expect(again.log.filter { $0 == .mark }.isEmpty && again.log.contains(.reset))
    }

    // Protection that ends while the field is looked at: the field is seen
    // again and the write follows it, but the operation stays private. No
    // text is read, the conversion is told the field is protected, and the
    // write happens once without an Undo (#257).
    @Test(arguments: [false, true])
    func keyStaysPrivateWhenProtectionEndsWhileLooking(live: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("かり", live: live))
        rig.clearLog()
        let reads = (doc.textReads, doc.selectedRangeReads)
        doc.onMarkRead = { [unowned doc] in doc.secure = false; doc.onMarkRead = nil }
        try rig.key(.character, scriptedReply(commit: "新", undoID: 7))
        #expect(doc.text == "前新後" && doc.mark == nil)
        // Only the caret of the now ordinary field is seen, as for a retried
        // key (retryKeepsProtectionObservedByTheFailedKey); no text is read.
        #expect(doc.textReads == reads.0 && doc.readSpans.isEmpty)
        #expect(doc.selectedRangeReads == reads.1 + 1)
        #expect(rig.requests.last?.context.text == .protected && rig.requests.last?.precedingLength == nil)
        #expect(rig.writes.count == 1 && rig.core.phase.undoTarget == nil)
        #expect(rig.log.filter { $0 == .observe }.count == 2)
    }

    // After looking again, another change during the send is followed too.
    // The operation stays private: the conversion is told it is protected.
    @Test(arguments: [false, true])
    func changeAfterLookingAgainIsFollowed(live: Bool) throws {
        let (rig, event) = try prepared(.key, live: live)
        let doc = rig.document
        rig.clearLog()
        doc.onMarkRead = { [unowned doc] in doc.secure = true; doc.onMarkRead = nil }
        rig.duringSend = { _ in doc.secure = false }
        _ = try rig.drive(event, reply: scriptedReply("新"), then: nil)
        #expect(doc.text == "前新後" && doc.mark == 1..<2)
        #expect(rig.requests.last?.context.text == .protected)
    }

    // A located mark in an ordinary field, protection starting before a tool
    // result and ending just before its write: the write is planned again
    // from the located mark, but still offers no Undo.
    @Test(arguments: [false, true])
    func writePlannedAgainNeverOffersUndo(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("かり", live: live))
        try #require(doc.mark == 1..<3)
        doc.secure = true
        rig.beforeWrite = { _ in doc.secure = false }
        try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil, undoID: 7)))
        #expect(doc.text == "前新後" && doc.mark == nil)
        #expect(rig.core.phase.undoTarget == nil)
        // The text seen before the change does not verify the commit.
        #expect(doc.protectedReads == 0)
    }

    // Protection that starts as the key is sent and lasts is one change:
    // the reply is written under it (#257).
    @Test(arguments: [false, true])
    func protectionThatStartsAtTheSendAndLastsIsWritten(live: Bool) throws {
        let (rig, event) = try prepared(.key, live: live)
        let doc = rig.document
        rig.clearLog()
        // Protection starts as the request is sent, before its context is read.
        rig.beforeSend = { _ in doc.secure = true }
        rig.duringSend = { _ in doc.secure = true }
        _ = try rig.drive(event, reply: scriptedReply("新"), then: nil)
        #expect(doc.text == "前新後" && doc.mark == 1..<2)
        #expect(!rig.log.contains(.reset))
    }

    // A mark written after protection changed still records where it is,
    // so the next operation can commit its first part and keep the rest.
    @Test(arguments: [false, true])
    func markWrittenAcrossAChangeCanBeSplitLater(live: Bool) throws {
        let (rig, event) = try prepared(.key, live: live)
        let doc = rig.document
        rig.duringSend = { _ in doc.secure = true }
        rig.beforeWrite = { _ in doc.secure = false }
        _ = try rig.drive(event, reply: scriptedReply("新", live: live), then: nil)
        try #require(doc.text == "前新後" && doc.mark == 1..<2)
        #expect(rig.core.phase.mark?.range?.location == 1 && rig.core.phase.mark?.range?.length == 1)
        try rig.key(.character, scriptedReply("天気", commit: "今日は", live: live))
        #expect(doc.text == "前今日は天気後" && doc.mark == 4..<6)
    }

    // With no mark, the first key and a tool result are written too when
    // protection changes just before the write.
    @Test(arguments: [false, true], [false, true])
    func writeWithoutAMarkIsPlannedOnceMore(live: Bool, tool: Bool) throws {
        for starts in [true, false] {
            let doc = FakeDocument()
            doc.secure = !starts
            let rig = try CoreRig(doc, live: live)
            rig.beforeWrite = { _ in doc.secure = starts }
            if tool {
                try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil, undoID: 7)))
                #expect(doc.text == "前新後" && doc.mark == nil, "\(starts)")
                #expect(rig.core.phase.undoTarget == nil, "\(starts)")
            } else {
                try rig.key(.character, scriptedReply("あ", live: live))
                #expect(doc.text == "前あ後" && doc.mark == 1..<2, "\(starts)")
            }
            #expect(!rig.log.contains(.reset), "\(starts)")
        }
    }

    // #255: protection that starts after the edit was looked at and before
    // the request is sent keeps the request private on every route, also
    // where no text before the caret is read.
    @Test(arguments: [false, true], Route.allCases)
    func protectionBeforeTheSendKeepsTheRequestPrivate(live: Bool, route: Route) throws {
        let (rig, event) = try prepared(route, live: live)
        let doc = rig.document
        let sent = rig.requests.count
        rig.duringObservation = { _ in doc.secure = true }
        if route == .turnOff {
            rig.converter.nextModeReply = scriptedReply(commit: "新", mode: nil, consumed: nil)
            _ = try rig.drive(event, reply: nil, then: nil)
        } else {
            _ = try rig.drive(event, reply: route.commits ? scriptedReply(commit: "新") : scriptedReply("新"), then: nil)
        }
        try #require(doc.secure && rig.requests.count > sent)
        #expect(rig.requests[sent...].allSatisfy { $0.context.text == .protected })
        #expect(doc.protectedReads == 0)
    }
}

extension ReceiverTests {
    // The adapter's own check of the destination sees protection change
    // before anything is written: the write reports it as such (#268).
    @Test(arguments: [false, true], [Change.protectionStarts, .protectionEnds])
    func protectionChangedWhileLocatingTheWriteIsReported(live: Bool, change: Change) throws {
        let doc = FakeDocument("前後", selection: 1..<1)
        doc.secure = change == .protectionEnds
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("あ", live: live))
        try #require(doc.text == "前あ後" && doc.mark == 1..<2)
        rig.clearLog()
        rig.beforeWrite = { [unowned doc] _ in
            doc.onMarkRead = { [unowned doc] in
                doc.onMarkRead = nil
                doc.secure.toggle()
            }
        }
        try rig.key(.character, scriptedReply("あい", live: live))
        // Then the same key writes once under the new protection (#257).
        #expect(rig.outcomes == [.protectionChanged, .confirmed], "\(rig.outcomes)")
        let now: Protection = doc.secure ? .protected : .normal
        #expect(rig.writes.map(\.protection) == [now])
        #expect(rig.log.filter { $0 == .mark }.count == 1 && !rig.log.contains(.commit))
        #expect(doc.text == "前あい後" && doc.mark == 1..<3)
    }
}
