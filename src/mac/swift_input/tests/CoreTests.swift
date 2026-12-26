// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

@MainActor
struct CoreTests {
    @Test(arguments: [false, true])
    func applicationShortcutLeavesTheCurrentMarkAlone(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("あ"))
        rig.clearLog()
        try rig.key(.unmapped)
        #expect(rig.log == [.finish(.passThrough), .delegate])
        #expect(rig.document.markedText == "あ")
        try rig.key(.character, scriptedReply("あい"))
        #expect(rig.document.text == "前あい後")
    }

    @Test(arguments: [false, true])
    func failedProbeDoesNotDelegateTheKey(live: Bool) throws {
        let rig = try CoreRig(live: live, probe: true)
        rig.converter.probeSucceeds = false
        try rig.key(.character, scriptedReply("あ"))
        try rig.key(.return, scriptedReply(commit: "あ"))
        #expect(rig.log.filter { $0 == .testKey || $0 == .key } == [.testKey, .key, .key])
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(!rig.log.contains(.delegate))
        #expect(rig.document.text == "前あ後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 2..<2)
    }

    @Test func failedSendAndNewKeyHaveSeparateDestinations() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply(consumed: nil, sent: false, error: nil))
        #expect(rig.document.text == "前a後")
        #expect(rig.log.suffix(2).elementsEqual([.finish(.passThrough), .delegate]))
        #expect(rig.writes.isEmpty)
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.requests.count == 2)
        #expect(rig.document.text == "前aあ後")
        #expect(rig.document.mark == 2..<3)
    }

    @Test(arguments: [false, true])
    func failedRestoreEndsOnlyTheOriginalReturn(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        let first = try rig.key(.return, scriptedReply(consumed: nil, sent: false, error: .restoreFailed))
        #expect(first == .consumed)
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        let second = try rig.key(.return, scriptedReply(consumed: false))
        #expect(second == .passThrough)
        #expect(rig.document.text == "前日本\n後")
        #expect(rig.log.filter { $0 == .delegate }.count == 1)
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.document.text == "前日本\nい後")
        #expect(rig.document.mark == 4..<5)
    }

    @Test func rejectedProofOfChangedMarkStopsTheOldRequest() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        try rig.notify(.click(rig.owner))
        try rig.document.replace("東京", cursor: 2..<2)
        rig.document.readable = false
        rig.clearLog()
        try rig.key(.return)
        #expect(rig.log.contains(.check))
        #expect(!rig.log.contains(.key))
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前東京後")
        // The application finishes the changed mark before returning control.
        rig.document.mark = nil
        rig.document.readable = true
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.document.text == "前東京あ後")
        #expect(rig.document.mark == 3..<4)
    }

    @Test func uncertainCommitIsNotReplayedByTheNextKey() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.nextWriteUnconfirmed = true
        try rig.key(.return, scriptedReply(commit: "日本"))
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
    }

    // Model calibration only. These conditions can make an application
    // duplicate text despite a plausible report to the input method.
    @Test func documentDoesNotConflateTheReportWithTheActualTarget() throws {
        let doc = FakeDocument("前日本後", selection: 3..<3)
        doc.ignoresReplacement = true
        try doc.replace("日本", at: 1..<3, cursor: 2..<2)
        #expect(doc.text == "前日本日本後")
        #expect(doc.mark == 3..<5)
        let report = doc.observation
        doc.reportedMark = .value(try #require(DocumentRange(location: 3, length: 2)))
        doc.mark = nil
        #expect(doc.observation == report)
        try doc.replace("い")
        #expect(doc.text == "前日本日本い後")
    }

    // SecureEventInputSuppressesAllSurroundingContext, with Tab as well.
    @Test(arguments: [false, true])
    func protectedKeysOmitTheProbeAndSelection(live: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live, probe: true)
        #expect(try rig.key(.tab, scriptedReply(consumed: true)) == .consumed)
        try rig.key(.character, scriptedReply("あ", live: live))
        try rig.key(.tab, scriptedReply("あ", live: live))
        try rig.key(.return, scriptedReply(commit: "あ", live: live))
        #expect(rig.requests.map(\.context.text) == [.protected, .protected, .protected, .protected])
        #expect(doc.selectedRangeReads == 0)
        #expect(doc.selectionReads == 0)
        #expect(doc.textReads == 0)
        #expect(doc.text == "前あ後")
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.testKey))
    }

    // ReconvertDoesNotReadTextUnderSecureInput
    @Test(arguments: [false, true])
    func protectedExplicitSelectionOnlyReadsItsOwnRange(live: Bool) throws {
        let doc = FakeDocument("前nihon後", selection: 1..<6)
        doc.secure = true
        let rig = try CoreRig(doc, live: live, probe: true)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("nihon", live: live))
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(doc.selectionReads == 1)
        // The core reads the selection; the call compares it once more
        // (reconversionContext), the check before the write and the write of
        // the mark (EditProof.canReplace) again: each read is of the selected
        // range only (#268).
        let own = try #require(DocumentRange(location: 1, length: 5))
        #expect(doc.protectedReadSpans == Array(repeating: own, count: 4))
        #expect(doc.mark == 1..<6)
        #expect(doc.text == "前nihon後")
    }

    // splitCommitBlocksOthersOnceItsWriteBegins
    @Test func nestedKeyDuringSplitHasItsOwnSingleAnswer() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.afterWrite = { driver in
            let inner = try driver.key(.character, character: "i")
            #expect(inner == .passThrough)
        }
        let outer = try rig.key(.character, scriptedReply("あ", commit: "日本"))
        #expect(outer == .consumed)
        let actions = rig.log.filter { ![.observe, .check, .show, .hide].contains($0) }
        #expect(actions == [.key, .permit, .commit, .reset,
                            .finish(.passThrough), .delegate, .finish(.consumed)])
        #expect(rig.document.text == "前日本i後")
        #expect(rig.document.mark == nil)
    }

    @Test func replacedPageRejectsTheOldClickEvenIfTheRowsMatch() throws {
        let rig = try CoreRig()
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        let shown = scriptedReply("日本", candidates: page)
        try rig.key(.character, shown)
        let first = try #require(rig.display.page)
        try rig.key(.space, shown)
        let current = try #require(rig.display.page)
        #expect(first.list != current.list)
        func choice(_ id: ListID) -> CandidateAction {
            CandidateAction(list: id, kind: .select, category: .conversion, id: 1, value: "二本")
        }
        rig.clearLog()
        try rig.notify(.candidate(first.token, choice(first.list)))
        #expect(rig.log.isEmpty)
        try rig.notify(.candidate(current.token, choice(current.list)), reply: scriptedReply("二本"))
        #expect(rig.log.filter { $0 == .candidate }.count == 1)
        #expect(rig.document.text == "前二本後")
    }

    @Test func replacedCorrectionCannotFireTwiceOnTheSameReading() throws {
        let rig = try CoreRig(live: true)
        func waiting(_ generation: UInt32) -> Reply {
            scriptedReply("にほん", callback: .init(action: .correction, generation: generation,
                                               reading: "にほん", delayMilliseconds: 10))
        }
        try rig.key(.character, waiting(10))
        let first = try #require(rig.timer.reservation)
        try rig.key(.character, waiting(11))
        let current = try #require(rig.timer.reservation)
        #expect(first.notice != current.notice)
        rig.clock = current.due
        rig.clearLog()
        try rig.notify(.correctionDue(first.notice))
        #expect(rig.log.isEmpty)
        try rig.fireTimer(scriptedReply("日本"))
        try rig.notify(.correctionDue(current.notice))
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(!rig.log.contains(.commit))
        #expect(rig.document.markedText == "日本")
    }

}

