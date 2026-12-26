// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqTextEditFixture
@testable import TitiqInput

@MainActor
struct TextEditTraceReplay {
    #if !TITIQ_TEXTEDIT_STRESS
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

    @Test(arguments: [false, true])
    func restoredWord(live: Bool) throws {
        var row = TitiqUndoTrace()
        row.live = live
        try replay(row)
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

    enum Change: CaseIterable { case alreadyHidden, moved, originalSuffix, changedPrefix, unreadable, retry }

    @Test(arguments: [false, true], Change.allCases)
    func transitionAloneDoesNotAuthorizeInsertion(live: Bool, change: Change) throws {
        let doc = FakeDocument("前後", selection: 1..<1)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("今日はいい天気", live: live))
        try #require(doc.mark == 1..<8)
        rig.clearLog()
        if change == .alreadyHidden { doc.reportedMark = .unavailable }
        rig.afterWrite = { _ in
            try #require(doc.text == "前今日は後")
            doc.reportedMark = .unavailable
            switch change {
            case .alreadyHidden: break
            case .moved: doc.selection = 5..<5
            case .originalSuffix:
                try doc.replace("いい天気", at: 4..<4)
                doc.selection = 4..<4
            case .changedPrefix: try doc.replace("昨日は", at: 1..<4)
            case .unreadable, .retry: doc.readable = false
            }
        }
        try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: false))
        if change == .alreadyHidden {
            #expect(doc.selection == 4..<4)
            #expect(rig.log.filter { $0 == .commit }.count == 1)
        }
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
    #endif

    fileprivate func prepare(_ row: TitiqTextEditTrace) throws -> CoreRig {
        let converted = String(cString: row.converted)
        let doc = FakeDocument("", selection: 0..<0)
        let rig = try CoreRig(doc, live: row.live)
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
                           selection: NSRange, hiddenAfterMark: Bool = false, blockSuffix: Bool = false) throws {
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
            if blockSuffix { doc.readable = false }
            doc.reportedMark = row.markAfter.length == NSNotFound ? .unavailable : .absent
            let client = DocumentClient(doc)
            try #require(doc.text == String(cString: row.prefix))
            try #require(doc.mark == (applied ? nil : Range<Int>(row.selectionBefore)))
            try #require(client.markedRange() == row.markAfter)
            try #require(client.selectedRange() == selection)
            // The measured sentinel persisted until the next setMarkedText,
            // even across keys when the suffix was never offered.
            if !hiddenAfterMark {
                driver.afterWrite = { _ in doc.reportedMark = nil }
            }
        }
        let typing = row.newInput
        let answer = try rig.key(typing ? .character : .other,
                                 scriptedReply(String(cString: row.suffix),
                                               commit: String(cString: row.prefix), live: false,
                                               replayKeyAfterCommit: typing ? true : nil),
                                 character: row.restored ? "h" : "i")
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    fileprivate func replay(_ row: TitiqTextEditTrace, prepared: CoreRig? = nil,
                            hiddenAfterMark: Bool = false) throws {
        let rig = try prepared ?? prepare(row)
        let doc = rig.document
        let prefix = String(cString: row.prefix)
        let suffix = String(cString: row.suffix)
        try split(row, rig: rig, applied: true, selection: row.selectionAfter, hiddenAfterMark: hiddenAfterMark)
        #expect(doc.text == prefix + suffix && doc.markedText == suffix)
        #expect(rig.log.filter { $0 == .mark }.count == 1)
        if hiddenAfterMark {
            #expect(DocumentClient(doc).markedRange() == row.markAfter)
            checkHiddenMark(rig, prefix: prefix, suffix: suffix, last: nil, committed: false)
        } else {
            let placed = NSRange(location: prefix.utf16.count, length: suffix.utf16.count)
            #expect(DocumentClient(doc).markedRange() == placed)
        }
        let last = String(cString: row.finalSuffix)
        let expected = prefix + last
        if row.restored {
            rig.converter.replyIfKeySent = scriptedReply(last, live: false)
            let next = try rig.key(.character, character: "a")
            #expect(rig.converter.replyIfKeySent == nil)
            rig.converter.replyIfKeySent = nil
            #expect(next == .consumed)
            #expect(doc.text == expected && doc.markedText == last)
            if hiddenAfterMark {
                checkHiddenMark(rig, prefix: prefix, suffix: suffix, last: last, committed: false)
            }
        }
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == expected && doc.mark == nil,
                "after Return: \(doc.text.debugDescription) outcomes=\(rig.outcomes) log=\(rig.log)")
        #expect(doc.selection == expected.utf16.count..<expected.utf16.count)
        #expect(!rig.log.contains(.reset))
        #expect(!rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .commit }.count == 2)
        if hiddenAfterMark {
            checkHiddenMark(rig, prefix: prefix, suffix: suffix, last: last, committed: true)
        }
    }

    // #216: after a reset the fixed reply appends は to 日本h.
    private func checkHiddenMark(_ rig: CoreRig, prefix: String, suffix: String, last: String?, committed: Bool) {
        var writes: [CoreRig.Action] = [.commit, .mark]
        if last != nil { writes.append(.mark) }
        if committed { writes.append(.commit) }
        let tail = last ?? suffix
        let oldPrefix = last == nil ? prefix : prefix + suffix
        let actual = TraceState(rig)
        let success = TraceState(prefix, tail, committed: committed, actions: writes)
        writes.insert(.reset, at: 2)
        let known = TraceState(oldPrefix, tail, committed: committed, actions: writes)
        #expect(actual == success || actual == known, "Unexpected #216 state: \(actual)")
    }
}

