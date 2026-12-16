// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqTextEditFixture
@testable import TitiqInput

@MainActor
struct TextEditTraceReplay {
    @Test(arguments: [false, true])
    func partialCommit(control: Bool) throws {
        let row = TitiqSegmentTrace()
        try replay(control ? TitiqControlTrace(row) : row)
    }

    @Test(arguments: [false, true])
    func continuingInput(control: Bool) throws {
        let row = TitiqContinueTrace()
        try replay(control ? TitiqControlTrace(row) : row)
    }

    @Test func restoredWord() throws {
        try replay(TitiqUndoTrace())
    }

    @Test func returnToField() throws {
        let row = TitiqReturnFieldTrace()
        let rig = try prepare(row)
        let doc = rig.document
        try rig.deactivate()
        let other = try CoreRig(FakeDocument("", selection: 0..<0), live: row.live)
        try other.deactivate()
        try rig.activate(doc)
        try replay(row, prepared: rig)
        #expect(other.document.text.isEmpty && other.document.mark == nil)
    }

    enum Change: CaseIterable { case moved, originalSuffix, changedPrefix, unreadable, retry }

    @Test(arguments: [false, true], Change.allCases)
    func transitionAloneDoesNotAuthorizeInsertion(live: Bool, change: Change) throws {
        let doc = FakeDocument("前後", selection: 1..<1)
        let rig = try CoreRig(doc, live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply("今日はいい天気", live: live))
        try #require(doc.mark == 1..<8)
        rig.clearLog()
        rig.afterWrite = { _ in
            try #require(doc.text == "前今日は後")
            doc.reportedMark = .unavailable
            switch change {
            case .moved: doc.selection = 5..<5
            case .originalSuffix:
                try doc.replace("いい天気", at: 4..<4)
                doc.selection = 4..<4
            case .changedPrefix: try doc.replace("昨日は", at: 1..<4)
            case .unreadable, .retry: doc.readable = false
            }
        }
        try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: false))
        if case .retry = change {
            doc.readable = true
            let navigation = try rig.drive(.key(rig.owner, .arrow), reply: nil, then: nil)
            #expect(navigation == .passThrough)
        }
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.mark))
        #expect(doc.text == (change == .originalSuffix ? "前今日はいい天気後" :
                            (change == .changedPrefix ? "前昨日は後" : "前今日は後")))
        if case .retry = change {
            doc.reportedMark = nil
            try rig.key(.return, scriptedReply(commit: "いい天気"))
            #expect(doc.mark == nil && doc.text == "前今日はいい天気後")
            #expect(rig.log.filter { $0 == .mark }.count == 1)
        }
    }

    fileprivate func prepare(_ row: TitiqTextEditTrace) throws -> CoreRig {
        let converted = String(cString: row.converted)
        let doc = FakeDocument("", selection: 0..<0)
        let rig = try CoreRig(doc, live: row.live)
        rig.viaHost = true
        let selection = try #require(Range<Int>(row.selectionBefore))
        if row.restored {
            try rig.key(.character, scriptedReply(commit: converted, undoID: 42))
            doc.reportedMark = .unavailable
            rig.afterWrite = { _ in
                doc.selection = selection
                doc.reportedMark = .value(try #require(DocumentRange(
                    location: row.markBefore.location, length: row.markBefore.length)))
            }
            try rig.undoLastCommit()
            try #require(rig.session.undos == 1)
        } else {
            try rig.key(.character, scriptedReply(converted, live: row.live))
            try rig.key(.space, scriptedReply(converted, live: false))
            doc.selection = selection
        }
        try #require(doc.markedText == converted && doc.mark == 0..<converted.utf16.count)
        let client = DocumentClient(doc)
        try #require(client.markedRange() == row.markBefore)
        try #require(client.selectedRange() == row.selectionBefore)
        return rig
    }

    fileprivate func split(_ row: TitiqTextEditTrace, rig: CoreRig, applied: Bool,
                           selection: NSRange) throws {
        let doc = rig.document
        rig.clearLog()
        rig.nextWriteApplies = applied
        rig.afterWrite = { driver in
            let plan = try #require(driver.writes.first)
            if row.replacement.location != NSNotFound {
                guard case .mark(let span) = plan.target, plan.verification == .anchored else {
                    Issue.record("Missing anchored replacement")
                    return
                }
                #expect(span.native == row.replacement)
            }
            if !applied {
                doc.selection = try #require(Range<Int>(selection))
                doc.ignoresReplacement = true
            }
            doc.reportedMark = row.markAfter.length == NSNotFound ? .unavailable : .absent
            let client = DocumentClient(doc)
            try #require(doc.text == String(cString: row.prefix))
            try #require(doc.mark == (applied ? nil : Range<Int>(row.selectionBefore)))
            try #require(client.markedRange() == row.markAfter)
            try #require(client.selectedRange() == selection)
            driver.afterWrite = { _ in doc.reportedMark = nil }
        }
        let answer = try rig.key(row.live ? .other : .character,
                                 scriptedReply(String(cString: row.suffix),
                                               commit: String(cString: row.prefix), live: false),
                                 character: row.restored ? "h" : "i")
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    private func replay(_ row: TitiqTextEditTrace, prepared: CoreRig? = nil) throws {
        let rig = try prepared ?? prepare(row)
        let doc = rig.document
        let prefix = String(cString: row.prefix)
        let suffix = String(cString: row.suffix)
        try split(row, rig: rig, applied: true, selection: row.selectionAfter)
        #expect(doc.text == prefix + suffix && doc.markedText == suffix)
        #expect(rig.log.filter { $0 == .mark }.count == 1)
        let last = String(cString: row.finalSuffix)
        let expected = prefix + last
        if row.restored {
            rig.replyIfKeySent = scriptedReply(last, live: false)
            let next = try rig.key(.character, character: "a")
            #expect(rig.replyIfKeySent == nil)
            rig.replyIfKeySent = nil
            #expect(next == .consumed)
            #expect(doc.text == expected && doc.markedText == last)
        }
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == expected && doc.mark == nil,
                "after Return: \(doc.text.debugDescription) outcomes=\(rig.outcomes) log=\(rig.log)")
        #expect(doc.selection == expected.utf16.count..<expected.utf16.count)
    }
}

@MainActor
struct TextEditInsertionSafety {
    @Test(arguments: [false, true])
    func ignoredInsertKeepsSelection(restored: Bool) throws {
        let row = restored ? TitiqUndoTrace() : TitiqContinueTrace()
        try ignoreInsert(row, selection: row.selectionBefore)
    }

    @Test(arguments: [false, true])
    func ignoredInsertWithIdenticalReports(restored: Bool) throws {
        let row = restored ? TitiqUndoTrace() : TitiqContinueTrace()
        try ignoreInsert(row, selection: row.selectionAfter)
    }

    private func ignoreInsert(_ row: TitiqTextEditTrace, selection: NSRange) throws {
        let replay = TextEditTraceReplay()
        let rig = try replay.prepare(row)
        try replay.split(row, rig: rig, applied: false, selection: selection)
        #expect(rig.document.text == String(cString: row.converted))
        #expect(rig.document.mark == Range<Int>(row.selectionBefore))
        #expect(!rig.log.contains(.mark))
    }
}
