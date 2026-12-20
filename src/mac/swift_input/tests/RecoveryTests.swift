// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// Verify which requests leave Core. Only the real Session can tell us
// whether learning changed. The fake host reports acceptance separately.
@MainActor
struct RecoveryTests: RecoveryFixture {
    @Test(arguments: [false, true])
    func unverifiedRestorationDoesNotCommitOrLearn(live: Bool) throws {
        let rig = try commitForUndo(live: live)
        let doc = rig.document
        rig.duringSend = { driver in
            #expect(driver.document.mark == nil)
            driver.duringSend = { confirming in
                #expect(confirming.document.mark == 0..<2)
            }
        }
        rig.afterWrite = { _ in
            doc.reportedMark = .value(try #require(DocumentRange(location: 2, length: 2)))
        }
        let restored = preview("日本")
        try rig.notify(.reedit(rig.owner), reply: restored, then: restored)
        let order: [CoreRig.Action] = [.prepareUndo(42), .mark, .undo(42)]
        #expect(rig.log.filter { order.contains($0) } == order)
        rig.clearLog()

        let version = try #require(rig.core.phase.mark?.version)
        doc.readable = false
        let answer = try rig.key(.return)
        #expect(answer == .consumed)
        #expect(rig.requests.isEmpty)
        #expect(rig.core.phase.mark?.version == version)
        #expect(rig.writes.isEmpty)
        #expect(doc.text == "日本")
        #expect(doc.mark == 0..<2)
        #expect(rig.core.phase.mark?.text == "日本")

        doc.readable = true
        let next = try rig.key(.character, scriptedReply("日本い"), character: "i")
        #expect(next == .consumed)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(!rig.log.contains(.commit))
        #expect(doc.text == "日本い", "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == 0..<3)
    }

    @Test(arguments: [false, true], [false, true])
    func commitCompositionChangesTheRevision(live: Bool, composing: Bool) throws {
        let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
        if composing { try rig.key(.character, scriptedReply("あ")) }
        rig.clearLog()
        let before = rig.core.revision
        try rig.notify(.submit(rig.owner), reply: composing ? scriptedReply(commit: "あ") : nil)
        #expect(rig.core.revision != before)
        #expect(rig.log.filter { $0 == .submit }.count == (composing ? 1 : 0))
        #expect(rig.document.text == (composing ? "あ" : ""))
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true], ["日本", "😀"])
    func emptySelectionPreviewsBeforeUndoingExactlyOneCommit(live: Bool, word: String) throws {
        let rig = try committed(word, live: live)
        let undo = preview(count: Int32(word.unicodeScalars.count))
        try rig.notify(.reedit(rig.owner), reply: undo, then: undo)
        let steps = rig.log.filter { ![.observe, .check, .show, .hide].contains($0) }
        #expect(steps == [.readSelection, .prepareUndo(42), .permit, .mark, .undo(42)])
        let range = try #require(DocumentRange(location: 1, length: 2))
        #expect(rig.writes.first?.target == .selection(range))
        #expect(rig.document.text == "前にほん後")
        #expect(rig.document.mark == 1..<4)
        #expect(rig.document.selection == 4..<4)
        try rig.key(.character, scriptedReply("にほんい"))
        #expect(rig.document.text == "前にほんい後")
        #expect(rig.log.filter { $0 == .undo(42) }.count == 1)
    }

