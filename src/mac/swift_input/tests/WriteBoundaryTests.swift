// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Mac controller regressions from 1c4a350f6. The comparison is the text,
// mark, selection, requested operations and key answers, not Session learning.
@MainActor
struct WriteBoundaryTests {
    private func shown(_ text: String, _ label: String) -> Reply {
        scriptedReply(text, candidates: samplePage(.conversion, [label], focus: 0))
    }

    enum SwitchPoint: CaseIterable { case before, during, after, completed }

    // NewClientCannotCommitThePreviousClientsComposition (kSwitchDuringMark,
    // kMarked). Also interrupt before issue or inside the call before mutation.
    @Test(arguments: [false, true], SwitchPoint.allCases)
    func switchingFieldsKeepsTheOfferedMarkWithItsOriginalClient(live: Bool, point: SwitchPoint) throws {
        let first = FakeDocument()
        let second = FakeDocument("別の欄")
        let rig = try CoreRig(first, live: live)
        let old = rig.owner
        let change: CoreRig.Hook = { driver in
            try driver.activate(second)
            try driver.notify(.deactivate(old))  // Late notification for A.
            try driver.notify(.submit(driver.owner))
        }
        switch point {
        case .before: rig.beforeWrite = change
        case .during: rig.duringWrite = change
        case .after: rig.afterWrite = change
        case .completed: break
        }
        let answer = try rig.key(.character, shown("あ", "亜"))
        #expect(answer == .consumed)
        if point == .completed {
            try rig.activate(first)
            #expect(rig.display.page?.candidates.rows.first?.value == "亜")
            try change(rig)
        }
        let sent = point != .before
        #expect(rig.writes.count == (sent ? 1 : 0))
        #expect(rig.outcomes == [sent ? (point == .completed ? .confirmed : .targetChanged) : .notAttempted])
        #expect(first.text == (sent ? "前あ後" : "前後"))
        #expect(first.mark == (sent ? 1..<2 : nil))
        #expect(second.text == "別の欄")
        #expect(second.selection == 1..<1)
        #expect(second.mark == nil)
        #expect(rig.display.page == nil)
        #expect(rig.core.phase.mark == nil)
        #expect(!rig.log.contains(.submit))
        #expect(!rig.log.contains(.commit))
        try checkEachFieldGoesOn(rig, first, second, sent: sent)
    }

    // Each field takes its own new character, and the mark offered to the
    // first one, if it was written, is committed there and nowhere else.
    private func checkEachFieldGoesOn(_ rig: CoreRig, _ first: FakeDocument, _ second: FakeDocument,
                                      sent: Bool) throws {
        try rig.key(.character, scriptedReply("う"), character: "u")
        #expect(second.text == "別うの欄")
        #expect(second.mark == 1..<2)

        try rig.activate(first)
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(rig.log.filter { $0 == .reset }.count == 2)
        #expect(rig.log.filter { $0 == .commit }.count == (sent ? 1 : 0))
        #expect(!rig.log.contains(.submit))
        #expect(first.text == (sent ? "前あい後" : "前い後"))
        #expect(first.mark == (sent ? 2..<3 : 1..<2))
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(first.text == (sent ? "前あい後" : "前い後"))
        #expect(first.mark == nil)
        #expect(first.selection == (sent ? 3..<3 : 2..<2))
        #expect(second.text == "別うの欄")
        #expect(second.mark == 1..<2)
        #expect(!rig.log.contains(.delegate))
    }

