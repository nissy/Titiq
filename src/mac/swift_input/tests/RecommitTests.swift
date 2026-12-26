// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// A word that was undone is typed on and committed again, and the presses of
// Kana or Eisu that ask for it are counted in pairs.
@MainActor
struct RecommitTests: RecoveryFixture {
    @Test(arguments: [false, true], [UInt64(499_000_000), 500_000_000])
    func noUndoTargetCanStartTheNextPair(live: Bool, interval: UInt64) throws {
        let rig = try CoreRig(live: live)
        let start = rig.clock
        try rig.key(.kana)
        rig.clock = start + interval
        try rig.key(.kana)
        #expect(rig.log.filter { $0 == .readSelection }.count == (interval < 500_000_000 ? 1 : 0))
        rig.clock += 125_000_000
        try rig.key(.kana)
        #expect(rig.log.filter { $0 == .readSelection }.count == (interval < 500_000_000 ? 2 : 1))
        #expect(rig.requests.isEmpty && rig.writes.isEmpty)
    }

    // DoubleTapKanaStartsANewPairAfterRestoringText. Test the boundary
    // once, plus the two ways a third press can start during recovery.
    enum Pair: CaseIterable { case early, boundary, afterWrite, undoEarly, undoLate }

    @Test(arguments: [false, true], Pair.allCases)
    func restoringTheSelectionConsumesThePairOnlyOnce(live: Bool, pair: Pair) throws {
        let undo = pair == .undoEarly || pair == .undoLate
        let doc = undo ? FakeDocument("前後", selection: 1..<1) : FakeDocument("前読み後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        if undo {
            try rig.key(.character, scriptedReply(commit: "読み", undoID: 42, live: live))
            rig.clearLog()
        }
        rig.clock = 1_000_000_000
        try rig.key(.kana)
        rig.clock = 1_125_000_000
        if pair == .afterWrite {
            rig.afterWrite = { driver in
                driver.clock = 1_250_000_000
                try driver.key(.kana)
            }
        }
        let answer = undo ? preview("よみ") : scriptedReply("よみ")
        try rig.key(.kana, answer, then: undo ? answer : nil)
        if pair != .afterWrite {
            rig.clock = 1_250_000_000
            try rig.key(.kana)
        }
        #expect(rig.log.filter { $0 == .reconvert || $0 == .undo(42) } == [undo ? .undo(42) : .reconvert])
        try #require(doc.markedText == "よみ" && !rig.log.contains(.toggle))
        let milliseconds: UInt64 = switch pair {
        case .early: 499
        case .boundary: 500
        case .undoLate: 501
        case .afterWrite, .undoEarly: 125
        }
        rig.clock = 1_250_000_000 + milliseconds * 1_000_000
        let paired = milliseconds < 500
        try rig.key(.kana, paired ? scriptedReply("ヨミ") : nil)
        let expected = paired ? "ヨミ" : "よみ"
        #expect(rig.log.filter { $0 == .toggle }.count == (paired ? 1 : 0))
        #expect(rig.document.markedText == expected)
        try rig.key(.return, scriptedReply(commit: expected))
        #expect(rig.document.text == "前" + expected + "後" && rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    @Test(arguments: [false, true])
    func typingAfterUndoContinuesTheRestoredWord(live: Bool) throws {
        try checkRestoredWord(live: live, reactivate: false)
    }

    fileprivate func checkRestoredWord(live: Bool, reactivate: Bool) throws {
        let doc = FakeDocument("", selection: 0..<0)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply(commit: "きょうは", undoID: 42))
        try #require(doc.text == "きょうは" && doc.mark == nil)
        rig.clearLog()
        rig.duringSend = { preparing in
            try #require(preparing.log.last == .prepareUndo(42))
            preparing.duringSend = { confirming in
                try #require(confirming.log.last == .undo(42))
                try #require(doc.markedText == "きょうは")
                if reactivate { try confirming.activate(doc) }
            }
        }
        try rig.undoLastCommit()
        try #require(rig.log.filter { $0 == .undo(42) }.count == 1)
        #expect(rig.session.undos == 1)
        // Inspect the target at send time, before inserting the reply.
        let inspect: CoreRig.Hook = { driver in
            try #require(driver.log.last == .key)
            #expect(doc.text == "きょうは")
            #expect(doc.mark == 0..<4, "送信時の下線 \(String(describing: doc.mark))、操作順 \(driver.log)")
        }
        rig.duringSend = { driver in
            if driver.log.last == .reset { driver.duringSend = inspect } else { try inspect(driver) }
        }
        let next = try rig.press(.text("い"))
        let sends = rig.log.filter { $0 == .prepareUndo(42) || $0 == .undo(42) || $0 == .reset || $0 == .key }
        #expect(next == .consumed)
        #expect(sends.filter { $0 != .reset } == [.prepareUndo(42), .undo(42), .key])
        #expect(doc.text == "きょうはい",
                "本文 \(doc.text.debugDescription)、送信順 \(sends)、書き込み \(rig.writes.map(\.action))、結果 \(rig.outcomes)")
        #expect(doc.mark == 0..<5)
        #expect(doc.selection == 5..<5)
    }

}

