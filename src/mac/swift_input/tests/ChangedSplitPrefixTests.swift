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