    // CandidateFocusCannotRestoreAnUnsentEdit and
    // CandidateFocusCannotRestoreReplacedText.
    @Test(arguments: [false, true], [false, true])
    func activationRestoresOnlyThePageForTheVisibleMark(live: Bool, sent: Bool) throws {
        let rig = try CoreRig(live: live)
        if sent { try rig.key(.character, shown("先", "最初")) }
        rig.clearLog()
        if sent { rig.afterWrite = { try $0.deactivate() } } else { rig.beforeWrite = { try $0.deactivate() } }
        try rig.key(.character, shown("次", "次"))
        #expect(rig.display.page == nil)
        #expect(rig.document.text == (sent ? "前次後" : "前後"))
        try rig.activate(rig.document)
        #expect(rig.display.page?.candidates.rows.first?.value == (sent ? "次" : nil))
        #expect(rig.log.filter { $0 == .show }.count == (sent ? 1 : 0))
        let text = sent ? "次い" : "い"
        try rig.key(.character, scriptedReply(text), character: "i")
        try rig.key(.return, scriptedReply(commit: text))
        #expect(rig.document.text == "前" + text + "後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    // ActivationCannotOverwriteTheNextFieldsInputPolicy and
    // FirstKeyWaitsForTheNewClientsCapabilities.
    @Test(arguments: [false, true], [false, true])
    func nestedActivationCannotInstallTheEarlierClientsCapabilities(live: Bool, replace: Bool) throws {
        let rig = try CoreRig(live: live, probe: true)
        let second = FakeDocument("別の欄")
        let last = replace ? FakeDocument() : second
        // The fewest capabilities a field has: Word's (#316).
        last.capabilities = [.surroundingText]
        rig.duringPrepare = { driver in
            let interrupted = driver.owner
            #expect(driver.log == [.reset, .prepare])
            // Check IMK's answer before the host processes the native key.
            let early = try driver.drive(.key(interrupted, .character), reply: nil, then: nil)
            #expect(early == .passThrough)
            try driver.activate(last)
            if replace {
                let stale = try driver.drive(.key(interrupted, .character), reply: nil, then: nil)
                #expect(stale == .passThrough)
                try driver.notify(.submit(interrupted))
            }
        }
        try rig.activate(second)
        #expect(rig.document === last)
        #expect(rig.log.filter { $0 == .reset }.count == (replace ? 2 : 1))
        #expect(rig.log.filter { $0 == .prepare }.count == (replace ? 2 : 1))
        #expect(!rig.log.contains(.key))
        #expect(rig.writes.isEmpty)
        rig.clearLog()
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(rig.requests.count == 1)
        #expect(rig.requests.first?.precedingLength == nil)
        #expect(rig.requests.first?.context.capabilities == [.surroundingText])
        #expect(last.selectedRangeReads == 0)
        #expect(last.textReads == 0)
        #expect(last.text == (replace ? "前い後" : "別いの欄"))
        #expect(last.mark == 1..<2)
        if replace { #expect(second.text == "別の欄") }
    }

    // FieldSwitchDoesNotKeepTemporaryAscii, including a failed RESET_CONTEXT.
    @Test(arguments: [InputMode.hiragana, .fullKatakana], [false, true])
    func switchingDuringTemporaryASCIIUsesTheSelectedMode(mode: InputMode, during: Bool) throws {
        for live in [false, true] {
            let rig = try CoreRig(mode: mode, live: live)
            try rig.key(.shiftCharacter, scriptedReply("A", mode: .halfASCII, comeback: mode))
            try rig.activate(rig.document)
            #expect(rig.core.mode == .halfASCII)
            let next = FakeDocument("", selection: 0..<0)
            rig.converter.resetSucceeds = false
            if during {
                rig.afterWrite = { try $0.activate(next) }
                try rig.key(.character, scriptedReply("Ai", mode: .halfASCII, comeback: mode))
            } else {
                try rig.activate(next)
            }
            #expect(rig.core.mode == mode)
            #expect(rig.log.filter { $0 == .reset }.count == 1)
            let text = mode == .hiragana ? "い" : "イ"
            try rig.key(.character, scriptedReply(text, mode: mode), character: "i")
            #expect(rig.requests.last?.context.settings.mode == mode)
            #expect(next.text == text)
            #expect(next.mark == 0..<1)
        }
    }
}

extension WriteBoundaryTests {
    // ReconvertRejectsPrivacyChangeDuringSelectionRead. A reconversion is
    // different from an ordinary key for which the server already replied.
    @Test(arguments: [false, true], [false, true])
    func interruptedSelectionReadCannotSendTheOldSelection(live: Bool, secure: Bool) throws {
        let doc = FakeDocument("前あ後", selection: 1..<2)
        doc.secure = secure
        let rig = try CoreRig(doc, live: live)
        rig.duringSelectionRead = { $0.document.secure.toggle() }
        try rig.notify(.reedit(rig.owner))
        #expect(doc.selectionReads == 1)
        // The adapter itself refuses the answer once protection changed.
        #expect(rig.selectionAnswers == [.unavailable])
        // The selected text is read before the change and nothing after it (#268).
        #expect(doc.readSpans == [try #require(DocumentRange(location: 1, length: 1))])
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        #expect(doc.text == "前あ後")
        #expect(doc.selection == 1..<2)
        #expect(doc.mark == nil)
    }

    // KeyContextKeepsTheReplyWhenProtectionChangesDuringSend, including
    // the unconsumed arrow and a character continuing an existing mark.
    @Test(arguments: [false, true], [false, true])
    func ordinaryResponseStaysWithTheSameFieldAcrossProtectionChanges(live: Bool, secure: Bool) throws {
        for consumed in [false, true] {
            let doc = FakeDocument()
            doc.secure = secure
            let rig = try CoreRig(doc, live: live)
            if consumed { try rig.key(.character, scriptedReply("あ")) }
            rig.clearLog()
            let prior = doc.selectedRangeReads
            rig.duringSend = { $0.document.secure.toggle() }
            let output = consumed ? scriptedReply("あい") : scriptedReply(consumed: false)
            let key = Event.Kind.key(rig.owner, consumed ? .character : .arrow)
            let answer = try rig.drive(key, reply: output, then: nil)
            #expect(answer == (consumed ? .consumed : .passThrough))
            #expect(rig.requests.count == 1)
            #expect((rig.requests.first?.context.text == .protected) == secure)
            #expect(doc.protectedReads == 0)
            #expect(doc.text == (consumed ? "前あい後" : "前後"))
            #expect(doc.mark == (consumed ? 1..<3 : nil))
            if secure { #expect(doc.selectedRangeReads == prior) }
            if consumed {
                let count = doc.selectedRangeReads
                try rig.key(.return, scriptedReply(commit: "あい"))
                #expect(doc.text == "前あい後")
                #expect(doc.mark == nil)
                #expect(doc.selection == 3..<3)
                if doc.secure { #expect(doc.selectedRangeReads == count) }
            }
        }
    }

    // CommitOnlyFinishesTheEditThatRequestedIt: the application can request
    // a submit for the original field after deactivation. A second request
    // must not reinsert the same text while the outer mark call returns.
    @Test(arguments: [false, true], [false, true])
    func submitAfterInstallingTheMarkFinishesItOnce(live: Bool, leave: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.afterWrite = { driver in
            if leave { try driver.deactivate() }
            try driver.notify(.submit(driver.owner), reply: scriptedReply(commit: "あ"))
            try driver.notify(.submit(driver.owner))
        }
        let answer = try rig.key(.character, shown("あ", "亜"))
        #expect(answer == .consumed)
        #expect(rig.log.filter { [.mark, .submit, .commit, .show].contains($0) } == [.mark, .submit, .commit])
        #expect(rig.document.text == "前あ後")
        #expect(rig.document.mark == nil)
        #expect(rig.display.page == nil)
        if leave { try rig.activate(rig.document) }
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == 2..<3)
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
    }

    // Calibrate the host: a call with an uncertain return may or may not
    // have affected the actual document. The reported snapshot lags behind.
    @Test(arguments: [false, true], [false, true])
    func anUnconfirmedWriteIsNeverAutomaticallyReissued(live: Bool, applied: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        doc.reportedText = doc.text
        doc.reportedSelection = .value(try #require(DocumentRange(location: 1, length: 0)))
        doc.reportedMark = .absent
        rig.nextWriteApplies = applied
        rig.nextWriteUnconfirmed = true
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.outcomes == [.unconfirmed])
        #expect(doc.text == (applied ? "前あ後" : "前後"))
        #expect(doc.mark == (applied ? 1..<2 : nil))
        #expect(doc.underline == .absent)
        #expect(doc.length == 2)
        doc.reportedText = nil
        doc.reportedSelection = nil
        doc.reportedMark = nil
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(doc.text == (applied ? "前あい後" : "前い後"))
        #expect(doc.mark == (applied ? 2..<3 : 1..<2))
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(doc.text == (applied ? "前あい後" : "前い後"))
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .mark }.count == 2)
        #expect(rig.log.filter { $0 == .commit }.count == (applied ? 2 : 1))
    }
}

extension WriteBoundaryTests {
    // NewClientCannotCommitThePreviousClientsComposition (kCommitted,
    // kProtected). The host can end the mark in A while B is still active.
    @Test(arguments: [false, true], [false, true])
    func returningUsesTheCurrentCaretOrEndsTheProtectedMark(live: Bool, protected: Bool) throws {
        let first = FakeDocument()
        let second = FakeDocument("別の欄")
        let rig = try CoreRig(first, live: live)
        try rig.key(.character, shown("あ", "亜"))
        try rig.activate(first)
        try rig.activate(second)
        try rig.notify(.submit(rig.owner))
        #expect(!rig.log.contains(.submit))
        #expect(second.text == "別の欄")
        #expect(second.mark == nil)
        if protected {
            try rig.key(.character, scriptedReply("う"), character: "u")
            first.secure = true
        } else {
            rig.converter.nextModeReply = scriptedReply(consumed: nil, sent: false, error: nil)
            try rig.notify(.mode(rig.owner, .direct))
            #expect(rig.core.mode == .direct)
            #expect(second.text == "別の欄")
            #expect(!rig.log.contains(.commit))
            try rig.notify(.mode(rig.owner, .hiragana))
            first.mark = nil
            first.selection = 3..<3
        }
        let reads = (first.selectedRangeReads, first.textReads)
        try rig.activate(first)
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(rig.log.filter { $0 == .reset }.count == 2)
        #expect(rig.log.filter { $0 == .commit }.count == (protected ? 1 : 0))
        #expect(first.mark == (protected ? 2..<3 : 3..<4))
        #expect((rig.requests.last?.context.text == .protected) == protected)
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(first.text == (protected ? "前あい後" : "前あ後い"))
        #expect(first.mark == nil)
        #expect(first.selection == (protected ? 3..<3 : 4..<4))
        #expect(second.text == (protected ? "別うの欄" : "別の欄"))
        if protected {
            #expect(first.selectedRangeReads == reads.0)
            #expect(first.textReads == reads.1)
        }
    }

