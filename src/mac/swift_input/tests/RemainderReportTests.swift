// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The application can move its caret or its mark while we read them. Only the
// last report before the write counts, and it has to name the destination.
@MainActor
struct RemainderReportTests: RemainderFixture {
    // A reported mark contradicts the destination even if the caret is
    // unreadable. A hidden report contradicts nothing, so the key still waits.
    @Test(arguments: [false, true], [false, true])
    func reportedMarkOutweighsAnUnreadableCaret(live: Bool, atWrite: Bool) throws {
        let reports: [(ObservedRange, waits: Bool)] = [
            (try mark(1, 2), false), (try mark(3, 1), false), (try mark(3, 0), true),
            (.absent, true), (.unavailable, true)
        ]
        for (report, waits) in reports {
            for key in [KeyKind.return, .space, .delete, .tab, .other] {
                let rig = try unplaced(live)
                let doc = rig.document
                let hide = {
                    doc.reportedMark = report
                    doc.reportedSelection = .unavailable
                }
                if atWrite {
                    doc.reportedSelection = nil
                    rig.beforeWrite = { (_: CoreRig) in hide() }
                } else { hide() }
                // A conflicting mark retires the suffix but still protects
                // the original word against a native replacement (#220).
                let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
                #expect(answer == .consumed && rig.core.hasRemainder, "\(report) \(key)")
                #expect(pending(rig) == (waits ? "箸" : nil), "\(report) \(key)")
                #expect(rig.writes.isEmpty && doc.text == "前この後", "\(report) \(key)")
            }
        }
    }

    // The latest report decides. One taken before the check neither waits nor
    // drops anything on its own, whichever of the two reports it was.
    @Test(arguments: [false, true])
    func reportsBeforeTheCheckDoNotDecide(live: Bool) throws {
        for key in [KeyKind.return, .character] {
            let rig = try unplaced(live)
            let doc = rig.document
            rig.beforeWrite = { (_: CoreRig) in doc.reportedSelection = nil }
            let typing = key == .character
            try rig.key(key, typing ? scriptedReply("箸い", live: live) : scriptedReply(commit: "箸", live: live))
            #expect(doc.text == (typing ? "前この箸い後" : "前この箸後"), "\(key)")
            #expect(rig.log.filter { $0 == .mark }.count == (typing ? 2 : 1), "\(key)")
        }
        // A mark seen first and then hidden still never allows a write. The
        // latest report contradicts nothing, so the key waits.
        for readable in [false, true] {
            let rig = try unplaced(live)
            let doc = rig.document
            doc.reportedMark = try mark(1, 2)
            rig.beforeWrite = { (_: CoreRig) in
                doc.reportedMark = .unavailable
                doc.reportedSelection = readable ? nil : .unavailable
            }
            let answer = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
            #expect(answer == .consumed && pending(rig) == "箸", "\(readable)")
            #expect(rig.writes.isEmpty && doc.text == "前この後")
        }
    }

    // When only the first look fails, every key acts as if it had succeeded.
    @Test(arguments: [false, true], [KeyKind.escape, .eisu, .kana, .arrow])
    func keyActsAlikeOnceTheCheckReadsTheCaret(live: Bool, key: KeyKind) throws {
        func press(readable: Bool) throws -> [String] {
            let rig = try unplaced(live)
            let doc = rig.document
            if readable { doc.reportedSelection = nil }
            rig.beforeWrite = { (_: CoreRig) in doc.reportedSelection = nil }
            rig.converter.replyIfKeySent = scriptedReply("箸", live: live)
            let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(rig.log.filter { $0 == .mark }.count >= 1)
            return [String(describing: answer), doc.text, String(describing: doc.mark),
                    "\(rig.core.mode)", "\(rig.log)"]
        }
        #expect(try press(readable: false) == press(readable: true))
    }

