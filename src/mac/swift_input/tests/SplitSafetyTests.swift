// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// mozc_imk_input_controller_test.mm at 1c4a350f6. A scripted response
// supplies the two parts, not a result for the document verification.
@MainActor
struct SplitSafetyTests {
    private func start(_ live: Bool, text: String = "この箸", secure: Bool = false,
                       replyLive: Bool? = nil) throws -> CoreRig {
        let doc = FakeDocument()
        doc.secure = secure
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply(text, live: replyLive))
        try #require(doc.mark == 1..<(1 + text.utf16.count))
        rig.clearLog()
        return rig
    }

    private func split(_ rig: CoreRig, live: Bool? = nil) throws {
        let reply = scriptedReply("箸", commit: "この",
                                  candidates: samplePage(.conversion, ["箸"], focus: 0), live: live)
        let outcome = try rig.key(.character, reply)
        #expect(outcome == .consumed)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    enum Host: CaseIterable { case sameCaret, movedCaret, selectedSuffix, protectionStarts, keepsOldText }

    @Test(arguments: [false, true], Host.allCases)
    func splitCommitNeverUsesTheMovedSelectionForItsPreedit(_ live: Bool, _ host: Host) throws {
        let rig = try start(live)
        let doc = rig.document
        var selectionReads = 0
        var textReads = 0
        let destination = host == .movedCaret ? 4..<4 :
            (host == .selectedSuffix || host == .protectionStarts ? 3..<4 : 3..<3)
        rig.afterWrite = { _ in
            if host == .keepsOldText { try doc.replace("前この箸後", at: 0..<4) }
            doc.selection = destination
            selectionReads = doc.selectedRangeReads
            textReads = doc.textReads
            if host == .protectionStarts { doc.secure = true }
        }
        try split(rig)
        if host == .sameCaret {
            #expect(doc.text == "前この箸後")
            #expect(doc.mark == 3..<4)
            #expect(rig.display.page != nil)
        } else {
            #expect(doc.text == (host == .keepsOldText ? "前この箸後" : "前この後"))
            #expect(doc.mark == nil)
            #expect(doc.selection == destination)
            #expect(rig.display.page == nil)
            #expect(!rig.log.contains(.reset))
        }
        if host == .protectionStarts {
            #expect(doc.selectedRangeReads == selectionReads)
            #expect(doc.textReads == textReads)
        }
        if host == .keepsOldText {
            // The document length on retry still belongs to the first write.
            let answer = try rig.drive(.key(rig.owner, .arrow), reply: nil, then: nil)
            #expect(answer == .passThrough)
            #expect(doc.text == "前この箸後")
            #expect(doc.mark == nil)
            #expect(!rig.log.contains(.reset))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitRecoversOnlyTheUnwrittenPartBeforeTheNextKey(live: Bool, reconnect: Bool) throws {
        enum Host { case unnotified, notified, protects }
        for host in [Host.unnotified, .notified, .protects] {
            let rig = try start(live)
            let doc = rig.document
            rig.afterWrite = { driver in
                if host == .notified { try driver.notify(.click(driver.owner)) }
                doc.secure = host == .protects
                doc.selection = 3..<4
            }
            try split(rig)
            try #require(doc.text == "前この後" && doc.mark == nil)
            let selections = doc.selectedRangeReads
            let reads = doc.textReads
            let navigation = try rig.drive(.key(rig.owner, .arrow), reply: nil, then: nil)
            #expect(navigation == .passThrough)
            #expect(doc.selection == 3..<4)
            if doc.secure {
                #expect(doc.selectedRangeReads == selections)
                #expect(doc.textReads == reads)
                doc.secure = false
            }
            doc.selection = 3..<3
            rig.duringSend = { driver in
                #expect(doc.text == "前この箸後")
                #expect(doc.mark == 3..<4)
                if reconnect {
                    driver.duringSend = { _ in
                        #expect(doc.text == "前この箸後")
                        #expect(doc.mark == nil)
                    }
                }
            }
            let answer = scriptedReply(reconnect ? "い" : "箸い")
            let failed = scriptedReply(sent: false, error: .restoreFailed)
            try rig.key(.character, reconnect ? failed : answer, then: reconnect ? answer : nil)
            #expect(doc.text == "前この箸い後")
            #expect(doc.mark == (reconnect ? 4..<5 : 3..<5))
            #expect(rig.log.filter { $0 == .key }.count == (reconnect ? 3 : 2))
            try rig.key(.return, scriptedReply(commit: reconnect ? "い" : "箸い", undoID: 2))
            #expect(doc.text == "前この箸い後")
            #expect(doc.mark == nil)
            #expect(rig.log.filter { $0 == .commit }.count == (reconnect ? 3 : 2))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitUsesTheResultCaretInUtf16(live: Bool, moves: Bool) throws {
        let rig = try start(live, text: "😀本箸")
        if moves { rig.afterWrite = { $0.document.selection = 3..<3 } }
        try rig.key(.character, scriptedReply("箸", commit: "😀本", cursorOffset: -1))
        #expect(rig.document.text == (moves ? "前😀箸本後" : "前😀本後"))
        #expect(rig.document.mark == (moves ? 3..<4 : nil))
    }

    @Test(arguments: [false, true])
    func splitCommitDoesNotFollowAReusedControllerToAnotherField(_ live: Bool) throws {
        let rig = try start(live)
        let first = rig.document
        rig.afterWrite = { $0.document.selection = 3..<4 }
        try split(rig)
        let other = FakeDocument("前この後", selection: 3..<3)
        try rig.activate(other)
        try rig.key(.character, scriptedReply("い"))
        #expect(other.text == "前このい後")
        #expect(first.text == "前この後")
        first.selection = 3..<3
        try rig.activate(first)
        try rig.key(.character, scriptedReply("う"))
        #expect(first.text == "前このう後")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitCannotResumeAfterAnotherControllerTakesFocus(live: Bool, duringInsert: Bool) throws {
        let rig = try start(live)
        let doc = rig.document
        rig.afterWrite = { driver in
            doc.selection = 3..<4
            if duringInsert { try driver.deactivate() }
        }
        try split(rig)
        if !duringInsert { try rig.deactivate() }
        doc.selection = 3..<3
        try rig.activate(doc)
        try rig.key(.character, scriptedReply("い"))
        #expect(doc.text == "前このい後")
        #expect(rig.log.filter { $0 == .reset }.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitBlocksReentrantServerRequestsDuringFirstWrite(live: Bool, duringLookup: Bool) throws {
        let rig = try start(live)
        let native: CoreRig.Hook = { driver in
            let chosen = duringLookup ? 4..<5 : 3..<4
            driver.document.selection = chosen
            let answer = try driver.drive(.key(driver.owner, .character), reply: nil, then: nil)
            #expect(answer == .passThrough)
            try driver.notify(.submit(driver.owner))
            try driver.notify(.toolResult(driver.owner, scriptedReply(commit: "箸", undoID: 2)))
            try driver.document.replace("i", at: chosen)
            driver.document.selection = 3..<3
        }
        if duringLookup { rig.beforeWrite = native } else { rig.afterWrite = native }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
        #expect(rig.document.text == (duringLookup ? "前この箸i" : "前このi"))
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == (duringLookup ? 0 : 1))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }

    @Test(arguments: [false, true])
    func splitCommitChecksTheCaretAfterReadingTheLastMark(_ live: Bool) throws {
        let rig = try start(live)
        let doc = rig.document
        doc.ignoresReplacement = true
        var read = false
        rig.afterWrite = { [doc] _ in
            doc.onTextRead = { read = true }
            doc.onMarkRead = { [weak doc] in
                if read { doc?.selection = 3..<4 }
            }
        }
        try split(rig)
        #expect(read)
        #expect(doc.text == "前この後")
        #expect(doc.selection == 3..<4)
        #expect(doc.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitBlocksReentrantRequestsWhileMarkingItsRemainder(live: Bool, deferred: Bool) throws {
        let rig = try start(live)
        let nested: CoreRig.Hook = { driver in
            #expect(driver.document.mark == 3..<4)
            driver.document.selection = 4..<5
            let answer = try driver.drive(.key(driver.owner, .character), reply: nil, then: nil)
            #expect(answer == .passThrough)
            try driver.notify(.toolResult(driver.owner, scriptedReply(commit: "箸", undoID: 2)))
            try driver.document.replace("a", at: 4..<5)
        }
        rig.afterWrite = { driver in
            if deferred { driver.document.selection = 3..<4 } else { driver.afterWrite = nested }
        }
        try split(rig)
        if deferred {
            try #require(rig.document.text == "前この後")
            rig.document.selection = 3..<3
            // The first attempt never issued a permit. Deliver the nested
            // key from the actual setMarkedText call on the following key.
            rig.afterWrite = nested
            let answer = try rig.key(.character)
            #expect(answer == .consumed)
        }
        #expect(rig.document.text == "前この箸a")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitCannotDisableTheNextFreshKey(live: Bool, secure: Bool) throws {
        let rig = try start(live, secure: secure)
        let doc = rig.document
        let selections = doc.selectedRangeReads
        let reads = doc.textReads
        rig.afterWrite = { $0.document.selection = 4..<4 }
        try split(rig)
        #expect(!rig.log.contains(.reset))
        try rig.key(.character, scriptedReply("い"))
        #expect(doc.text == "前この後い")
        #expect(doc.mark == 4..<5)
        #expect(rig.log.filter { $0 == .reset || $0 == .key } == [.key, .reset, .key])
        if secure {
            #expect(rig.requests.last?.context.text == .protected)
            #expect(doc.selectedRangeReads == selections)
            #expect(doc.textReads == reads)
        }
    }

    @Test(arguments: [false, true])
    func uncertainSuffixDoesNotBecomeAnUnwrittenRemainder(_ live: Bool) throws {
        let rig = try start(live)
        rig.afterWrite = { $0.nextWriteApplies = false }
        try split(rig)
        #expect(!rig.core.hasRemainder)
        #expect(!rig.log.contains(.show))
        #expect(rig.outcomes.last == .unconfirmed)
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.document.text == "前このい後")
        #expect(rig.document.mark == 3..<4)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }
}

extension SplitSafetyTests {
    private func committed(_ live: Bool, text: String = "日本", prefix: String = "前",
                           suffix: String = "後", offset: Int32 = 0, moveBack: Int = 0) throws -> CoreRig {
        let start = prefix.utf16.count
        let doc = FakeDocument(prefix + suffix, selection: start..<start)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("よみ"))
        if moveBack != 0 {
            rig.afterWrite = { driver in
                let position = driver.document.selection.lowerBound - moveBack
                driver.document.selection = position..<position
            }
        }
        try rig.key(.return, scriptedReply(commit: text, undoID: 42, cursorOffset: offset))
        try #require(doc.text == prefix + text + suffix)
        try #require(doc.mark == nil)
        rig.clearLog()
        return rig
    }

    private func undo(_ reading: String = "よみ", count: Int32 = 2, offset: Int32 = 0) -> Reply {
        scriptedReply(reading, deletion: .init(offset: -count - offset, length: count))
    }

    @Test(arguments: [false, true])
    func undoReplacesOnlyTheCommittedUtf16Range(_ live: Bool) throws {
        struct Row { let prefix: String, word: String, count: Int32; var offset: Int32 = 0, moveBack = 0 }
        let rows = [
            Row(prefix: "", word: "日本", count: 2), Row(prefix: "", word: "😀", count: 1),
            Row(prefix: "", word: "𠮷野", count: 2), Row(prefix: "前😀", word: "日本", count: 2),
            Row(prefix: "前😀", word: "𠮷", count: 1), Row(prefix: "前😀", word: "👩‍💻", count: 3),
            Row(prefix: "前😀", word: "あ😀𠮷野", count: 4, offset: -2, moveBack: 3),
            Row(prefix: "", word: "😀", count: 1, offset: -1, moveBack: 2),
            Row(prefix: "", word: "（）", count: 2, offset: -1)
        ]
        for row in rows {
            let (prefix, word) = (row.prefix, row.word)
            let rig = try committed(live, text: word, prefix: prefix, suffix: "🍎後",
                                    offset: row.offset, moveBack: row.moveBack)
            let response = undo(count: row.count, offset: row.offset)
            try rig.notify(.reedit(rig.owner), reply: response, then: response)
            let original = try #require(DocumentRange(location: prefix.utf16.count, length: word.utf16.count))
            #expect(rig.writes.count == 1)
            #expect(rig.writes.first?.target == .selection(original))
            #expect(rig.log.filter { $0 == .prepareUndo(42) || $0 == .mark || $0 == .undo(42) }
                    == [.prepareUndo(42), .mark, .undo(42)])
            #expect(rig.document.text == prefix + "よみ🍎後")
            #expect(rig.document.mark == original.location..<(original.location + 2))
            try rig.key(.return, scriptedReply(commit: "読み"))
            #expect(rig.document.text == prefix + "読み🍎後")
            #expect(rig.document.mark == nil)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func undoRequiresTheApplicationToAcceptTheMark(live: Bool, refuses: Bool) throws {
        let rig = try committed(live)
        rig.document.reportedMark = .absent
        rig.nextWriteApplies = !refuses
        try rig.notify(.reedit(rig.owner), reply: undo(), then: refuses ? nil : undo())
        #expect(rig.document.text == (refuses ? "前日本後" : "前よみ後"))
        #expect(rig.log.contains(.undo(42)) == !refuses)
        #expect(rig.document.mark == (refuses ? nil : 1..<3))
    }

    @Test(arguments: [false, true], [false, true])
    func undoRequiresTheSameTextInsideTheMark(live: Bool, atCaret: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        rig.afterWrite = { _ in
            try doc.replace("東京", at: 1..<3, cursor: 2..<2)
            if atCaret { doc.reportedMark = .value(try #require(DocumentRange(location: 3, length: 2))) }
        }
        try rig.notify(.reedit(rig.owner), reply: undo())
        #expect(!rig.log.contains(.undo(42)))
        #expect(doc.text == "前東京後")
        #expect(doc.mark == nil)
        doc.reportedMark = nil
        doc.selection = 4..<4
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(doc.text == "前東京後う")
    }

    @Test(arguments: [false, true])
    func undoWithAReportedMarkButNoMarkedSubstring(_ live: Bool) throws {
        let rig = try committed(live)
        rig.afterWrite = { $0.document.readable = false }
        try rig.notify(.reedit(rig.owner), reply: undo(), then: undo())
        #expect(rig.log.contains(.undo(42)))
        #expect(rig.document.markedText == "よみ")
        rig.document.readable = true
        try rig.key(.return, scriptedReply(commit: "ヨミ"))
        #expect(rig.document.text == "前ヨミ後")
    }

    @Test(arguments: [false, true])
    func undoWithCaretMarkAndLongerReadingLeavesSuffixAlone(_ live: Bool) throws {
        let rig = try committed(live, suffix: "後段")
        let doc = rig.document
        doc.readLimit = 2
        rig.afterWrite = { _ in
            doc.reportedMark = .value(try #require(DocumentRange(location: 4, length: 3)))
        }
        try rig.notify(.reedit(rig.owner), reply: undo("にほん"), then: undo("にほん"))
        #expect(doc.text == "前にほん後段")
        #expect(doc.mark == 1..<4)
        try rig.key(.character, scriptedReply("にほんい"))
        #expect(doc.text == "前にほんい後段")
        #expect(doc.mark == 1..<5)
    }

    @Test(arguments: [false, true], [false, true])
    func undoWithoutMarkedRangeDoesNotLeaveAnAmbiguousMark(live: Bool, refuses: Bool) throws {
        let rig = try committed(live)
        rig.document.reportedMark = .absent
        rig.nextWriteApplies = !refuses
        try rig.notify(.reedit(rig.owner), reply: undo("日本"))
        #expect(!rig.log.contains(.undo(42)))
        #expect(rig.document.mark == nil)
        #expect(rig.document.text == "前日本後")
    }

    @Test(arguments: [false, true], [false, true])
    func undoWithoutMarkedRangeChecksTheCaretForOverlappingText(live: Bool, refuses: Bool) throws {
        let rig = try committed(live, suffix: "語後")
        rig.document.reportedMark = .absent
        rig.nextWriteApplies = !refuses
        try rig.notify(.reedit(rig.owner), reply: undo("日本語"), then: refuses ? nil : undo("日本語"))
        #expect(rig.log.contains(.undo(42)) == !refuses)
        #expect(rig.document.text == (refuses ? "前日本語後" : "前日本語語後"))
    }

    @Test(arguments: [false, true], [false, true])
    func undoRestoresOnlyItsOwnMarkOnFailure(live: Bool, disconnected: Bool) throws {
        let rig = try committed(live, text: "𠮷山")
        try rig.notify(.reedit(rig.owner), reply: undo(), then: scriptedReply(sent: !disconnected))
        #expect(rig.log.contains(.undo(42)))
        #expect(rig.log.contains(.reset) == disconnected)
        #expect(rig.document.text == "前𠮷山後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func reconvertResultReplacesTheSelectionOnlyOnce(live: Bool, reportsMark: Bool) throws {
        let doc = FakeDocument("前あ後", selection: 1..<2)
        doc.reportedMark = reportsMark ? .absent : .unavailable
        let rig = try CoreRig(doc, live: live)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply(commit: "foo"))
        #expect(doc.text == "前foo後")
        #expect(rig.writes.count == 1)
        let destination = try #require(DocumentRange(location: 1, length: 1))
        #expect(rig.writes.first?.target == .selection(destination))
        doc.selection = 5..<5
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(doc.text == "前foo後う")
    }

    @Test(arguments: [false, true], [false, true])
    func reconvertChecksTheSelectionAndItsTextAfterTheResponse(live: Bool, moved: Bool) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        rig.duringSend = { _ in
            if moved { doc.selection = 4..<4 } else {
                try doc.replace("東京", at: 1..<3)
                doc.selection = 1..<3
            }
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("にほん"))
        #expect(rig.log.filter { $0 == .reconvert || $0 == .reset } == [.reconvert, .reset])
        #expect(rig.writes.isEmpty)
        #expect(doc.mark == nil)
        #expect(doc.text == (moved ? "前日本後" : "前東京後"))
    }
}

extension SplitSafetyTests {
    @Test(arguments: [false, true])
    func reconvertWithoutTextNeverReplacesAnEarlierSelection(_ live: Bool) throws {
        // The integrated three cases plus a present but empty Result.
        for response in [scriptedReply(), scriptedReply(consumed: false), scriptedReply(""),
                         scriptedReply(commit: "")] {
            let doc = FakeDocument("前あ\nい後", selection: 1..<4)
            let rig = try CoreRig(doc, live: live)
            try rig.notify(.reedit(rig.owner), reply: response)
            #expect(rig.log.contains(.reconvert))
            #expect(rig.writes.isEmpty)
            #expect(doc.text == "前あ\nい後")
            doc.selection = 5..<5
            try rig.key(.character, scriptedReply(commit: "う"))
            #expect(doc.text == "前あ\nい後う")
        }
    }

    @Test(arguments: [false, true], [false, true])
    func splitNextKeyChoosesTheCurrentRecoveryRecordOnce(live: Bool, secure: Bool) throws {
        // kKeepsMark / kEndsMark. The original candidate-only mutation is
        // not an IMK event and cannot be injected through the Swift driver.
        for ends in [false, true] {
            let rig = try start(live)
            try split(rig)
            let doc = rig.document
            try #require(doc.mark == 3..<4)
            doc.secure = secure
            if ends { doc.mark = nil }
            doc.selection = 4..<4
            let selections = doc.selectedRangeReads
            let reads = doc.textReads
            rig.clearLog()
            try rig.key(.character, scriptedReply(ends ? "い" : "箸い"))
            #expect(rig.log.filter { $0 == .key }.count == 1)
            #expect(rig.log.contains(.reset) == ends)
            #expect(!rig.log.contains(.commit))
            #expect(doc.text == "前この箸い後")
            #expect(doc.mark == (ends ? 4..<5 : 3..<5))
            if secure {
                #expect(rig.requests.last?.context.text == .protected)
                #expect(doc.selectedRangeReads == selections)
                #expect(doc.textReads == reads)
            }
        }
    }

    @Test(arguments: [false, true])
    func unwrittenNextKeyRechecksTheOldEditAtEachBoundary(_ live: Bool) throws {
        try checkReset(live: live, cancel: true)
    }

    fileprivate func checkReset(live: Bool, cancel: Bool) throws {
        let rig = try start(live)
        let first = rig.document
        rig.afterWrite = { $0.document.selection = 3..<4 }
        try split(rig)
        let other = FakeDocument("別欄")
        rig.clearLog()
        if !cancel { rig.duringSend = { try $0.activate(other) } }
        let answer = try rig.key(cancel ? .escape : .character)
        #expect(answer == .consumed)
        #expect(rig.log.contains(.reset))
        #expect(!rig.log.contains(.key))
        #expect(rig.writes.isEmpty)
        #expect(first.text == "前この後")
        #expect(first.selection == 3..<4)
        #expect(first.mark == nil)
        #expect(other.text == "別欄")
    }
}

extension SplitSafetyTests {
    @Test(arguments: [false, true])
    func undoDoesNotClaimAnIdenticalAdjacentMark(_ live: Bool) throws {
        let rig = try committed(live, prefix: "", suffix: "日本")
        let doc = rig.document
        rig.afterWrite = { _ in
            doc.mark = 2..<4
            doc.selection = 4..<4
        }
        try rig.notify(.reedit(rig.owner), reply: undo("日本"))
        #expect(!rig.log.contains(.undo(42)))
        #expect(doc.text == "日本日本")
        #expect(doc.mark == 2..<4)
        #expect(doc.selection == 4..<4)
        try rig.key(.character, scriptedReply("い"))
        #expect(doc.text == "日本日本い")
        #expect(doc.mark == 4..<5)
    }

    @Test(arguments: [false, true], [false, true])
    func undoAtPreviousCaretNeverRedirectsTheNextKeyIntoTheSuffix(live: Bool, reconnect: Bool) throws {
        let rig = try committed(live, prefix: "", suffix: "日本")
        let doc = rig.document
        doc.readLimit = 2
        doc.reportedMark = .value(try #require(DocumentRange(location: 2, length: 0)))
        rig.afterWrite = { _ in
            doc.reportedMark = nil
            doc.mark = 2..<5
            doc.selection = 2..<2
        }
        try rig.notify(.reedit(rig.owner), reply: undo("にほん"), then: undo("にほん"))
        #expect(rig.log.contains(.undo(42)))
        if reconnect {
            try rig.key(.character, scriptedReply(sent: false, error: .restoreFailed), then: scriptedReply("い"))
            #expect(doc.text == "にほんい日本")
            #expect(doc.mark == 3..<4)
        } else {
            try rig.key(.other, scriptedReply("ニホン"))
            #expect(doc.text == "ニホン日本")
            #expect(doc.mark == 0..<3)
        }
    }

    @Test(arguments: [false, true])
    func undoRejectsDeletionOutsideTheLastCommit(_ live: Bool) throws {
        let outside = [(-3, 2), (-2, -1), (-2, 0), (-2, 3), (-1, 1), (1, 2)].map { offset, length in
            scriptedReply("よみ", deletion: .init(offset: offset, length: length))
        }
        for bad in outside + [scriptedReply("", deletion: .init(offset: -2, length: 2))] {
            let rig = try committed(live, prefix: "")
            try rig.notify(.reedit(rig.owner), reply: bad)
            #expect(rig.log.contains(.prepareUndo(42)))
            #expect(!rig.log.contains(.undo(42)))
            #expect(rig.writes.isEmpty)
            #expect(rig.document.text == "日本後")
            rig.document.selection = 3..<3
            try rig.key(.character, scriptedReply(commit: "う"))
            #expect(rig.document.text == "日本後う")
        }
    }
}

extension SplitSafetyTests {
    // The controller receives a combined result. Simulate the two observed
    // sources separately. Only VM tests exercise the actual keyboard layouts.
    @Test(arguments: [false, true], [true, false])
    func firstClauseAndNextCharacterKeepTheEntireSuffix(live: Bool, clause: Bool) throws {
        let rig = try start(live, text: clause ? "今日はいい天気" : "今日は")
        let suffix = clause ? "いい天気" : "い"
        if !clause && live {
            try rig.key(.character, scriptedReply("今日はい"), character: "i")
            #expect(rig.document.markedText == "今日はい")
            #expect(!rig.log.contains(.commit))
            try rig.key(.return, scriptedReply(commit: "今日はい"))
        } else {
            try rig.key(clause ? .other : .character, scriptedReply(suffix, commit: "今日は"), character: "i")
            #expect(rig.document.markedText == suffix)
            #expect(rig.log.filter { $0 == .commit }.count == 1)
            try rig.key(.return, scriptedReply(commit: suffix))
        }
        #expect(rig.document.text == "前今日は" + suffix + "後")
        #expect(rig.document.mark == nil)
        #expect(!rig.log.contains(.delegate))
    }

    @Test(arguments: [false, true])
    func replacementRangeIsUsedOnceForTheMarkedText(_ live: Bool) throws {
        let doc = FakeDocument("前肩がこる後", selection: 1..<5)
        let rig = try CoreRig(doc, live: live)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("肩がこる"))
        #expect(doc.mark == 1..<5)
        try rig.notify(.cursor(rig.owner))
        #expect(doc.text == "前肩がこる後")
        try rig.key(.escape, scriptedReply("かたがこる"))
        #expect(doc.text == "前かたがこる後")
        try rig.key(.return, scriptedReply(commit: "肩が凝る"))
        #expect(doc.text == "前肩が凝る後")
        #expect(doc.mark == nil)
        #expect(rig.writes.filter { if case .selection = $0.target { true } else { false } }.count == 1)
    }

    @Test(arguments: [false, true], ["日本", "nihon"])
    func explicitReconversionAcceptsAnUnavailableInitialMark(live: Bool, word: String) throws {
        let end = 1 + word.utf16.count
        let doc = FakeDocument("前" + word + "後", selection: 1..<end)
        doc.reportedMark = .unavailable
        let rig = try CoreRig(doc, live: live)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply(word))
        #expect(doc.markedText == word)
        doc.reportedMark = nil
        try rig.key(.space, scriptedReply("日本"))
        try rig.key(.return, scriptedReply(commit: "日本"))
        #expect(doc.text == "前日本後")
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.delegate))
    }

    @Test(arguments: [false, true], [false, true])
    func undoWithCaretReportedOnlyAfterMarkSupportsCtrlKAndEnter(live: Bool, wholeWord: Bool) throws {
        let restored = wholeWord ? "日本" : "にほん"
        let suffix = wholeWord ? "" : "日本"
        let rig = try committed(live, prefix: "", suffix: suffix)
        let doc = rig.document
        doc.readLimit = 2
        let count = restored.utf16.count
        rig.afterWrite = { _ in
            doc.reportedMark = .value(try #require(DocumentRange(location: count, length: count)))
            if wholeWord { doc.selection = 0..<count }
        }
        try rig.notify(.reedit(rig.owner), reply: undo(restored), then: undo(restored))
        #expect(doc.markedText == restored)
        #expect(rig.log.filter { $0 == .undo(42) }.count == 1)
        try rig.key(.other, scriptedReply("ニホン"))
        #expect(doc.mark == 0..<3)
        #expect(doc.text == "ニホン" + suffix)
        doc.reportedMark = .value(try #require(DocumentRange(location: 3, length: 3)))
        try rig.key(.return, scriptedReply(commit: "ニホン"))
        #expect(doc.text == "ニホン" + suffix)
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.delegate))
    }
}

