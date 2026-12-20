// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A click before or while Titiq writes, and the first key after it
// (EditStage.replacement, #360).
@MainActor
struct ClickDuringWriteTests {
    private func typed(_ live: Bool) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かり", live: live))
        rig.clearLog()
        return rig
    }

    // The converter already holds the reply that the field will not show: its
    // session goes once, and the mark still shown waits to be proven again.
    @Test(arguments: [false, true])
    func aClickBeforeTheMarkIsWrittenKeepsTheShownMark(live: Bool) throws {
        let rig = try typed(live)
        rig.beforeWrite = { try $0.notify(.click($0.owner)) }
        try rig.key(.character, scriptedReply("かりん", live: live))
        #expect(rig.document.text == "前かり後" && rig.document.mark == 1..<3)
        #expect(rig.writes.isEmpty && rig.log.filter { $0 == .reset }.count == 1)
        guard case .recovering(let mark) = rig.core.phase else {
            Issue.record("the shown mark was not kept: \(rig.core.phase)")
            return
        }
        #expect(mark.text == "かり" && mark.anchored)
    }

    // The rest of a split, clicked while it is written: it is in the field,
    // and stays a mark to be proven again.
    @Test(arguments: [false, true])
    func aClickWhileTheRestIsWrittenKeepsItsMark(live: Bool) throws {
        let rig = try typed(live)
        rig.afterWrite = { driver in
            driver.afterWrite = { try $0.notify(.click($0.owner)) }
        }
        try rig.key(.character, scriptedReply("天気", commit: "今日は", live: live))
        #expect(rig.document.text == "前今日は天気後" && rig.document.mark == 4..<6)
        #expect(rig.log.filter { $0 == .commit }.count == 1 && rig.log.filter { $0 == .mark }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        guard case .recovering(let mark) = rig.core.phase else {
            Issue.record("the rest was not kept: \(rig.core.phase)")
            return
        }
        #expect(mark.text == "天気" && mark.anchored)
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
