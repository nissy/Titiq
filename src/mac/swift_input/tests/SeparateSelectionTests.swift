// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

private extension FakeDocument {
    // The application's own edit of the selection; its mark stays.
    func rewrite(at selected: Range<Int>, keeping mark: Range<Int>?, selecting selection: Range<Int>) throws {
        try replace("新", at: selected)
        self.mark = mark
        self.selection = selection
    }
}

// The user comes back to an interrupted mark with a selection elsewhere.
@MainActor
struct SeparateSelectionTests {
    enum Host: CaseIterable {
        case select, end, inside, secure, noSelection, noText, unsupported
        case moved, rewritten, newMark, changeBeforeSend, changeDuringCheck, lostSupport, reactivate
        case markEnded, otherMark, endReport, visibleWithoutText, visibleWithoutReplacement

        var fate: Fate {
            switch self {
            case .select, .end: .applied
            case .moved, .rewritten, .newMark, .changeDuringCheck, .lostSupport, .reactivate,
                 .markEnded: .stale
            case .changeBeforeSend: .unsent
            case .endReport, .otherMark, .visibleWithoutText, .visibleWithoutReplacement: .blocked
            case .inside, .secure, .noSelection, .noText, .unsupported: .refused
            }
        }
    }

    // What becomes of the first key. applied: typed over the selection. stale:
    // its reply came after a change, so nothing is written. unsent: the key
    // was consumed before conversion. blocked: delegation could replace a
    // visible mark. refused: the key is the application's.
    enum Fate { case applied, stale, unsent, blocked, refused }

    // The field the user comes back to: the old mark "きょう" (1..<4) may
    // still stand, and the selection is somewhere else.
    @MainActor
    private struct SeparateField {
        let host: Host
        let doc: FakeDocument
        let selected: Range<Int>
        let priorMark: Range<Int>?
        var atEnd: Bool { selected == 5..<5 }

        init(_ host: Host, _ doc: FakeDocument, marked: Bool) {
            self.host = host
            self.doc = doc
            selected = switch host {
            case .inside: 2..<2
            case .end: 5..<5
            default: 4..<5
            }
            priorMark = !marked ? nil : host == .otherMark ? 4..<5 : doc.mark
            doc.mark = priorMark
            doc.selection = selected
            doc.secure = host == .secure
            switch host {
            case .otherMark, .visibleWithoutText, .visibleWithoutReplacement: break
            case .endReport: doc.reportedMark = .reportedMark(location: 4, length: 3)
            default: doc.reportedMark = .unavailable
            }
            switch host {
            case .noSelection: doc.reportedSelection = .unavailable
            case .noText, .visibleWithoutText: doc.readable = false
            case .unsupported, .visibleWithoutReplacement: doc.capabilities.remove(.explicitReplacement)
            default: break
            }
        }

        // The application rewrites the selection as its mark is next asked for.
        func rewriteAtTheNextMarkQuery(_ rig: CoreRig) {
            doc.onMarkRead = { [unowned rig, unowned doc, host, selected, priorMark] in
                doc.onMarkRead = nil
                #expect(rig.log.contains(.key) == (host == .changeDuringCheck))
                do { try doc.rewrite(at: selected, keeping: priorMark, selecting: 5..<5) } catch { Issue.record(error) }
            }
        }

        // What the application does while the converter works on the key.
        func changeDuringSend(_ rig: CoreRig) throws {
            switch host {
            case .moved: doc.selection = 5..<5
            case .rewritten: try doc.rewrite(at: selected, keeping: priorMark, selecting: selected)
            case .changeDuringCheck: rewriteAtTheNextMarkQuery(rig)
            case .lostSupport: doc.capabilities.remove(.explicitReplacement)
            case .reactivate: try rig.activate(doc)
            case .markEnded: doc.reportedMark = nil
            case .newMark:
                doc.reportedMark = nil
                doc.mark = selected
            default: break
            }
        }

        func checkApplied(_ rig: CoreRig) throws {
            let range = try #require(DocumentRange(location: selected.lowerBound, length: selected.count))
            #expect(rig.writes.map(\.target) == [.selection(range)])
            #expect(doc.text == (atEnd ? "前きょう後い" : "前きょうい"))
            #expect(doc.mark == selected.lowerBound..<(selected.lowerBound + 1))
            #expect(rig.core.phase.mark?.text == "い")
        }