    // CandidateFocusNewerUpdateDuringSetMarkedTextWins. Deliver the newer
    // candidate page through a second key rather than a renderer-only hook.
    @Test(arguments: [false, true])
    func nestedKeyOwnsTheVisibleCandidatePage(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.afterWrite = { driver in
            let answer = try driver.key(.character, self.shown("あい", "新規"), character: "i")
            #expect(answer == .consumed)
        }
        let outer = try rig.key(.character, shown("あ", "外側"))
        #expect(outer == .consumed)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 2)
        #expect(rig.log.filter { $0 == .show }.count == 1)
        #expect(rig.display.page?.candidates.rows.first?.value == "新規")
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == 1..<3)
        try rig.key(.return, scriptedReply(commit: "あい"))
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == nil)
        #expect(rig.display.page == nil)
    }
}

// Separate the write result from what happened in the document. Do not
// prescribe how recovery ends the old mark, or allow a second server commit.
extension WriteBoundaryTests {
    @Test(arguments: [false, true], [false, true])
    func uncertainCommitPreservesTheWordThroughTheNextKey(live: Bool, applied: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.nextWriteUnconfirmed = true
        rig.nextWriteApplies = applied
        try rig.key(.return, scriptedReply(commit: "日本"))
        try #require(rig.outcomes == [.unconfirmed])
        try #require(doc.text == "前日本後")
        try #require(doc.mark == (applied ? nil : 1..<3))
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(doc.text == "前日本い後", "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == 3..<4)
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(doc.text == "前日本い後", "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .key }.count == 3)
        #expect(!rig.log.contains(.submit))
    }

    // Extend the renderer-level UpdateCandidates test through the key that
    // ends composition. An empty Core list alone says nothing about the UI.
    @Test(arguments: [false, true], [KeyKind.escape, .delete])
    func clearingTheLastMarkWithdrawsTheVisibleList(live: Bool, key: KeyKind) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, shown("あ", "亜"))
        try #require(rig.display.page != nil)
        rig.clearLog()
        try rig.key(key, scriptedReply())
        #expect(rig.document.text == "前後")
        #expect(rig.document.mark == nil)
        #expect(rig.display.page == nil)
        #expect(!rig.log.contains(.commit))
    }