    @Test func explicitSelectionNeverUndoesThePreviousCommit() throws {
        let rig = try committed()
        rig.document.selection = 1..<3
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("日本"))
        #expect(rig.requests.count == 1)
        #expect(rig.log.contains(.reconvert))
        #expect(rig.document.mark == 1..<3)
        #expect(rig.document.text == "前日本後")
    }

    enum Interrupted { case unreadable, moved, protected, replaced }

    @Test(arguments: [Interrupted.unreadable, .moved, .protected, .replaced])
    func changedWhilePreparingUndoCannotUndoLearning(_ interruption: Interrupted) throws {
        let rig = try committed()
        rig.duringSend = { driver in
            switch interruption {
            case .unreadable: driver.document.readable = false
            case .moved: driver.document.selection = 0..<0
            case .protected: driver.document.secure = true
            case .replaced: try driver.document.replace("東京", at: 1..<3)
            }
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        #expect(rig.log.contains(.prepareUndo(42)))
        #expect(!rig.log.contains(.undo(42)))
        #expect(rig.writes.isEmpty)
        #expect(rig.document.mark == nil)
        #expect(rig.document.text == (interruption == .replaced ? "前東京後" : "前日本後"))
    }

    @Test func unreadableOrUnconfirmedPreviewNeverRequestsUndo() throws {
        let rig = try committed()
        rig.document.readable = false
        try rig.notify(.reedit(rig.owner))
        #expect(rig.requests.isEmpty)
        rig.document.readable = true
        rig.nextWriteUnconfirmed = true
        try rig.notify(.reedit(rig.owner), reply: preview())
        #expect(rig.log.contains(.prepareUndo(42)))
        #expect(rig.log.contains(.mark))
        #expect(!rig.log.contains(.undo(42)))
    }

    @Test func wrongDeletionSpanCannotAuthorizeUndo() throws {
        let rig = try committed("😀")
        // Two UTF-16 code units, one scalar in the protocol.
        try rig.notify(.reedit(rig.owner), reply: preview(count: 2))
        #expect(rig.requests.count == 1)
        #expect(rig.log.contains(.prepareUndo(42)))
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前😀後")
    }

    @Test(arguments: [false, true])
    func missingMarkOnReactivationCannotResumeTheOldEdit(live: Bool) throws {
        let rig = try waiting(live: live)
        let pending = try #require(rig.timer.reservation)
        try rig.notify(.deactivate(rig.owner))
        rig.document.mark = nil  // The app has already finished it.
        try rig.reactivate()
        rig.clock = pending.due
        try rig.notify(.correctionDue(pending.notice))
        try rig.notify(.submit(rig.owner))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(!rig.log.contains(.reserve))
        #expect(!rig.log.contains(.submit))
        #expect(!rig.log.contains(.correct))
        #expect(rig.writes.isEmpty)
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.document.text == "前にほんい後")
        #expect(rig.document.mark == 4..<5)
    }

    @Test(arguments: [false, true])
    func resumeOnlyTheUnsentCorrectionOnce(live: Bool) throws {
        let rig = try waiting(live: live)
        let old = try #require(rig.timer.reservation)
        try rig.notify(.deactivate(rig.owner))
        try rig.reactivate()
        let resumed = try #require(rig.timer.reservation)
        #expect(resumed.notice.token.owner == rig.owner && resumed.due == old.due && resumed.notice != old.notice)
        #expect(rig.log.filter { $0 == .reserve }.count == 1)
        rig.clock = resumed.due
        try rig.notify(.correctionDue(old.notice))
        try rig.fireTimer(scriptedReply("日本"))
        try rig.notify(.correctionDue(resumed.notice))
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(!rig.log.contains(.commit))
        #expect(!rig.log.contains(.submit))
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == 1..<3)
    }

    @Test(arguments: [false, true])
    func failedRestoreRetriesOnlyTheNewCharacterOnce(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        let failed = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
        let answer = try rig.key(.character, failed, then: scriptedReply("い"), character: "i")
        #expect(answer == .consumed)
        let sequence = rig.log.filter { ![.observe, .check, .show, .hide].contains($0) }
        #expect(sequence == [.key, .permit, .commit, .key, .permit, .mark, .finish(.consumed)])
        try #require(rig.requests.count == 2)
        #expect(rig.requests[0].id != rig.requests[1].id)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
        try rig.key(.character, scriptedReply("いい"), character: "i")
        #expect(rig.document.text == "前日本いい後")
        #expect(rig.document.mark == 3..<5)
    }

    // #282: after a failed restore (not interrupted), a mark whose text the
    // application answers for another range is not committed as shown.
    @Test(arguments: [false, true])
    func failedRestoreDoesNotCommitAContradictedMark(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.document.answersRange = { span in
            span == DocumentRange(location: 1, length: 2) ? NSRange(location: 2, length: 2) : span.native
        }
        let failed = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
        _ = try? rig.key(.character, failed, then: scriptedReply("い"), character: "i")
        #expect(!rig.log.contains(.commit))
        #expect(rig.document.text.hasPrefix("前日本"))
        #expect(!rig.document.text.contains("日本日本"))
    }

    // #282: a preview whose text the application answers for another range
    // does not let Undo go ahead on the mark alone.
    @Test(arguments: [false, true])
    func undoIgnoresAPreviewAnsweredForAnotherRange(live: Bool) throws {
        let rig = try committed(live: live)
        rig.document.answersRange = { span in
            span.location == 1 && span.length == 3 ? NSRange(location: 2, length: 3) : span.native
        }
        try? rig.notify(.reedit(rig.owner), reply: preview())
        #expect(!rig.log.contains(.undo(42)))
    }

    @Test(arguments: [false, true])
    func halfASCIIWithoutAMarkRequestsDirectOnlyOnce(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.notify(.mode(rig.owner, .halfASCII))
        try rig.notify(.mode(rig.owner, .halfASCII))
        #expect(rig.core.mode == .direct)
        #expect(rig.requests.count == 1)
        #expect(rig.log.contains(.mode(.direct)))
        #expect(rig.writes.isEmpty)
        rig.clearLog()
        let answer = try rig.key(.character)
        #expect(answer == .passThrough)
        #expect(rig.requests.isEmpty)
        #expect(rig.document.text == "前a後")
    }

    @Test func missingOriginDoesNotDelegateAConsumedSplitKey() throws {
        let rig = try CoreRig()
        rig.document.secure = true
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        let answer = try rig.key(.character, scriptedReply("い", commit: "日本", replayKeyAfterCommit: true))
        #expect(answer == .consumed)
        #expect(!rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
        #expect(rig.log.filter { $0 == .mark }.count == 1)
    }
}