        // Only what the application did itself.
        func checkUntouched(_ rig: CoreRig) {
            #expect(rig.writes.isEmpty)
            let changed = host == .changeBeforeSend || host == .changeDuringCheck
            #expect(doc.text == (host == .rewritten || changed ? "前きょう新" : "前きょう後"))
            #expect(doc.mark == (host == .newMark ? selected : priorMark))
            #expect(doc.selection == (host == .moved || changed ? 5..<5 : selected))
        }
    }

    @Test(arguments: [false, true], Host.allCases.filter { $0 != .reactivate })
    func returningToASeparateSelectionRequiresAnExplicitTarget(live: Bool, host: Host) throws {
        try checkSeparateSelection(live: live, host: host)
    }

    fileprivate func checkSeparateSelection(live: Bool, host: Host) throws {
        let marks = host == .select || host == .end ? [false, true] : [host != .markEnded]
        for stillMarked in marks {
            let doc = FakeDocument()
            let rig = try CoreRig(doc, live: live)
            try rig.key(.character, scriptedReply("きょう"))
            try rig.deactivate()
            let field = SeparateField(host, doc, marked: stillMarked)
            let (reads, body) = (doc.selectedRangeReads, doc.textReads)
            rig.clearLog()
            try rig.activate(doc)
            if host == .changeBeforeSend { rig.beforeSend = { field.rewriteAtTheNextMarkQuery($0) } }
            rig.duringSend = { try field.changeDuringSend($0) }
            let fate = host.fate
            let sent = fate == .applied || fate == .stale
            let answer: Disposition?
            if fate == .blocked {
                doc.ignoresReplacement = true
                answer = try rig.key(.character, character: "i")
                #expect(!rig.log.contains(.delegate))
            } else {
                answer = try rig.drive(.key(rig.owner, .character), reply: sent ? scriptedReply("い") : nil, then: nil)
            }
            #expect(answer == (fate == .refused ? .passThrough : .consumed))
            #expect(rig.log.filter { $0 == .reset }.count == (fate == .stale ? 2 : 1))
            #expect(rig.log.filter { $0 == .key }.count == (sent ? 1 : 0))
            #expect(!rig.log.contains(.commit))
            if fate == .applied { try field.checkApplied(rig) } else { field.checkUntouched(rig) }
            if doc.secure {
                #expect(doc.selectedRangeReads == reads)
                #expect(doc.textReads == body)
            }
        }
    }
}