    // A hidden mark never proves that the old one ended, even at the right
    // caret: the rest waits. While it is still hidden at the next key, and
    // everything else agrees, that key commits the rest and no more (#435).
    @Test(arguments: [false, true], [KeyKind.return, .space, .tab, .other])
    func hiddenMarkKeepsTheRemainderForOneKey(live: Bool, key: KeyKind) throws {
        for reported in [false, true] {
            let rig = try unplaced(live)
            let doc = rig.document
            doc.reportedMark = .unavailable
            doc.reportedSelection = nil
            let first = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(first == .consumed && pending(rig) == "箸")
            #expect(rig.writes.isEmpty && doc.text == "前この後")
            if reported {
                doc.reportedMark = nil
                rig.duringSend = { #expect($0.document.text == "前この箸後" && $0.document.mark == 3..<4) }
            }
            let answer = try rig.key(key, reported ? scriptedReply("端", live: live) : nil)
            #expect(answer == .consumed && !rig.core.hasRemainder)
            #expect(doc.text == (reported ? "前この端後" : "前この箸後") && doc.mark == (reported ? 3..<4 : nil))
        }
    }

    // The last report decides. One taken before the text was read neither
    // allows a write nor delays it.
    @Test(arguments: [false, true], [false, true])
    func lastReportOfTheMarkDecides(live: Bool, ends: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        var reads = 0
        rig.beforeWrite = { [unowned doc] (_: CoreRig) in
            doc.reportedMark = ends ? .unavailable : nil
            doc.onTextRead = { [unowned doc] in
                reads += 1
                doc.reportedMark = ends ? nil : .unavailable
            }
        }
        rig.duringWrite = { _ in doc.onTextRead = nil }
        let reply = ends ? scriptedReply(commit: "箸", live: live) : nil
        let answer = try rig.drive(.key(rig.owner, .return), reply: reply, then: nil)
        doc.onTextRead = nil
        #expect(reads == 1 && answer == .consumed)
        #expect(pending(rig) == (ends ? nil : "箸"))
        #expect(rig.log.filter { $0 == .mark }.count == (ends ? 1 : 0))
        #expect(doc.text == (ends ? "前この箸後" : "前この後"))
    }

    // Waiting needs every other check to pass, whether the mismatch was there
    // when the key arrived or appeared before the check.
    @Test(arguments: [false, true], [false, true])
    func hiddenMarkDoesNotExcuseAnotherMismatch(live: Bool, atWrite: Bool) throws {
        let changes: [(CoreRig) throws -> Void] = [
            { try $0.document.replace("その", at: 1..<3); $0.document.selection = 3..<3 },
            { $0.document.readable = false },
            { $0.document.selection = 4..<4 },
            { $0.document.reportedMark = try self.mark(1, 2) },
            // The prefix and the caret still match, but the length does not.
            { try $0.document.replace("後ろ", at: 3..<4); $0.document.selection = 3..<3 }
        ]
        for (index, change) in changes.enumerated() {
            let rig = try unplaced(live)
            let doc = rig.document
            doc.reportedSelection = nil
            doc.reportedMark = .unavailable
            if atWrite { rig.beforeWrite = change } else { try change(rig) }
            let answer = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
            if index == 3 {
                #expect(answer == .consumed && rig.core.hasRemainder && pending(rig) == nil)
                // The next key gives the rest up: the caret is not its own.
                doc.reportedMark = .unavailable
                doc.reportedSelection = .unavailable
                #expect(try rig.drive(.key(rig.owner, .return), reply: nil, then: nil) == .passThrough)
                #expect(doc.text == "前この後" && !rig.core.hasRemainder)
            } else {
                #expect(answer == .passThrough && !rig.core.hasRemainder, "\(index)")
            }
            #expect(rig.writes.isEmpty, "\(index)")
        }
    }

    // Only the rest waits. Each way out still works while the report is hidden.
    @Test(arguments: [false, true])
    func hiddenMarkNeverTrapsTheUser(live: Bool) throws {
        for key in [KeyKind.escape, .eisu, .kana, .unmapped] {
            let rig = try unplaced(live)
            rig.document.reportedSelection = nil
            rig.document.reportedMark = .unavailable
            _ = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(!rig.core.hasRemainder && rig.writes.isEmpty, "\(key)")
            #expect(rig.document.text == "前この後", "\(key)")
        }
        // The application could still own the old mark, so it gets the letter.
        let rig = try unplaced(live)
        rig.document.reportedSelection = nil
        rig.document.reportedMark = .unavailable
        let answer = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(answer == .passThrough && !rig.core.hasRemainder && rig.writes.isEmpty)
    }

    enum Fate { case writes, waits, drops }

    struct Carets: CustomStringConvertible {
        // nil is an unreadable caret.
        let reports: [Int?], result: Fate
        var description: String { "\(reports.map { $0 ?? -1 })" }
        static let all = [
            Carets(reports: [3, 3], result: .writes), Carets(reports: [3, 4], result: .drops),
            Carets(reports: [4, 3], result: .drops), Carets(reports: [4, 3, 3, 4], result: .drops),
            Carets(reports: [nil, 3], result: .waits), Carets(reports: [3, nil], result: .waits),
            Carets(reports: [4, nil], result: .drops), Carets(reports: [nil, 4], result: .waits),
            // Nothing is read between the last check and the write.
            Carets(reports: [3, 3, 4], result: .writes), Carets(reports: [3, 3, nil], result: .writes)
        ]
    }

    private func script(_ carets: [Range<Int>?], on doc: FakeDocument) {
        var rest = carets[...]
        doc.onSelectedRangeRead = { [weak doc] in
            guard let doc, let next = rest.popFirst() else { return }
            doc.reportedSelection = next == nil ? .unavailable : nil
            if let next { doc.selection = next }
        }
    }

    @Test(arguments: Carets.all, [false, true])
    func remainderNeedsItsOwnCaretInTheLastReport(carets: Carets, ignores: Bool) throws {
        for live in [false, true] {
            let rig = try unplaced(live)
            let doc = rig.document
            doc.reportedSelection = nil
            doc.ignoresReplacement = ignores
            var caretAtWrite: Range<Int>?
            rig.beforeWrite = { _ in self.script(carets.reports.map { $0.map { $0..<$0 } }, on: doc) }
            rig.duringWrite = { _ in
                caretAtWrite = doc.selection
                doc.onSelectedRangeRead = nil
            }
            let writes = carets.result == .writes
            let reply = writes ? scriptedReply("箸", live: live) : nil
            let answer = try rig.drive(.key(rig.owner, .space), reply: reply, then: nil)
            doc.onSelectedRangeRead = nil
            #expect(answer == (carets.result == .drops ? .passThrough : .consumed))
            #expect(pending(rig) == (carets.result == .waits ? "箸" : nil))
            #expect(caretAtWrite == (writes ? 3..<3 : nil))
            #expect(doc.text == (writes ? "前この箸後" : "前この後"))
            #expect(doc.mark == (writes ? 3..<4 : nil))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func reconversionNeedsItsOwnSelectionInTheLastReport(live: Bool, returns: Bool) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        rig.beforeWrite = { _ in
            self.script(returns ? [4..<4, 1..<3, 1..<3] : [1..<3, 1..<3, 4..<4], on: doc)
        }
        rig.duringWrite = { _ in doc.onSelectedRangeRead = nil }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("にほん", live: live))
        doc.onSelectedRangeRead = nil
        #expect(doc.text == (returns ? "前にほん後" : "前日本後"))
        #expect(doc.mark == (returns ? 1..<4 : nil))
    }