// mozc_imk_input_controller_test.mm injects these interruptions through
// MockClient. Keep both suites' callback timing and next-key checks in sync.
extension SplitSafetyTests {
    @Test(arguments: [false, true], [false, true])
    func protectedReturnAfterFieldSwitchPreservesChangedMark(live: Bool, secure: Bool) throws {
        let rig = try start(live, text: "きょう", replyLive: live)
        let first = rig.document
        let second = FakeDocument("別欄")
        try rig.activate(second)
        try first.replace("あした", cursor: 3..<3)
        try #require(first.mark == 1..<4 && first.selection == 4..<4)
        let selections = first.selectedRangeReads
        let reads = first.textReads
        first.secure = secure
        rig.clearLog()
        try rig.activate(first)
        #expect(rig.writes.isEmpty)
        let answer = try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(answer == .consumed)
        #expect(first.text == "前あしたい後", "本文 \(first.text.debugDescription)")
        #expect(first.mark == 4..<5)
        #expect(first.selection == 5..<5)
        #expect(second.text == "別欄")
        #expect(second.mark == nil)
        #expect(second.selection == 1..<1)
        #expect(rig.log.filter { $0 == .key || $0 == .commit || $0 == .mark } == [.commit, .key, .mark])
        if secure {
            #expect(first.selectedRangeReads == selections)
            #expect(first.textReads == reads)
            #expect(rig.requests.last?.context.text == .protected)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitSurvivesRepeatedActivationDuringInsert(live: Bool, moved: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { driver in
            try #require(doc.text == "前この後" && doc.mark == nil)
            doc.selection = moved ? 4..<4 : 3..<3
            try driver.activate(doc)
        }
        try split(rig, live: live)
        let inspect: CoreRig.Hook = { driver in
            #expect(driver.log.last == .key)
            #expect(doc.text == (moved ? "前この後" : "前この箸後"), "送信時 \(doc.text.debugDescription)")
            #expect(doc.mark == (moved ? nil : 3..<4))
            #expect(doc.selection == 4..<4)
        }
        rig.duringSend = { driver in
            if driver.log.last == .reset {
                driver.duringSend = inspect
            } else {
                try inspect(driver)
            }
        }
        let answer = try rig.key(.character, scriptedReply(moved ? "い" : "箸い", live: live), character: "i")
        #expect(answer == .consumed)
        let sends = rig.log.filter { $0 == .key || $0 == .reset }
        #expect(sends == (moved ? [.key, .reset, .key] : [.key, .key]), "送信順 \(sends)")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(doc.text == (moved ? "前この後い" : "前この箸い後"))
        #expect(doc.mark == (moved ? 4..<5 : 3..<5))
        #expect(doc.selection == 5..<5)
    }

