// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Mac controller regressions from 1c4a350f6. The comparison is the text,
// mark, selection, requested operations and key answers, not Session learning.
@MainActor
struct WriteBoundaryTests: WriteFixture {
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
        var earlier: Owner?
        rig.duringPrepare = { driver in
            let interrupted = driver.owner
            earlier = interrupted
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
        if replace {
            let stale = try #require(earlier)
            let answer = try rig.drive(.key(stale, .character), reply: nil, then: nil)
            #expect(answer == .passThrough)
            try rig.notify(.submit(stale))
            #expect(rig.log.filter { $0 == .mark || $0 == .commit } == [.mark])
        }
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
        for (consumed, immediate) in [(false, false), (true, false), (true, true)] {
            let doc = FakeDocument()
            doc.secure = secure
            let rig = try CoreRig(doc, live: live)
            if consumed && !immediate { try rig.key(.character, scriptedReply("あ")) }
            rig.clearLog()
            let prior = doc.selectedRangeReads
            var reads = 0
            rig.duringSend = { driver in
                reads = driver.document.textReads
                driver.document.secure.toggle()
            }
            let output = immediate ? scriptedReply(commit: "あ") :
                (consumed ? scriptedReply("あい") : scriptedReply(consumed: false))
            let key = Event.Kind.key(rig.owner, consumed ? .character : .arrow)
            let answer = try rig.drive(key, reply: output, then: nil)
            #expect(answer == (consumed ? .consumed : .passThrough))
            #expect(rig.requests.count == 1)
            #expect((rig.requests.first?.context.text == .protected) == secure)
            #expect(doc.protectedReads == 0)
            if !secure { #expect(doc.textReads == reads) }
            if immediate {
                #expect(doc.text == "前あ後" && doc.mark == nil && doc.selection == 2..<2)
                #expect(rig.log.filter { $0 == .commit }.count == 1)
                continue
            }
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
