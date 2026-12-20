// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A page of candidates and a pending correction last as long as their mark.
@MainActor
struct PageExpiryTests: WriteFixture {
    // CandidateFocusNewerUpdateDuringSetMarkedTextWins. Deliver the newer
    // candidate page through a second key rather than a renderer-only hook.
    @Test(arguments: [false, true])
    func nestedKeyOwnsTheVisibleCandidatePage(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.afterWrite = { driver in
            let answer = try driver.key(.character, self.shown("あい", "新規"), character: "i")
            #expect(answer == .consumed)
        }
        let outer = try rig.key(.character, shown("あ", "外側"))
        #expect(outer == .consumed)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 2)
        #expect(rig.log.filter { $0 == .show }.count == 1)
        #expect(rig.display.page?.candidates.rows.first?.value == "新規")
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == 1..<3)
        try rig.key(.return, scriptedReply(commit: "あい"))
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == nil)
        #expect(rig.display.page == nil)
    }

    // Extend the renderer-level UpdateCandidates test through the key that
    // ends composition. An empty Core list alone says nothing about the UI.
    @Test(arguments: [false, true], [KeyKind.escape, .delete])
    func clearingTheLastMarkWithdrawsTheVisibleList(live: Bool, key: KeyKind) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, shown("あ", "亜"))
        try #require(rig.display.page != nil)
        rig.clearLog()
        try rig.key(key, scriptedReply())
        #expect(rig.document.text == "前後")
        #expect(rig.document.mark == nil)
        #expect(rig.display.page == nil)
        #expect(!rig.log.contains(.commit))
    }

    enum BeforePoll: CaseIterable { case uninterrupted, registerWord, suspendWhileReading }

    @Test(arguments: [false, true], BeforePoll.allCases)
    func anUnsentCorrectionSurvivesUnrelatedWork(live: Bool, point: BeforePoll) throws {
        let rig = try CoreRig(live: live)
        let poll = Reply.Callback(action: .correction, generation: 5, reading: "にほん", delayMilliseconds: 10)
        if !live { try rig.key(.character, scriptedReply("にほん")) }
        try rig.key(live ? .character : .space, scriptedReply("にほん", callback: poll))
        let original = try #require(rig.timer.reservation)
        rig.clearLog()
        switch point {
        case .uninterrupted: break
        case .registerWord:
            try rig.notify(.registerWord(rig.owner))
            #expect(rig.log.contains(.external))
            #expect(rig.timer.reservation?.notice == original.notice)
        case .suspendWhileReading:
            rig.document.onMarkRead = {
                rig.document.onMarkRead = nil
                do { try rig.deactivate() } catch { Issue.record(error) }
            }
            rig.clock = original.due
            try rig.fireTimer()
            try #require(!rig.core.active)
            #expect(!rig.log.contains(.correct))
            try rig.activate(rig.document)
            #expect(rig.timer.reservation?.due == original.due)
            #expect(rig.timer.reservation?.notice != original.notice)
        }
        if let pending = rig.timer.reservation {
            rig.clock = pending.due
            try rig.fireTimer(scriptedReply("日本"))
        }
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(!rig.log.contains(.commit))
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == 1..<3)
    }

    @Test(arguments: [false, true], [false, true])
    func sameFieldWithoutSelectionKeepsTheReading(live: Bool, reactivate: Bool) throws {
        let doc = FakeDocument()
        doc.capabilities.remove(.selectedRange)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, shown("あ", "亜"))
        try #require(doc.mark == 1..<2)
        try #require(rig.display.page?.candidates.rows.first?.value == "亜")
        if reactivate { try rig.activate(doc) }
        #expect(rig.display.page?.candidates.rows.first?.value == "亜")
        #expect(rig.session.reading == "あ")
        let answer = try rig.press(.text("い"), character: "i")
        #expect(answer == .consumed)
        #expect(doc.text == "前あい後")
        #expect(doc.mark == 1..<3)
        #expect(doc.selection == 3..<3)
        try rig.press(.enter)
        #expect(doc.text == "前あい後")
        #expect(doc.mark == nil)
        #expect(doc.selectedRangeReads == 0)
        #expect(!rig.log.contains(.reset))
        #expect(rig.session.commits == 1)
        #expect(rig.log.filter { $0 == .key }.count == 3)
    }

    enum AfterScheduling: CaseIterable { case switchField, endMark, refreshList }

    // One reply shows a page and asks for a correction later.
    private func showPageAndPoll(_ generation: UInt32, in rig: CoreRig, live: Bool) throws {
        if !live { try rig.press(.text("にほん")) }
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        let poll = Reply.Callback(action: .correction, generation: generation,
                                  reading: "にほん", delayMilliseconds: 10)
        try rig.key(live ? .character : .space,
                    scriptedReply("日本", candidates: page, callback: poll, live: live))
    }

    @Test(arguments: [false, true], AfterScheduling.allCases)
    func scheduledPageAndCorrectionExpireTogether(live: Bool, change: AfterScheduling) throws {
        let rig = try CoreRig(live: live)
        let original = rig.document
        try showPageAndPoll(1, in: rig, live: live)
        let old = try #require(rig.display.page)
        let poll = try #require(rig.timer.reservation)
        switch change {
        case .switchField:
            try rig.activate(FakeDocument("別欄"))
            try showPageAndPoll(2, in: rig, live: live)
        case .refreshList:
            try showPageAndPoll(2, in: rig, live: live)
        case .endMark:
            original.mark = nil
        }
        let current = rig.display.page
        let pending = rig.timer.reservation
        rig.clearLog()
        rig.clock = poll.due
        let row = CandidateAction(list: old.list, kind: .select, category: .conversion, id: 1, value: "二本")
        try rig.notify(.candidate(old.token, row))
        try rig.notify(.correctionDue(poll.notice))
        #expect(!rig.log.contains(.candidate))
        #expect(!rig.log.contains(.correct))
        #expect(!rig.log.contains(.submit))
        #expect(rig.writes.isEmpty)
        #expect(rig.session.commits == 0)
        #expect(original.text == "前日本後")
        if change == .endMark {
            #expect(rig.display.page == nil)
            #expect(rig.core.currentReservation == nil)
            #expect(original.mark == nil)
        } else {
            try #require(current != nil && pending != nil)
            #expect(current?.list != old.list)
            #expect(pending?.notice != poll.notice)
            #expect(rig.display.page?.list == current?.list)
            #expect(rig.core.currentReservation?.notice == pending?.notice)
            #expect(rig.document.markedText == "日本")
            #expect(rig.requests.isEmpty)
        }
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == (change == .switchField ? "別日本い欄" : "前日本い後"))
        #expect(rig.document.mark == (change == .endMark ? 3..<4 : 1..<4))
    }
}