    // Without a mark there is no conversion to continue. Space is then the
    // ordinary key and replaces the selection, whatever happened before it.
    @Test(arguments: [false, true], [false, true])
    func reconvertRejectedMarkLeavesSpaceOrdinary(live: Bool, refuses: Bool) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        rig.nextWriteApplies = !refuses
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("日本", live: live))
        #expect(rig.log.filter { $0 == .reconvert || $0 == .mark } == [.reconvert, .mark])
        try #require(doc.text == "前日本後")
        try #require(doc.mark == (refuses ? nil : 1..<3))
        if refuses { try #require(doc.selection == 1..<3) }
        let reply = refuses ? scriptedReply(commit: "　", live: live) : scriptedReply("二本", live: live)
        rig.converter.replyIfKeySent = reply
        let answer = try rig.key(.space)
        let sends = rig.log.filter { $0 == .key }.count
        #expect(sends == 1)
        #expect(answer == .consumed)
        #expect(!rig.log.contains(.delegate))
        #expect(doc.selection == (refuses ? 2..<2 : 3..<3))
        #expect(doc.text == (refuses ? "前　後" : "前二本後"), "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == (refuses ? nil : 1..<3))
        #expect(rig.log.filter { $0 == .commit }.count == (refuses ? 1 : 0))
    }

    @Test(arguments: [false, true], [false, true])
    func splitCommitUnavailableCaretDefersReturn(live: Bool, unavailable: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { _ in
            if unavailable { doc.reportedSelection = .unavailable }
        }
        try split(rig, live: live)
        try #require(doc.text == (unavailable ? "前この後" : "前この箸後"))
        try #require(doc.mark == (unavailable ? nil : 3..<4))
        try #require(doc.selection == (unavailable ? 3..<3 : 4..<4))
        rig.clearLog()
        let answer = try rig.key(.return, unavailable ? nil : scriptedReply(commit: "箸", live: live))
        doc.reportedSelection = nil
        #expect(answer == .consumed)
        #expect(doc.text == (unavailable ? "前この後" : "前この箸後"), "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == nil)
        #expect(doc.selection == (unavailable ? 3..<3 : 4..<4))
        #expect(!rig.log.contains(.reset))
        if unavailable {
            #expect(!rig.log.contains(.key))
            #expect(rig.writes.isEmpty)
            if case .remainder(let pending?) = rig.core.phase {
                #expect(pending.text == "箸")
                #expect(pending.caret == DocumentRange(location: 3, length: 0))
            } else {
                Issue.record("The unwritten 箸 was lost while the caret was unavailable")
            }
        } else {
            #expect(rig.log.filter { $0 == .key }.count == 1)
            #expect(rig.log.filter { $0 == .commit }.count == 1)
        }
    }
}

