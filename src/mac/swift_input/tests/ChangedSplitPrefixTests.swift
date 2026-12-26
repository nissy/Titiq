// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

@MainActor
struct ChangedSplitPrefixTests: RemainderFixture {
    // Conversion changes この to 子の. The caret and the two characters
    // before it are identical whether the client removed the old 箸 or not.
    @Test(arguments: [false, true], [false, true])
    func onlyTheCompletelyReplacedMarkCanResume(live: Bool, partial: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { driver in
            let field = driver.document
            try #require(field.text == "前子の後" && field.mark == nil)
            if partial {
                try field.replace("箸", at: 3..<3)
                field.selection = 3..<3
            }
            field.reportedSelection = .unavailable
            field.reportedMark = .unavailable
        }
        try rig.key(.other, scriptedReply("箸", commit: "子の", live: live))
        try #require(doc.text == (partial ? "前子の箸後" : "前子の後") && doc.selection == 3..<3)
        if !partial { try #require(pending(rig) == "箸") }
        rig.clearLog()
        doc.reportedMark = nil
        doc.reportedSelection = nil
        rig.converter.replyIfKeySent = scriptedReply(commit: "箸", live: live)
        let answer = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(doc.text == "前子の箸後" && doc.mark == nil)
        #expect(!rig.core.hasRemainder)
        if partial {
            #expect(rig.writes.isEmpty && !rig.log.contains(.key))
        } else {
            #expect(answer == .consumed && doc.selection == 4..<4)
            #expect(rig.log.filter { $0 == .mark }.count == 1)
            #expect(rig.log.filter { $0 == .commit }.count == 1)
        }
    }
}

extension ChangedSplitPrefixTests {
    @Test(arguments: [false, true], [false, true])
    func oneMissingCaretDuringTheSameSplit(live: Bool, moved: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        rig.afterWrite = { driver in
            let field = driver.document
            field.reportedMark = .unavailable
            var first = true
            field.onSelectedRangeRead = { [weak field] in
                field?.reportedSelection = first ? .unavailable : nil
                if !first {
                    if moved { field?.selection = 0..<0 }
                    field?.onSelectedRangeRead = nil
                }
                first = false
            }
            driver.beforeWrite = { inner in
                inner.duringWrite = { $0.document.reportedMark = nil }
            }
        }
        try split(rig, live: live)
        if moved {
            // As with a move reported immediately, the next key verifies
            // the position before releasing anything from this split.
            try #require(doc.selection == 0..<0 && doc.text == "前この後")
            _ = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        }
        #expect(doc.text == (moved ? "前この後" : "前この箸後"))
        #expect(!rig.core.hasRemainder)
        #expect(rig.log.filter { $0 == .mark }.count == (moved ? 0 : 1))
    }
}
extension ChangedSplitPrefixTests {
    @Test(arguments: [false, true], [false, true])
    func retryOfMissingCaretMustNoticeAnOldMarkOrProtection(live: Bool, protects: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        var reads: (Int, Int)?
        let old = try mark(1, 3)
        rig.afterWrite = { driver in
            let field = driver.document
            field.reportedMark = .unavailable
            field.reportedSelection = .unavailable
            field.onSelectedRangeRead = { [weak field] in
                guard let field else { return }
                field.onSelectedRangeRead = nil
                field.onMarkRead = { [weak field] in
                    guard let field else { return }
                    field.onMarkRead = nil
                    reads = (field.textReads, field.selectedRangeReads)
                    field.reportedSelection = nil
                    if protects { field.secure = true } else { field.reportedMark = old }
                }
            }
        }
        try split(rig, live: live)
        let prior = try #require(reads)
        #expect(doc.text == "前この後" && doc.mark == nil && doc.selection == 3..<3)
        #expect(!rig.log.contains(.mark))
        if protects {
            #expect(doc.textReads == prior.0 && doc.selectedRangeReads == prior.1 && doc.protectedReads == 0)
        }
    }
}

extension ChangedSplitPrefixTests {
    @Test(arguments: [false, true], [0, 2, Int.max])
    func anUnusableLengthKeepsTheChangedClauseWithItsSuffix(live: Bool, length: Int) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        doc.reportedLength = length
        try rig.key(.other, scriptedReply("箸", commit: "子の", live: live))
        #expect(doc.text == "前子の箸後" && doc.markedText == "子の箸")
        #expect(!rig.log.contains(.commit))
        try rig.key(.return, scriptedReply("", commit: "箸", live: live))
        #expect(doc.text == "前子の箸後" && doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }
}

extension CombinedCommitTests {
    // Word can refuse the prefix and still report the original underline.
    // Passing the next key to the application would replace that entire word:
    // the one after it finds the underline where the word is and ends it.
    @Test(arguments: [false, true], [false, true])
    func rejectedPrefixProtectsTheWord(live: Bool, enter: Bool) throws {
        for field in [Field.office, .ordinary] {
            try rejectedPrefix(live: live, enter: enter, field: field)
        }
    }

