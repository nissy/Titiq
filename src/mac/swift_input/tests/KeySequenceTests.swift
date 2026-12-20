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
        let page = correction ? nil : try #require(rig.display.page)
        let reservation = correction ? try #require(rig.timer.reservation) : nil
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
            do {
                if let reservation {
                    rig.clock = reservation.due
                    // The undo stopped the timer: an old notice reaches Core.
                    try rig.notify(.correctionDue(reservation.notice))
                } else if let page {
                    let choice = CandidateAction(list: page.list, kind: .select, category: .conversion,
                                                 id: 1, value: "京は")
                    try rig.notify(.candidate(page.token, choice))
                }
            } catch { Issue.record(error) }
        }
        let next = try rig.press(.text("い"))
        #expect(notices == 1 && next == .consumed)
        #expect(rig.log.contains(.key) && !rig.log.contains(.candidate) && !rig.log.contains(.correct))
        #expect(doc.text == "きょうはい")
    }
}
