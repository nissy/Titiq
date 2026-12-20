// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// Keys typed through the product's executor into a field reached as IMK
// reaches it: what it reads and writes there, also when the field's reports
// lag, its mark ended, or the write itself calls back.
@MainActor
struct ProofHostTests {
    // mozc_imk_input_controller.mm verifyContinuingComposition/applyEdit:
    // uninterrupted typing uses the host's implicit mark, not a substring.
    @Test(arguments: [false, true], [false, true])
    func delayedHostReportsDuringOrdinaryTyping(live: Bool, laggingRange: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        client.reportedDocument = "前日本過去の文後"
        if laggingRange { client.reportedMark = NSRange(location: 3, length: 1) }
        for text in ["き", "きょ", "きょう"] {
            let result = try field.key(text)
            #expect(result == .consumed)
            #expect(client.document == "前日本\(text)後")
            #expect(client.mark == NSRange(location: 3, length: text.utf16.count))
        }
        // The text before the first key, for the converter; never the mark.
        #expect(client.reads == [NSRange(location: 0, length: 3)])
        #expect(client.writes == 3)
        #expect(client.commits == 0)
        #expect(rig.log == [.key, .key, .key])
    }

    @Test(arguments: [false, true])
    func idleWithAnExistingHostMarkDoesNotEatKeystrokes(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        client.mark = NSRange(location: 1, length: 2)
        for text in ["あ", "あい"] {
            let result = try field.key(text)
            #expect(result == .consumed)
            #expect(client.document == "前\(text)後")
        }
        #expect(client.writes == 2)
        #expect(client.commits == 0)
        #expect(rig.log == [.key, .key])
    }

    // A suspended edit has an interrupted owner. finishInterruptedMark and
    // newTypingTarget both reject Office fields; handleEvent returns NO.
    @Test(arguments: [false, true], ["com.microsoft.Word", "com.microsoft.Excel", "com.microsoft.Powerpoint"])
    func officeReactivationReturnsAnUnresolvableKey(live: Bool, bundle: String) throws {
        let client = ProofClient()
        client.bundle = bundle
        let doc = FakeDocument()
        doc.capabilities = try #require(HostAdapter.capabilities(client))
        let rig = try CoreRig(doc, live: live)
        let field = ProofHost(rig, client)
        _ = try field.key("きょう")
        _ = try field.run(.deactivate(rig.owner))
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        _ = try field.run(.activate(rig.owner, live: rig.liveFields))
        // The application gets the key; the converter never sees it.
        let disposition = try field.run(.key(rig.owner, .character))
        #expect(disposition == .passThrough)
        #expect(client.document == "前日本きょう後")
        #expect(client.writes == 1)
        #expect(client.bundleReads == 2)
        #expect(client.selectionReads == 0)
        #expect(client.reads.isEmpty)
        #expect(rig.log == [.key, .reset])
    }

    // mozc_imk_input_controller_test.mm @ 1c4a350f6:
    // SameFieldEndedMarkDoesNotReplaceCurrentSelection (kTyping, no click)
    // and ReturningToAnEndedMarkCannotSubmitTheOldEdit (kType).
    @Test(arguments: [false, true], [false, true])
    func endedMarkUsesOnlyTheNewSelection(live: Bool, returning: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        client.document = "前後"
        client.selection = NSRange(location: 1, length: 0)
        let original = returning ? "きょう" : "この箸"
        _ = try field.key(original)
        if returning { _ = try field.run(.deactivate(rig.owner)) }
        client.mark = NSRange(location: returning ? NSNotFound : 4, length: 0)
        client.selection = NSRange(location: 4, length: 1)
        if returning {
            rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
            _ = try field.run(.activate(rig.owner, live: rig.liveFields))
        }
        let result = try field.key(returning ? "い" : "あ")
        #expect(result == .consumed)
        #expect(client.document == (returning ? "前きょうい" : "前この箸あ"))
        #expect(client.mark == NSRange(location: 4, length: 1))
        #expect(client.writes == 2)
        #expect(client.commits == 0)
        #expect(rig.log == [.key, .reset, .key])
    }

    // The nested call uses the actual SDK path, including a second
    // observation of the outer mark while setMarkedText is still on stack.
    @Test(arguments: [false, true])
    func firstKeyWithoutAReportedMarkAndNestedSecondKey(_ live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        client.mark = NSRange(location: NSNotFound, length: NSNotFound)
        let report = HostAdapter.mark(in: client)
        #expect(report == .unavailable)
        let first = try #require(DocumentRange(location: 3, length: 1))
        client.onWrite = { [unowned client, unowned field] in
            client.onWrite = nil
            do { #expect(try field.key("あい") == .consumed) } catch { Issue.record(error) }
        }
        #expect(try field.key("あ") == .consumed)
        #expect(field.writes == [.init(target: .mark(first), outcome: .confirmed),
                                 .init(target: .noMark, outcome: .targetChanged)])
        #expect(client.writes == 2)
        #expect(client.document == "前日本あい後")
        #expect(client.mark == NSRange(location: 3, length: 2))
        #expect(rig.core.phase.mark?.text == "あい")
    }

    // Integrated RepeatedActivationDuringReturnKeepsTheCommit.
    @Test(arguments: [false, true])
    func repeatedActivationDuringReturnKeepsTheCommit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        client.document = "前後"
        client.selection = NSRange(location: 1, length: 0)
        _ = try field.key("きょう")
        _ = try field.run(.deactivate(rig.owner))
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        _ = try field.run(.activate(rig.owner, live: rig.liveFields))
        rig.duringSend = { [unowned client] driver in
            client.onRead = { [unowned client] in
                client.onRead = nil
                let repeatOwner = Owner(controller: driver.owner.controller, field: driver.owner.field,
                                        activation: ActivationID(3))
                guard case .idle = driver.step(.activate(repeatOwner, live: driver.liveFields)) else {
                    Issue.record("A duplicate activation retired the pending Return")
                    return
                }
            }
        }
        let answer = try field.run(.key(rig.owner, .return), [scriptedReply(commit: "今日", undoID: 47)])
        #expect(answer == .consumed)
        #expect(client.onRead == nil)
        #expect(client.document == "前今日後")
        #expect(client.commits == 1)
        #expect(rig.log == [.key, .key])
    }
}
