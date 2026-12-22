// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// What lets a write or a commit go ahead: one permit for one write, and the
// place, text, length and selection it was planned for.
@MainActor
struct EditProofTests {
    @Test(arguments: [true, false])
    func aSinglePermitCoversOneSDKWriteEvenIfTheOwnerChanges(_ reenter: Bool) throws {
        let rig = try CoreRig()
        let client = ProofClient()
        var active = true
        client.onWrite = { if reenter { active = false } }
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else {
            Issue.record("The first key must observe the document")
            return
        }
        let observation = rig.host.observe(client) { active }
        guard case .perform(.send(let request)) = rig.step(.host(token, .observed(observation))),
              rig.core.beginRequest(request),
              case .perform(.write(let plan)) = rig.step(rig.accept(scriptedReply("あ"), for: request)) else {
            Issue.record("Expected one write after sending the first key")
            return
        }
        let outcome = rig.host.apply(plan, to: client, current: { active }, issue: { _ in rig.core.issuePermit(plan) })
        #expect(outcome == (reenter ? .targetChanged : .confirmed))
        #expect(client.writes == 1)
        #expect(client.document == "前日本あ後")
        switch rig.core.issuePermit(plan) {
        case .issued: Issue.record("The same write received a second permit")
        case .rejected: break
        }
    }

    @Test(arguments: [false, true])
    func immediateFirstCommitRequiresTheOriginalSelection(_ moved: Bool) throws {
        let rig = try CoreRig()
        let client = ProofClient()
        client.mark = NSRange(location: NSNotFound, length: NSNotFound)
        let reply = scriptedReply(commit: "　")
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .space)),
              case .perform(.send(let request)) = rig.step(.host(token, .observed(rig.host.observe(client) { true }))),
              rig.core.beginRequest(request),
              case .perform(.write(let plan)) = rig.step(rig.accept(reply, for: request)) else {
            Issue.record("Expected one insertion from the first Space")
            return
        }
        if moved { client.selection = NSRange(location: 1, length: 0) }
        let outcome = rig.host.apply(plan, to: client, current: { true }, issue: { _ in rig.core.issuePermit(plan) })
        #expect(outcome == (moved ? .notAttempted : .confirmed))
        #expect(client.writes == (moved ? 0 : 1))
        #expect(client.document == (moved ? "前日本後" : "前日本　後"))
    }

    @Test func prefixCommitChecksLengthAndCaretAfterTheRead() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        let prefix = try #require(DocumentRange(location: 1, length: 2))
        let caret = try #require(DocumentRange(location: 3, length: 0))
        func confirmed(_ length: Int) -> Bool {
            host.verifyCommit(client, range: prefix, text: "日本",
                              selection: caret, documentLength: length) { true } == .current
        }
        #expect(!confirmed(5))
        #expect(confirmed(4))
        client.onRead = { [weak client] in client?.selection = NSRange(location: 4, length: 0) }
        #expect(!confirmed(4))
    }

    @Test func movedSelectionRejectsTheRemainderBeforeAskingForPermission() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
        let token = Token(owner: owner, operation: OperationID(1), edit: nil)
        let caret = try #require(DocumentRange(location: 3, length: 0))
        let span = try #require(DocumentRange(location: 1, length: 2))
        let prefix = try #require(SelectedText(range: span, text: "日本"))
        let anchor = WriteAnchor(original: caret, documentLength: 4, commitCursorOffset: 0, prefix: prefix)
        let cursor = try #require(MarkedRange(cursor: 1, in: "い"))
        let plan = WritePlan(token: token, ordinal: WriteOrdinal(2), protection: .normal,
                             target: .selection(caret), action: .mark("い", selection: cursor), anchor: anchor)
        client.onRead = { [weak client] in client?.selection = NSRange(location: 3, length: 1) }
        var asked = false
        let result = host.apply(plan, to: client, current: { true }, issue: { _ in
            asked = true
            return .rejected
        })
        #expect(result == .notAttempted)
        #expect(!asked)
        #expect(client.writes == 0)
    }

    @Test func unavailableMarkIsNotEvidenceOfEndingAnEarlierEdit() throws {
        let client = ProofClient()
        let host = try client.preparedHost()
        client.mark = NSRange(location: NSNotFound, length: NSNotFound)
        let span = try #require(DocumentRange(location: 1, length: 2))
        let caret = try #require(DocumentRange(location: 3, length: 0))
        let prefix = try #require(SelectedText(range: span, text: "日本"))
        let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
        let edit = EditVersion(edit: EditID(1), revision: RevisionID(1))
        let token = Token(owner: owner, operation: OperationID(2), edit: edit)
        let cursor = try #require(MarkedRange(cursor: 1, in: "い"))
        for target: WriteTarget in [.mark(span), .selection(caret)] {
            let anchored = target == .mark(span)
            let anchor = WriteAnchor(original: anchored ? span : caret, documentLength: 4, commitCursorOffset: 0,
                                     priorText: anchored ? "日本" : nil,
                                     priorSelection: caret, prefix: anchored ? nil : prefix)
            let plan = WritePlan(token: token, ordinal: WriteOrdinal(2), protection: .normal,
                                 target: target, action: .mark("い", selection: cursor), anchor: anchor)
            let outcome = host.apply(plan, to: client, current: { true }, issue: { _ in
                Issue.record("Missing mark did not prove the old edit ended")
                return .rejected
            })
            // Neither is written. Only the rest of a commit may try again.
            #expect(outcome == (anchored ? .notAttempted : .unproven))
        }
        #expect(client.writes == 0)
    }
}