    enum BeforePoll: CaseIterable { case uninterrupted, registerWord, suspendWhileReading }

    @Test(arguments: [false, true], BeforePoll.allCases)
    func anUnsentCorrectionSurvivesUnrelatedWork(live: Bool, point: BeforePoll) throws {
        let rig = try CoreRig(live: live)
        let poll = Reply.Callback(action: .correction, generation: 5, reading: "にほん", delayMilliseconds: 10)
        if !live { try rig.key(.character, scriptedReply("にほん")) }
        try rig.key(live ? .character : .space, scriptedReply("にほん", callback: poll))
        let original = try #require(rig.timer.reservation)
        rig.clearLog()
        switch point {
        case .uninterrupted: break
        case .registerWord:
            try rig.notify(.registerWord(rig.owner))
            #expect(rig.log.contains(.external))
            #expect(rig.timer.reservation?.notice == original.notice)
        case .suspendWhileReading:
            rig.document.onMarkRead = {
                rig.document.onMarkRead = nil
                do { try rig.deactivate() } catch { Issue.record(error) }
            }
            rig.clock = original.due
            try rig.fireTimer()
            try #require(!rig.core.active)
            #expect(!rig.log.contains(.correct))
            try rig.activate(rig.document)
            #expect(rig.timer.reservation?.due == original.due)
            #expect(rig.timer.reservation?.notice != original.notice)
        }
        if let pending = rig.timer.reservation {
            rig.clock = pending.due
            try rig.fireTimer(scriptedReply("日本"))
        }
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(!rig.log.contains(.commit))
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == 1..<3)
    }
}

extension WriteBoundaryTests {
    @Test(arguments: [false, true], [false, true])
    func uncertainCommitKeepsTheActualSpelling(live: Bool, applied: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("にほん", live: live))
        rig.nextWriteApplies = applied
        rig.nextWriteUnconfirmed = true
        try rig.key(.return, scriptedReply(commit: "日本", live: live))
        let surviving = applied ? "日本" : "にほん"
        try #require(rig.document.text == "前" + surviving + "後")
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        try rig.key(.return, scriptedReply(commit: "い", live: live))
        #expect(rig.document.text == "前" + surviving + "い後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .key }.count == 4)
        #expect(!rig.log.contains(.submit))
    }
}