    private func rejectedPrefix(live: Bool, enter: Bool, field: Field) throws {
        let rig = try converted(.typing, in: field, live: live)
        let doc = rig.document
        rig.nextWriteApplies = false
        try split(rig, .typing)
        try #require(doc.text == "前今日は後" && doc.mark == 1..<4)
        rig.clearLog()
        let answer = try rig.press(enter ? .enter : .text("う"), character: "u")
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(doc.text == "前今日は後", "actual: \(doc.text)")
        #expect(doc.mark == 1..<4 && doc.selection == 4..<4)
        #expect(try rig.press(.enter) == .consumed && !rig.log.contains(.delegate))
        #expect(doc.text == "前今日は後" && doc.mark == nil)
        try rig.press(.text("う"), character: "u")
        #expect(doc.text == "前今日はう後")
    }

    // RejectedPrefixProtectsTheWord (#226). A mark with both coordinates
    // missing is a reply, not the exception below. The actual underline stays
    // in the field until it ends it, independent of what it reports.
    @Test(arguments: [false, true], [Field.office, .ordinary])
    func aHiddenRefusedWordSurvivesUntilTheFieldEndsIt(live: Bool, field: Field) throws {
        for enter in [false, true] {
            let rig = try converted(.typing, in: field, live: live)
            let doc = rig.document
            rig.nextWriteApplies = false
            try split(rig, .typing)
            try #require(doc.text == "前今日は後" && doc.mark == 1..<4 && doc.selection == 4..<4)
            rig.clearLog()
            if enter { doc.reportedMark = .unavailable }
            let first = try rig.press(enter ? .enter : .text("う"), character: enter ? "\r" : "u")
            #expect(first == .consumed && doc.text == "前今日は後" && doc.mark == 1..<4)
            doc.reportedMark = .unavailable
            let second = try rig.press(.enter, character: "\r")
            #expect(second == .consumed && !rig.log.contains(.delegate))
            #expect(doc.text == "前今日は後")
            #expect(doc.mark == 1..<4 && doc.selection == 4..<4)
            #expect(rig.log.filter { $0 == .reset }.count <= 1)
            doc.mark = nil
            doc.reportedMark = nil
            #expect(try rig.press(.enter, character: "\r") == .passThrough)
            #expect(doc.text == "前今日は\n後" && doc.mark == nil && doc.selection == 5..<5)
        }
    }

    private func refused(_ field: Field, live: Bool) throws -> CoreRig {
        let rig = try converted(.typing, in: field, live: live)
        rig.nextWriteApplies = false
        try split(rig, .typing)
        try #require(rig.document.text == "前今日は後" && rig.document.mark == 1..<4)
        try #require(rig.document.selection == 4..<4 && !rig.log.contains(.mark))
        rig.clearLog()
        return rig
    }

    @Test(arguments: [false, true], [Field.office, .ordinary])
    func anUnreadableRefusalWaitsForCancellation(live: Bool, field: Field) throws {
        let rig = try refused(field, live: live)
        let doc = rig.document
        rig.markQueryRaises = { true }
        #expect(try rig.press(.enter) == .consumed && doc.text == "前今日は後")
        #expect(try rig.press(.enter) == .consumed)
        #expect(try rig.press(.delete) == .consumed)
        #expect(try rig.press(.text("う"), character: "u") == .consumed)
        #expect(doc.text == "前今日は後" && doc.mark == 1..<4 && rig.writes.isEmpty)
        #expect(try rig.press(.escape) == .consumed)
        #expect(doc.text == "前今日は後" && rig.writes.isEmpty)
        #expect(!rig.core.hasRemainder && rig.core.phase.mark == nil)
    }

