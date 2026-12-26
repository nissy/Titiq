// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What the application must show before an undo is confirmed, and which text
// a refused preview leaves.
@MainActor
struct UndoPreviewTests {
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

    // A zero length and an unavailable length are different host answers.
    @Test(arguments: [false, true], [false, true])
    func undoRequiresTheApplicationToAcceptTheMark(live: Bool, refuses: Bool) throws {
        for report in [ObservedRange.absent, .unavailable] {
            let rig = try committed(live)
            rig.document.reportedMark = report
            rig.nextWriteApplies = !refuses
            try rig.notify(.reedit(rig.owner), reply: undo(), then: refuses ? nil : undo())
            #expect(rig.document.text == (refuses ? "前日本後" : "前よみ後"))
            #expect(rig.log.contains(.undo(42)) == !refuses)
            #expect(rig.document.mark == (refuses ? nil : 1..<3))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func undoRequiresTheSameTextInsideTheMark(live: Bool, atCaret: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        rig.afterWrite = { [unowned doc] _ in
            if atCaret { doc.reportedMark = .value(try #require(DocumentRange(location: 3, length: 2))) }
            doc.onMarkRead = { [unowned doc] in
                doc.onMarkRead = nil
                do { try doc.replace("東京", at: 1..<3, cursor: 2..<2) } catch { Issue.record(error) }
            }
        }
        try rig.notify(.reedit(rig.owner), reply: undo())
        #expect(!rig.log.contains(.undo(42)))
        #expect(doc.text == "前東京後")
        #expect(doc.mark == nil)
        doc.reportedMark = nil
        try rig.expectNextCommitAtEnd("前東京後")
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
        try rig.expectNextCommitAtEnd("前ヨミ後")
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
        for report in [ObservedRange.absent, .unavailable] {
            let rig = try committed(live)
            rig.document.reportedMark = report
            rig.nextWriteApplies = !refuses
            try rig.notify(.reedit(rig.owner), reply: undo("日本"))
            #expect(!rig.log.contains(.undo(42)))
            #expect(rig.document.mark == nil)
            try rig.expectNextCommitAtEnd("前日本後")
        }
    }

    @Test(arguments: [false, true], [false, true])
    func undoWithoutMarkedRangeChecksTheCaretForOverlappingText(live: Bool, refuses: Bool) throws {
        for report in [ObservedRange.absent, .unavailable] {
            let rig = try committed(live, suffix: "語後")
            rig.document.reportedMark = report
            rig.nextWriteApplies = !refuses
            try rig.notify(.reedit(rig.owner), reply: undo("日本語"), then: refuses ? nil : undo("日本語"))
            #expect(rig.log.contains(.undo(42)) == !refuses)
            #expect(rig.document.text == (refuses ? "前日本語後" : "前日本語語後"))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func undoRestoresOnlyItsOwnMarkOnFailure(live: Bool, disconnected: Bool) throws {
        let rig = try committed(live, text: "𠮷山")
        rig.duringSend = { preparing in
            preparing.duringSend = { confirming in
                #expect(confirming.log.last == .undo(42))
                #expect(confirming.document.text == "前よみ後" && confirming.document.mark == 1..<3)
            }
        }
        try rig.notify(.reedit(rig.owner), reply: undo(), then: scriptedReply(sent: !disconnected))
        #expect(rig.log.contains(.undo(42)))
        #expect(rig.log.contains(.reset) == disconnected)
        try rig.expectNextCommitAtEnd("前𠮷山後")
    }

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

extension UndoPreviewTests {
    // The preview starts exactly where a successful replacement would start.
    @Test(arguments: [false, true])
    func undoMustNotInsertAtTheStartOfTheCommit(_ live: Bool) throws {
        let rig = try committed(live, text: "い", offset: -1, moveBack: 1)
        let doc = rig.document
        try #require(doc.selection == 1..<1)
        doc.ignoresReplacement = true
        defer {
            #expect(rig.log.contains(.prepareUndo(42)), "操作 \(rig.log)")
            #expect(!rig.log.contains(.undo(42)), "操作 \(rig.log)")
        }
        let preview = scriptedReply("い", deletion: .init(offset: 0, length: 1), live: live)
        try rig.notify(.reedit(rig.owner), reply: preview)
        #expect(doc.text == "前い後")
        #expect(doc.mark == nil)
        #expect(doc.selection == 1..<1)
    }

    // The insertion is already observed. Change the marked text during the
    // length check for the separate write that would remove it.
    @Test func undoMustRecheckTheTextAfterMeasuringTheInsertion() throws {
        let doc = FakeDocument("前いい後", selection: 3..<3)
        doc.mark = 2..<3
        let client = DocumentClient(doc)
        let host = HostAdapter(capabilities: doc.capabilities) { false }
        let extra = try #require(DocumentRange(location: 2, length: 1))
        let original = Committed(id: 42, text: "い", span: try #require(DocumentRange(location: 1, length: 1)),
                                 caret: try #require(DocumentRange(location: 2, length: 0)), cursorOffset: 0)
        let anchor = WriteAnchor(original: extra, documentLength: 4, commitCursorOffset: 0, priorText: "い",
                                 priorSelection: nil)
        var plan = WritePlan(token: StageScript.token(), ordinal: WriteOrdinal(2), protection: .normal,
                             target: .selection(extra), action: .commit(""), anchor: anchor)
        plan.undoRollback = (original, try #require(MarkedRange(location: 1, length: 0, in: "い")))
        client.queried = { query in
            guard query == .length else { return }
            do { try doc.replace("X", cursor: 1..<1) } catch { Issue.record(error) }
        }
        _ = host.apply(plan, to: client, current: { true }, issue: { _ in
            Issue.record("変更済みの下線を消す許可を求めた")
            return .rejected
        })
        #expect(doc.text == "前いX後")
    }

    @Test(arguments: [false, true])
    func undoLeavesAnInsertedMarkAloneWhenEvidenceChanges(_ live: Bool) throws {
        enum Change: CaseIterable { case move, edit, protect, length }
        for change in Change.allCases {
            var lengthReads = 0
            let rig = try committed(live, text: "い")
            let doc = rig.document
            doc.ignoresReplacement = true
            rig.afterWrite = { [unowned doc] _ in
                try #require(doc.text == "前いい後" && doc.mark == 2..<3)
                switch change {
                case .length:
                    doc.onLengthRead = { [unowned doc] in
                        lengthReads += 1
                        guard lengthReads == 2 else { return }
                        doc.onLengthRead = nil
                        do {
                            try doc.replace("X", cursor: 1..<1)
                        } catch { Issue.record(error) }
                    }
                case .move: doc.selection = 4..<4
                case .edit:
                    doc.mark = nil
                    doc.selection = 1..<2
                    try doc.replace("別")
                    doc.mark = 2..<3
                    doc.selection = 3..<3
                case .protect:
                    doc.secure = true
                    doc.onSelectedRangeRead = { Issue.record("保護中に選択を照会") }
                }
            }
            try rig.undoLastCommit()
            #expect(!rig.log.contains(.undo(42)))
            #expect(rig.writes.count == 1)
            #expect(doc.protectedReads == 0)
            if change == .length { #expect(lengthReads == 2) }
            let expected = change == .length ? "前いX後" : (change == .edit ? "前別い後" : "前いい後")
            #expect(doc.text == expected)
            #expect(doc.mark == 2..<3)
            #expect(doc.selection == (change == .move ? 4..<4 : 3..<3))
        }
    }

    @Test(arguments: [false, true])
    func undoMustNotInsertBetweenIdenticalNeighbors(_ live: Bool) throws {
        enum Host { case honors, ignores, unsupported, moves, zeroLength, shortRead }
        for host in [Host.honors, .ignores, .unsupported, .moves, .zeroLength, .shortRead] {
            let rig = try committed(live, text: "い", prefix: "前い", suffix: "い後")
            let doc = rig.document
            doc.ignoresReplacement = host != .honors
            if host == .zeroLength { doc.reportedLength = 0 }
            if host == .shortRead { doc.readLimit = 1 }
            if host == .unsupported { doc.capabilities.remove(.explicitReplacement) }
            if host == .moves { rig.duringSend = { $0.document.selection = 4..<4 } }
            try rig.undoLastCommit()
            if host == .zeroLength {
                #expect(rig.writes.isEmpty)
            } else if host != .unsupported {
                #expect(rig.log.contains(.prepareUndo(42)))
            }
            #expect(rig.log.contains(.undo(42)) == (host == .honors))
            #expect(rig.session.undos == (host == .honors ? 1 : 0))
            try #require(doc.text == "前いいい後")
            #expect(doc.mark == (host == .honors ? 2..<3 : nil))
            #expect(doc.selection == (host == .moves ? 4..<4 : 3..<3))
            if host == .honors { try rig.press(.enter) }
            try rig.press(.text("あ"))
            try rig.press(.enter)
            #expect(doc.text == (host == .moves ? "前いいいあ後" : "前いいあい後"))
            #expect(doc.mark == nil)
        }
    }
}

extension SplitCommitTests {
    @Test(arguments: [false, true], [false, true])
    func undoAfterInterruptedSplit(live: Bool, ignores: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        doc.ignoresReplacement = ignores
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.markedText == "箸")
                doc.selection = 4..<5
                let answer = try nested.key(.character, character: "a")
                #expect(answer == .consumed)
            }
        }
        try splitDuringNativeInput(rig, live: live)
        try #require(doc.text == "前この箸後" && doc.mark == nil && doc.selection == 4..<4)
        #expect(!rig.log.contains(.delegate))
        doc.selection = 5..<5
        try rig.press(.text("い"))
        try rig.press(.enter)
        try #require(doc.text == "前この箸後い" && doc.mark == nil)
        rig.clearLog()
        try rig.undoLastCommit()
        #expect(rig.log.contains(.prepareUndo(1)))
        #expect(rig.log.contains(.undo(1)) == !ignores)
        #expect(doc.text == "前この箸後い")
        #expect(doc.mark == (ignores ? nil : 5..<6))
        #expect(doc.selection == 6..<6)
    }
}