extension WriteBoundaryTests {
    @Test(arguments: [false, true], [false, true])
    func leavingAnUnconfirmedCommitRevokesItsSpelling(live: Bool, anotherField: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        rig.nextWriteUnconfirmed = true
        rig.nextWriteApplies = false
        try rig.key(.return, scriptedReply(commit: "日本", live: live))
        try #require(doc.markedText == "日本")
        if anotherField { try rig.activate(FakeDocument("別欄")) } else { try rig.deactivate() }
        try doc.replace("東京", cursor: 2..<2)
        doc.secure = true
        let reads = doc.textReads
        let selections = doc.selectedRangeReads
        try rig.activate(doc)
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(doc.text == "前東京い後", "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == 3..<4)
        #expect(doc.textReads == reads)
        #expect(doc.selectedRangeReads == selections)
    }

    @Test(arguments: [false, true], [false, true])
    func clickCancelsOnlyTheToolWrite(live: Bool, sent: Bool) throws {
        let rig = try CoreRig(live: live)
        let click: CoreRig.Hook = { try $0.notify(.click($0.owner)) }
        if sent { rig.afterWrite = click } else { rig.beforeWrite = click }
        let result = scriptedReply(commit: "日本", consumed: nil, undoID: 7)
        try rig.notify(.toolResult(rig.owner, result))
        try rig.notify(.mode(rig.owner, .direct))
        #expect(rig.core.mode == .direct)
        #expect(rig.log.filter { $0 == .mode(.direct) }.count == 1)
        #expect(rig.writes.count == (sent ? 1 : 0))
        #expect(rig.core.phase.undoTarget == nil)
        #expect(rig.document.text == (sent ? "前日本後" : "前後"))
    }
}

extension WriteBoundaryTests {
    @Test(arguments: [false, true], [false, true])
    func returnCannotOverwriteAChangeDuringTheFinalMarkRead(live: Bool, changed: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        try #require(doc.mark == 1..<3)
        rig.clearLog()
        var queried = false
        rig.beforeWrite = { driver in
            doc.onMarkRead = {
                doc.onMarkRead = nil
                queried = true
                guard changed else { return }
                do {
                    try driver.notify(.click(driver.owner))
                    try doc.replace("東京", cursor: 2..<2)
                } catch { Issue.record(error) }
            }
        }
        let answer = try rig.key(.return, scriptedReply(commit: "日本", undoID: 47, live: live))
        doc.onMarkRead = nil
        try #require(queried)
        #expect(answer == .consumed)
        let surviving = changed ? "東京" : "日本"
        #expect(doc.text == "前" + surviving + "後", "Return \(rig.log)")
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == (changed ? 0 : 1))
        if changed {
            #expect(rig.core.phase.undoTarget == nil)
        } else {
            #expect(doc.mark == nil)
        }
        rig.converter.replyIfKeySent = scriptedReply("い", live: live)
        try rig.key(.character, character: "i")
        #expect(doc.text == "前" + surviving + "い後", "次打 \(rig.log)")
        #expect(doc.mark == 3..<4)
    }

    @Test(arguments: [false, true], [false, true])
    func firstProtectedCharacterAfterClickSurvives(live: Bool, reactivate: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", live: live))
        try rig.notify(.click(rig.owner))
        try #require(doc.mark == 1..<4)
        try #require(doc.capabilities.contains(.explicitReplacement))
        let reads = (doc.selectedRangeReads, doc.textReads)
        rig.clearLog()
        doc.secure = true
        if reactivate {
            try rig.deactivate()
            try rig.activate(doc)
        }
        rig.converter.replyIfKeySent = scriptedReply("い", live: live)
        let answer = try rig.key(.character, character: "i")
        #expect(answer == .consumed)
        #expect(doc.text == "前きょうい後", "保護中の初打 \(rig.log)")
        #expect(doc.mark == 4..<5)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.requests.last?.context.text == .protected)
        #expect(doc.selectedRangeReads == reads.0)
        #expect(doc.textReads == reads.1)
    }

    @Test(arguments: [false, true], [false, true])
    func firstCharacterAfterHostCommitSurvivesResetFailure(live: Bool, resetSucceeds: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        try #require(doc.mark == 1..<3)
        doc.mark = nil
        doc.selection = 3..<3
        rig.clearLog()
        rig.converter.resetSucceeds = resetSucceeds
        rig.converter.replyIfKeySent = scriptedReply("い", live: live)
        let answer = try rig.key(.character, character: "i")
        let delegated = answer == .passThrough
        if resetSucceeds { #expect(!delegated) }
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .key || $0 == .delegate }.count == 1)
        #expect(!rig.log.contains(.submit))
        #expect(doc.text == (delegated ? "前日本i後" : "前日本い後"), "自己確定後の初打 \(rig.log)")
        #expect(doc.mark == (delegated ? nil : 3..<4))
        #expect(doc.selection == 4..<4)
    }
}

extension WriteBoundaryTests {
    enum MarkClick: CaseIterable { case none, beforeMutation, afterMutation }

