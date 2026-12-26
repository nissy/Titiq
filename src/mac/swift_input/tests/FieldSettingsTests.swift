// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// The settings and capabilities a field is prepared with, and that they are
// the current field's when the mode or the field changes.
@MainActor
struct FieldSettingsTests {
    @Test(arguments: [false, true], [false, true])
    func modeNoticeKeepsThePreparedFieldAndItsEdit(live: Bool, failure: Bool) throws {
        let rig = try CoreRig(live: live)
        let client = ProofClient()
        let field = ProofHost(rig, client)
        client.bundle = "com.microsoft.Word"
        client.document = "前後"
        client.selection = NSRange(location: 1, length: 0)
        try rig.deactivate()
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        _ = try field.run(.activate(rig.owner, live: rig.liveFields))
        let initial = rig.core.capabilities
        try #require(!initial.contains(.selectedRange))
        try #require(initial.contains(.suppressSuggestion))
        _ = try field.key("あ")
        let edit = try #require(rig.core.phase.mark?.version)
        let supportReads = client.supportReads
        client.bundle = "test.field"
        rig.preparedSettings = failure ? nil : InputSettings(
            mode: .hiragana, liveConversion: !live, correctionContext: false, yenAsBackslash: true)
        field.failsModes = failure
        _ = try field.run(.mode(rig.owner, failure ? .halfASCII : .hiragana))
        #expect(client.bundleReads == 1)
        #expect(client.windowReads == 1)
        #expect(client.supportReads == supportReads)
        #expect(rig.core.capabilities == initial)
        #expect(rig.core.settings.liveConversion == (failure ? live : !live))
        #expect(rig.core.settings.yenAsBackslash == !failure)
        #expect(rig.core.mode == (failure ? .halfASCII : .hiragana))
        #expect(rig.core.phase.mark?.version == edit)
        field.failsModes = false
        let answer = try field.key("あい")
        #expect(answer == .consumed)
        #expect(client.document == "前あい後")
        #expect(client.mark == NSRange(location: 1, length: 2))
        #expect(client.selectionReads == 0)
        #expect(client.reads.isEmpty)
        #expect(client.commits == 0)
    }

    @Test(arguments: [false, true])
    func bundleLookupExceptionLeavesTheFieldUnprepared(_ live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.deactivate()
        rig.activation += 1
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field,
                          activation: ActivationID(rig.activation))
        guard case .perform(.prepare(let token)) = rig.step(.activate(rig.owner, live: rig.liveFields)) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        // Missing bundleIdentifier raises an ObjC exception inside TitiqFieldBundle.
        let failure = HostAdapter.prepare(NSObject(), token: token, current: { rig.core.isCurrent(token) },
                                          suppressSuggestion: { false }, configure: { _ in
            Issue.record("An unidentified field was treated as a restricted one")
            return .unread
        })
        guard case .completed(_, .prepared(false, _, _)) = failure, case .idle = rig.step(failure) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        try rig.notify(.mode(rig.owner, .hiragana))
        #expect(rig.core.capabilities.isEmpty)
        let answer = try rig.key(.character, character: "i")
        #expect(answer == .passThrough)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前i後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selectedRangeReads == 0 && rig.document.textReads == 0)

