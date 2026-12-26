// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqReplyFixture
@testable import TitiqInput

// The old controller gives up a reconversion, an undo and a pair of Kana
// presses once the context it began with has changed. A submit, a repeated
// activation and a key for the application all change it, and so does any input
// that can move the caret away from Titiq's commit, such as a click
// (KeysThatGoToTheApplicationChangeTheRevision). The converter drops the words
// before the caret when the revision changes and the application gives no text;
// the commit itself keeps it.
@MainActor
struct ContextChangeTests: UndoFixture {
    enum Between: CaseIterable {
        case nothing, partialCommit
        case unmapped, unused, unanswered, directCharacter, directYen, click, submit, repeatedActivation, departure
        case toolResult
    }

    private func perform(_ between: Between, _ rig: CoreRig) throws {
        let doc = rig.document
        switch between {
        case .nothing, .partialCommit: break
        case .directYen, .directCharacter: try performDirect(between, rig)
        case .unmapped: try rig.key(.unmapped)
        case .unused: try rig.key(.delete, scriptedReply(consumed: false))
        case .unanswered: try rig.key(.delete, scriptedReply(consumed: nil, sent: false, error: nil))
        case .repeatedActivation: try rig.activate(doc)
        case .departure:
            try rig.deactivate()
            try rig.activate(doc)
        case .click: try rig.notify(.click(rig.owner))
        case .submit: try rig.notify(.submit(rig.owner))
        case .toolResult:
            // A tool's text reaches the application without the converter (#328).
            try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "着", consumed: nil)))
            #expect(doc.text == "服を着")
        }
    }

    // A key in direct input: Titiq writes the yen sign, the application the rest.
    private func performDirect(_ between: Between, _ rig: CoreRig) throws {
        rig.core.mode = .direct
        if between == .directYen {
            try rig.key(.backslash)
            try #require(rig.document.text == "服を\\")
        } else {
            let answer = try rig.key(.character)
            #expect(answer == .passThrough)
        }
        rig.core.mode = .hiragana
    }

    @Test(arguments: [false, true])
    func delegatedDeletesAnnounceTheRevisionOfTheNextKey(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.preparedSettings = InputSettings(mode: .hiragana, liveConversion: live,
                                             correctionContext: false, yenAsBackslash: true)
        try rig.activate(FakeDocument("日本語", selection: 3..<3))
        for _ in 0..<2 {
            let before = rig.core.revision
            let answer = try rig.key(.delete, scriptedReply(consumed: false))
            #expect(answer == .passThrough)
            let sent = try #require(rig.requests.last)
            #expect(sent.revision == before)
            #expect(sent.revisionAfterDelegation(deleting: true) == rig.core.revision)
            #expect(before != rig.core.revision)
        }
        let announced = try #require(rig.requests.last?.revisionAfterDelegation(deleting: true))
        try rig.key(.character, scriptedReply("あ", live: live))
        let next = try #require(rig.requests.last)
        #expect(next.revision == announced)
        #expect(next.revisionAfterDelegation(deleting: false) == nil)
    }

    @Test(arguments: [false, true], Between.allCases)
    func onlyInputOutsideTitiqSeparatesTheNextWord(live: Bool, between: Between) throws {
        let rig = try CoreRig(live: live)
        rig.preparedSettings = InputSettings(mode: .hiragana, liveConversion: live,
                                             correctionContext: false, yenAsBackslash: true)
        try rig.activate(FakeDocument("", selection: 0..<0))
        func revision() throws -> UInt32 { try #require(rig.requests.last).revision }
        try rig.key(.character, scriptedReply("ふくを", live: live))
        let first = try revision()
        switch between {
        case .partialCommit:
            try rig.key(.character, scriptedReply("を", commit: "服", live: live))
            try rig.key(.return, scriptedReply(commit: "を", undoID: 42, live: live))
        default: try rig.key(.return, scriptedReply(commit: "服を", undoID: 42, live: live))
        }
        try #require(rig.document.text == "服を" && rig.document.mark == nil)
        #expect(rig.core.revision == first)
        try perform(between, rig)
        try rig.key(.character, scriptedReply("きる", live: live))
        let separated = between != .nothing && between != .partialCommit
        let last = try #require(rig.requests.last)
        guard case .key = last.kind else { Issue.record("The next word sent no key."); return }
        #expect((last.revision != first) == separated)
    }

    enum Notice: CaseIterable { case submit, activation, shortcut }
    enum ReconversionStep: CaseIterable { case selection, request, response, check, write }

    private func notify(_ notice: Notice, _ rig: CoreRig) throws {
        switch notice {
        case .submit: try rig.notify(.submit(rig.owner))
        case .activation: try rig.notify(.activate(rig.owner, live: rig.liveFields))
        case .shortcut:
            let answer = try rig.key(.unmapped)
            #expect(answer == .passThrough)
        }
    }

    struct Path: CustomStringConvertible {
        let live: Bool, kana: Bool, notice: Notice
        var description: String { "live=\(live) kana=\(kana) \(notice)" }
        static let all = [false, true].flatMap { live in
            [false, true].flatMap { kana in Notice.allCases.map { Path(live: live, kana: kana, notice: $0) } }
        }
    }

    @Test(arguments: Path.all, ReconversionStep.allCases)
    func reconversionStopsWhenItsContextChanges(path: Path, step: ReconversionStep) throws {
        let live = path.live
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        let doc = rig.document
        if path.kana { try rig.key(.kana) }
        rig.clearLog()
        var notices = 0
        let interrupt: CoreRig.Hook = { driver in
            notices += 1
            try self.notify(path.notice, driver)
        }
        switch step {
        case .selection: rig.duringSelectionRead = interrupt
        case .request: rig.beforeSend = interrupt
        case .response: rig.duringSend = interrupt
        case .check:
            // The receiver also reads before sending; the check follows the reply.
            rig.duringSend = { _ in
                doc.onTextRead = {
                    doc.onTextRead = nil
                    do { try interrupt(rig) } catch { Issue.record(error) }
                }
            }
        case .write: rig.beforeWrite = interrupt
        }
        let sent = step != .selection && step != .request
        let reply = sent ? scriptedReply("よみ", live: live) : nil
        if path.kana {
            let answer = try rig.key(.kana, reply)
            #expect(answer == .consumed)
        } else {
            try rig.notify(.reedit(rig.owner), reply: reply)
        }
        doc.onTextRead = nil
        #expect(notices == 1)
        #expect(rig.log.filter { $0 == .reconvert || $0 == .reset } == (sent ? [.reconvert, .reset] : []))
        #expect(rig.writes.isEmpty)
        #expect(doc.text == "前読み後" && doc.mark == nil && doc.selection == 1..<3)
        #expect(rig.core.phase.mark == nil)
        // The interrupted pair is over: the next press is a first press.
        rig.clearLog()
        try rig.key(.kana)
        #expect(!rig.log.contains(.readSelection))
        try rig.key(.kana, scriptedReply("よみ", live: live))
        #expect(rig.log.filter { $0 == .reconvert }.count == 1)
        #expect(doc.text == "前よみ後" && doc.mark == 1..<3)
    }

    // A submit finishes a composition, so only the activation keeps one.
    enum Pair: CaseIterable { case selectionThenSubmit, selectionThenActivation, compositionThenActivation }

    @Test(arguments: [false, true], Pair.allCases)
    func contextChangeEndsAPairOfKanaPresses(live: Bool, pair: Pair) throws {
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        let composing = pair == .compositionThenActivation
        if composing { try rig.key(.character, scriptedReply("よみ", live: live)) }
        try rig.key(.kana)
        try notify(pair == .selectionThenSubmit ? .submit : .activation, rig)
        try rig.key(.kana)
        #expect(!rig.log.contains(.readSelection) && !rig.log.contains(.toggle))
        try rig.key(.kana, scriptedReply(composing ? "ヨミ" : "よみ", live: live))
        #expect(rig.log.filter { $0 == .toggle || $0 == .reconvert } == [composing ? .toggle : .reconvert])
        #expect(rig.document.text == (composing ? "前ヨミ後" : "前よみ後"))
    }

    @Test(arguments: [false, true], Notice.allCases)
    func interruptedKanaUndoCannotStartTheNextPair(live: Bool, notice: Notice) throws {
        let rig = try committed(live)
        try rig.key(.kana)
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            try self.notify(notice, driver)
        }
        try rig.key(.kana, preview())
        expectUntouched(rig, "日本")
        rig.clearLog()
        try rig.key(.kana)
        #expect(!rig.log.contains(.readSelection))
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    // Only a declined restoration can start a retry: the reset that drops its
    // answer is our own, not a change of context by the application.
    @Test(arguments: [false, true])
    func declinedReconversionStillStartsTheNextPair(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        try rig.key(.kana)
        rig.duringSend = { driver in driver.document.selection = 3..<4 }
        try rig.key(.kana, scriptedReply("よみ", live: live))
        #expect(rig.log.filter { $0 == .reconvert || $0 == .reset } == [.reconvert, .reset])
        #expect(rig.document.text == "前読み後" && rig.document.mark == nil && rig.writes.isEmpty)
        rig.clearLog()
        try rig.key(.kana, scriptedReply("あと", live: live))
        #expect(rig.log.filter { $0 == .reconvert } == [.reconvert])
        #expect(rig.document.text == "前読みあと" && rig.document.mark == 3..<5)
    }

    // Eisu has no text to restore, so its pair outlives the context.
    @Test(arguments: [false, true])
    func contextChangeKeepsAPairOfEisuPresses(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("あ", live: live))
        try rig.key(.eisu)
        try notify(.activation, rig)
        rig.clearLog()
        try rig.key(.eisu, scriptedReply(commit: "a", live: live))
        #expect(rig.requests.contains { if case .commitRaw = $0.kind { true } else { false } })
        #expect(rig.document.text == "前a後" && rig.document.mark == nil)
    }

    // The same key first settles a mark left by an earlier edit. That is
    // part of this operation, not a change of context by the application.
    @Test(arguments: [false, true])
    func reconversionStartsAfterTheInterruptedMarkEnded(live: Bool) throws {
        let doc = FakeDocument("前後日本", selection: 1..<1)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("あ", live: live))
        try rig.activate(FakeDocument("別", selection: 1..<1))
        try rig.activate(doc)
        try #require(rig.core.phase.mark != nil)
        doc.mark = nil
        doc.selection = 3..<5
        rig.clearLog()
        let command = try #require(Reply(TitiqImmediateReply(true)).callback)
        try rig.key(.other, scriptedReply(callback: command, live: live), then: scriptedReply("にほん", live: live))
        #expect(rig.log.filter { $0 == .reconvert } == [.reconvert])
        #expect(doc.text == "前あ後にほん" && doc.mark == 3..<6)
    }

    // checkingMark_ in the old controller: an activation that only answers our
    // own question about the mark is not a change of context.
    @Test(arguments: [false, true])
    func activationWhileCheckingTheMarkKeepsTheUndo(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("にほん", live: live))
        let revision = rig.core.revision
        rig.beforeWrite = { driver in try self.notify(.activation, driver) }
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 42, live: live))
        #expect(rig.document.text == "前日本後" && rig.document.mark == nil)
        #expect(rig.core.revision == revision)
        #expect(rig.core.phase.undoTarget?.id == 42)
    }

    @Test(arguments: [false, true])
    func activationWhileObservingTheMarkKeepsThePairOfKana(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("よみ", live: live))
        try rig.key(.kana)
        var revision = rig.core.revision
        let interrupt: CoreRig.Hook = { driver in
            revision = driver.core.revision
            try self.notify(.activation, driver)
        }
        rig.duringObservation = interrupt
        try rig.key(.kana, scriptedReply("ヨミ", live: live))
        #expect(rig.duringObservation == nil && rig.core.revision == revision)
        #expect(rig.log.contains(.toggle) && rig.document.text == "前ヨミ後")
        // The same holds while the mark is checked on return to the field.
        try rig.notify(.deactivate(rig.owner))
        rig.duringObservation = interrupt
        try rig.activate(rig.document)
        #expect(rig.duringObservation == nil && rig.core.revision == revision)
        #expect(rig.core.phase.mark != nil && rig.document.text == "前ヨミ後")
    }
}