extension SplitSafetyTests {
    @Test(arguments: [false, true])
    func activationBeforePrefixMutationRestoresTheSuffixAtTheVerifiedCaret(live: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.duringWrite = { driver in
            try #require(doc.markedText == "この箸")
            try driver.activate(doc)
        }
        try split(rig, live: live)
        rig.duringSend = { driver in
            #expect(driver.log.last == .key)
            #expect(doc.markedText == "箸")
            #expect(doc.text == "前この箸後")
        }
        try #require(rig.session.reading == "箸")
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(doc.text == "前この箸い後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 2)
        #expect(!rig.log.contains(.reset))
    }
}

extension SplitSafetyTests {
    enum Delay: CaseIterable { case none, moved, unreadable }

    @Test(arguments: [false, true], Delay.allCases)
    func consecutiveClauseCommitsKeepTheLastClause(live: Bool, delay: Delay) throws {
        let rig = try start(live, text: "きょうはいいてんき", replyLive: live)
        let doc = rig.document
        switch delay {
        case .none: break
        case .moved: rig.afterWrite = { $0.document.selection = 4..<5 }
        case .unreadable: rig.afterWrite = { $0.document.reportedSelection = .unavailable }
        }
        try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live))
        if delay != .none {
            try #require(doc.text == "前今日は後" && doc.mark == nil)
            doc.selection = 4..<4
            // Only the check before the write can read the caret again.
            rig.beforeWrite = { $0.document.reportedSelection = nil }
        }
        rig.duringSend = { driver in
            #expect(driver.log.last == .key)
            #expect(doc.text == "前今日はいい天気後")
            #expect(doc.mark == 4..<8)
        }
        let answer = try rig.key(.other, scriptedReply("天気", commit: "いい", live: live))
        #expect(answer == .consumed)
        #expect(doc.text == "前今日はいい天気後", "本文 \(doc.text.debugDescription) 書き込み \(rig.outcomes)")
        #expect(doc.mark == 6..<8)
        #expect(doc.selection == 8..<8)
        #expect(rig.log.filter { $0 == .commit }.count == 2)
        #expect(!rig.log.contains(.reset))
        #expect(rig.session.reading == "天気")
        try rig.press(.enter)
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
        #expect(rig.session.commits == 3)
    }

    @Test(arguments: [false, true], [false, true])
    func nativeKeyDuringRemainderPreservesTheClause(live: Bool, hostEndedMark: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.text == "前この箸後" && doc.mark == 3..<4)
                if hostEndedMark { doc.mark = nil }
                doc.selection = 4..<5
                let answer = try nested.key(.character, character: "a")
                #expect(answer == .passThrough)
            }
        }
        try split(rig, live: live)
        #expect(doc.text == "前この箸a", "本文 \(doc.text.debugDescription) 操作 \(rig.log)")
        #expect(doc.mark == nil)
        #expect(doc.selection == 5..<5)
        #expect(rig.log.filter { $0 == .delegate }.count == 1)
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func switchingFieldsDuringResetPreventsThePendingKey(live: Bool) throws {
        try SplitSafetyTests().checkReset(live: live, cancel: false)
    }
}