    @Test(arguments: [false, true], MarkClick.allCases)
    func clickDuringOrdinaryMarkDoesNotRepeatTheReading(live: Bool, click: MarkClick) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        let interrupt: CoreRig.Hook = { driver in
            try #require(driver.log.last == .mark)
            try #require(doc.markedText == (click == .beforeMutation ? nil : "あ"))
            try driver.notify(.click(driver.owner))
        }
        switch click {
        case .none: break
        case .beforeMutation: rig.duringWrite = interrupt
        case .afterMutation: rig.afterWrite = interrupt
        }
        let first = try rig.press(.text("あ"))
        #expect(first == .consumed)
        try #require(doc.text == "前あ後" && doc.mark == 1..<2)
        let second = try rig.press(.text("い"), character: "i")
        #expect(second == .consumed)
        #expect(doc.text == "前あい後", "次打 \(rig.log)")
        #expect(doc.selection == 3..<3)
        #expect(doc.mark == (rig.log.contains(.reset) ? 2..<3 : 1..<3))
        #expect(doc.markedText == rig.session.reading)
        try rig.press(.enter)
        #expect(doc.text == "前あい後")
        #expect(doc.mark == nil)
        #expect(rig.session.commits == 1)
        #expect(rig.log.filter { $0 == .key }.count == 3)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 3)
    }

    @Test(arguments: [false, true], [false, true])
    func sameFieldWithoutSelectionKeepsTheReading(live: Bool, reactivate: Bool) throws {
        let doc = FakeDocument()
        doc.capabilities.remove(.selectedRange)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, shown("あ", "亜"))
        try #require(doc.mark == 1..<2)
        try #require(rig.display.page?.candidates.rows.first?.value == "亜")
        if reactivate { try rig.activate(doc) }
        #expect(rig.display.page?.candidates.rows.first?.value == "亜")
        #expect(rig.session.reading == "あ")
        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed)
        #expect(doc.text == "前あい後")
        #expect(doc.mark == 1..<3)
        #expect(doc.selection == 3..<3)
        try rig.press(.enter)
        #expect(doc.text == "前あい後")
        #expect(doc.mark == nil)
        #expect(doc.selectedRangeReads == 0)
        #expect(!rig.log.contains(.reset))
        #expect(rig.session.commits == 1)
        #expect(rig.log.filter { $0 == .key }.count == 3)
    }

    @Test(arguments: [false, true], [false, true])
    func submitDuringInitialObservationKeepsTheFirstKey(live: Bool, submit: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        if submit {
            doc.onMarkRead = {
                doc.onMarkRead = nil
                #expect(rig.log == [.observe])
                do { try rig.notify(.submit(rig.owner)) } catch { Issue.record(error) }
            }
        }
        let first = try rig.press(.text("あ"))
        #expect(first == .consumed)
        #expect(doc.markedText == "あ")
        #expect(rig.log.filter { $0 == .key || $0 == .submit || $0 == .delegate } == [.key])
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前あい後")
        #expect(doc.mark == 1..<3)
        #expect(doc.selection == 3..<3)
        try rig.press(.enter)
        #expect(doc.text == "前あい後")
        #expect(doc.mark == nil)
        #expect(rig.session.commits == 1)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 3)
    }

    @Test(arguments: [false, true], [false, true])
    func newInputRetiresAnOutstandingSettingsRefresh(live: Bool, switchField: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        try rig.press(.text("あ"))
        guard case .perform(.refreshSettings(let token, let caps)) = rig.step(.mode(rig.owner, .direct))
        else { throw CoreRig.Failure.unexpectedCommand }
        #expect(caps == first.capabilities)
        if switchField {
            let second = FakeDocument("別欄")
            second.capabilities = [.surroundingText]
            try rig.activate(second)
        }
        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed)
        let stale = InputSettings(mode: .hiragana, liveConversion: !live,
                                  correctionContext: false, yenAsBackslash: true)
        try rig.notify(.host(token, .settingsRefreshed(stale)))
        #expect(rig.core.mode == .hiragana)
        #expect(rig.core.settings.liveConversion == live)
        #expect(rig.core.capabilities == rig.document.capabilities)
        #expect(rig.document.markedText == (switchField ? "い" : "あい"))
        try rig.press(.enter)
        #expect(first.text == (switchField ? "前あ後" : "前あい後"))
        #expect(rig.document.text == (switchField ? "別い欄" : "前あい後"))
        #expect(rig.document.mark == nil)
        #expect(rig.session.commits == 1)
    }

    enum PreparationNotice: CaseIterable { case none, submit, click, failure }

    @Test(arguments: [false, true], PreparationNotice.allCases)
    func preparingANewFieldKeepsItsSettings(live: Bool, notice: PreparationNotice) throws {
        let rig = try CoreRig(live: !live, probe: true)
        let first = rig.document
        try rig.press(.text("あ"))
        rig.clearLog()
        let second = FakeDocument("別欄")
        second.capabilities.remove(.selectedRange)
        let fresh = InputSettings(mode: .hiragana, liveConversion: live,
                                  correctionContext: false, yenAsBackslash: true)
        rig.preparedSettings = notice == .failure ? nil : fresh
        rig.duringPrepare = { driver in
            try #require(driver.log == [.reset, .prepare])
            switch notice {
            case .none, .failure: break
            case .submit: try driver.notify(.submit(driver.owner))
            case .click: try driver.notify(.click(driver.owner))
            }
        }
        try rig.activate(second)
        #expect(rig.log == [.reset, .prepare])
        if notice == .failure {
            let early = try rig.press(.text("あ"))
            #expect(early == .passThrough)
            #expect(rig.log == [.reset, .prepare, .finish(.passThrough), .delegate])
            #expect(second.text == "別a欄")
            #expect(second.mark == nil)
            rig.preparedSettings = fresh
            try rig.activate(second)
            #expect(rig.log.filter { $0 == .prepare }.count == 2)
        }
        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed)
        let context = try #require(rig.requests.last?.context)
        #expect(context.settings.liveConversion == live)
        #expect(!context.settings.correctionContext)
        #expect(context.settings.yenAsBackslash)
        #expect(context.capabilities == second.capabilities)
        #expect(rig.log.filter { $0 == .key || $0 == .testKey || $0 == .submit } == [.key])
        let expected = notice == .failure ? "別aい欄" : "別い欄"
        #expect(second.text == expected)
        #expect(second.mark == (notice == .failure ? 2..<3 : 1..<2))
        try rig.press(.enter)
        #expect(second.text == expected)
        #expect(second.mark == nil)
        #expect(second.selectedRangeReads == 0)
        #expect(first.text == "前あ後")
        #expect(first.mark == 1..<2)
        #expect(rig.session.commits == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func firstProtectedKeyAfterClickStartsAFreshReading(live: Bool, resetSucceeds: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("きょう"))
        try rig.notify(.click(rig.owner))
        try #require(doc.mark == 1..<4)
        let reads = (doc.selectedRangeReads, doc.textReads)
        rig.clearLog()
        doc.secure = true
        rig.converter.resetSucceeds = resetSucceeds
        let first = try rig.press(.text("い"), character: "i")
        #expect(first == .consumed)
        #expect(rig.session.failedResets == (resetSucceeds ? 0 : 1))
        #expect(rig.log.filter { $0 == .key || $0 == .reset || $0 == .delegate } == [.reset, .key])
        #expect(rig.requests.last?.context.text == .protected)
        #expect(doc.text == "前きょうい後", "保護中の初打 \(rig.log)")
        #expect(doc.mark == 4..<5)
        rig.converter.resetSucceeds = true
        try rig.press(.text("う"), character: "u")
        #expect(doc.text == "前きょういう後")
        #expect(doc.mark == 4..<6)
        #expect(doc.selection == 6..<6)
        try rig.press(.enter)
        #expect(doc.text == "前きょういう後")
        #expect(doc.mark == nil)
        #expect(doc.selectedRangeReads == reads.0)
        #expect(doc.textReads == reads.1)
        #expect(rig.session.commits == 1)
        #expect(rig.session.lastCommit == nil)
    }
}