extension ContextChangeTests {
    // #226, 7967. An unanswered caret does not tell us whether the
    // application moved it. Only a key passed to the application can do so.
    @Test(arguments: [false, true])
    func arrowWithUnknownCaretSeparatesOnlyDelegatedInput(live: Bool) throws {
        for (sent, used) in [(true, true), (true, false), (false, false)] {
            let rig = try CoreRig(live: live)
            rig.document.reportedSelection = .unavailable
            let before = rig.core.revision
            let reply = scriptedReply(consumed: used, sent: sent, error: sent ? .success : nil)
            let answer = try rig.drive(.key(rig.owner, .arrow), reply: reply, then: nil)
            #expect(rig.requests.last?.revision == before)
            #expect(answer == (used ? .consumed : .passThrough))
            #expect((rig.core.revision != before) == !used)
            #expect(rig.writes.isEmpty)
        }
    }

    // The text is committed once, but after either of these it is no longer
    // known to be right before the caret.
    @Test(arguments: [false, true], [Notice.activation, .shortcut])
    func contextChangeDuringACommitLeavesNothingToUndo(live: Bool, notice: Notice) throws {
        let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
        try rig.key(.character, scriptedReply("にほん", live: live))
        let revision = rig.core.revision
        rig.duringWrite = { driver in try self.notify(notice, driver) }
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 42, live: live))
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.core.revision != revision)
        #expect(rig.core.phase.undoTarget == nil)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }
}

extension ContextChangeTests {
    @Test(arguments: [false, true])
    func aClickKeepsTheTextAndItsStyling(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("あ", live: live))
        let before = try #require(rig.core.phase.mark)
        rig.clearLog()
        try rig.notify(.click(rig.owner))
        let after = try #require(rig.core.phase.mark)
        #expect(rig.requests.isEmpty && rig.writes.isEmpty)
        #expect(rig.document.text == "前あ後" && rig.document.mark == 1..<2)
        #expect(after.text == before.text && after.styling.highlights == before.styling.highlights)
        #expect(after.styling.unspecifiedSelection == before.styling.unspecifiedSelection)
    }
}