@MainActor
struct CombinedCommitTests {
    // webkit: Safari answers the document length 0 while a mark is set, and
    // clips reads at the end (#211, VM trace of 2026-12-18).
    enum Field: CaseIterable { case ordinary, office, secure, evernote, webkit }
    enum Operation: CaseIterable {
        case typing, clause

        var suffix: String { self == .typing ? "い" : "いい天気" }
        var converted: String { self == .typing ? "今日は" : "今日はいい天気" }
    }

    private func converted(_ operation: Operation, in field: Field, live: Bool,
                           text: String = "前後") throws -> CoreRig {
        let doc = FakeDocument(text)
        switch field {
        case .ordinary: break
        case .office: doc.capabilities.remove(.selectedRange)
        case .secure: doc.secure = true
        case .evernote: doc.capabilities.remove(.surroundingText)
        case .webkit: doc.reportedLength = 0; doc.clipsReads = true
        }
        doc.capabilities = try #require(HostAdapter.capabilities(DocumentClient(doc)))
        let rig = try CoreRig(doc, live: live)
        let keys = operation == .typing ? "kyouha" : "kyouhaiitenki"
        let readings = ["k", "ky", "きょ", "きょう", "きょうh", "きょうは",
                        "きょうはい", "きょうはいい", "きょうはいいt", "きょうはいいて",
                        "きょうはいいてn", "きょうはいいてんk", "きょうはいいてんき"]
        for (key, reading) in zip(keys, readings) {
            try rig.key(.character, scriptedReply(reading, live: live), character: String(key))
        }
        try rig.key(.space, scriptedReply(operation.converted, live: live))
        try #require(doc.markedText == operation.converted)
        rig.clearLog()
        return rig
    }