@MainActor
struct TextEditInsertionSafety {
    #if !TITIQ_TEXTEDIT_STRESS
    @Test(arguments: [false, true])
    func unavailableReportDoesNotAuthorizeReplacingAnotherSelection(live: Bool) throws {
        var row = TitiqUndoTrace()
        row.live = live
        let replay = TextEditTraceReplay()
        let rig = try replay.prepare(row)
        // Force the first attempt to be withheld. The next key still
        // observes the sentinel, but the user has selected a different span.
        let doc = rig.document
        try replay.split(row, rig: rig, applied: true, selection: row.selectionAfter, blockSuffix: true)
        try #require(rig.core.hasRemainder && doc.text == "日本" && doc.mark == nil)
        doc.readable = true
        doc.selection = 0..<2
        rig.clearLog()
        try #require(DocumentClient(doc).markedRange() == row.markAfter)
        _ = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        #expect(!rig.log.contains(.commit) && !rig.log.contains(.mark))
        #expect(doc.text == "日本" && doc.mark == nil && doc.selection == 0..<2)
    }

    @Test(arguments: [false, true])
    func ignoredInsertKeepsSelection(restored: Bool) throws {
        let row = restored ? TitiqUndoTrace() : TitiqContinueTrace()
        try ignoreInsert(row, selection: row.selectionBefore)
    }
    #endif

    fileprivate func ignoreInsert(_ row: TitiqTextEditTrace, selection: NSRange) throws {
        let replay = TextEditTraceReplay()
        let rig = try replay.prepare(row)
        try replay.split(row, rig: rig, applied: false, selection: selection)
        #expect(rig.document.text == String(cString: row.converted))
        #expect(rig.document.mark == Range<Int>(row.selectionBefore))
        #expect(!rig.log.contains(.mark))
        if selection == row.selectionAfter {
            // #215: the field replaces the entire original mark with the suffix.
            let actual = TraceState(rig)
            let success = TraceState("", String(cString: row.converted), actions: [.commit])
            let known = TraceState("", String(cString: row.suffix), actions: [.commit, .mark, .reset])
            #expect(actual == success || actual == known, "Unexpected #215 state: \(actual)")
        }
    }
}

// Check the actual field after each key independently of the original
// expectations. A different failure must not inherit the same diagnosis.
private struct TraceState: Equatable {
    let text: String
    let mark: Range<Int>?
    let selection: Range<Int>
    let actions: [CoreRig.Action]

    @MainActor
    init(_ rig: CoreRig) {
        text = rig.document.text
        mark = rig.document.mark
        selection = rig.document.selection
        actions = rig.log.filter { [.commit, .mark, .reset, .delegate].contains($0) }
    }

    init(_ prefix: String, _ tail: String, committed: Bool = false, actions: [CoreRig.Action]) {
        text = prefix + tail
        let end = text.utf16.count
        mark = committed ? nil : prefix.utf16.count..<end
        selection = end..<end
        self.actions = actions
    }
}

#if TITIQ_TEXTEDIT_STRESS
@MainActor
struct TextEditStressTests {
    @Test(arguments: [false, true])
    func ignoredInsertWithIdenticalReports(restored: Bool) throws {
        let row = restored ? TitiqUndoTrace() : TitiqContinueTrace()
        try TextEditInsertionSafety().ignoreInsert(row, selection: row.selectionAfter)
    }

    @Test func reportStillHiddenAfterSuccessfulMark() throws {
        try TextEditTraceReplay().replay(TitiqUndoTrace(), hiddenAfterMark: true)
    }
}
#endif