    // The same reads without a move restore the rest once.
    @Test(arguments: [false, true])
    func steadyCaretRestoresTheRemainderOnce(live: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        rig.beforeWrite = { _ in self.script([3..<3, 3..<3], on: doc) }
        try rig.key(.return, scriptedReply(commit: "箸", live: live))
        #expect(doc.text == "前この箸後" && rig.log.filter { $0 == .mark }.count == 1)
        doc.onSelectedRangeRead = nil
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == "前この箸い後" && doc.mark == 4..<5)
    }

    @Test(arguments: [false, true], 1...2)
    func protectionStartingDuringTheCheckStopsTheRemainder(live: Bool, read: Int) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        var reads = 0
        rig.beforeWrite = { _ in
            doc.onSelectedRangeRead = {
                reads += 1
                if reads == read { doc.secure = true }
            }
        }
        let answer = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(reads == read && rig.writes.isEmpty)
        #expect(answer == .passThrough && !rig.core.hasRemainder)
        #expect(doc.text == "前この後" && doc.mark == nil)
    }
}

extension RemainderReportTests {
    // Once the write began, its result is the application's. Never offer it again.
    @Test(arguments: [false, true])
    func ignoredRemainderIsNotWrittenAgain(live: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        rig.nextWriteApplies = false
        _ = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(rig.outcomes.last == .unconfirmed && !rig.core.hasRemainder)
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == "前このい後")
        #expect(rig.writes.filter { if case .mark("箸", _) = $0.action { true } else { false } }.count == 1)
    }
}

