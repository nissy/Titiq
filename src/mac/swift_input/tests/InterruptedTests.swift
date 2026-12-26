// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Cases from the tests of the old controller at 1c4a350f6.
@MainActor
struct InterruptedTests: InterruptedFixture {
    // #259: hiding the window of an interrupted mark keeps its edit, so a
    // stated writing direction lasts for the key that resumes it.
    @Test(arguments: [false, true])
    func interruptedMarkHidesUnderItsEdit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        let edit = try #require(rig.core.phase.mark?.version.edit)
        rig.display.edits = []
        rig.duringSend = { $0.document.secure = true }
        try #require(try rig.key(.return, failed) == .consumed)
        try #require(rig.document.mark == 1..<5)
        #expect(rig.display.edits == [edit])
    }

    @Test(arguments: [false, true])
    func failedReplayRetriesOnlyTheNewCharacter(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        try rig.key(.character, failed, then: scriptedReply("い"), character: "i")
        #expect(rig.document.text == "前きょうはい後")
        #expect(rig.document.mark == 5..<6)
        #expect(rig.log.filter { $0 == .key || $0 == .commit || $0 == .mark } == [.key, .commit, .key, .mark])
        #expect(rig.requests.count == 2)
    }

    @Test(arguments: [false, true])
    func failedReplayKeepsInterruptedMarksInTwoFields(live: Bool) throws {
        let rig = try interrupted(live)
        let first = rig.document
        let second = FakeDocument("別の欄", selection: 2..<2)
        try rig.activate(second)
        try rig.key(.character, scriptedReply("あす"))
        rig.duringSend = { $0.document.secure = true }
        try rig.key(.return, failed)
        let reads = (first.selectedRangeReads, second.selectedRangeReads)
        try #require(first.mark == 1..<5)
        try #require(second.mark == 2..<4)
        try rig.activate(first)
        rig.clearLog()
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(first.text == "前きょうはあ後")
        #expect(first.mark == 5..<6)
        #expect(second.text == "別のあす欄")
        #expect(second.mark == 2..<4)
        try rig.activate(second)
        rig.clearLog()
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(first.text == "前きょうはあ後")
        #expect(first.mark == 5..<6)
        #expect(second.text == "別のあすい欄")
        #expect(second.mark == 4..<5)
        #expect(first.selectedRangeReads == reads.0)
        #expect(second.selectedRangeReads == reads.1)
        #expect(first.protectedReads + second.protectedReads == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func failedReplayDoesNotMoveAnUnreportedCaretBackToTheMark(live: Bool, hidden: Bool) throws {
        let caret = hidden ? 6..<6 : 2..<2
        let rig = try interrupted(live, moved: caret)
        rig.document.secure = false
        rig.document.reportedMark = .unavailable
        if hidden { rig.document.reportedSelection = .unavailable }
        let answer = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(answer == .passThrough)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前きょうは後")
        #expect(rig.document.selection == caret)
    }

    @Test(arguments: [false, true], [false, true])
    func failedReplayDuringModeSwitchPreservesTheDisplayedText(live: Bool, direct: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        let mode: InputMode = direct ? .direct : .fullKatakana
        rig.converter.nextModeReply = failed
        try rig.notify(.mode(rig.owner, mode))
        #expect(rig.requests.count == 1)
        #expect(rig.core.mode == mode)
        #expect(rig.document.text == "前きょうは後")
        #expect(rig.document.mark == nil)
        #expect(rig.core.phase.mark == nil)
        #expect(rig.core.candidate == nil)
    }

    private enum OrphanState { case marked, moved, selected, otherField, rewritten, shifted, refused }

    // What happens to the field, protected or not, between the failed replay
    // and the next key; the text once "あ" is typed, and where it starts.
    private struct Orphan {
        let state: OrphanState, expected: String, start: Int
        var secure = [false, true]

        static let rows = [
            Orphan(state: .marked, expected: "前きょうはあ後", start: 5),
            Orphan(state: .moved, expected: "前きょうは後あ", start: 6),
            Orphan(state: .selected, expected: "前きょうはあ", start: 5),
            Orphan(state: .otherField, expected: "別あの欄", start: 1),
            Orphan(state: .rewritten, expected: "前あしたはあ後", start: 5, secure: [false]),
            Orphan(state: .shifted, expected: "前追きょうはあ後", start: 6, secure: [false]),
            Orphan(state: .refused, expected: "前きょうはあ後", start: 5, secure: [true])
        ]
        var moved: Range<Int>? {
            switch state {
            case .moved: 6..<6
            case .selected: 5..<6
            default: nil
            }
        }
    }

    private func change(_ state: OrphanState, _ rig: CoreRig) throws {
        let doc = rig.document
        switch state {
        case .otherField:
            let field = FakeDocument("別の欄")
            field.secure = doc.secure
            try rig.activate(field)
        case .rewritten: try doc.replace("あしたは", at: 1..<5, cursor: 4..<4)
        case .shifted:
            try doc.replace("追", at: 1..<1)
            doc.mark = 2..<6
            doc.selection = 2..<2
        case .refused:
            doc.reportedMark = .unavailable
            let answer = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
            #expect(answer == .passThrough)
            #expect(rig.requests.isEmpty)
            #expect(rig.writes.isEmpty)
            #expect(doc.text == "前きょうは後")
            #expect(doc.mark == 1..<5)
            doc.reportedMark = nil
        case .marked, .moved, .selected: break
        }
    }

    @Test(arguments: [false, true], [false, true])
    func failedReplayKeepsOrphanedMarkThroughTheNextKey(live: Bool, commit: Bool) throws {
        for row in Orphan.rows {
            for secure in row.secure {
                let rig = try interrupted(live, moved: row.moved)
                let doc = rig.document
                let reads = doc.selectedRangeReads
                doc.secure = secure
                try change(row.state, rig)
                rig.clearLog()
                let target = rig.document
                try rig.key(.character, commit ? scriptedReply(commit: "あ") : scriptedReply("あ"))
                #expect(rig.requests.count == 1)
                #expect(target.text == row.expected)
                #expect(target.mark == (commit ? nil : row.start..<(row.start + 1)))
                if secure {
                    #expect(rig.requests.map(\.context.text) == [.protected])
                    #expect(doc.selectedRangeReads == reads)
                    #expect(target.protectedReads == 0)
                    if doc !== target { #expect(target.selectedRangeReads == 0) }
                }
                if row.moved != nil || doc !== target {
                    #expect(rig.log.filter { $0 == .commit }.count == (commit ? 1 : 0))
                }
                if doc !== target {
                    #expect(doc.text == "前きょうは後")
                    if commit { try checkReturn(to: doc, rig, reads: reads, leaving: row.expected) }
                }
            }
        }
    }

    // Back in the first field, the next commit goes after its kept mark.
    private func checkReturn(to doc: FakeDocument, _ rig: CoreRig, reads: Int, leaving text: String) throws {
        let other = rig.document
        try rig.activate(doc)
        try rig.key(.character, scriptedReply(commit: "あ"))
        #expect(rig.log.filter { $0 == .key }.count == 2)
        #expect(doc.text == "前きょうはあ後")
        #expect(doc.mark == nil)
        #expect(other.text == text)
        if doc.secure {
            #expect(doc.selectedRangeReads == reads)
            #expect(doc.protectedReads == 0)
        }
    }

    @Test(arguments: [false, true])
    func failedReplayFinishesTheMarkOnceBeforeOtherActions(live: Bool) throws {
        enum Action { case submit, direct, eisu, modifier }
        for action in [Action.submit, .direct, .eisu, .modifier] {
            let rig = try interrupted(live)
            let doc = rig.document
            let reads = doc.selectedRangeReads
            rig.duringSend = { _ in #expect(doc.mark == nil) }
            switch action {
            case .submit:
                try rig.notify(.submit(rig.owner))
                try rig.notify(.submit(rig.owner))
            case .direct: try rig.notify(.mode(rig.owner, .direct))
            case .eisu: try rig.key(.eisu)
            case .modifier:
                // Only a mapped flagsChanged event reaches Core.
                try rig.press(.modifier)
                #expect(rig.requests.map(\.context.text) == [.protected])
            }
            let direct = action == .direct || action == .eisu
            #expect(rig.requests.count == (action == .submit ? 0 : 1))
            #expect(!rig.log.contains(.submit))
            #expect(rig.core.mode == (direct ? .direct : .hiragana))
            #expect(rig.writes.count == 1)
            #expect(doc.mark == nil)
            #expect(doc.text == "前きょうは後")
            #expect(doc.selectedRangeReads == reads)
            #expect(doc.protectedReads == 0)
            #expect(rig.core.phase.mark == nil)
            #expect(rig.core.candidate == nil)
        }
    }

    @Test(arguments: [false, true])
    func failedReplayPreservesTheMarkBeforeTheNextKey(live: Bool) throws {
        try checkReplay(live: live, changed: false)
    }

    fileprivate func checkReplay(live: Bool, changed: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        if changed {
            rig.duringSend = { driver in try driver.key(.character, scriptedReply("東京")) }
        }
        let answer = try rig.key(.return, failed)
        #expect(answer == .consumed)
        if changed {
            #expect(rig.document.text == "前東京後")
            #expect(rig.document.mark == 1..<3)
            #expect(rig.core.phase.mark?.text == "東京")
        } else {
            #expect(rig.document.mark == nil)
            #expect(rig.core.phase.mark == nil)
            rig.document.selection = 6..<6
            try rig.key(.character, scriptedReply(commit: "う"))
            #expect(rig.document.text == "前きょうは後う")
        }
    }
}

extension InterruptedTests {
    // Two clients of the SAME controller. TextEdit's two windows exercise
    // the separate-controller case instead (the original edit stays away).
    @Test(arguments: [false, true])
    func returningFieldDoesNotReplaceARefusedCommit(live: Bool) throws {
        let first = FakeDocument()
        let second = FakeDocument("別欄")
        let rig = try CoreRig(first, live: live)
        try rig.press(.text("日本"))
        try rig.activate(second)
        try rig.activate(first)
        guard case .recovering = rig.core.phase else { Issue.record("missing suspended edit"); return }
        rig.clearLog()
        rig.nextWriteApplies = false
        try rig.press(.text("い"), character: "i")
        try #require(first.text == "前日本後" && first.markedText == "日本")
        #expect(!rig.log.contains(.mark))
        #expect(!rig.log.contains(.delegate))
        #expect(!rig.log.contains(.key))
        try rig.press(.text("う"), character: "u")
        try rig.press(.enter)
        #expect(first.text == "前日本う後" && first.mark == nil)
        #expect(second.text == "別欄" && second.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func failedDeleteFinishesTheMarkWithoutRepeatingTheKey(live: Bool, reconnects: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("あい", live: live))
        try #require(doc.text == "前あい後" && doc.mark == 1..<3 && doc.selection == 3..<3)
        rig.clearLog()
        let delete = if reconnects { try rig.key(.delete, failed) } else { try rig.press(.delete) }
        #expect(delete == .consumed)
        let writes: [CoreRig.Action] = [.key, .mark, .commit, .reset, .delegate]
        let first: [CoreRig.Action] = [.key, reconnects ? .commit : .mark]
        #expect(rig.log.filter { writes.contains($0) } == first)
        #expect(rig.requests.count == 1)
        #expect(doc.text == (reconnects ? "前あい後" : "前あ後"))
        #expect(doc.mark == (reconnects ? nil : 1..<2))
        #expect(doc.selection == (reconnects ? 3..<3 : 2..<2))
        if reconnects { #expect(rig.writes.map(\.target) == [.implicitMark(length: 2)]) }
        #expect(rig.session.commits == 0)

        let next = try rig.press(.text("う"), character: "u")
        let text = reconnects ? "前あいう後" : "前あう後"
        #expect(next == .consumed)
        #expect(doc.text == text)
        #expect(doc.mark == (reconnects ? 3..<4 : 1..<3))
        #expect(doc.selection == (reconnects ? 4..<4 : 3..<3))
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == text && doc.mark == nil)
        #expect(doc.selection == (reconnects ? 4..<4 : 3..<3))
        #expect(rig.log.filter { writes.contains($0) } == first + [.key, .mark, .key, .commit])
        #expect(rig.requests.count == 3)
        #expect(rig.requests.allSatisfy { $0.context.settings.liveConversion == live })
        #expect(rig.session.commits == 1)
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func keyDuringFailedReplayStartsAnotherMark(live: Bool) throws {
        try InterruptedTests().checkReplay(live: live, changed: true)
    }
}

extension InterruptedTests {
    enum ReturnMark: CaseIterable { case selected, atEnd, changedAfterRedisplay }

    @Test(arguments: [false, true], ReturnMark.allCases)
    func onlyTheSameReadingContinuesAfterRedisplay(live: Bool, report: ReturnMark) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        let page = samplePage(.conversion, ["今日"], focus: 0)
        try rig.key(.character, scriptedReply("きょう", candidates: page, live: live))
        try rig.deactivate()
        if report == .selected { doc.selection = 1..<4 }
        if report == .atEnd {
            doc.reportedMark = .reportedMark(location: 4, length: 3)
            doc.onReplaced = { [weak doc] _, _ in doc?.reportedMark = nil }
        }
        let selection = doc.selection
        rig.clearLog()
        try rig.activate(doc)
        try #require(doc.text == "前きょう後" && doc.mark == 1..<4 && doc.selection == selection)
        try #require(rig.display.page?.candidates.rows.first?.value == "今日")
        let changed = report == .changedAfterRedisplay
        if changed { try doc.replace("あした", cursor: 3..<3) }
        #expect(try rig.press(.text("い"), character: "i") == .consumed)
        #expect(doc.text == (changed ? "前あしたい後" : "前きょうい後"))
        #expect(doc.mark == (changed ? 4..<5 : 1..<5))
        #expect(rig.log.filter { $0 == .reset }.count == (changed ? 1 : 0))
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }

    @Test(arguments: [false, true])
    func failedReturnClearsThePageBeforeTheNextWord(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let page = samplePage(.conversion, ["亜"], focus: 0)
        try rig.key(.character, scriptedReply("あ", candidates: page, live: live))
        try #require(rig.display.page != nil)
        rig.clearLog()
        rig.afterWrite = { try $0.notify(.submit($0.owner)) }
        #expect(try rig.key(.return, failed) == .consumed)
        #expect(rig.display.page == nil && rig.document.mark == nil)
        #expect(!rig.log.contains(.submit) && rig.log.filter { $0 == .commit }.count == 1)
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.text == "前あい後" && rig.document.mark == 2..<3)
    }

    @Test(arguments: [false, true])
    func fieldSwitchDuringSecondMarkCheckStopsTheUpdate(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        let second = FakeDocument("別欄")
        try rig.key(.character, scriptedReply("あ", live: live))
        rig.clearLog()
        rig.beforeWrite = { [unowned first] driver in
            first.onMarkRead = { [unowned first, unowned driver] in
                first.onMarkRead = nil
                do { try driver.activate(second) } catch { Issue.record(error) }
            }
        }
        defer { first.onMarkRead = nil }
        try rig.key(.character, scriptedReply("あい", live: live))
        #expect(rig.document === second && rig.writes.isEmpty)
        #expect(first.text == "前あ後" && first.mark == 1..<2)
        #expect(second.text == "別欄" && second.mark == nil)
    }
}