extension WriteBoundaryTests {
    enum AfterScheduling: CaseIterable { case switchField, endMark, refreshList }

    // One reply shows a page and asks for a correction later.
    private func showPageAndPoll(_ generation: UInt32, in rig: CoreRig, live: Bool) throws {
        if !live { try rig.press(.text("にほん")) }
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        let poll = Reply.Callback(action: .correction, generation: generation,
                                  reading: "にほん", delayMilliseconds: 10)
        try rig.key(live ? .character : .space,
                    scriptedReply("日本", candidates: page, callback: poll, live: live))
    }

    @Test(arguments: [false, true], AfterScheduling.allCases)
    func scheduledPageAndCorrectionExpireTogether(live: Bool, change: AfterScheduling) throws {
        let rig = try CoreRig(live: live)
        let original = rig.document
        try showPageAndPoll(1, in: rig, live: live)
        let old = try #require(rig.display.page)
        let poll = try #require(rig.timer.reservation)
        switch change {
        case .switchField:
            try rig.activate(FakeDocument("別欄"))
            try showPageAndPoll(2, in: rig, live: live)
        case .refreshList:
            try showPageAndPoll(2, in: rig, live: live)
        case .endMark:
            original.mark = nil
        }
        let current = rig.display.page
        let pending = rig.timer.reservation
        rig.clearLog()
        rig.clock = poll.due
        let row = CandidateAction(list: old.list, kind: .select, category: .conversion, id: 1, value: "二本")
        try rig.notify(.candidate(old.token, row))
        try rig.notify(.correctionDue(poll.notice))
        #expect(!rig.log.contains(.candidate))
        #expect(!rig.log.contains(.correct))
        #expect(!rig.log.contains(.submit))
        #expect(rig.writes.isEmpty)
        #expect(rig.session.commits == 0)
        #expect(original.text == "前日本後")
        if change == .endMark {
            #expect(rig.display.page == nil)
            #expect(rig.core.currentReservation == nil)
            #expect(original.mark == nil)
        } else {
            try #require(current != nil && pending != nil)
            #expect(current?.list != old.list)
            #expect(pending?.notice != poll.notice)
            #expect(rig.display.page?.list == current?.list)
            #expect(rig.core.currentReservation?.notice == pending?.notice)
            #expect(rig.document.markedText == "日本")
            #expect(rig.requests.isEmpty)
        }
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == (change == .switchField ? "別日本い欄" : "前日本い後"))
        #expect(rig.document.mark == (change == .endMark ? 3..<4 : 1..<4))
    }
}