extension RecoveryTests {
    // Also ClickWhileComposingLeavesTheComposition.
    @Test(arguments: [false, true])
    func redrawDoesNotStartANewEditOrSendACommand(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("会議", live: live))
        let version = rig.core.phase.mark?.version
        rig.clearLog()
        try rig.notify(.cursor(rig.owner))
        #expect(rig.writes.count == 1)
        #expect(rig.document.text == "前会議後")
        #expect(rig.core.phase.mark?.version == version)
        try rig.notify(.click(rig.owner))
        try rig.notify(.cursor(rig.owner))
        #expect(rig.writes.count == 1)
        #expect(rig.requests.isEmpty)
    }

    @Test func fieldSwitchDoesNotKeepTemporaryASCII() throws {
        let rig = try CoreRig()
        try rig.key(.shiftCharacter, scriptedReply("A", mode: .halfASCII, comeback: .hiragana))
        rig.clearLog()
        rig.owner = Owner(controller: rig.owner.controller, field: FieldID(2), activation: ActivationID(2))
        try rig.notify(.activate(rig.owner, live: rig.liveFields))
        #expect(rig.core.mode == .hiragana)
        #expect(rig.log.filter { $0 == .displayMode }.count == 1)
        #expect(rig.writes.isEmpty)
    }

    @Test func serverModeChangesArePresentedOnce() throws {
        let rig = try CoreRig()
        try rig.key(.shiftCharacter, scriptedReply("A", mode: .halfASCII))
        try rig.key(.character, scriptedReply("AB", mode: .halfASCII))
        #expect(rig.log.filter { $0 == .displayMode }.count == 1)
        try rig.key(.return, scriptedReply(commit: "AB"))
        #expect(rig.log.filter { $0 == .displayMode }.count == 2)
        #expect(rig.core.mode == .hiragana)
    }
}
