// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What arrives while a mark is recovered or an undo is confirmed.
@MainActor
struct RecoveryReentryTests: RecoveryFixture {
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

    @Test(arguments: [false, true])
    func interruptedProtectedFieldCannotReplayThePreviousSpelling(live: Bool) throws {
        let rig = try waiting(live: live)
        try rig.notify(.deactivate(rig.owner))
        let old = try #require(rig.document.mark)
        try rig.document.replace("あした", at: old, cursor: 3..<3)
        rig.document.secure = true
        // Read when the field is prepared.
        rig.document.capabilities.remove(.explicitReplacement)
        rig.clearLog()
        let reads = rig.document.textReads
        let selections = rig.document.selectionReads
        try rig.reactivate()
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(!rig.log.contains(.reserve))
        // Inspect the return value before the host handles its native key.
        let next = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(next == .passThrough)
        #expect(rig.document.text == "前あした後")
        #expect(rig.document.textReads == reads)
        #expect(rig.document.selectionReads == selections)
        #expect(rig.writes.isEmpty)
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

    // Integrated FirstKeyWaitsForTheNewClientsCapabilities.
    @Test func interruptedPreparationCannotLeakAPreviousField() throws {
        let rig = try CoreRig(probe: true)
        try rig.key(.character, scriptedReply("前の欄"))
        let next = Owner(controller: rig.owner.controller, field: FieldID(2), activation: ActivationID(2))
        let repeated = Owner(controller: next.controller, field: next.field, activation: ActivationID(3))
        guard case .perform(.send(let request)) = rig.step(.activate(next, live: rig.liveFields)),
              case .resetContext = request.kind, request.changingOwner, rig.core.beginRequest(request),
              case .perform(.prepare(let token)) = rig.step(
                rig.accept(scriptedReply(consumed: false), for: request)),
              case .finish(.passThrough) = rig.step(.key(next, .character)),
              case .idle = rig.step(.activate(repeated, live: rig.liveFields)),
              case .idle = rig.step(.completed(token, .prepared(succeeded: true, capabilities: [])))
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

    // splitCommitBlocksReentrantRequestsWhileMarkingItsRemainder.
    @Test(arguments: [false, true])
    func keyDuringTheSecondWritePreservesTheMarkWhenRangesAreIgnored(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("この箸"))
        rig.clearLog()
        rig.afterWrite = { driver in
            driver.afterWrite = { inner in
                inner.document.selection = 4..<5
                inner.document.ignoresReplacement = true
                let answer = try inner.key(.character, character: "a")
                #expect(answer == .consumed)
            }
        }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
        #expect(rig.document.text == "前この箸a後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }

    @Test func toolResultAndClickAreBoundToTheCurrentEdit() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("よみ"))
        let result = scriptedReply(commit: "読み", consumed: nil, undoID: 7)
        try rig.notify(.toolResult(rig.owner, result))
        #expect(rig.document.text == "前読み後")
        // The reading replaced is dropped with a reset, which ends undo (#402).
        #expect(rig.core.phase.undoTarget == nil && rig.log.filter { $0 == .reset }.count == 1)
        try rig.key(.character, scriptedReply("よみ"))
        try rig.notify(.click(rig.owner))
        try rig.document.replace("東京", cursor: 2..<2)
        try rig.notify(.toolResult(rig.owner, result))
        #expect(rig.document.text == "前読み東京後")
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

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

    @Test(arguments: [false, true], [false, true])
    func failedUndoPreservesTheApplicationsEditWhenProtectionStarts(live: Bool, protected: Bool) throws {
        let rig = try committed(live: live)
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
}

extension ResilienceTests {
    // CorrectionResumesOnlyForTheSameUnfinishedMark: both kinds of
    // suspension after the poll, including the next editing key.
    @Test(arguments: [false, true], [false, true])
    func interruptionDuringCorrectionDoesNotReplayASentRequest(live: Bool, ended: Bool) throws {
        let rig = try RecoveryTests().waiting(live: live)
        let old = try #require(rig.timer.reservation)
        rig.duringSend = { driver in try driver.notify(.deactivate(driver.owner)) }
        rig.clock = old.due
        try rig.fireTimer(scriptedReply("日本"))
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
    func shortcutInjectedDuringUndoGetsItsOwnAnswer(live: Bool) throws {
        let rig = try CoreRig(live: live)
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
