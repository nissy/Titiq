// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

private extension CoreRig {
    func reactivate() throws {
        owner = Owner(controller: owner.controller, field: owner.field,
                      activation: ActivationID(owner.activation.rawValue + 1))
        try notify(.activate(owner))
    }
}

// Verify which requests leave Core. Only the real Session can tell us
// whether learning changed. The fake host reports acceptance separately.
@MainActor
struct RecoveryTests {
    private func committed(_ text: String = "日本", live: Bool = false) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply(text))
        try rig.key(.return, scriptedReply(commit: text, undoID: 42))
        try #require(rig.document.mark == nil)
        try #require(rig.document.text == "前" + text + "後")
        try #require(rig.document.selection == 3..<3)
        rig.clearLog()
        return rig
    }

    private func preview(_ reading: String = "にほん", count: Int32 = 2, live: Bool? = nil) -> Reply {
        scriptedReply(reading, deletion: .init(offset: -count, length: count), live: live)
    }

    private func commitForUndo(_ text: String = "日本", live: Bool) throws -> CoreRig {
        let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
        rig.viaHost = true
        try rig.key(.character, scriptedReply(commit: text, undoID: 42))
        try #require(rig.document.text == text)
        try #require(rig.document.mark == nil)
        try #require(rig.document.selection == text.utf16.count..<text.utf16.count)
        try #require(rig.core.phase.undoTarget?.id == 42)
        rig.clearLog()
        return rig
    }

    @Test(arguments: [false, true])
    func UnverifiedRestorationDoesNotCommitOrLearn(live: Bool) throws {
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
    func CommitCompositionChangesTheRevision(live: Bool, composing: Bool) throws {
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

    @Test(arguments: [false, true])
    func sameFieldActivationDuringUndoCannotExposeAnUnconfirmedMarkToTyping(live: Bool) throws {
        let rig = try commitForUndo(live: live)
        rig.afterWrite = { driver in
            #expect(driver.document.markedText == "日本")
            #expect(!driver.log.contains(.undo(42)))
            try driver.activate(driver.document)
        }
        try rig.notify(.reedit(rig.owner), reply: preview("日本", live: live))
        #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == 1)
        #expect(rig.log.filter { $0 == .mark }.count == 1)
        #expect(rig.document.text == "日本")
        let next = try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(next == .consumed)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(!rig.log.contains(.undo(42)))
        #expect(rig.document.text == "日本い", "本文 \(rig.document.text.debugDescription)")
        #expect(rig.document.mark == 2..<3)
        try rig.key(.return, scriptedReply(commit: "い", live: live))
        #expect(rig.document.text == "日本い", "本文 \(rig.document.text.debugDescription)")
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

    fileprivate func waiting(live: Bool, reading: String = "にほん") throws -> CoreRig {
        let rig = try CoreRig(live: live)
        let callback = try #require(Reply(TitiqCorrectionReply(reading)).callback)
        if !live { try rig.key(.character, scriptedReply(reading)) }
        try rig.key(live ? .character : .space, scriptedReply(reading, callback: callback))
        try #require(rig.reservation != nil)
        rig.clearLog()
        return rig
    }

    @Test(arguments: [false, true])
    func missingMarkOnReactivationCannotResumeTheOldEdit(live: Bool) throws {
        let rig = try waiting(live: live)
        let pending = try #require(rig.reservation)
        try rig.notify(.deactivate(rig.owner))
        rig.document.mark = nil  // The app has already finished it.
        try rig.reactivate()
        rig.now = pending.2
        try rig.notify(.correctionDue(pending.0, pending.1))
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
        let old = try #require(rig.reservation)
        try rig.notify(.deactivate(rig.owner))
        try rig.reactivate()
        let resumed = try #require(rig.reservation)
        #expect(resumed.0.owner == rig.owner)
        #expect(rig.log.filter { $0 == .reserve }.count == 1)
        rig.now = resumed.2
        try rig.notify(.correctionDue(old.0, old.1))
        try rig.notify(.correctionDue(resumed.0, resumed.1), reply: scriptedReply("日本"))
        try rig.notify(.correctionDue(resumed.0, resumed.1))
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
}

extension RecoveryTests {
    @Test(arguments: [false, true])
    func interruptedProtectedFieldCannotReplayThePreviousSpelling(live: Bool) throws {
        let rig = try waiting(live: live)
        try rig.notify(.deactivate(rig.owner))
        let old = try #require(rig.document.mark)
        try rig.document.replace("あした", at: old, cursor: 3..<3)
        rig.document.secure = true
        rig.clearLog()
        let reads = rig.document.textReads
        let selections = rig.document.selectionReads
        try rig.reactivate()
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(!rig.log.contains(.reserve))
        // Inspect the return value before the host handles its native key.
        rig.document.capabilities.remove(.explicitReplacement)
        let next = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(next == .passThrough)
        #expect(rig.document.text == "前あした後")
        #expect(rig.document.textReads == reads)
        #expect(rig.document.selectionReads == selections)
        #expect(rig.writes.isEmpty)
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

    @Test func nestedCharacterCanContinueTheAlreadyVisibleMark() throws {
        let rig = try CoreRig()
        rig.afterWrite = { driver in
            let inner = try driver.key(.character, scriptedReply("あい"))
            #expect(inner == .consumed)
        }
        let outer = try rig.key(.character, scriptedReply("あ"))
        #expect(outer == .consumed)
        try #require(rig.writes.count == 2)
        #expect(rig.writes[0].target == .noMark)
        let original = try #require(DocumentRange(location: 1, length: 1))
        #expect(rig.writes[1].target == .mark(original))
        try rig.key(.return, scriptedReply(commit: "あい"))
        #expect(rig.document.text == "前あい後")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }
}

extension RecoveryTests {
    // Integrated FirstKeyWaitsForTheNewClientsCapabilities.
    @Test func interruptedPreparationCannotLeakAPreviousField() throws {
        let rig = try CoreRig(probe: true)
        try rig.key(.character, scriptedReply("前の欄"))
        let next = Owner(controller: rig.owner.controller, field: FieldID(2), activation: ActivationID(2))
        let repeated = Owner(controller: next.controller, field: next.field, activation: ActivationID(3))
        guard case .perform(.send(let request)) = rig.step(.activate(next)),
              case .resetContext = request.kind, request.changingOwner, rig.core.beginRequest(request),
              case .perform(.prepare(let token)) = rig.step(
                rig.accept(scriptedReply(consumed: false), for: request)),
              case .finish(.passThrough) = rig.step(.key(next, .character)),
              case .idle = rig.step(.activate(repeated)),
              case .idle = rig.step(.prepared(token, succeeded: true, capabilities: []))
        else { throw CoreRig.Failure.unexpectedCommand }
        rig.document = FakeDocument("別の欄", selection: 1..<2)
        rig.owner = next
        rig.clearLog()
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.document.text == "別い欄")
        #expect(rig.requests.count == 1)
        #expect(rig.requests.first?.precedingLength == nil)
    }

    // Integrated KeyContextKeepsTheReplyWhenProtectionChangesDuringSend.
    @Test(arguments: [false, true], [false, true])
    func protectionSwitchWhileSending(live: Bool, secure: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.document.secure = secure
        rig.duringSend = { $0.document.secure.toggle() }
        try rig.key(.character, scriptedReply(commit: "あ", undoID: 3))
        #expect(rig.document.text == "前あ後")
        #expect(rig.requests.count == 1)
        #expect(rig.document.protectedReads == 0)
        #expect(rig.core.phase.undoTarget == nil)
    }

    @Test(arguments: [false, true])
    func protectedClickAndEndedMark(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょう"))
        try rig.notify(.click(rig.owner))
        try rig.document.replace("あした", cursor: 3..<3)
        rig.document.secure = true
        rig.clearLog()
        try rig.key(.return)
        #expect(rig.document.text == "前あした後")
        #expect(!rig.log.contains(.key))
        #expect(rig.writes.isEmpty)
        rig.document.mark = nil
        rig.document.selection = 4..<5
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.document.text == "前あしたあ")
        #expect(rig.document.protectedReads == 0)
        #expect(rig.document.selectionReads == 0)
    }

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
        try rig.notify(.activate(rig.owner))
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

    @Test(arguments: [false, true], [UInt64(499_000_000), 500_000_000])
    func noUndoTargetCanStartTheNextPair(live: Bool, interval: UInt64) throws {
        let rig = try CoreRig(live: live)
        let start = rig.now
        try rig.key(.kana)
        rig.now = start + interval
        try rig.key(.kana)
        #expect(rig.log.filter { $0 == .readSelection }.count == (interval < 500_000_000 ? 1 : 0))
        rig.now += 125_000_000
        try rig.key(.kana)
        #expect(rig.log.filter { $0 == .readSelection }.count == (interval < 500_000_000 ? 2 : 1))
        #expect(rig.requests.isEmpty && rig.writes.isEmpty)
    }

    // SplitCommitBlocksReentrantRequestsWhileMarkingItsRemainder.
    @Test(arguments: [false, true])
    func keyDuringTheSecondWriteGoesToTheApplication(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("この箸"))
        rig.clearLog()
        rig.afterWrite = { driver in
            driver.afterWrite = { inner in
                guard try inner.drive(.key(inner.owner, .character), reply: nil, then: nil) == .passThrough
                else { throw CoreRig.Failure.noKeyAnswer }
                try inner.document.replace("a", at: 4..<5)
            }
        }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
        #expect(rig.document.text == "前この箸a")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }
}

extension RecoveryTests {
    // DoubleTapKanaStartsANewPairAfterRestoringText.
    @Test(arguments: [false, true])
    func restoringTheSelectionConsumesThePairOnlyOnce(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        try rig.key(.kana)
        try rig.key(.kana, scriptedReply("よみ"))
        try rig.key(.kana)
        #expect(rig.log.filter { $0 == .reconvert || $0 == .toggle } == [.reconvert])
        try rig.key(.kana, scriptedReply("ヨミ"))
        #expect(rig.log.filter { $0 == .toggle }.count == 1)
        #expect(rig.document.text == "前ヨミ後")
    }

    @Test func toolResultAndClickAreBoundToTheCurrentEdit() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("よみ"))
        let result = scriptedReply(commit: "読み", consumed: nil, undoID: 7)
        try rig.notify(.toolResult(rig.owner, result))
        #expect(rig.document.text == "前読み後")
        #expect(rig.core.phase.undoTarget?.id == 7)
        try rig.key(.character, scriptedReply("よみ"))
        try rig.notify(.click(rig.owner))
        try rig.document.replace("東京", cursor: 2..<2)
        try rig.notify(.toolResult(rig.owner, result))
        #expect(rig.document.text == "前読み東京後")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }
}

extension RecoveryTests {
    @Test(arguments: [false, true])
    func ownerResetPrecedesReentrantDeactivationInTheNewField(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        let second = FakeDocument()
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.duringPrepare = { driver in
            #expect(driver.log == [.reset, .prepare])
            try driver.deactivate()
            try driver.activate(second)
        }
        try rig.activate(second)
        try rig.key(.character, scriptedReply("い"), character: "i")
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(first.text == "前日本後")
        #expect(first.markedText == "日本")
        #expect(second.text == "前い後")
        #expect(second.mark == nil)
    }
}


extension RecoveryTests {
    @Test(arguments: [false, true])
    func activationBeforeUndoMarkMutationLeavesOnlyTheOriginalCommit(live: Bool) throws {
        let rig = try commitForUndo(live: live)
        rig.duringWrite = { driver in
            try #require(driver.document.mark == nil)
            try driver.activate(driver.document)
        }
        try rig.notify(.reedit(rig.owner), reply: preview("にほん", live: live))
        try #require(rig.document.markedText == "にほん")
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        try rig.key(.return, scriptedReply(commit: "い", live: live))
        #expect(!rig.log.contains(.undo(42)))
        #expect(rig.document.text == "日本い", "本文 \(rig.document.text.debugDescription)")
        #expect(rig.document.mark == nil)
    }
}

extension RecoveryTests {
    @Test(arguments: [false, true], [false, true])
    func failedUndoPreservesTheApplicationsEditWhenProtectionStarts(live: Bool, protected: Bool) throws {
        let rig = try committed(live: live)
        rig.viaHost = true
        let doc = rig.document
        rig.duringSend = { preparing in
            try #require(preparing.log.last == .prepareUndo(42))
            preparing.duringSend = { confirming in
                try #require(confirming.log.last == .undo(42))
                try #require(doc.markedText == "よみ")
                try doc.replace("東京", at: 1..<3, cursor: 2..<2)
            }
        }
        try rig.notify(.reedit(rig.owner), reply: preview("よみ", live: live),
                       then: scriptedReply(consumed: false))
        try #require(doc.text == "前東京後")
        let reads = doc.textReads
        let selections = doc.selectedRangeReads
        doc.secure = protected
        let next = try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(next == .consumed)
        #expect(rig.log.filter { $0 == .undo(42) || $0 == .key } == [.undo(42), .key])
        if protected {
            #expect(rig.requests.last?.context.text == .protected)
            #expect(doc.textReads == reads)
            #expect(doc.selectedRangeReads == selections)
        }
        #expect(doc.text == "前東京い後", "本文 \(doc.text.debugDescription)、書き込み \(rig.writes.map(\.action))")
        #expect(doc.mark == 3..<4)
        #expect(doc.selection == 4..<4)
    }

    @Test(arguments: [false, true])
    func typingAfterUndoContinuesTheRestoredWord(live: Bool) throws {
        try checkRestoredWord(live: live, reactivate: false)
    }

    fileprivate func checkRestoredWord(live: Bool, reactivate: Bool) throws {
        let doc = FakeDocument("", selection: 0..<0)
        let rig = try CoreRig(doc, live: live)
        rig.viaHost = true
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
            let reset = driver.log.contains(.reset)
            #expect(doc.text == "きょうは")
            #expect(doc.mark == (reset ? nil : 0..<4), "送信時の下線 \(String(describing: doc.mark))、操作順 \(driver.log)")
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
        #expect(doc.mark == (sends.contains(.reset) ? 4..<5 : 0..<5))
        #expect(doc.selection == 5..<5)
    }
}

extension ResilienceTests {
    // CorrectionResumesOnlyForTheSameUnfinishedMark: both kinds of
    // suspension after the poll, including the next editing key.
    @Test(arguments: [false, true], [false, true])
    func interruptionDuringCorrectionDoesNotReplayASentRequest(live: Bool, ended: Bool) throws {
        let rig = try RecoveryTests().waiting(live: live)
        let old = try #require(rig.reservation)
        rig.duringSend = { driver in try driver.notify(.deactivate(driver.owner)) }
        rig.now = old.2
        try rig.notify(.correctionDue(old.0, old.1), reply: scriptedReply("日本"))
        if ended {
            rig.document.mark = nil
            rig.document.selection = 5..<5
        }
        try rig.reactivate()
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(!rig.log.contains(.reserve))
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前にほん後")
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(rig.document.text == (ended ? "前にほん後い" : "前にほんい後"))
        #expect(rig.document.markedText == "い")
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(rig.document.text == (ended ? "前にほん後い" : "前にほんい後"))
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func reactivationDuringUndoConfirmationDoesNotDuplicateTheRestoredWord(live: Bool) throws {
        try RecoveryTests().checkRestoredWord(live: live, reactivate: true)
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func shortcutInjectedDuringUndoGetsItsOwnAnswer(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        try rig.press(.text("日本"))
        try rig.press(.enter)
        let id = try #require(rig.session.lastCommit?.undoID)
        try rig.press(.kana)
        rig.clearLog()
        rig.duringSend = { preparing in
            try #require(preparing.log.last == .prepareUndo(id))
            preparing.duringSend = { confirming in
                try #require(confirming.log.last == .undo(id))
                try #require(confirming.document.markedText == "日本")
                let shortcut = try confirming.key(.unmapped)
                #expect(shortcut == .passThrough)
            }
        }
        let kana = try rig.press(.kana)
        #expect(kana == .consumed)
        #expect(rig.session.undos == 1)
        #expect(rig.log.filter { $0 == .prepareUndo(id) || $0 == .undo(id) } == [.prepareUndo(id), .undo(id)])
        let answers: [CoreRig.Action] = [.finish(.passThrough), .delegate, .finish(.consumed)]
        #expect(rig.log.filter { answers.contains($0) } == answers)
        #expect(rig.document.text == "前日本後")
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.markedText == rig.session.reading)
        #expect(rig.session.undos == 1)
    }
}

extension RecoveryTests {
    enum RecommitRoute: CaseIterable { case exactMark, caretMark, adjacentUtf16, explicitSelection }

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
        rig.viaHost = true
        try prepareUndoableWord(in: rig, word: word, reading: reading, selected: route == .explicitSelection)
        for id in [UInt64(41), 42] {
            rig.clearLog()
            let enter = try rig.key(.return, scriptedReply(commit: word, undoID: id))
            #expect(enter == .consumed)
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
        let selected = route == .explicitSelection ? reading : ""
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
}

extension RecoveryTests {
    @Test(arguments: [false, true], [false, true])
    func successfulCorrectionCannotRewriteTheNextEditAfterReturn(live: Bool, delayed: Bool) throws {
        let rig = try waiting(live: live, reading: "はし")
        rig.viaHost = true
        let doc = rig.document
        let owner = rig.owner
        let original = try #require(rig.core.phase.mark?.version.edit)
        let poll = try #require(rig.reservation)
        try #require(rig.core.currentReservation?.id == poll.1)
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
        rig.now = poll.2
        try rig.notify(.correctionDue(poll.0, poll.1), reply: scriptedReply("箸", live: live))
        if delayed {
            let beforeDelivery = try #require(afterTyping)
            #expect(rig.log == beforeDelivery)
        } else {
            try #require(doc.text == "前箸後" && doc.mark == 1..<2)
            next = try finishCorrectionAndType(in: rig)
        }
        // Manual delivery leaves CoreRig's record of the one-shot schedule.
        // Core has consumed it; repeating the old notification must do nothing.
        #expect(rig.core.currentReservation == nil)
        let beforeRepeatedDue = rig.log
        try rig.notify(.correctionDue(poll.0, poll.1))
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
        #expect(sent.commandType == 29 && sent.generation == 7 && sent.reading == "はし")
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
}

extension RecoveryTests {
    struct KanaSequence: Sendable {
        let milliseconds: [UInt64]
        let attempts: [Int]
    }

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
            rig.now = time * 1_000_000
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
        rig.now = 1_000_000_000
        let first = try rig.key(.eisu)
        #expect(first == .consumed && rig.core.mode == .direct)
        try #require(rig.requests.count == 1)
        guard case .turnOff = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        rig.clearLog()
        rig.now = 1_250_000_000
        let second = try rig.key(.eisu, scriptedReply(mode: nil, consumed: nil))
        #expect(second == .consumed)
        #expect(rig.requests.count == 1 && rig.log.filter { $0 == .commitRaw }.count == 1)
        #expect(rig.document.text == "前後" && rig.writes.isEmpty && rig.document.mark == nil)
        let next = try rig.key(.character, character: "a")
        #expect(next == .passThrough && rig.document.text == "前a後")
    }
}
