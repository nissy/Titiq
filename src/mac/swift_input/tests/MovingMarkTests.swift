// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

@MainActor
struct MovingMarkTests {
    @Test(arguments: [false, true], [false, true])
    func movingOrShorteningTheActualMarkCannotReplaceOtherText(live: Bool, late: Bool) throws {
        for span in [0..<2, 1..<2, 2..<4] {
            let rig = try CoreRig(live: live)
            let doc = rig.document
            try rig.press(.text("かり"))
            try #require(doc.text == "前かり後" && doc.mark == 1..<3)
            rig.clearLog()
            let move: CoreRig.Hook = { driver in
                driver.document.mark = span
                driver.document.selection = span.upperBound..<span.upperBound
            }
            if late { rig.beforeWrite = move } else { try move(rig) }
            let answer = try rig.press(.text("い"), character: "i")
            #expect(answer == .consumed && !rig.log.contains(.delegate))
            #expect(doc.text == "前かり後", "span \(span) text \(doc.text)")
            #expect(doc.mark == span && doc.selection == span.upperBound..<span.upperBound)
        }
    }

    // The real selection still follows the actual mark, not the delayed report.
    @Test(arguments: [false, true])
    func aDelayedLengthDoesNotLoseNormalTyping(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("か"))
        let one = try #require(DocumentRange(location: 1, length: 1))
        doc.reportedMark = .value(one)
        let reads = doc.textReads
        try rig.press(.text("り"), character: "r")
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前かりい後" && doc.markedText == "かりい")
        doc.reportedMark = .reportedMark(location: 1, length: 2)
        try rig.press(.text("う"), character: "u")
        #expect(doc.text == "前かりいう後" && doc.markedText == "かりいう")
        #expect(doc.textReads == reads && !rig.log.contains(.delegate))
        doc.reportedMark = nil
        try rig.press(.enter)
        #expect(doc.text == "前かりいう後" && doc.mark == nil)
    }
}
extension MovingMarkTests {
    @Test(arguments: [false, true], [false, true])
    func retryCannotConsumeTheMovedMarkAndResumesOnlyOnce(live: Bool, late: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("かり"))
        try #require(doc.text == "前かり後" && doc.mark == 1..<3)
        let move: CoreRig.Hook = { driver in
            driver.document.mark = 0..<2
            driver.document.selection = 2..<2
        }
        if late { rig.beforeWrite = move } else { try move(rig) }
        rig.clearLog()
        #expect(try rig.press(.text("い"), character: "i") == .consumed && !rig.log.contains(.delegate))
        #expect(doc.text == "前かり後" && doc.mark == 0..<2 && doc.selection == 2..<2)
        doc.mark = 1..<3
        doc.selection = 3..<3
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前かりい後")
        try rig.press(.enter)
        #expect(doc.text == "前かりい後" && doc.mark == nil && doc.selection == 4..<4)
    }

    // Known limitation (#435): Titiq writes nothing over a mark that stands
    // elsewhere, and stops one key at most. The next one goes on, and the
    // application replaces its own mark with it: the word, and any text it
    // moved the mark over. No application is known to move it (#264).
    @Test(arguments: [false, true], [false, true])
    func aMovedMarkStopsOneKeyAndIsThenReplacedByTheNext(live: Bool, enter: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("かり"))
        doc.mark = 0..<2
        doc.selection = 2..<2
        rig.clearLog()
        #expect(try rig.press(.text("い"), character: "i") == .consumed)
        #expect(doc.text == "前かり後" && rig.writes.isEmpty)
        #expect(try rig.press(enter ? .enter : .text("い"), character: "i") == (enter ? .passThrough : .consumed))
        #expect(doc.text == (enter ? "\nり後" : "いり後"))
        #expect(!rig.log.contains(.commit))
    }

    @Test(arguments: [false, true], [false, true])
    func protectionStartsWithAMovedMark(live: Bool, late: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("かり"))
        try #require(doc.mark == 1..<3)
        var reads: (Int, Int)?
        let protect: CoreRig.Hook = { driver in
            let field = driver.document
            reads = (field.textReads, field.selectedRangeReads)
            field.mark = 0..<2
            field.selection = 2..<2
            field.secure = true
        }
        if late { rig.beforeWrite = protect } else { try protect(rig) }
        let answer = try rig.press(.text("い"), character: "i")
        let prior = try #require(reads)
        #expect(answer == .consumed && doc.text == "前かり後" && doc.mark == 0..<2)
        #expect(doc.textReads == prior.0 && doc.selectedRangeReads == prior.1 && doc.protectedReads == 0)
    }

    @Test(arguments: [false, true])
    func aFieldWithoutSelectionSupportIsNotQueriedForIt(live: Bool) throws {
        let doc = FakeDocument()
        doc.capabilities.remove(.selectedRange)
        doc.capabilities = try #require(HostAdapter.capabilities(DocumentClient(doc)))
        let rig = try CoreRig(doc, live: live)
        try rig.press(.text("かり"))
        try #require(doc.mark == 1..<3)
        let reads = (doc.textReads, doc.selectedRangeReads)
        doc.reportedMark = .unavailable
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前かりい後" && doc.markedText == "かりい")
        #expect(doc.textReads == reads.0 && doc.selectedRangeReads == reads.1)
        doc.reportedMark = nil
        try rig.press(.enter)
        #expect(doc.text == "前かりい後" && doc.mark == nil)
    }
}
extension MovingMarkTests {
    @Test(arguments: [false, true], [false, true])
    func surroundingTextNeverBecomesPartOfTheFirstReading(live: Bool, late: Bool) throws {
        for (span, caret) in [(1..<4, 3..<3), (2..<4, 2..<2)] {
            let rig = try CoreRig(live: live)
            let doc = rig.document
            try rig.press(.text("かり"))
            try #require(doc.text == "前かり後" && doc.mark == 1..<3 && doc.selection == 3..<3)
            rig.clearLog()
            let move: CoreRig.Hook = { driver in
                driver.document.mark = span
                driver.document.selection = caret
            }
            if late { rig.beforeWrite = move } else { try move(rig) }
            let answer = try rig.press(.text("い"), character: "i")
            #expect(answer == .consumed && !rig.log.contains(.delegate))
            #expect(doc.text == "前かり後", "span \(span), caret \(caret), text \(doc.text)")
            #expect(doc.mark == span && doc.selection == caret)
        }
    }

