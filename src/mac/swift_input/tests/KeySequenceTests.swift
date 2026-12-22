// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqReplyFixture
@testable import TitiqInput

// Pairs of Kana and Eisu presses in the old controller tests, under the rule
// in titiq_input.md: a click starts a new sequence for both keys (decided on
// 2026-12-17 in #223; the old controller kept an Eisu pair across a click).
@MainActor
struct KeySequenceTests {
    private func toggles(_ rig: CoreRig) -> [Request] {
        rig.requests.filter { if case .toggleKana = $0.kind { true } else { false } }
    }

    // DoubleTapKanaReconvert: the press after a click is a first press, and
    // the pair after it reconverts the selection made after the click.
    @Test(arguments: [false, true])
    func clickStartsANewPairOfKanaPresses(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        try rig.key(.kana)
        try rig.notify(.click(rig.owner))
        rig.document.selection = 1..<4
        rig.clearLog()
        try rig.key(.kana)
        #expect(!rig.log.contains(.readSelection) && !rig.log.contains(.reconvert))
        try rig.key(.kana, scriptedReply("よみご", live: live))
        let sent = rig.requests.compactMap { if case .reconvert(let text) = $0.kind { text.text } else { nil } }
        #expect(sent == ["読み後"])
        #expect(rig.document.text == "前よみご" && rig.document.mark == 1..<4)
    }

    @Test(arguments: [false, true])
    func clickStartsANewPairOfEisuPresses(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.clock = 1_000_000_000
        try rig.key(.eisu)
        try #require(rig.core.mode == .direct)
        try rig.notify(.click(rig.owner))
        rig.clearLog()
        rig.clock = 1_250_000_000
        let second = try rig.key(.eisu)
        #expect(second == .consumed && !rig.log.contains(.commitRaw))
        #expect(rig.document.text == "前後" && rig.writes.isEmpty)
    }