// An application can ignore the replacement range and replace its mark
// even when the selection is elsewhere (#284). Exercise actual delegation.
extension SeparateSelectionTests {
    private func returningToOldMark(live: Bool, ignores: Bool, selection: Range<Int>) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", live: live))
        try rig.deactivate()
        doc.selection = selection
        doc.ignoresReplacement = ignores
        rig.clearLog()
        try rig.activate(doc)
        try #require(doc.mark == 1..<4 && doc.selection == selection)
        return rig
    }

    @Test(arguments: [false, true], [false, true])
    func endingOldMarkMovesTheSelection(live: Bool, ignores: Bool) throws {
        for selected in [4..<5, 5..<5] {
            let rig = try returningToOldMark(live: live, ignores: ignores, selection: selected)
            let doc = rig.document
            let answer = try rig.key(.character, character: "i")
            #expect(answer == .consumed)
            #expect(!rig.log.contains(.delegate) && !rig.log.contains(.key))
            #expect(rig.log.filter { $0 == .commit }.count == 1)
            #expect(doc.text == "前きょう後" && doc.mark == nil && doc.selection == 4..<4)
            doc.selection = selected
            try typeAndCommit(rig, live: live, selected: selected)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func endingOldMarkKeepsTheSelection(live: Bool, ignores: Bool) throws {
        for selected in [4..<5, 5..<5] {
            let rig = try returningToOldMark(live: live, ignores: ignores, selection: selected)
            rig.afterWrite = { driver in
                try #require(driver.document.mark == nil && driver.document.text == "前きょう後")
                try #require(!driver.log.contains(.key))
                driver.document.selection = selected
            }
            #expect(try rig.key(.character, character: "i") == .consumed)
            #expect(!rig.log.contains(.delegate) && !rig.log.contains(.key))
            #expect(rig.document.text == "前きょう後" && rig.document.mark == nil)
            #expect(rig.document.selection == selected && rig.writes.count == 1)
            try typeAndCommit(rig, live: live, selected: selected)
            #expect(rig.log.filter { $0 == .commit }.count == 2)
        }
    }

    // Option+A arrives as a character without literal text. Neither that
    // nor an empty literal asks to stop after ending the old word.
    @Test(arguments: [false, true])
    func aCharacterWithoutLiteralContinuesAfterReturning(live: Bool) throws {
        for literal in [nil, ""] {
            let rig = try returningToOldMark(live: live, ignores: true, selection: 4..<5)
            rig.afterWrite = { $0.document.selection = 4..<5 }
            let answer = try rig.drive(.key(rig.owner, .character), reply: scriptedReply("å", live: live),
                                       then: nil, literal: literal)
            #expect(answer == .consumed)
            #expect(rig.log.filter { $0 == .key }.count == 1)
            #expect(rig.document.text == "前きょうå" && rig.document.mark == 4..<5)
        }
    }

    @Test(arguments: [false, true])
    func returningToASeparateSelectionStopsOnlyOnce(live: Bool) throws {
        let rig = try returningToOldMark(live: live, ignores: true, selection: 4..<5)
        rig.document.reportedSelection = .unavailable
        try checkBlockedCharacter(rig)
        try #require(rig.core.phase.stopped)
        rig.document.reportedSelection = nil
        rig.afterWrite = { $0.document.selection = 4..<5 }
        try typeAndCommit(rig, live: live, selected: 4..<5)
    }

    @Test(arguments: [false, true])
    func anUnconfirmedEndDoesNotReleaseTheOldMark(live: Bool) throws {
        let rig = try returningToOldMark(live: live, ignores: true, selection: 4..<5)
        rig.nextWriteApplies = false
        rig.nextWriteUnconfirmed = true
        #expect(try rig.key(.shiftCharacter, character: "I") == .consumed)
        #expect(!rig.log.contains(.delegate) && !rig.log.contains(.key))
        #expect(rig.writes.count == 1 && rig.core.phase.mark?.text == "きょう")
        #expect(rig.document.text == "前きょう後" && rig.document.mark == 1..<4)
    }

    private func typeAndCommit(_ rig: CoreRig, live: Bool, selected: Range<Int>) throws {
        let doc = rig.document
        let prefix = selected.isEmpty ? "前きょう後" : "前きょう"
        let answer = try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(doc.text == prefix + "い" && doc.markedText == "い")
        try rig.key(.character, scriptedReply("いう", live: live), character: "u")
        #expect(doc.text == prefix + "いう" && doc.markedText == "いう")
        try rig.key(.return, scriptedReply(commit: "いう", live: live))
        #expect(doc.text == prefix + "いう" && doc.mark == nil)
        #expect(!rig.log.contains(.delegate))
    }

    @Test(arguments: [false, true], [false, true])
    func oldMarkMovesDuringConversion(live: Bool, ignores: Bool) throws {
        let rig = try returningToOldMark(live: live, ignores: ignores, selection: 4..<5)
        rig.afterWrite = { $0.document.selection = 4..<5 }
        rig.duringSend = { driver in
            try #require(driver.log.last == .key)
            driver.document.mark = 4..<5
        }
        // Option+A has no literal. It still reaches conversion after recovery.
        let answer = try rig.drive(.key(rig.owner, .character), reply: scriptedReply("å", live: live), then: nil)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(!rig.log.contains(.mark) && !rig.log.contains(.delegate))
        #expect(rig.document.text == "前きょう後" && rig.document.mark == 4..<5)
    }

    @Test(arguments: [false, true], [false, true])
    func oldMarkWithDifferentTextIsNotOurs(live: Bool, ignores: Bool) throws {
        let rig = try returningToOldMark(live: live, ignores: ignores, selection: 4..<5)
        let doc = rig.document
        try doc.replace("あした", cursor: 3..<3)
        doc.selection = 4..<5
        let answer = try rig.key(.character, character: "i")
        #expect(answer == .consumed)
        #expect(!rig.log.contains(.key) && !rig.log.contains(.delegate))
        #expect(rig.writes.isEmpty)
        #expect(doc.text == "前あした後" && doc.mark == 1..<4 && doc.selection == 4..<5)
    }
}

extension SeparateSelectionTests {
    @Test(arguments: [false, true], [false, true])
    func protectionEndsBeforeTheSelectionMovesOutside(live: Bool, ignores: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょ", live: live))
        try #require(doc.mark == 1..<3)
        let reads = (doc.selectedRangeReads, doc.textReads)
        doc.secure = true
        try rig.key(.character, scriptedReply("きょう", live: live), character: "u")
        try #require(doc.mark == 1..<4 && doc.text == "前きょう後")
        try #require(rig.requests.last?.context.text == .protected)
        #expect(doc.selectedRangeReads == reads.0 && doc.textReads == reads.1)
        doc.secure = false
        try rig.deactivate()
        doc.selection = 4..<5
        doc.ignoresReplacement = ignores
        rig.clearLog()
        try rig.activate(doc)
        let answer = try rig.key(.character, character: "i")
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(!rig.log.contains(.key) && rig.writes.isEmpty)
        #expect(doc.text == "前きょう後" && doc.mark == 1..<4 && doc.selection == 4..<5)
        #expect(doc.protectedReads == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func protectionStartsJustAfterEndingTheOldMark(live: Bool, ignores: Bool) throws {
        let rig = try returningToOldMark(live: live, ignores: ignores, selection: 4..<5)
        let doc = rig.document
        var reads: (selection: Int, text: Int)?
        rig.afterWrite = { driver in
            try #require(driver.document.mark == nil && driver.document.text == "前きょう後")
            driver.document.selection = 4..<5
            reads = (driver.document.selectedRangeReads, driver.document.textReads)
            driver.document.secure = true
        }
        let answer = try rig.key(.character, character: "i")
        let before = try #require(reads)
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(!rig.log.contains(.key) && rig.writes.count == 1)
        #expect(doc.text == "前きょう後" && doc.mark == nil && doc.selection == 4..<5)
        #expect(doc.selectedRangeReads == before.selection && doc.textReads == before.text)
        #expect(doc.protectedReads == 0)
    }
}

extension SeparateSelectionTests {
    @Test(arguments: [false, true], [false, true])
    func visibleMarkDoesNotPermitDelegationWithoutSelectionAccess(live: Bool, ignores: Bool) throws {
        let doc = FakeDocument()
        doc.capabilities.remove(.selectedRange)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょう", live: live))
        try rig.deactivate()
        doc.selection = 4..<5
        doc.ignoresReplacement = ignores
        rig.clearLog()
        try rig.activate(doc)
        try #require(doc.mark == 1..<4 && !rig.core.capabilities.contains(.selectedRange))
        try checkBlockedCharacter(rig)
        #expect(doc.selectedRangeReads == 0 && doc.selectionReads == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func oldMarkBecomesHiddenDuringTheSelectionQuery(live: Bool, ignores: Bool) throws {
        let rig = try returningToOldMark(live: live, ignores: ignores, selection: 4..<5)
        let doc = rig.document
        var hidden = false
        defer {
            doc.onMarkRead = nil
            doc.onSelectedRangeRead = nil
        }
        doc.onMarkRead = { [unowned doc] in
            doc.onMarkRead = nil
            doc.onSelectedRangeRead = { [unowned doc] in
                doc.onSelectedRangeRead = nil
                doc.reportedMark = .unavailable
                hidden = true
            }
        }
        try checkBlockedCharacter(rig)
        #expect(hidden)
    }

    private func checkBlockedCharacter(_ rig: CoreRig) throws {
        let doc = rig.document
        let answer = try rig.key(.character, character: "i")
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(!rig.log.contains(.key) && rig.writes.isEmpty)
        #expect(doc.text == "前きょう後" && doc.mark == 1..<4 && doc.selection == 4..<5)
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func reactivationDuringSendInvalidatesTheSeparateSelection(live: Bool) throws {
        try SeparateSelectionTests().checkSeparateSelection(live: live, host: .reactivate)
    }
}