    private func split(_ rig: CoreRig, _ operation: Operation, commits: Int = 1) throws {
        let typing = operation == .typing
        let reply = scriptedReply(operation.suffix, commit: "今日は", live: rig.session.live,
                                  replayKeyAfterCommit: typing ? true : nil)
        let answer = try rig.key(typing ? .character : .other, reply, character: typing ? "i" : "n")
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == commits)
    }

    @Test(arguments: [false, true], Field.allCases)
    func typingAfterConversion(live: Bool, field: Field) throws {
        try check(.typing, in: field, live: live)
    }

    @Test(arguments: [false, true], Field.allCases)
    func ctrlNRetainsTheRemainingClause(live: Bool, field: Field) throws {
        try check(.clause, in: field, live: live)
    }

    private func check(_ operation: Operation, in field: Field, live: Bool) throws {
        let rig = try converted(operation, in: field, live: live)
        let doc = rig.document
        let original = try #require(rig.core.phase.mark?.version.edit)
        #expect(rig.core.phase.mark?.styling.unspecifiedSelection == live)
        // A field without a usable length keeps the prefix marked (#211,
        // decided 12/18): one edit, committed once.
        let held = field == .webkit && operation == .clause ? "今日は" : ""
        try split(rig, operation, commits: held.isEmpty ? 1 : 0)
        #expect(rig.core.phase.mark?.styling.unspecifiedSelection == live)
        var suffix = operation.suffix
        let start = 4 - held.utf16.count
        #expect(doc.text == "前今日は" + suffix + "後")
        #expect(doc.markedText == held + suffix)
        #expect(doc.mark == start..<(4 + suffix.utf16.count))
        #expect(rig.core.phase.mark?.held == held.utf16.count)
        #expect(rig.log.filter { $0 == .mark }.count == 1)
        let current = try #require(rig.core.phase.mark?.version.edit)
        #expect((current != original) == (operation == .typing))
        if operation == .typing {
            let next = try rig.press(.text("う"), character: "u")
            suffix += "う"
            #expect(next == .consumed)
            #expect(doc.text == "前今日はいう後")
            #expect(doc.markedText == held + suffix)
            #expect(rig.core.phase.mark?.version.edit == current)
        }
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == "前今日は" + suffix + "後")
        #expect(doc.mark == nil)
        let end = 4 + suffix.utf16.count
        #expect(doc.selection == end..<end)
        #expect(rig.log.filter { $0 == .commit }.count == (held.isEmpty ? 2 : 1))
        #expect(rig.log.filter { $0 == .key }.count == (operation == .typing ? 3 : 2))
        #expect(!rig.log.contains(.delegate))
        #expect(!rig.log.contains(.reset))
        #expect(rig.requests.allSatisfy { $0.context.settings.liveConversion == live })
        if field == .secure || field == .office {
            #expect(doc.selectedRangeReads == 0)
            #expect(doc.selectionReads == 0)
        }
        if field != .ordinary && field != .webkit { #expect(doc.textReads == 0) }
        if field == .secure { #expect(rig.requests.allSatisfy { $0.context.text == .protected }) }
    }

    // A: WebKit answers the length 0 (#211). The committed prefix stays
    // marked with the rest; Return commits all of it once.
    @Test(arguments: [false, true])
    func webkitKeepsTheWholeTextMarked(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        let reply = scriptedReply("いい天気", commit: "今日は", live: live)
        #expect(try rig.key(.other, reply, character: "n") == .consumed)
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.markedText == "今日はいい天気")
        #expect(!rig.log.contains(.commit))
        // The rest can still be converted.
        #expect(try rig.key(.space, scriptedReply("いい転機", live: live)) == .consumed)
        #expect(doc.markedText == "今日はいい転機")
        #expect(try rig.key(.return, scriptedReply("", commit: "いい転機", live: live)) == .consumed)
        #expect(doc.text == "前今日はいい転機後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    // The application asks for a commit, e.g. when it loses focus: the
    // session returns only the rest, and the held prefix goes ahead of it.
    @Test(arguments: [false, true])
    func webkitSubmitKeepsTheCommittedPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        try rig.notify(.submit(rig.owner), reply: scriptedReply("", commit: "いい天気", live: live))
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
    }

    // Protection turns on or off while the second Ctrl+N is sent: the
    // split is blocked, so the held prefix and the rest commit once (#257).
    @Test(arguments: [false, true], [false, true])
    func webkitHeldSplitBlockedByProtectionCommitsOnce(live: Bool, startsSecure: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(doc.markedText == "今日はいい天気")
        doc.secure = startsSecure
        rig.clearLog()
        rig.duringSend = { _ in doc.secure = !startsSecure }
        _ = try rig.key(.other, scriptedReply("天気", commit: "いい", live: live), character: "n")
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.log.contains(.reset))
    }

    // The candidate window and the ruby are measured after the held prefix.
    @Test(arguments: [false, true])
    func webkitCandidatesAreShownAfterTheHeldPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.space, scriptedReply("いい転機", live: live))
        #expect(rig.display.held.last == 3)
        _ = try rig.key(.return, scriptedReply("", commit: "いい転機", live: live))
        _ = try rig.key(.character, scriptedReply("あ", live: live), character: "a")
        #expect(rig.display.held.last == 0)
    }

    // Returning to the field redraws the list after the held prefix too.
    @Test(arguments: [false, true])
    func webkitRedisplayAfterReturningKeepsTheHeldOffset(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.space, scriptedReply("いい転機", live: live))
        try rig.deactivate()
        rig.display.held.removeAll()
        try rig.activate(rig.document)
        #expect(!rig.display.held.isEmpty)
        #expect(rig.display.held.allSatisfy { $0 == 3 })
    }

    // A commit the application asks for, with no reply, writes the whole
    // held mark only over the original mark (#211).
    @Test(arguments: [false, true])
    func webkitUnansweredSubmitRequiresTheWholeOriginalMark(live: Bool) throws {
        for changed in [1..<3, 2..<5] {
            let rig = try converted(.clause, in: .webkit, live: live)
            let doc = rig.document
            _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
            #expect(doc.markedText == "今日はいい天気")
            rig.clearLog()
            rig.duringSend = { _ in doc.mark = changed }
            try rig.notify(.submit(rig.owner), reply: scriptedReply(sent: false, error: nil))
            #expect(doc.text == "前今日はいい天気後")
            #expect(doc.mark == changed)
            #expect(!rig.log.contains(.commit))
        }
    }

    // Backspace that empties the rest commits the held prefix alone.
    @Test(arguments: [false, true])
    func webkitEmptiedRestCommitsTheHeldPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(try rig.key(.delete, scriptedReply("", live: live)) == .consumed)
        #expect(doc.text == "前今日は後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    // A tool's result while a prefix is held commits after the prefix.
    @Test(arguments: [false, true])
    func webkitToolResultKeepsTheHeldPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        try rig.notify(.toolResult(rig.owner, scriptedReply("", commit: "いい天気", live: live)))
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
    }

    // Undo after a held commit takes back only the session's last commit,
    // as after Ctrl+N and Return in a field with a length.
    @Test(arguments: [false, true])
    func webkitUndoTargetsOnlyTheLastCommit(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.return, scriptedReply("", commit: "いい天気", undoID: 7, live: live))
        let target = try #require(rig.core.phase.undoTarget)
        #expect(target.text == "いい天気")
        #expect(target.span == DocumentRange(location: 4, length: 4))
    }

    // A held prefix belongs to its edit: after leaving the field, typing
    // over a separate selection starts a new edit without it.
    @Test(arguments: [false, true])
    func webkitHeldPrefixStaysWithItsEdit(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(rig.core.phase.mark?.held == 3)
        try rig.deactivate()
        doc.reportedMark = .unavailable
        doc.selection = 8..<9
        rig.clearLog()
        try rig.activate(doc)
        let answer = try rig.drive(.key(rig.owner, .character), reply: scriptedReply("い", live: live), then: nil)
        #expect(answer == .consumed)
        let range = try #require(DocumentRange(location: 8, length: 1))
        #expect(rig.writes.map(\.target) == [.selection(range)])
        #expect(doc.text == "前今日はいい天気い")
        #expect(rig.core.phase.mark?.text == "い")
        #expect(rig.core.phase.mark?.held == 0)
    }

    // Two prefixes in a row, then the last clause changes and commits.
    @Test(arguments: [false, true])
    func webkitHeldPrefixesAccumulate(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.other, scriptedReply("天気", commit: "いい", live: live), character: "n")
        #expect(doc.markedText == "今日はいい天気")
        _ = try rig.key(.space, scriptedReply("転機", live: live))
        #expect(doc.markedText == "今日はいい転機")
        _ = try rig.key(.return, scriptedReply("", commit: "転機", live: live))
        #expect(doc.text == "前今日はいい転機後")
    }

    // Escape cancels only the rest; the session committed the prefix.
    @Test(arguments: [false, true])
    func webkitEscapeKeepsTheCommittedPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(try rig.key(.escape, scriptedReply("", live: live)) == .consumed)
        #expect(doc.text == "前今日は後")
        #expect(doc.mark == nil)
    }

    // Keeping the prefix marked still replaces only the original mark: one
    // the application cut or moved during the call is left alone (#211).
    @Test(arguments: [false, true])
    func webkitHoldRequiresTheWholeOriginalMark(live: Bool) throws {
        for changed in [1..<3, 2..<5] {
            let rig = try converted(.clause, in: .webkit, live: live)
            let doc = rig.document
            rig.duringSend = { _ in doc.mark = changed }
            _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
            #expect(doc.text == "前今日はいい天気後")
            #expect(doc.mark == changed)
            #expect(!rig.log.contains(.commit))
            #expect(!rig.log.contains(.mark))
        }
    }

    // A new key after Ctrl+N starts a new edit: the held prefix ends with
    // the old one, and Escape in the new edit leaves it committed.
    @Test(arguments: [false, true])
    func webkitNewKeyEndsTheHeldEdit(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        let edit = rig.core.phase.mark?.version.edit
        let typed = scriptedReply("あ", commit: "いい天気", live: live, replayKeyAfterCommit: true)
        #expect(try rig.key(.character, typed, character: "a") == .consumed)
        #expect(doc.text == "前今日はいい天気あ後")
        #expect(doc.markedText == "あ")
        #expect(rig.core.phase.mark?.held == 0)
        #expect(rig.core.phase.mark?.version.edit != edit)
        #expect(try rig.key(.escape, scriptedReply("", live: live)) == .consumed)
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
    }

    @Test(arguments: [false, true], [Field.ordinary, Field.evernote])
    func splitCommitRequiresTheWholeOriginalMarkBeforeInserting(live: Bool, field: Field) throws {
        for changed in [1..<3, 2..<5] {
            let rig = try converted(.typing, in: field, live: live)
            let doc = rig.document
            rig.duringSend = { _ in doc.mark = changed }
            let reply = scriptedReply("い", commit: "今日は", live: live, replayKeyAfterCommit: true)
            _ = try rig.key(.character, reply, character: "i")
            #expect(doc.text == "前今日は後")
            #expect(doc.mark == changed)
            #expect(!rig.log.contains(.commit))
            #expect(!rig.log.contains(.mark))
        }
    }

    enum ProtectionChange: CaseIterable { case starts, ends, onlyDuringSend }

    @Test(arguments: [false, true], ProtectionChange.allCases)
    func protectionChangesDuringSend(live: Bool, change: ProtectionChange) throws {
        for operation in Operation.allCases {
            // Keep a known origin even when the key starts under protection.
            let rig = try converted(operation, in: .ordinary, live: live)
            let doc = rig.document
            try #require(rig.core.phase.mark?.range?.location == 1)
            doc.secure = change == .ends
            if change == .onlyDuringSend {
                // Protected only from the send to the reply.
                rig.beforeSend = { _ in doc.secure = true }
            }
            var selections = 0
            var reads = 0
            rig.duringSend = { driver in
                try #require(driver.log.last == .key)
                #expect((driver.requests.last?.context.text == .protected) == (change != .starts))
                selections = doc.selectedRangeReads
                reads = doc.textReads
                doc.secure = change == .starts
            }
            // The rest has no proven place, so all of it is committed (#257).
            try split(rig, operation)
            let whole = "今日は" + operation.suffix
            let end = 1 + whole.utf16.count
            #expect(doc.text == "前" + whole + "後")
            #expect(doc.mark == nil)
            #expect(doc.selection == end..<end)
            #expect(!rig.log.contains(.mark))
            #expect(rig.core.phase.undoTarget == nil)
            #expect(doc.textReads == reads)
            if doc.secure { #expect(doc.selectedRangeReads == selections) }

            doc.secure = false
            let enter = try rig.key(.return, scriptedReply(consumed: false))
            #expect(enter == .passThrough)
            #expect(doc.text == "前" + whole + "\n後")
            #expect(doc.mark == nil)
            #expect(doc.selection == (end + 1)..<(end + 1))
            #expect(rig.log.filter { [.key, .commit, .mark, .reset, .delegate].contains($0) } ==
                    [.key, .commit, .reset, .key, .delegate], "\(rig.log)")
        }
    }

    enum Change: CaseIterable {
        case protectionStarts, protectionEnds, evernoteMoved, evernoteSelected, evernoteUnavailable
        case evernoteMarkAtEnd, officeStillMarked

        var field: Field {
            switch self {
            case .protectionStarts: .ordinary
            case .protectionEnds: .secure
            case .evernoteMoved, .evernoteSelected, .evernoteUnavailable, .evernoteMarkAtEnd: .evernote
            case .officeStillMarked: .office
            }
        }

        // What the application does once the first insertion is in its text.
        @MainActor func happen(in doc: FakeDocument) {
            switch self {
            case .protectionStarts: doc.secure = true
            case .protectionEnds: doc.secure = false
            case .evernoteMoved: doc.selection = 5..<5
            case .evernoteSelected: doc.selection = 4..<5
            case .evernoteUnavailable: doc.reportedSelection = .unavailable
            case .evernoteMarkAtEnd: doc.reportedMark = nil
            case .officeStillMarked: break
            }
        }

        // The application's own selection, or the end of the first part.
        var selection: Range<Int> {
            switch self {
            case .evernoteMoved: 5..<5
            case .evernoteSelected: 4..<5
            default: 4..<4
            }
        }
    }

    @Test(arguments: [false, true], Change.allCases)
    func firstInsertionCannotGrantPermissionAfterAChange(live: Bool, change: Change) throws {
        for operation in Operation.allCases {
            let rig = try converted(operation, in: change.field, live: live)
            let doc = rig.document
            if change == .officeStillMarked { rig.nextWriteApplies = false }
            if change == .evernoteMarkAtEnd {
                let mark = try #require(doc.mark)
                let end = try #require(DocumentRange(location: mark.upperBound, length: mark.count))
                doc.reportedMark = .value(end)
            }
            var selections = 0
            var reads = 0
            rig.afterWrite = { _ in
                selections = doc.selectedRangeReads
                reads = doc.textReads
                change.happen(in: doc)
            }
            try split(rig, operation)
            #expect(!rig.log.contains(.mark))
            #expect(doc.textReads == reads)
            if change.field != .evernote { #expect(doc.selectedRangeReads == selections) }
            if change == .officeStillMarked {
                #expect(doc.text == "前" + operation.converted + "後")
                #expect(doc.markedText == operation.converted)
            } else {
                // Known limit: the rest (operation.suffix: い while typing,
                // いい天気 for a clause) is lost. Protection that starts or
                // ends here is #257; the other changes are #348.
                #expect(doc.text == "前今日は後")
                #expect(doc.mark == nil)
                #expect(doc.selection == change.selection)
            }
        }
    }
}