extension RemainderReportTests {
    // Protection starts just before the suffix. The original key leaves
    // the unwritten rest pending. A later Return cannot use that permission.
    @Test(arguments: [false, true])
    func protectionBeforeTheSuffixSeparatesTheSplitFromTheNextReturn(live: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { driver in
            driver.beforeWrite = { $0.document.secure = true }
        }
        try split(rig, live: live)
        #expect(rig.outcomes.last == .protectionChanged && pending(rig) == "箸")
        #expect(doc.text == "前この後" && doc.mark == nil)
        #expect(rig.writes.count == 1 && !rig.log.contains(.reset))

        doc.secure = false
        rig.clearLog()
        rig.beforeWrite = { $0.document.secure = true }
        let answer = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(answer == .passThrough && !rig.core.hasRemainder)
        #expect(rig.outcomes == [.protectionChanged] && rig.writes.isEmpty)
        #expect(doc.text == "前この後" && doc.mark == nil)
    }

    // The field inserted the prefix but raised before acknowledging it.
    // The next letter must use the session's own reading after recovery.
    @Test(arguments: [false, true])
    func uncertainAppliedPrefixDoesNotReplayEitherPart(live: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.nextWriteUnconfirmed = true
        try split(rig, live: live)
        try #require(rig.outcomes == [.unconfirmed])
        try #require(doc.text == "前この後" && doc.mark == nil)
        #expect(!rig.core.hasRemainder && !rig.log.contains(.show))

        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed)
        #expect(doc.text == "前このい後" && doc.mark == 3..<4)
        #expect(rig.log.filter { $0 == .commit || $0 == .mark } == [.commit, .mark])
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == "前このい後" && doc.mark == nil)
    }

    // The field actually installed the suffix. Neither an exception nor
    // a change of protection after insertion permits a second offer.
    @Test(arguments: [false, true], [false, true])
    func appliedSuffixIsNeverOfferedTwice(live: Bool, deferred: Bool) throws {
        for raises in [false, true] {
            let rig = try deferred ? unplaced(live) : start(live, replyLive: live)
            let doc = rig.document
            let interrupt: CoreRig.Hook = { driver in
                if raises {
                    driver.nextWriteUnconfirmed = true
                } else {
                    driver.afterWrite = { $0.document.secure = true }
                }
            }
            if deferred {
                doc.reportedSelection = nil
                try interrupt(rig)
                let answer = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
                #expect(answer == .consumed && !rig.log.contains(.key))
            } else {
                rig.afterWrite = interrupt
                try split(rig, live: live)
            }
            #expect(rig.outcomes.last == (raises ? .unconfirmed : .targetChanged))
            #expect(!rig.core.hasRemainder && !rig.log.contains(.show))
            try #require(doc.text == "前この箸後" && doc.mark == 3..<4)
            doc.secure = false
            try rig.key(.character, scriptedReply("い", live: live), character: "i")
            #expect(doc.text == "前この箸い後" && doc.mark == 4..<5)
            #expect(rig.log.filter { $0 == .mark }.count == 2)
        }
    }
}
