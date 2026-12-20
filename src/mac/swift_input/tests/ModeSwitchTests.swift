// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Requests that change the input mode: their order, their replies and what
// becomes of the mark.
@MainActor
struct ModeSwitchTests {
    @Test(arguments: [false, true], [false, true])
    func resetReportsTheSessionModeAfterAModeRequest(live: Bool, succeeds: Bool) throws {
        let rig = try CoreRig(mode: .fullKatakana, live: live)
        let failure = scriptedReply(mode: nil, consumed: nil, sent: false, error: .failure)
        if !succeeds { rig.converter.nextModeReply = failure }
        try rig.notify(.mode(rig.owner, .hiragana))
        let expected: InputMode = succeeds ? .hiragana : .fullKatakana
        #expect(rig.session.mode == expected)
        #expect(rig.session.resetReply(succeeds: true).mode == expected)
        try rig.activate(FakeDocument("別欄"))
        #expect(rig.session.mode == expected)
        #expect(rig.session.reading.isEmpty)
    }

    enum OffReply: CaseIterable { case result, cancel, missing }

    @Test(arguments: [false, true], OffReply.allCases)
    func switchingToDirectResolvesTheMarkOnce(live: Bool, reply: OffReply) throws {
        let rig = try CoreRig(live: live)
        let mark = reply == .result ? "abcdef" : "日本"
        let page = samplePage(.conversion, [mark], focus: 0)
        try rig.key(.character, scriptedReply(mark, candidates: page, live: live))
        try #require(rig.document.markedText == mark)
        try #require(rig.display.page != nil)
        rig.clearLog()
        let expected: String
        switch reply {
        case .result: expected = "foo"
        case .cancel: expected = ""
        case .missing: expected = mark
        }
        rig.converter.nextModeReply = scriptedReply(commit: reply == .result ? expected : nil, mode: nil,
                                          consumed: nil, sent: reply != .missing, error: nil)
        try rig.notify(.mode(rig.owner, .direct))
        try requireTurnOff(rig, followedByReset: reply == .missing)
        #expect(rig.writes.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == (reply == .cancel ? 0 : 1))
        #expect(rig.core.phase.mark == nil)
        #expect(rig.display.page == nil)
        #expect(rig.document.mark == nil)
        #expect(rig.document.text == "前" + expected + "後")
        let end = 1 + expected.utf16.count
        #expect(rig.document.selection == end..<end)
    }

    @Test(arguments: [false, true], [false, true])
    func onlyLeavingDirectTurnsOnBeforeChangingMode(live: Bool, emptyReply: Bool) throws {
        let rig = try CoreRig(mode: .direct, live: live)
        let empty = Reply(sent: true, sessionID: nil, error: nil, consumed: nil, privateInput: nil,
                          mode: nil, status: nil, result: nil, preedit: nil, deletion: nil,
                          candidates: nil, callback: nil,
                          live: .init(conversion: nil, pending: nil, reading: nil,
                                      correctionPending: nil, precedingTextRequestLength: nil),
                          replayKeyAfterCommit: nil)
        if emptyReply {
            rig.converter.nextModeReply = empty
            rig.duringSend = { $0.converter.nextModeReply = empty }
        }
        try rig.notify(.mode(rig.owner, .hiragana))
        try requireHiraganaFromDirect(rig)
        rig.clearLog()
        if emptyReply { rig.converter.nextModeReply = empty }
        try rig.notify(.mode(rig.owner, .halfKatakana))
        #expect(rig.core.mode == .halfKatakana)
        try #require(rig.requests.count == 1)
        guard case .mode(.halfKatakana) = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        rig.clearLog()
        try rig.notify(.mode(rig.owner, .halfKatakana))
        #expect(rig.core.mode == .halfKatakana)
        #expect(rig.requests.isEmpty)
    }

    @Test(arguments: [false, true], ["test.field", "com.microsoft.Word"])
    func modeSelectionRespectsTheApplication(live: Bool, bundle: String) throws {
        let doc = FakeDocument()
        doc.capabilities = EditProof.capabilities(bundle: bundle, prefix: "test")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.eisu)
        try requireTurnOff(rig)
        #expect(rig.display.modes == (bundle == "com.microsoft.Word" ? [] : [.direct]))
        rig.clearLog()
        try rig.key(.kana)
        try requireHiraganaFromDirect(rig)
        #expect(rig.display.modes == (bundle == "com.microsoft.Word" ? [] : [.hiragana]))
    }

    @Test(arguments: [false, true], [false, true])
    func directEditingThenKanaKeepsEachKeyOnce(live: Bool, offSent: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.converter.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: offSent, error: nil)
        try rig.key(.eisu)
        try requireTurnOff(rig)
        rig.clearLog()
        try rig.key(.character)
        #expect(rig.document.text == "前a後")
        try rig.key(.space)
        #expect(rig.document.text == "前a 後")
        try rig.key(.delete)
        #expect(rig.document.text == "前a後")
        #expect(rig.log.filter { $0 == .delegate }.count == 3)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        try rig.key(.kana)
        try requireHiraganaFromDirect(rig)
        try rig.press(.text("あ"))
        #expect(rig.requests.last?.context.settings.mode == .hiragana)
        #expect(rig.document.mark == 2..<3)
        #expect(rig.document.markedText == "あ")
        try rig.press(.enter)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.document.text == "前aあ後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
    }

    @Test(arguments: [false, true], [false, true])
    func halfASCIIWithoutComebackDelegatesAfterReturn(live: Bool, offSent: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("あ"))
        try rig.key(.eisu)
        #expect(rig.core.mode == .halfASCII)
        try rig.press(.text("a"))
        #expect(rig.requests.last?.context.settings.mode == .halfASCII)
        #expect(rig.document.markedText == "あa")
        #expect(!rig.log.contains(.commit))
        rig.converter.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: offSent, error: nil)
        try rig.press(.enter)
        try #require(rig.requests.count == 5)
        guard case .key = rig.requests[0].kind,
              case .mode(.halfASCII) = rig.requests[1].kind,
              case .key = rig.requests[2].kind,
              case .key = rig.requests[3].kind,
              case .turnOff = rig.requests[4].kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(rig.log.filter { $0 == .commit || $0 == .mode(.direct) } == [.commit, .mode(.direct)])
        #expect(rig.core.mode == .direct)
        #expect(rig.document.text == "前あa後")
        #expect(rig.document.mark == nil)
        rig.clearLog()
        let answer = try rig.key(.character)
        #expect(answer == .passThrough)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前あaa後")
        #expect(rig.document.selection == 4..<4)
    }

    private func requireTurnOff(_ rig: CoreRig, followedByReset: Bool = false) throws {
        #expect(rig.core.mode == .direct)
        try #require(rig.requests.count == (followedByReset ? 2 : 1))
        guard case .turnOff = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        if followedByReset {
            guard case .resetContext = rig.requests[1].kind else { throw CoreRig.Failure.unexpectedCommand }
        }
    }

    private func requireHiraganaFromDirect(_ rig: CoreRig) throws {
        #expect(rig.core.mode == .hiragana)
        try #require(rig.requests.count == 2)
        guard case .turnOn(.hiragana) = rig.requests[0].kind,
              case .mode(.hiragana) = rig.requests[1].kind else { throw CoreRig.Failure.unexpectedCommand }
    }
}