extension SplitSafetyTests {
    // splitNextKeyChoosesTheCurrentRecoveryRecordOnce: kChangesField.
    // Compare direct activation with InputDriver's deactivate-then-activate.
    @Test(arguments: [false, true], [false, true])
    func switchingFieldsWhileReadingTheSplitMarkRetiresTheKey(live: Bool, secure: Bool) throws {
        for deactivateFirst in [false, true] {
            let rig = try start(live, replyLive: live)
            try split(rig, live: live)
            let first = rig.document
            let firstField = rig.owner.field
            try #require(first.text == "前この箸後" && first.mark == 3..<4)
            try #require(rig.core.candidate != nil)
            let other = FakeDocument("別欄", selection: 1..<1)
            first.selection = 4..<4
            first.secure = secure
            other.secure = secure
            let baseline = (selections: first.selectedRangeReads, text: first.textReads)
            rig.clearLog()
            first.onMarkRead = {
                first.onMarkRead = nil
                do {
                    try rig.activate(other, deactivateFirst: deactivateFirst)
                } catch { Issue.record(error) }
            }
            defer { first.onMarkRead = nil }
            let answer = try rig.key(.character, character: "i")
            #expect(answer == .consumed)
            #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 1)
            let owner = try #require(rig.core.owner)
            try #require(rig.core.active && rig.document === other && owner.field != firstField)
            #expect(rig.log.filter { $0 == .reset }.count == 1)
            #expect(rig.requests.count == 1)
            #expect(rig.requests.first?.token.owner == owner)
            #expect(!rig.log.contains(.key))
            #expect(!rig.log.contains(.delegate))
            #expect(rig.writes.isEmpty)
            #expect(rig.core.candidate == nil)
            if deactivateFirst { #expect(rig.display.page == nil) }
            #expect(first.text == "前この箸後")
            #expect(first.mark == 3..<4)
            #expect(first.selection == 4..<4)
            #expect(other.text == "別欄")
            #expect(other.mark == nil)
            #expect(other.selection == 1..<1)
            if secure { expectNoProtectedReads(first, other, since: baseline) }

            try expectFreshInput(in: rig, owner: owner, leaving: first)
            if secure { expectNoProtectedReads(first, other, since: baseline) }
        }
    }

    private func expectNoProtectedReads(_ first: FakeDocument, _ other: FakeDocument,
                                        since baseline: (selections: Int, text: Int)) {
        #expect(first.selectedRangeReads == baseline.selections)
        #expect(first.textReads == baseline.text)
        #expect(other.selectedRangeReads == 0)
        #expect(other.textReads == 0)
    }

    private func expectFreshInput(in rig: CoreRig, owner: Owner, leaving first: FakeDocument) throws {
        let other = rig.document
        // Use the fake session's reading to detect a leaked suffix, rather
        // than supplying a fixed reply for this fresh key.
        rig.clearLog()
        let next = try rig.press(.text("う"), character: "u")
        #expect(next == .consumed)
        #expect(rig.requests.count == 1)
        #expect(rig.requests.first?.token.owner == owner)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .mark || $0 == .commit } == [.mark])
        #expect(!rig.log.contains(.delegate))
        #expect(first.text == "前この箸後")
        #expect(first.mark == 3..<4)
        #expect(first.selection == 4..<4)
        #expect(other.text == "別う欄")
        #expect(other.mark == 1..<2)
    }
}

// The caret was known when the first part was written. Being unable to read
// it now is no reason to lose the rest: an editing key waits for the caret.
extension SplitSafetyTests {
    private func unplaced(_ live: Bool) throws -> CoreRig {
        let rig = try start(live, replyLive: live)
        rig.afterWrite = { $0.document.reportedSelection = .unavailable }
        try rig.key(.other, scriptedReply("箸", commit: "この", live: live))
        try #require(rig.document.text == "前この後" && rig.document.mark == nil)
        rig.clearLog()
        return rig
    }

    private func pending(_ rig: CoreRig) -> String? {
        guard case .remainder(let rest?) = rig.core.phase else { return nil }
        return rest.text
    }

    // ToolResultKeepsItsOriginalEditAcrossClientQueries: a tool result, or a
    // commit IMK asks for (#362), that arrives while the rest waits to be
    // written is not applied. The rest is written once by the next key.
    @Test(arguments: [false, true], [false, true])
    func toolResultAndSubmitWaitForTheRemainder(live: Bool, submit: Bool) throws {
        let rig = try unplaced(live)
        let (doc, revision) = (rig.document, rig.core.revision)
        try #require(pending(rig) == "箸")
        try rig.notify(submit ? .submit(rig.owner) : .toolResult(rig.owner, scriptedReply(commit: "新", consumed: nil)))
        #expect(rig.writes.isEmpty && rig.log.isEmpty && rig.requests.isEmpty && rig.core.revision == revision)
        #expect(doc.text == "前この後" && pending(rig) == "箸")
        doc.reportedSelection = nil
        rig.clearLog()
        #expect(try rig.key(.return, scriptedReply(commit: "箸", live: live)) == .consumed)
        #expect(rig.log.filter { $0 == .mark }.count == 1 && rig.log.filter { $0 == .commit }.count == 1)
        #expect(doc.text == "前この箸後" && doc.mark == nil && !rig.core.hasRemainder)
    }

    // A second activation of the same field is no departure. The rest is
    // still written once, and the key that asked for it goes on.
    @Test(arguments: [false, true])
    func reactivationDuringTheCheckKeepsTheRemainder(live: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        var activations = 0
        doc.onTextRead = { [unowned doc] in
            doc.onTextRead = nil
            activations += 1
            do { try rig.activate(doc) } catch { Issue.record(error) }
        }
        let answer = try rig.key(.return, scriptedReply(commit: "箸", live: live))
        doc.onTextRead = nil
        #expect(activations == 1 && answer == .consumed)
        #expect(rig.log.filter { $0 == .mark }.count == 1 && rig.log.filter { $0 == .commit }.count == 1)
        #expect(doc.text == "前この箸後" && doc.mark == nil && !rig.core.hasRemainder)
    }

    @Test(arguments: [false, true], [KeyKind.return, .space, .delete, .tab, .other])
    func editingKeyWaitsForTheCaretOfTheRemainder(live: Bool, key: KeyKind) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        for _ in 0..<2 {
            let answer = try rig.key(key)
            #expect(answer == .consumed)
            #expect(pending(rig) == "箸")
        }
        #expect(!rig.log.contains(.reset) && !rig.log.contains(.key) && rig.writes.isEmpty)
        #expect(doc.text == "前この後" && doc.selection == 3..<3)
        // The next key restores the rest once and then has its own meaning.
        doc.reportedSelection = nil
        rig.duringSend = { _ in #expect(doc.text == "前この箸後" && doc.mark == 3..<4) }
        let answer = try rig.key(.return, scriptedReply(commit: "箸", live: live))
        #expect(answer == .consumed)
        #expect(doc.text == "前この箸後" && doc.mark == nil && doc.selection == 4..<4)
        #expect(rig.log.filter { $0 == .key || $0 == .mark || $0 == .commit } == [.mark, .key, .commit])
    }

    // The caret can also become unreadable after the key has observed it.
    enum Moment: CaseIterable { case beforeWrite, whileReadingThePrefix }

    @Test(arguments: [false, true], Moment.allCases)
    func editingKeyWaitsWhenTheCaretDisappearsBeforeTheWrite(live: Bool, moment: Moment) throws {
        for key in [KeyKind.return, .space, .delete, .tab, .other, .character, .escape] {
            let rig = try unplaced(live)
            let doc = rig.document
            doc.reportedSelection = nil
            switch moment {
            case .beforeWrite: rig.beforeWrite = { (_: CoreRig) in doc.reportedSelection = .unavailable }
            case .whileReadingThePrefix: doc.onTextRead = { doc.reportedSelection = .unavailable }
            }
            let typing = key == .character
            let answer = try rig.key(key, typing ? scriptedReply("い", live: live) : nil)
            doc.onTextRead = nil
            let waits = !typing && key != .escape
            #expect(answer == .consumed, "\(key)")
            #expect(pending(rig) == (waits ? "箸" : nil), "\(key)")
            #expect(doc.text == (typing ? "前このい後" : "前この後"), "\(key)")
            guard waits else { continue }
            #expect(!rig.log.contains(.reset) && !rig.log.contains(.key) && rig.writes.isEmpty, "\(key)")
        }
    }