        // The host inserted the delegated i. Prepare this very field again.
        let doc = rig.document
        try rig.activate(doc)
        try rig.key(.character, scriptedReply("日本", live: live))
        try #require(doc.mark == 2..<4)
        rig.afterWrite = { _ in doc.selection = 5..<5 }
        try rig.key(.character, scriptedReply("い", commit: "日本", live: live, replayKeyAfterCommit: true))
        #expect(doc.text == "前i日本後" && doc.selection == 5..<5 && doc.mark == nil)
        #expect(rig.log.filter { $0 == .mark || $0 == .commit } == [.mark, .commit])
    }

    // Only a converter that did not answer leaves the field usable: one that
    // was not bound is not prepared at all (#478).
    @Test func anUnboundFieldIsNotPrepared() throws {
        let rig = try CoreRig()
        let token = Token(owner: rig.owner, operation: OperationID(1), edit: nil)
        for refused in [false, true] {
            let outcome = HostAdapter.prepare(rig.client(rig.document), token: token, current: { true },
                                              suppressSuggestion: { false },
                                              configure: { _ in refused ? .refused : .unread })
            guard case .completed(_, .prepared(let succeeded, _, let settings)) = outcome
            else { Issue.record("\(outcome)"); return }
            #expect(succeeded == !refused && (settings?.isUnread ?? false) == !refused)
        }
    }

    @Test func onlyTheDictionaryToolsSuppressLiveConversion() {
        for other in ["", "example.Tool.ConfigDialog", "com.apple.TextEdit",
                      "org.mozc.inputmethod.Japanese.Tool.DictionaryTool"] {
            #expect(!EditProof.capabilities(bundle: other, prefix: "example").contains(.suppressLiveConversion))
        }
        for tool in dictionaryTools {
            let name = "example.Tool." + tool
            #expect(EditProof.capabilities(bundle: name, prefix: "example").contains(.suppressLiveConversion))
            for other in [name + ".Other", "other." + name, "exampleX.Tool." + tool] {
                #expect(!EditProof.capabilities(bundle: other, prefix: "example").contains(.suppressLiveConversion))
            }
        }
    }

    @Test(arguments: [false, true])
    func settingsRefreshCarriesTheCurrentFieldCapabilitiesToTheNextKey(dictionaryActive: Bool) throws {
        let dictionary = FakeDocument()
        dictionary.capabilities = EditProof.capabilities(bundle: "example.Tool.DictionaryTool", prefix: "example")
        let ordinary = FakeDocument()
        ordinary.capabilities = EditProof.capabilities(bundle: "example.Tool.DictionaryTool.Other", prefix: "example")
        let previous = dictionaryActive ? ordinary : dictionary
        let current = dictionaryActive ? dictionary : ordinary
        let rig = try CoreRig(previous)
        let previousOwner = rig.owner
        try #require(rig.core.capabilities.contains(.suppressLiveConversion) == !dictionaryActive)
        try rig.activate(current)
        rig.clearLog()
        try #require(!rig.core.settings.correctionContext)

        guard case .perform(.refreshSettings(let token, let caps)) = rig.step(.mode(rig.owner, .hiragana))
        else { throw CoreRig.Failure.unexpectedCommand }
        #expect(token.owner == rig.owner && token.owner.field != previousOwner.field)
        #expect(caps == current.capabilities)
        #expect(caps.contains(.suppressLiveConversion) == dictionaryActive)

        try rig.notify(.host(token, .settingsRefreshed(correctionSettings(live: false))))
        try checkFirstKey(in: rig, live: false)
        #expect(previous.text == "前後" && current.text == "前あ後")
    }

    @Test(arguments: dictionaryTools)
    func returningFromDictionaryUsesOrdinarySettingsBeforeAnyModeNotification(tool: String) throws {
        let ordinary = FakeDocument()
        ordinary.capabilities = EditProof.capabilities(bundle: "example.Tool." + tool + ".Other", prefix: "example")
        let dictionary = FakeDocument()
        dictionary.capabilities = EditProof.capabilities(bundle: "example.Tool." + tool, prefix: "example")
        let rig = try CoreRig(ordinary, live: true, probe: true)
        let original = rig.owner
        rig.preparedSettings = correctionSettings(live: false)
        try rig.activate(dictionary)
        try #require(rig.owner.field != original.field && rig.core.capabilities.contains(.suppressLiveConversion))
        rig.clearLog()
        try checkFirstKey(in: rig, live: false)
        #expect(ordinary.text == "前後")

        rig.preparedSettings = correctionSettings(live: true)
        try rig.activate(ordinary)
        try #require(rig.owner.field == original.field && rig.owner != original)
        try #require(!rig.core.capabilities.contains(.suppressLiveConversion))
        rig.clearLog()
        try checkFirstKey(in: rig, live: true)
        for live in [true, false, true] {
            rig.clearLog()
            rig.preparedSettings = correctionSettings(live: live)
            try rig.notify(.mode(rig.owner, .hiragana))
            #expect(rig.log.filter { $0 == .refreshSettings }.count == 1)
            try checkFirstKey(in: rig, live: live)
        }
        #expect(ordinary.text == "前ああああ後" && dictionary.text == "前あ後")
    }

    private func correctionSettings(live: Bool) -> InputSettings {
        InputSettings(mode: .hiragana, liveConversion: live, correctionContext: true, yenAsBackslash: false)
    }

    private func checkFirstKey(in rig: CoreRig, live: Bool) throws {
        let current = rig.document
        let start = current.selection.lowerBound
        let expected = "前" + String(repeating: "あ", count: start) + "後"
        let owner = rig.owner
        try #require(rig.requests.isEmpty && current.mark == nil)
        let answer = try rig.press(.text("あ"))
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .testKey || $0 == .key } == [.testKey, .key])
        #expect(rig.requests.count == 2)
        #expect(rig.requests.allSatisfy {
            $0.token.owner == owner && $0.context.capabilities == current.capabilities &&
                $0.context.settings.correctionContext && $0.context.settings.liveConversion == live
        })
        try #require(current.mark == start..<(start + 1) && current.markedText == "あ")
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(current.text == expected && current.mark == nil && current.selection == (start + 1)..<(start + 1))
    }
}

private let dictionaryTools = ["DictionaryCostInspector", "DictionaryTool", "WordRegisterDialog"]