extension CoreTests {
    @Test(arguments: [false, true], [false, true])
    func sameFieldActivationDuringFirstMark(live: Bool, beforeMutation: Bool) throws {
        let rig = try CoreRig(live: live)
        let activate: CoreRig.Hook = { driver in
            #expect(driver.document.markedText == (beforeMutation ? nil : "あ"))
            try driver.activate(driver.document)
        }
        if beforeMutation { rig.duringWrite = activate } else { rig.afterWrite = activate }
        try rig.press(.text("あ"))
        try #require(rig.document.markedText == "あ")
        #expect(rig.session.reading == "あ")
        try rig.press(.text("い"))
        #expect(rig.document.mark == 1..<3 && rig.document.selection == 3..<3)
        #expect(rig.document.text == "前あい後", "events=\(rig.log)")
        try rig.press(.enter)
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func modifierBetweenKanaTapsKeepsThePairAndUndoTarget(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("日本"))
        try rig.press(.enter)
        try rig.key(.kana)
        try rig.press(.modifier)
        try rig.press(.kana)
        #expect(rig.log.filter { $0 == .readSelection }.count == 1)
        #expect(rig.session.undos == 1)
        #expect(rig.document.mark == 1..<3)
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func clickRevokesAnOtherwiseAvailableUndo(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("日本"))
        try rig.press(.enter)
        try #require(rig.session.lastCommit?.undoID != nil)
        rig.clearLog()
        try rig.notify(.click(rig.owner))
        try rig.undoLastCommit()
        #expect(rig.requests.isEmpty)
        #expect(rig.session.undos == 0)
        #expect(rig.document.mark == nil)
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func hostEndingAMarkInvalidatesBothPageAndClick(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        try rig.key(.character, scriptedReply("日本", candidates: page, live: live))
        let old = try #require(rig.display.page)
        rig.document.mark = nil
        rig.document.selection = 3..<3
        rig.clearLog()
        let answer = try rig.press(.enter)
        #expect(answer == .passThrough)
        #expect(rig.session.reading.isEmpty)
        #expect(rig.display.page == nil)
        #expect(rig.log.filter { $0 == .hide }.count == 1)
        let choice = CandidateAction(list: old.list, kind: .select, category: .conversion, id: 1, value: "二本")
        try rig.notify(.candidate(old.token, choice))
        #expect(!rig.log.contains(.candidate))
        #expect(rig.document.text == "前日本\n後")
        #expect(rig.document.mark == nil)
    }
}
