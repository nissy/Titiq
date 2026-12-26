// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqReplyFixture
@testable import TitiqInput

// Undo changes text that is already committed. Each case names the old
// controller test whose order and expected text it follows.
@MainActor
struct UndoSafetyTests: UndoFixture {
    // A nonempty selection is an explicit reconversion in this receiver. See
    // explicitSelectionNeverUndoesThePreviousCommit.
    @Test(arguments: [false, true], 0..<4)
    func undoRejectsInvalidSelectionBeforeRevertingLearning(live: Bool, row: Int) throws {
        let rig = try committed(live, suffix: "日本")
        let reports: [ObservedRange] = [try at(1), .absent, .unavailable, try at(4)]
        rig.document.reportedSelection = reports[row]
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本日本")
        try expectTypingAtEnd(rig, "日本日本")
    }

    // advanceContextRevision in the old controller: once the field was left
    // or submitted, equal text at an equal caret is no longer our last commit.
    enum Expiry: CaseIterable { case submit, deactivate, anotherField, repeatedActivation }

    @Test(arguments: [false, true], Expiry.allCases)
    func leavingOrSubmittingExpiresTheUndoTarget(live: Bool, expiry: Expiry) throws {
        let rig = try committed(live)
        let doc = rig.document
        switch expiry {
        case .submit: try rig.notify(.submit(rig.owner))
        case .deactivate:
            try rig.deactivate()
            try rig.activate(doc)
        case .anotherField:
            try rig.activate(FakeDocument("別", selection: 1..<1))
            try rig.activate(doc)
        case .repeatedActivation: try rig.activate(doc)
        }
        try #require(rig.document === doc && doc.selection == 2..<2)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true])
    func undoCannotReuseAnIdForAnIdenticalUntaggedCommit(live: Bool) throws {
        let rig = try committed(live)
        rig.document.selection = 0..<2
        try rig.key(.character, scriptedReply(commit: "日本", live: live))
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
    }

    @Test(arguments: [false, true], [false, true])
    func undoRequiresTheSameTextAtTheSamePosition(live: Bool, readable: Bool) throws {
        let rig = try committed(live)
        if readable { try rig.document.replace("東京", at: 0..<2) }
        rig.document.readable = readable
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, readable ? "東京" : "日本")
    }

    // Core already rejects unavailable proof. Exercise the exception
    // boundary once with the same commit proof used before preparing Undo.
    @Test func raisingCommitReadCannotAuthorizeUndo() throws {
        let client = TitiqRaisingTextClient()
        client.document = "日本"
        client.selection = NSRange(location: 2, length: 0)
        client.limit = 1
        let span = try #require(DocumentRange(location: 0, length: 2))
        let caret = try #require(DocumentRange(location: 2, length: 0))
        let host = HostAdapter(capabilities: .selectedRange, secureInput: { false })
        let result = host.check(.commit(range: span, text: "日本", selection: caret), in: client) { true }
        #expect(result == .unavailable)
        #expect(client.reads.first?.rangeValue == NSRange(location: 0, length: 2))
    }