extension RecommitTests {
    enum RecommitRoute: CaseIterable { case exactMark, caretMark, adjacentUtf16, explicitSelection, directSelection }

    // DoubleKanaUsesTheSameSpanBeforeAndAfterRecommit, with the current
    // selection-reconversion contract for the explicitly selected input.
    @Test(arguments: [false, true], RecommitRoute.allCases)
    func doubleKanaKeepsTheOriginalSpanAcrossRecommit(live: Bool, route: RecommitRoute) throws {
        let adjacent = route == .adjacentUtf16
        let prefix = adjacent ? "前😀" : ""
        let suffix = adjacent ? "𠮷野後" : ""
        let word = adjacent ? "𠮷野" : "日本"
        let reading = adjacent ? "よしの" : "にほん"
        let span = try #require(DocumentRange(location: prefix.utf16.count, length: word.utf16.count))
        let doc = recommitDocument(route, prefix: prefix, suffix: suffix, reading: reading)
        let rig = try CoreRig(doc, live: live)
        if route != .directSelection {
            try prepareUndoableWord(in: rig, word: word, reading: reading, selected: route == .explicitSelection)
        }
        for id in [UInt64(41), 42] {
            rig.clearLog()
            let result = scriptedReply(commit: word, undoID: id)
            if id == 41 && route == .directSelection {
                try rig.notify(.reedit(rig.owner), reply: result)
                #expect(rig.log.contains(.reconvert))
            } else {
                #expect(try rig.key(.return, result) == .consumed)
            }
            #expect(rig.log.filter { $0 == .commit }.count == 1)
            try #require(doc.text == prefix + word + suffix && doc.mark == nil)
            try #require(doc.selection == span.end..<span.end)
            try #require(rig.core.phase.undoTarget?.id == id && rig.core.phase.undoTarget?.span == span)
            if id == 41 && route == .exactMark { #expect(doc.textReads == 0) }

            let response = preview(reading, count: Int32(word.unicodeScalars.count))
            let restored = span.location..<(span.location + reading.utf16.count)
            try undoWithTwoKanaTaps(in: rig, id: id, committed: span, restoring: restored, response: response)
            #expect(doc.text == prefix + reading + suffix)
            #expect(doc.mark == restored)
            #expect(doc.selection == restored.upperBound..<restored.upperBound)
        }
        #expect(rig.session.undos == 2)
        rig.clearLog()
        let next = try rig.press(.text("い"), character: "i")
        #expect(next == .consumed)
        #expect(rig.requests.count == 1)
        #expect(rig.log.filter { $0 == .key || $0 == .mark || $0 == .commit || $0 == .delegate } == [.key, .mark])
        #expect(doc.text == prefix + reading + "い" + suffix)
        #expect(doc.mark == span.location..<(span.location + reading.utf16.count + 1))
    }

    private func recommitDocument(_ route: RecommitRoute, prefix: String, suffix: String,
                                  reading: String) -> FakeDocument {
        let start = prefix.utf16.count
        let selected = route == .explicitSelection || route == .directSelection ? reading : ""
        let doc = FakeDocument(prefix + selected + suffix, selection: start..<(start + selected.utf16.count))
        if route != .exactMark {
            // Match MockClient.markAtCaret without moving the real underline.
            doc.onMarkRead = { [weak doc] in
                guard let doc else { return }
                doc.reportedMark = DocumentRange(location: doc.selection.lowerBound, length: doc.mark?.count ?? 0)
                    .map(ObservedRange.value)
            }
        }
        return doc
    }

    private func prepareUndoableWord(in rig: CoreRig, word: String, reading: String, selected: Bool) throws {
        guard selected else {
            try rig.key(.character, scriptedReply(word))
            return
        }
        let span = try #require(DocumentRange(location: 0, length: reading.utf16.count))
        try rig.key(.kana)
        try rig.key(.kana, scriptedReply(reading, live: false))
        #expect(rig.log.filter { $0 == .reconvert }.count == 1)
        #expect(rig.writes.map(\.target) == [.selection(span)])
        #expect(rig.document.mark == 0..<span.end)
        #expect(rig.document.markedText == reading)
        rig.clearLog()
        let space = try rig.key(.space, scriptedReply(word, live: false))
        #expect(space == .consumed)
        #expect(rig.requests.count == 1)
        #expect(rig.log.filter { $0 == .key || $0 == .mark || $0 == .commit || $0 == .delegate } == [.key, .mark])
        #expect(rig.document.text == word)
        #expect(rig.document.markedText == word)
        #expect(rig.document.mark == span.location..<(span.location + word.utf16.count))
    }

    private func undoWithTwoKanaTaps(in rig: CoreRig, id: UInt64, committed: DocumentRange,
                                     restoring: Range<Int>, response: Reply) throws {
        rig.clearLog()
        let first = try rig.key(.kana)
        #expect(first == .consumed)
        #expect(rig.requests.isEmpty)
        rig.duringSend = { preparing in
            #expect(preparing.log.last == .prepareUndo(id))
            #expect(preparing.document.mark == nil)
            preparing.duringSend = { confirming in
                #expect(confirming.log.last == .undo(id))
                #expect(confirming.document.mark == restoring)
            }
        }
        let second = try rig.key(.kana, response, then: response)
        #expect(second == .consumed)
        #expect(rig.requests.count == 2)
        let order: [CoreRig.Action] = [.prepareUndo(id), .mark, .undo(id)]
        #expect(rig.log.filter { order.contains($0) } == order)
        #expect(rig.writes.map(\.target) == [.selection(committed)])
        #expect(!rig.log.contains(.delegate))
    }

    @Test(arguments: [false, true], [false, true])
    func successfulCorrectionCannotRewriteTheNextEditAfterReturn(live: Bool, delayed: Bool) throws {
        let rig = try waiting(live: live, reading: "はし")
        let doc = rig.document
        let owner = rig.owner
        let original = try #require(rig.core.phase.mark?.version.edit)
        let poll = try #require(rig.timer.reservation)
        try #require(rig.core.currentReservation?.notice == poll.notice)
        try #require(doc.text == "前はし後" && doc.mark == 1..<3)
        var next: EditVersion?
        var afterTyping: [CoreRig.Action]?
        if delayed {
            // CoreRig applies the successful result to the session model
            // first. Delay only delivery to Core, not the engine's answer.
            rig.duringSend = { driver in
                try #require(driver.log.last == .correct && driver.session.reading == "箸")
                try #require(doc.text == "前はし後" && doc.mark == 1..<3)
                next = try finishCorrectionAndType(in: driver)
                afterTyping = driver.log
            }
        }
        rig.clock = poll.due
        try rig.fireTimer(scriptedReply("箸", live: live))
        if delayed {
            let beforeDelivery = try #require(afterTyping)
            #expect(rig.log == beforeDelivery)
        } else {
            try #require(doc.text == "前箸後" && doc.mark == 1..<2)
            next = try finishCorrectionAndType(in: rig)
        }
        // The timer fired once. Core has consumed the reservation; the same
        // notification delivered again must do nothing.
        #expect(rig.core.currentReservation == nil)
        let beforeRepeatedDue = rig.log
        try rig.notify(.correctionDue(poll.notice))
        #expect(rig.log == beforeRepeatedDue)

        let edit = try #require(next)
        #expect(rig.core.active && rig.core.owner == owner)
        #expect(edit.edit != original && rig.core.phase.mark?.version == edit)
        #expect(doc.text == "前箸い後" && doc.mark == 2..<3 && doc.selection == 3..<3)
        let actions: [CoreRig.Action] = [.correct, .key, .mark, .commit, .reset, .delegate, .reserve]
        let prefix: [CoreRig.Action] = delayed ? [.correct] : [.correct, .mark]
        #expect(rig.log.filter { actions.contains($0) } == prefix + [.key, .commit, .key, .mark])
        #expect(rig.requests.count == 3 && rig.writes.count == (delayed ? 2 : 3))
        guard let first = rig.requests.first, case .correct(let sent) = first.kind else {
            throw CoreRig.Failure.unexpectedCommand
        }
        #expect(sent.action == .correction && sent.generation == 7 && sent.reading == "はし")
        #expect(sent.delayMilliseconds == 10)
        let data = try #require(sent.commandData)
        #expect(TitiqMatchesCorrectionCommand(data, "はし"))
        #expect(rig.requests.allSatisfy { $0.token.owner == owner && $0.context.settings.liveConversion == live })
        #expect(rig.session.commits == 1)
    }

    private func finishCorrectionAndType(in rig: CoreRig) throws -> EditVersion {
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        try #require(rig.document.text == "前箸後" && rig.document.mark == nil && rig.document.selection == 2..<2)
        let next = try rig.press(.text("い"), character: "i")
        #expect(next == .consumed)
        try #require(rig.document.text == "前箸い後" && rig.document.mark == 2..<3 && rig.document.selection == 3..<3)
        return try #require(rig.core.phase.mark?.version)
    }

    struct KanaSequence: Sendable {
        let milliseconds: [UInt64]
        let attempts: [Int]
    }
}

extension RecommitTests {
    @Test(arguments: [false, true], [
        KanaSequence(milliseconds: [1000, 1499], attempts: [2]),
        KanaSequence(milliseconds: [1000, 1500, 2001], attempts: []),
        KanaSequence(milliseconds: [1000, 2000, 2250], attempts: [3]),
        KanaSequence(milliseconds: [1000, 1125, 1250], attempts: [2, 3]),
        KanaSequence(milliseconds: [1000, 1125, 1250, 1375], attempts: [2, 3, 4])
    ])
    func declinedUndoCanStartTheNextPair(live: Bool, sequence: KanaSequence) throws {
        let rig = try commitForUndo("日", live: live)
        for (index, time) in sequence.milliseconds.enumerated() {
            rig.clearLog()
            rig.clock = time * 1_000_000
            let attempt = sequence.attempts.contains(index + 1)
            let answer = try rig.key(.kana, attempt ? scriptedReply(mode: nil, consumed: nil) : nil)
            #expect(answer == .consumed)
            #expect(rig.requests.count == (attempt ? 1 : 0))
            #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == rig.requests.count)
            #expect(rig.document.text == "日" && rig.document.mark == nil && rig.writes.isEmpty)
        }
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == "日い" && rig.document.markedText == "い")
        try rig.press(.enter)
        #expect(rig.document.text == "日い" && rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func doubleEisuRequestsRawTextOnlyOnTheSecondPress(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.clock = 1_000_000_000
        let first = try rig.key(.eisu)
        #expect(first == .consumed && rig.core.mode == .direct)
        try #require(rig.requests.count == 1)
        guard case .turnOff = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        rig.clearLog()
        rig.clock = 1_250_000_000
        let second = try rig.key(.eisu, scriptedReply(mode: nil, consumed: nil))
        #expect(second == .consumed)
        #expect(rig.requests.count == 1 && rig.log.filter { $0 == .commitRaw }.count == 1)
        #expect(rig.document.text == "前後" && rig.writes.isEmpty && rig.document.mark == nil)
        let next = try rig.key(.character, character: "a")
        #expect(next == .passThrough && rig.document.text == "前a後")
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func reactivationDuringUndoConfirmationDoesNotDuplicateTheRestoredWord(live: Bool) throws {
        try RecommitTests().checkRestoredWord(live: live, reactivate: true)
    }
}
