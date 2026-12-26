// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// From the tests of the old controller at 1c4a350f6. A scripted response
// supplies the two parts, not a result for the document verification.
@MainActor
struct SplitCommitTests: SplitFixture {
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
    func splitCommitCannotDisableTheNextFreshKey(live: Bool, secure: Bool) throws {
        let rig = try start(live, secure: secure, replyLive: live)
        let doc = rig.document
        let selections = doc.selectedRangeReads
        let reads = doc.textReads
        rig.afterWrite = { $0.document.selection = 4..<4 }
        try split(rig, live: live, commits: secure ? 0 : 1)
        #expect(!rig.log.contains(.reset))
        #expect(doc.text == (secure ? "前この箸後" : "前この後"))
        #expect(doc.markedText == (secure ? "この箸" : nil))
        #expect(doc.selection == 4..<4)

        // Use the session's actual reading. A scripted "い" would hide
        // whether the old suffix was dropped or sent twice (#214).
        let key = try rig.press(.text("い"), character: "i")
        #expect(key == .consumed)
        let expected = secure ? "前この箸い後" : "前この後い"
        #expect(doc.text == expected)
        #expect(doc.mark == (secure ? 1..<5 : 4..<5))
        let sends = rig.log.filter { $0 == .reset || $0 == .key }
        #expect(sends == (secure ? [.key, .key] : [.key, .reset, .key]))
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == expected)
        #expect(doc.mark == nil)
        #expect(doc.selection == 5..<5)
        #expect(!rig.log.contains(.delegate))
        if secure {
            #expect(rig.requests.allSatisfy { $0.context.text == .protected })
            #expect(doc.selectedRangeReads == selections)
            #expect(doc.textReads == reads)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func protectedSplitFollowsOnlyTheReportedEndOfTheMark(live: Bool, ended: Bool) throws {
        let rig = try start(live, secure: true, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { _ in
            if ended { doc.mark = nil }
            doc.selection = 5..<5
        }
        try split(rig, live: live, commits: 0)
        #expect(doc.text == "前この箸後")
        #expect(doc.markedText == (ended ? nil : "この箸"))
        let key = try rig.press(.text("い"), character: "i")
        #expect(key == .consumed)
        let expected = ended ? "前この箸後い" : "前この箸い後"
        #expect(doc.text == expected)
        #expect(doc.markedText == (ended ? "い" : "この箸い"))
        #expect(rig.log.filter { $0 == .reset }.count == (ended ? 1 : 0))
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == expected)
        #expect(doc.mark == nil)
        #expect(doc.selectedRangeReads == 0)
        #expect(doc.selectionReads == 0)
        #expect(doc.textReads == 0)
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

extension SplitCommitTests {
    @Test(arguments: [false, true], [false, true])
    func splitNextKeyChoosesTheCurrentRecoveryRecordOnce(live: Bool, secure: Bool) throws {
        // kKeepsMark / kEndsMark. The original candidate-only mutation is
        // not an IMK event and cannot be injected through the Swift driver.
        for ends in [false, true] {
            let rig = try start(live)
            try split(rig)
            let doc = rig.document
            let page = try #require(rig.display.page)
            try #require(doc.mark == 3..<4)
            doc.secure = secure
            if ends { doc.mark = nil }
            doc.selection = 4..<4
            let selections = doc.selectedRangeReads
            let reads = doc.textReads
            rig.clearLog()
            if !ends && !secure {
                let late = CandidateAction(list: page.list, kind: .select, category: .conversion, id: 0, value: "箸")
                rig.duringObservation = { try $0.notify(.candidate(page.token, late)) }
            }
            try rig.key(.character, scriptedReply(ends ? "い" : "箸い"))
            if !ends && !secure { #expect(rig.requests.count == 1) }
            #expect(rig.log.filter { $0 == .key }.count == 1)
            #expect(rig.log.contains(.reset) == ends)
            #expect(!rig.log.contains(.commit) && rig.display.page == nil)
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
}

extension SplitCommitTests {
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
            if case .remainder(let pending?, _) = rig.core.phase {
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
                #expect(answer == (hostEndedMark ? .passThrough : .consumed))
            }
        }
        try splitDuringNativeInput(rig, live: live)
        #expect(doc.text == (hostEndedMark ? "前この箸a" : "前この箸後"), "本文 \(doc.text.debugDescription) 操作 \(rig.log)")
        #expect(doc.mark == nil)
        #expect(doc.selection == (hostEndedMark ? 5..<5 : 4..<4))
        #expect(rig.log.filter { $0 == .delegate }.count == (hostEndedMark ? 1 : 0))
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func switchingFieldsDuringResetPreventsThePendingKey(live: Bool) throws {
        try SplitCommitTests().checkReset(live: live, cancel: false)
    }
}