extension WriteBoundaryTests {
    @Test(arguments: [false, true], [false, true])
    func visitingAProtectedFieldDoesNotReplayEitherReading(live: Bool, ended: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        try rig.press(.text("日本"))
        let second = FakeDocument("別欄")
        second.secure = true
        try rig.activate(second)
        rig.clearLog()
        try rig.press(.text("う"), character: "u")
        try rig.press(.enter)
        #expect(rig.requests.map(\.context.text) == [.protected, .protected])
        #expect(rig.session.lastCommit == nil)
        try #require(first.mark == 1..<3)
        if ended { first.mark = nil }
        rig.clearLog()
        try rig.activate(first)
        #expect(rig.writes.isEmpty)
        #expect(first.text == "前日本後")
        #expect(rig.session.reading.isEmpty)
        try rig.press(.text("い"), character: "i")
        #expect(first.text == "前日本い後")
        #expect(first.mark == 3..<4)
        #expect(first.selection == 4..<4)
        try rig.press(.enter)
        #expect(first.text == "前日本い後")
        #expect(first.mark == nil)
        #expect(second.text == "別う欄")
        #expect(second.mark == nil)
        #expect(second.selectedRangeReads == 0)
        #expect(second.textReads == 0)
        #expect(rig.session.commits == 2)
    }
}

extension WriteBoundaryTests {
    // ToolResultKeepsPrivacyAndNewUndoAcrossClientQueries: kNewUndo.
    @Test(arguments: [false, true], [false, true])
    func staleToolResultCannotReplaceTheNewFieldsUndo(live: Bool, switchesFields: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        let firstOwner = rig.owner
        let other = FakeDocument()
        let originalID: UInt64 = 41
        let freshID: UInt64 = 42
        let result = scriptedReply(commit: "補", consumed: nil, undoID: originalID)
        var queries = 0
        // Install the hook after Core has planned A's write. Change fields
        // inside HostAdapter's markedRange call, before it issues a permit.
        rig.beforeWrite = { driver in
            first.onMarkRead = {
                first.onMarkRead = nil
                queries += 1
                #expect(driver.writes.isEmpty)
                #expect(first.text == other.text && first.selection == other.selection && first.mark == other.mark)
                guard switchesFields else { return }
                do {
                    try driver.activate(other)
                    try driver.key(.character, scriptedReply("よみ", live: live))
                    try driver.key(.return, scriptedReply(commit: "補", undoID: freshID, live: live))
                    try #require(driver.core.phase.undoTarget?.id == freshID)
                } catch { Issue.record(error) }
            }
        }
        defer { first.onMarkRead = nil }
        try rig.notify(.toolResult(firstOwner, result))
        try #require(queries == 1)
        guard switchesFields else {
            try #require(rig.document === first)
            checkUninterruptedToolResult(in: rig, owner: firstOwner, id: originalID)
            #expect(other.text == "前後" && other.mark == nil && other.selection == 1..<1)
            return
        }
        try #require(rig.document === other && rig.owner.field != firstOwner.field)
        try #require(rig.core.active && rig.core.owner == rig.owner)
        #expect(rig.outcomes.last == .notAttempted)
        let actions: [CoreRig.Action] = [.reset, .key, .mark, .commit, .delegate]
        #expect(rig.log.filter { actions.contains($0) } == [.reset, .key, .mark, .key, .commit])
        #expect(rig.requests.map(\.token.owner) == Array(repeating: rig.owner, count: 3))
        #expect(rig.requests.allSatisfy { $0.context.settings.liveConversion == live })
        #expect(rig.writes.map(\.token.owner) == [rig.owner, rig.owner])
        #expect(first.text == "前後" && first.mark == nil && first.selection == 1..<1)
        try #require(other.text == "前補後" && other.mark == nil && other.selection == 2..<2)
        try #require(rig.core.phase.undoTarget?.id == freshID)

        try undoNewFieldCommit(in: rig, id: freshID, live: live)
        #expect(first.text == "前後" && first.mark == nil && first.selection == 1..<1)
    }

    private func checkUninterruptedToolResult(in rig: CoreRig, owner: Owner, id: UInt64) {
        #expect(rig.core.active && rig.core.owner == owner)
        #expect(rig.requests.isEmpty)
        #expect(rig.log.filter { $0 == .commit || $0 == .mark } == [.commit])
        #expect(rig.writes.map(\.token.owner) == [owner])
        #expect(rig.outcomes == [.confirmed])
        #expect(rig.document.text == "前補後" && rig.document.mark == nil && rig.document.selection == 2..<2)
        #expect(rig.core.phase.undoTarget?.id == id)
    }

    private func undoNewFieldCommit(in rig: CoreRig, id: UInt64, live: Bool) throws {
        rig.clearLog()
        let response = scriptedReply("よみ", deletion: .init(offset: -1, length: 1), live: live)
        try rig.notify(.reedit(rig.owner), reply: response, then: response)
        let order: [CoreRig.Action] = [.prepareUndo(id), .mark, .undo(id)]
        #expect(rig.log.filter { order.contains($0) } == order)
        #expect(rig.requests.map(\.token.owner) == [rig.owner, rig.owner])
        let range = try #require(DocumentRange(location: 1, length: 1))
        #expect(rig.writes.map(\.target) == [.selection(range)])
        #expect(rig.session.undos == 1)
        #expect(rig.document.text == "前よみ後")
        #expect(rig.document.mark == 1..<3)
        #expect(rig.document.selection == 3..<3)
    }
}