    // Here the real mark never moves. Only its reported location is the
    // expected end caret, even when another word follows that caret.
    @Test(arguments: [false, true])
    func ordinaryTypingWithTheMarkReportedAtTheExpectedCaret(live: Bool) throws {
        let doc = FakeDocument("前後続文")
        let rig = try CoreRig(doc, live: live)
        try rig.press(.text("かり"))
        try #require(doc.mark == 1..<3 && doc.selection == 3..<3)
        doc.reportedMark = .reportedMark(location: 3, length: 2)
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前かりい後続文" && doc.mark == 1..<4)
        doc.reportedMark = nil
        try rig.press(.enter)
        #expect(doc.text == "前かりい後続文" && doc.mark == nil && !rig.log.contains(.delegate))
    }
}

extension MovingMarkTests {
    @Test(arguments: [false, true], [false, true])
    func deletingCannotExposeTheFollowingText(live: Bool, late: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("かり"))
        try rig.press(.delete)
        try #require(doc.text == "前か後" && doc.mark == 1..<2 && doc.selection == 2..<2)
        rig.clearLog()
        if late {
            rig.beforeWrite = { $0.document.mark = 1..<3 }
        } else {
            doc.mark = 1..<3
        }
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前か後" && doc.mark == 1..<3 && !rig.log.contains(.delegate))
        // The next key goes on (aMovedMarkStopsOneKeyAndIsThenReplacedByTheNext).
        #expect(try rig.press(.enter) == .passThrough && !rig.log.contains(.commit))
        #expect(doc.text == "前\n")
    }

    @Test(arguments: [false, true], [false, true])
    func caughtUpReportRetiresOldLengths(live: Bool, atPermit: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("か"))
        try rig.press(.text("り"))
        doc.reportedMark = .reportedMark(location: 1, length: 1)
        if atPermit {
            rig.beforeWrite = { $0.document.reportedMark = nil }
            try rig.press(.text("い"))
            try #require(doc.text == "前かりい後" && doc.mark == 1..<4)
            doc.mark = 1..<2
        } else {
            doc.reportedMark = nil
            rig.beforeWrite = { $0.document.mark = 1..<2 }
        }
        let original = doc.text
        try rig.press(.text("う"))
        #expect(doc.text == original && doc.mark == 1..<2 && !rig.log.contains(.delegate))
    }
}

extension MovingMarkTests {
    @Test(arguments: [false, true])
    func aModifierCanRetireAnOldLengthWithoutWriting(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("か"))
        try rig.press(.text("り"))
        try rig.press(.modifier)
        try #require(doc.text == "前かり後" && doc.mark == 1..<3 && doc.selection == 3..<3)
        doc.mark = 1..<2
        rig.clearLog()
        try rig.press(.text("い"))
        #expect(doc.text == "前かり後" && doc.mark == 1..<2 && !rig.log.contains(.delegate))
    }
}