    @Test(arguments: [Field.office, .ordinary])
    func aContradictoryFirstReportCannotAuthorizeALaterCommit(field: Field) throws {
        let rig = try converted(.typing, in: field, live: true)
        let doc = rig.document
        rig.nextWriteApplies = false
        let changed = try #require(DocumentRange(location: 1, length: 2))
        rig.afterWrite = { $0.document.reportedMark = .value(changed) }
        try split(rig, .typing)
        try #require(doc.mark == 1..<4 && doc.text == "前今日は後" && !rig.log.contains(.mark))
        doc.reportedMark = nil
        rig.clearLog()
        #expect(try rig.press(.enter) == .consumed)
        #expect(try rig.press(.enter) == .consumed)
        #expect(rig.writes.isEmpty && doc.text == "前今日は後" && doc.mark == 1..<4)
    }

    enum RefusalChange: CaseIterable { case secondRead, refusedAgain, protected, moved, clicked }

    @Test(arguments: [false, true], RefusalChange.allCases)
    func matchingOnceDoesNotReleaseARefusedWord(live: Bool, change: RefusalChange) throws {
        let rig = try refused(.ordinary, live: live)
        let doc = rig.document
        let reads = doc.selectedRangeReads
        if change == .protected { doc.secure = true }
        if change == .moved { doc.selection = 4..<5 }
        if change == .clicked { try rig.notify(.click(rig.owner)) }
        #expect(try rig.press(.enter) == .consumed)
        if change == .protected {
            #expect(doc.selectedRangeReads == reads && doc.protectedReads == 0)
            doc.secure = false
        }
        doc.selection = 4..<4
        if change == .secondRead { rig.duringSend = { $0.markQueryRaises = { true } } }
        if change == .refusedAgain { rig.nextWriteApplies = false }
        #expect(try rig.press(.enter) == .consumed)
        if change == .secondRead { try #require(rig.markQueryRaises != nil) }
        let attempts = change == .refusedAgain ? 1 : 0
        #expect(rig.writes.count == attempts && doc.mark == 1..<4)
        #expect(try rig.press(.enter) == .consumed)
        #expect(doc.text == "前今日は後" && doc.mark == 1..<4 && rig.writes.count == attempts)
        #expect(rig.log.filter { $0 == .reset }.count <= 1)
        rig.markQueryRaises = nil
        doc.mark = nil
        #expect(try rig.press(.enter) == .passThrough)
        #expect(doc.text == "前今日は\n後" && doc.mark == nil)
    }
}

extension CombinedCommitTests {
    // #218: even a whole commit would duplicate the part outside this mark.
    @Test(arguments: [false, true], ProtectionChange.allCases)
    func shorterMarkWhileSplitChangesProtection(live: Bool, change: ProtectionChange) throws {
        for operation in Operation.allCases {
            let rig = try converted(operation, in: .ordinary, live: live)
            let doc = rig.document
            let original = "前" + operation.converted + "後"
            try #require(doc.text == original && rig.core.phase.mark?.range?.location == 1)
            doc.secure = change == .ends
            if change == .onlyDuringSend { rig.beforeSend = { _ in doc.secure = true } }
            var selections = 0
            rig.duringSend = { driver in
                try #require(driver.log.last == .key)
                #expect((driver.requests.last?.context.text == .protected) == (change != .starts))
                selections = doc.selectedRangeReads
                doc.mark = 1..<3
                doc.selection = 3..<3
                doc.secure = change == .starts
            }
            try split(rig, operation, commits: 0)
            #expect(doc.text == original && doc.mark == 1..<3 && doc.selection == 3..<3)
            #expect(!rig.log.contains(.mark) && !rig.log.contains(.delegate))
            #expect(doc.protectedReads == 0)
            if doc.secure { #expect(doc.selectedRangeReads == selections) }
        }
    }
}

extension CombinedCommitTests {
    @Test(arguments: [false, true])
    func shorterMarkWhenProtectionEndsWithoutKnownOrigin(live: Bool) throws {
        for operation in Operation.allCases {
            let rig = try converted(operation, in: .secure, live: live)
            let doc = rig.document
            try #require(rig.core.phase.mark?.range == nil)
            rig.duringSend = { _ in
                doc.mark = 1..<3
                doc.selection = 3..<3
                doc.secure = false
            }
            try split(rig, operation, commits: 0)
            #expect(doc.text == "前" + operation.converted + "後" && doc.mark == 1..<3)
            #expect(doc.protectedReads == 0)
        }
    }
}