    @Test(arguments: [false, true])
    func undoNeverReadsOrReusesSecureText(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        doc.secure = true
        let reads = doc.textReads
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
        // The word committed under protection is not restorable afterwards.
        doc.selection = 0..<2
        try rig.key(.character, scriptedReply(commit: "東京", undoID: 43, live: live))
        doc.secure = false
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)) && !rig.log.contains(.prepareUndo(43)))
        #expect(doc.textReads == reads)
        #expect(!rig.log.contains(.reset))
        #expect(doc.text == "東京" && doc.mark == nil)
    }

    @Test(arguments: [false, true])
    func undoDoesNotMatchAnotherClientWithTheSameTextAndCaret(live: Bool) throws {
        let rig = try committed(live)
        let first = rig.document
        // The old test asks from another client that was never activated.
        let reads = first.textReads
        let stranger = Owner(controller: rig.owner.controller, field: FieldID(99),
                             activation: rig.owner.activation)
        try rig.notify(.reedit(stranger))
        #expect(rig.log.isEmpty && first.textReads == reads)
        #expect(rig.core.phase.undoTarget?.id == 42)
        let other = FakeDocument("日本", selection: 2..<2)
        try rig.activate(other)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        #expect(other.textReads == 0)
        expectUntouched(rig, "日本")
        // Returning does not revive the old permission to undo either.
        try rig.activate(first)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
    }

    // Read 1 precedes PREPARE_UNDO, 2 follows its reply and 3 is the last
    // check before the preview is marked.
    @Test(arguments: [false, true], [1, 2, 3])
    func undoChecksTheCaretAndPrivacyAfterReadingText(live: Bool, read: Int) throws {
        for secure in [false, true] {
            let rig = try committed(live, suffix: "日本")
            let doc = rig.document
            let before = doc.textReads
            doc.onTextRead = { [unowned doc] in
                guard doc.textReads - before == read else { return }
                if secure { doc.secure = true } else { doc.selection = 4..<4 }
            }
            try rig.notify(.reedit(rig.owner), reply: read == 1 ? nil : preview())
            doc.onTextRead = nil
            #expect(doc.textReads - before == read)
            #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == (read == 1 ? 0 : 1))
            #expect(!rig.log.contains(.reset))
            expectUntouched(rig, "日本日本")
            doc.secure = false
            try expectTypingAtEnd(rig, "日本日本")
        }
    }

    @Test(arguments: [false, true])
    func undoStopsIfTheClientDeactivatesDuringTheRead(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        let reads = doc.textReads
        doc.onTextRead = {
            do { try rig.deactivate() } catch { Issue.record(error) }
        }
        try rig.notify(.reedit(rig.owner))
        doc.onTextRead = nil
        #expect(doc.textReads == reads + 1)
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
        try rig.activate(doc)
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true])
    func undoResponseCannotReplaceOrResetANewerCommit(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            // The same range, caret and deletion describe both commits.
            doc.selection = 0..<2
            try driver.key(.character, scriptedReply(commit: "東京", undoID: 43, live: live))
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        #expect(!rig.log.contains(.undo(42)) && !rig.log.contains(.reset) && !rig.log.contains(.mark))
        #expect(doc.text == "東京" && doc.mark == nil)
        #expect(rig.core.phase.mark == nil && rig.core.phase.undoTarget?.id == 43)
        // Only a new request for the latest commit may restore its reading.
        try rig.notify(.reedit(rig.owner), reply: preview(), then: preview())
        #expect(rig.log.filter { $0 == .undo(43) }.count == 1)
        #expect(doc.text == "よみ" && doc.mark == 0..<2)
    }

    @Test(arguments: [false, true])
    func undoResponseCannotReplaceOrResetANewerComposition(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            try driver.key(.character, scriptedReply("あ", live: live))
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        #expect(!rig.log.contains(.undo(42)) && !rig.log.contains(.reset))
        #expect(doc.text == "日本あ" && doc.mark == 2..<3)
        #expect(rig.core.phase.mark?.text == "あ")
        try rig.key(.return, scriptedReply(commit: "あ", live: live))
        #expect(doc.text == "日本あ" && doc.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func undoDiscardsTheResponseIfOnlyTheInputFieldChanged(live: Bool, deactivates: Bool) throws {
        let rig = try committed(live)
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            if deactivates { try driver.deactivate() } else { try driver.notify(.click(driver.owner)) }
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        expectUntouched(rig, "日本")
        if deactivates { try rig.activate(rig.document) }
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true], 0..<4)
    func undoChecksSelectionAgainWhenTheResponseArrives(live: Bool, row: Int) throws {
        let rig = try committed(live, suffix: "日本")
        let reports: [ObservedRange] = [.absent, .unavailable, try at(1), try at(4)]
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            driver.document.reportedSelection = reports[row]
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        expectUntouched(rig, "日本日本")
        try expectTypingAtEnd(rig, "日本日本")
    }

    @Test(arguments: [false, true])
    func undoChecksALongerReadingInASizeLimitedClient(live: Bool) throws {
        let rig = try committed(live, prefix: "前", suffix: "後")
        rig.document.readLimit = 2
        try rig.notify(.reedit(rig.owner), reply: preview("にほん"), then: preview("にほん"))
        #expect(rig.log.filter { $0 == .undo(42) }.count == 1)
        #expect(rig.document.text == "前にほん後" && rig.document.mark == 1..<4)
        try rig.key(.return, scriptedReply(commit: "ニホン", live: live))
        #expect(rig.document.text == "前ニホン後" && rig.document.mark == nil)
        try expectTypingAtEnd(rig, "前ニホン後")
    }
}