    // DoubleTapKanaWhileComposingToggles and its protected variant. The
    // toggle carries no text before the caret but the current revision.
    @Test(arguments: [false, true], [false, true])
    func kanaPairsWhileComposingToggleTheScript(live: Bool, protected: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.document.secure = protected
        try rig.key(.character, scriptedReply("よみ", live: live))
        rig.clearLog()
        try rig.key(.kana)
        try rig.key(.kana, scriptedReply("ヨミ", live: live))
        if !protected {
            try rig.key(.kana)
            try rig.key(.kana, scriptedReply("よみ", live: live))
        }
        let sent = toggles(rig)
        #expect(sent.count == (protected ? 1 : 2))
        for request in sent {
            #expect(request.precedingLength == nil && request.revision == rig.core.revision)
            #expect(request.context.text == (protected ? .protected
                                                       : .normal(preceding: nil, correctionPreceding: nil)))
        }
        #expect(rig.document.markedText == (protected ? "ヨミ" : "よみ"))
    }

    // Kana while already in hiragana changes no text. The interrupted
    // character must still appear once, before the next key (#408).
    private func kanaDuringTyping(_ live: Bool) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        var inner: Disposition?
        rig.beforeWrite = { inner = try $0.press(.kana) }
        let outer = try rig.press(.text("い"), character: "i")
        try #require(inner == .consumed && outer == .consumed)
        #expect(rig.document.text == "前かりい後" && rig.document.markedText == "かりい")
        #expect(rig.session.reading == "かりい" && rig.session.commits == 0)
        #expect(rig.writes.count == 1 && rig.log.filter { $0 == .key }.count == 1)
        #expect(!rig.log.contains(.reset) && !rig.log.contains(.toggle))
        return rig
    }

    @Test(arguments: [false, true], [false, true])
    func kanaKeepsTheWholeReadingUntilReturn(live: Bool, continuesTyping: Bool) throws {
        let rig = try kanaDuringTyping(live)
        if continuesTyping {
            try rig.press(.text("う"), character: "u")
            #expect(rig.document.text == "前かりいう後" && rig.document.markedText == "かりいう")
        }
        let answer = try rig.press(.enter)
        #expect(answer == .consumed && rig.session.commits == 1 && rig.session.reading.isEmpty)
        #expect(rig.document.text == (continuesTyping ? "前かりいう後" : "前かりい後"))
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func theOvertakingKanaStartsAnOrdinaryPair(live: Bool, expired: Bool) throws {
        let rig = try kanaDuringTyping(live)
        if expired {
            rig.clock += 500_000_000
            try rig.press(.kana)
            #expect(rig.document.markedText == "かりい" && !rig.log.contains(.toggle))
        }
        let answer = try rig.key(.kana, scriptedReply("カリイ", live: live))
        #expect(answer == .consumed && rig.log.filter { $0 == .toggle }.count == 1)
        #expect(rig.document.text == "前カリイ後" && rig.document.markedText == "カリイ")
        try rig.press(.enter)
        #expect(rig.document.text == "前カリイ後" && rig.document.mark == nil && rig.session.commits == 1)
    }

    // Both presses arrive before the field sees the appended character.
    @Test(arguments: [false, true])
    func bothKanaPressesOvertakeTheSameCharacter(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        var first: Disposition?
        var second: Disposition?
        rig.beforeWrite = { driver in
            first = try driver.press(.kana)
            try #require(driver.document.markedText == "かり" && driver.session.reading == "かりい")
            second = try driver.key(.kana, scriptedReply("カリイ", live: live))
        }
        let outer = try rig.press(.text("い"), character: "i")
        #expect(outer == .consumed && first == .consumed && second == .consumed)
        #expect(toggles(rig).count == 1 && !rig.log.contains(.reset) && rig.writes.count == 1)
        #expect(rig.document.text == "前カリイ後" && rig.document.markedText == "カリイ")
        try rig.press(.enter)
        #expect(rig.document.text == "前カリイ後" && rig.document.mark == nil && rig.session.commits == 1)
    }

    enum InterruptedKana: CaseIterable { case katakana, clicked }

    @Test(arguments: [false, true], InterruptedKana.allCases)
    func kanaStillEndsAnInterruptedEditOutsideHiraganaTyping(live: Bool, change: InterruptedKana) throws {
        let rig = try CoreRig(mode: change == .katakana ? .fullKatakana : .hiragana, live: live)
        let shown = change == .katakana ? "カリ" : "かり"
        try rig.press(.text(shown))
        if change == .clicked { try rig.notify(.click(rig.owner)) }
        rig.clearLog()
        rig.beforeWrite = { try $0.press(.kana) }
        try rig.press(.text(change == .katakana ? "イ" : "い"), character: "i")
        #expect(rig.document.text == "前\(shown)後" && rig.document.mark == nil && rig.session.reading.isEmpty)
        #expect(rig.core.mode == .hiragana && rig.log.filter { $0 == .reset }.count == 1)
        try rig.press(.text("う"), character: "u")
        #expect(rig.document.text == "前\(shown)う後" && rig.document.markedText == "う")
    }

    // CancellationDuringMarkQuerySupersedesTheKey. In the old controller an
    // answer arriving while it queried the restored mark dropped the key and
    // the word. Here a candidate choice or a correction arriving then is
    // ignored and the key goes on (decided on 2026-12-17 in #223).
    @Test(arguments: [false, true], [false, true])
    func noticeDuringTheRestoredMarkQueryKeepsTheKey(live: Bool, correction: Bool) throws {
        let doc = FakeDocument("", selection: 0..<0)
        let rig = try CoreRig(doc, live: live)
        let callback = Reply.Callback(action: .correction, generation: 10, reading: "きょうは", delayMilliseconds: 10)
        try rig.key(.character, correction
            ? scriptedReply("きょうは", callback: callback, live: live)
            : scriptedReply("きょうは", candidates: samplePage(.conversion, ["今日は", "京は"], focus: 0), live: live))
        let late: () throws -> Void
        if correction {
            let reservation = try #require(rig.timer.reservation)
            late = {
                rig.clock = reservation.due
                // The undo stopped the timer: an old notice reaches Core.
                try rig.notify(.correctionDue(reservation.notice))
            }
        } else {
            let page = try #require(rig.display.page)
            let choice = CandidateAction(list: page.list, kind: .select, category: .conversion, id: 1, value: "京は")
            late = { try rig.notify(.candidate(page.token, choice)) }
        }
        try rig.key(.return, scriptedReply(commit: "きょうは", undoID: 42, live: live))
        try #require(doc.text == "きょうは" && doc.mark == nil)
        rig.duringSend = { preparing in
            preparing.duringSend = { _ in try #require(doc.markedText == "きょうは") }
        }
        try rig.undoLastCommit()
        try #require(doc.markedText == "きょうは")
        rig.clearLog()
        var notices = 0
        doc.onMarkRead = { [unowned doc] in
            doc.onMarkRead = nil
            notices += 1
            do { try late() } catch { Issue.record(error) }
        }
        let next = try rig.press(.text("い"))
        #expect(notices == 1 && next == .consumed)
        #expect(rig.log.contains(.key) && !rig.log.contains(.candidate) && !rig.log.contains(.correct))
        #expect(doc.text == "きょうはい")
    }
}