    @Test(arguments: [false, true], [KeyKind.arrow, .eisu, .kana])
    func otherKeysKeepTheirRoleWhenTheCaretDisappearsBeforeTheWrite(live: Bool, key: KeyKind) throws {
        let rig = try unplaced(live)
        rig.document.reportedSelection = nil
        rig.beforeWrite = { $0.document.reportedSelection = .unavailable }
        let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
        #expect(answer == (key == .arrow ? .passThrough : .consumed))
        #expect(pending(rig) == (key == .arrow ? "箸" : nil))
        #expect(rig.core.mode == (key == .eisu ? .direct : .hiragana))
        #expect(rig.writes.isEmpty && rig.document.text == "前この後")
    }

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
                // The application gets the key back once the rest is gone.
                // Known limit where the report contradicts (!waits): the
                // rest 箸 is lost, as with a stale mark in Word (#217).
                let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
                #expect(answer == (waits ? .consumed : .passThrough), "\(report) \(key)")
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
            return ["\(answer)", doc.text, "\(String(describing: doc.mark))", "\(rig.core.mode)", "\(rig.log)"]
        }
        #expect(try press(readable: false) == press(readable: true))
    }

    // Pressing and releasing Shift alone asks for nothing here. The rest stays
    // and the application still sees the release.
    @Test(arguments: [false, true], [false, true])
    func modifierAloneKeepsTheUnplacedRemainder(live: Bool, atWrite: Bool) throws {
        for hidden in [false, true] {
            let rig = try unplaced(live)
            let doc = rig.document
            let hide = {
                if hidden {
                    doc.reportedSelection = nil
                    doc.reportedMark = .unavailable
                } else { doc.reportedSelection = .unavailable }
            }
            if atWrite {
                doc.reportedSelection = nil
                rig.beforeWrite = { (_: CoreRig) in hide() }
            } else { hide() }
            let answer = try rig.drive(.modifier(rig.owner, .other), reply: nil, then: nil)
            #expect(answer == .passThrough && pending(rig) == "箸", "\(hidden)")
            #expect(rig.writes.isEmpty && !rig.log.contains(.key) && !rig.log.contains(.reset))
        }
    }

    @Test(arguments: [false, true])
    func modeSwitchLeavesTheUnplacedRemainder(live: Bool) throws {
        let rig = try unplaced(live)
        try rig.notify(.mode(rig.owner, .direct))
        #expect(rig.core.mode == .direct && !rig.core.hasRemainder)
        #expect(rig.writes.isEmpty && rig.document.text == "前この後")
    }

    // A hidden mark never proves that the old one ended, even at the right
    // caret. The rest waits until the application reports the end.
    @Test(arguments: [false, true], [KeyKind.return, .space, .delete, .tab, .other])
    func hiddenMarkKeepsTheRemainderUntilItsEndIsReported(live: Bool, key: KeyKind) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedMark = .unavailable
        for selection in [ObservedRange.unavailable, nil, nil] {
            doc.reportedSelection = selection
            let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(answer == .consumed && pending(rig) == "箸")
            #expect(rig.writes.isEmpty && doc.text == "前この後")
        }
        doc.reportedMark = nil
        rig.duringSend = { #expect($0.document.text == "前この箸後" && $0.document.mark == 3..<4) }
        let answer = try rig.key(key, scriptedReply("端", live: live))
        #expect(answer == .consumed && !rig.core.hasRemainder)
        #expect(doc.text == "前この端後" && doc.mark == 3..<4)
    }

    // The last report decides. One taken before the text was read neither
    // allows a write nor delays it.
    @Test(arguments: [false, true], [false, true])
    func lastReportOfTheMarkDecides(live: Bool, ends: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        var reads = 0
        rig.beforeWrite = { (_: CoreRig) in
            doc.reportedMark = ends ? .unavailable : nil
            doc.onTextRead = { [weak doc] in
                reads += 1
                doc?.reportedMark = ends ? nil : .unavailable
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
            #expect(answer == .passThrough && !rig.core.hasRemainder, "\(index)")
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

    private func mark(_ location: Int, _ length: Int) throws -> ObservedRange {
        .value(try #require(DocumentRange(location: location, length: length)))
    }

    @Test(arguments: [false, true], [KeyKind.space, .delete, .tab, .other])
    func firstKeyAfterTheCaretReturnsActsOnTheRemainder(live: Bool, key: KeyKind) throws {
        let rig = try unplaced(live)
        try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
        rig.document.reportedSelection = nil
        rig.duringSend = { #expect($0.document.text == "前この箸後" && $0.document.mark == 3..<4) }
        let answer = try rig.key(key, scriptedReply("端", live: live))
        #expect(answer == .consumed && !rig.core.hasRemainder)
        #expect(rig.document.text == "前この端後" && rig.document.mark == 3..<4)
    }

    // The same caret and length do not prove the text before it.
    @Test(arguments: [false, true])
    func editingKeyDoesNotRestoreAfterAChangedPrefix(live: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        try doc.replace("その", at: 1..<3)
        doc.selection = 3..<3
        let answer = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(answer == .passThrough && !rig.core.hasRemainder)
        #expect(rig.writes.isEmpty && doc.text == "前その後")
    }

    // Nobody pressed a key, so a late correction may not discard anything. The
    // deferral retires the one for the whole clause and never reserves another.
    @Test(arguments: [false, true])
    func lateCorrectionKeepsTheUnplacedRemainder(live: Bool) throws {
        func correction(_ reading: String) -> Reply.Callback {
            .init(action: .correction, generation: 1, reading: reading, delayMilliseconds: 10)
        }
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("この箸", callback: correction("このはし"), live: live))
        let due = try #require(rig.timer.reservation)
        try #require(rig.core.currentReservation?.notice == due.notice)
        rig.afterWrite = { $0.document.reportedSelection = .unavailable }
        try rig.key(.other, scriptedReply("箸", commit: "この", callback: correction("はし"), live: live))
        try #require(pending(rig) == "箸")
        #expect(rig.core.currentReservation == nil)
        rig.clearLog()
        rig.clock = due.due
        try rig.notify(.correctionDue(due.notice))
        #expect(pending(rig) == "箸" && rig.log.isEmpty)
    }

    // A caret that is readable elsewhere, or protection, is evidence that the
    // old position is no longer ours to wait for.
    @Test(arguments: [false, true], [false, true])
    func editingKeyDoesNotWaitAfterTheCaretMovedOrProtectionBegan(live: Bool, secure: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        if secure { doc.secure = true } else { doc.selection = 4..<4 }
        let answer = try rig.key(.return)
        #expect(answer == .passThrough)
        #expect(!rig.core.hasRemainder && rig.writes.isEmpty)
        #expect(doc.text.hasPrefix("前この"))
    }

    // Every other role is unchanged while the caret is unreadable.
    @Test(arguments: [false, true])
    func otherKeysStillLeaveTheUnplacedRemainder(live: Bool) throws {
        var rig = try unplaced(live)
        var answer = try rig.drive(.key(rig.owner, .arrow), reply: nil, then: nil)
        #expect(answer == .passThrough && pending(rig) == "箸")
        answer = try rig.key(.escape)
        #expect(answer == .consumed && !rig.core.hasRemainder && rig.writes.isEmpty)
        #expect(rig.document.text == "前この後")

        rig = try unplaced(live)
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(!rig.core.hasRemainder && rig.document.text == "前このい後")

        rig = try unplaced(live)
        answer = try rig.drive(.key(rig.owner, .unmapped), reply: nil, then: nil)
        #expect(answer == .passThrough && !rig.core.hasRemainder && rig.writes.isEmpty)

        for (key, mode) in [(KeyKind.eisu, InputMode.direct), (.kana, .hiragana)] {
            rig = try unplaced(live)
            try rig.key(key)
            #expect(rig.core.mode == mode && !rig.core.hasRemainder)
            #expect(rig.document.text == "前この後")
        }
    }
}

// The application can move its caret while we read it. Only the last report
// before the write counts, and it has to name the destination itself.
extension SplitSafetyTests {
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

    // Once the write began, its result is the application's. Never offer it again.
    @Test(arguments: [false, true])
    func ignoredRemainderIsNotWrittenAgain(live: Bool) throws {
        let rig = try unplaced(live)
        let doc = rig.document
        doc.reportedSelection = nil
        rig.nextWriteApplies = false
        try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(rig.outcomes.last == .unconfirmed && !rig.core.hasRemainder)
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == "前このい後")
        #expect(rig.writes.filter { if case .mark("箸", _) = $0.action { true } else { false } }.count == 1)
    }
}
