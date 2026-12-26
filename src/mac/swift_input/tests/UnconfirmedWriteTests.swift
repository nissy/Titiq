// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A write whose result is not known. Separate it from what happened in the
// document. Do not prescribe how recovery ends the old mark, or allow a second
// server commit.
@MainActor
struct UnconfirmedWriteTests: WriteFixture {
    // CommitOnlyFinishesTheEditThatRequestedIt: the application can request
    // a submit for the original field after deactivation. A second request
    // must not reinsert the same text while the outer mark call returns.
    @Test(arguments: [false, true], [false, true])
    func submitAfterInstallingTheMarkFinishesItOnce(live: Bool, leave: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.afterWrite = { driver in
            if leave { try driver.deactivate() }
            try driver.notify(.submit(driver.owner), reply: scriptedReply(commit: "あ"))
            try driver.notify(.submit(driver.owner))
        }
        let answer = try rig.key(.character, shown("あ", "亜"))
        #expect(answer == .consumed)
        #expect(rig.log.filter { [.mark, .submit, .commit, .show].contains($0) } == [.mark, .submit, .commit])
        #expect(rig.document.text == "前あ後")
        #expect(rig.document.mark == nil)
        #expect(rig.display.page == nil)
        if leave { try rig.activate(rig.document) }
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == 2..<3)
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
    }

    // Calibrate the host: a call with an uncertain return may or may not
    // have affected the actual document. The reported snapshot lags behind.
    @Test(arguments: [false, true], [false, true])
    func anUnconfirmedWriteIsNeverAutomaticallyReissued(live: Bool, applied: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        doc.reportedText = doc.text
        doc.reportedSelection = .value(try #require(DocumentRange(location: 1, length: 0)))
        doc.reportedMark = .absent
        rig.nextWriteApplies = applied
        rig.nextWriteUnconfirmed = true
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.outcomes == [.unconfirmed])
        #expect(doc.text == (applied ? "前あ後" : "前後"))
        #expect(doc.mark == (applied ? 1..<2 : nil))
        #expect(doc.underline == .absent)
        #expect(doc.length == 2)
        doc.reportedText = nil
        doc.reportedSelection = nil
        doc.reportedMark = nil
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(doc.text == (applied ? "前あい後" : "前い後"))
        #expect(doc.mark == (applied ? 2..<3 : 1..<2))
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(doc.text == (applied ? "前あい後" : "前い後"))
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .mark }.count == 2)
        #expect(rig.log.filter { $0 == .commit }.count == (applied ? 2 : 1))
    }

    @Test(arguments: [false, true], [false, true])
    func uncertainCommitPreservesTheWordThroughTheNextKey(live: Bool, applied: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.nextWriteUnconfirmed = true
        rig.nextWriteApplies = applied
        try rig.key(.return, scriptedReply(commit: "日本"))
        try #require(rig.outcomes == [.unconfirmed])
        try #require(doc.text == "前日本後")
        try #require(doc.mark == (applied ? nil : 1..<3))
        try rig.key(.character, scriptedReply("い"), character: "i")
        #expect(doc.text == "前日本い後", "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == 3..<4)
        try rig.key(.return, scriptedReply(commit: "い"))
        #expect(doc.text == "前日本い後", "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .key }.count == 3)
        #expect(!rig.log.contains(.submit))
    }

    @Test(arguments: [false, true], [false, true])
    func uncertainCommitKeepsTheActualSpelling(live: Bool, applied: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("にほん", live: live))
        rig.nextWriteApplies = applied
        rig.nextWriteUnconfirmed = true
        try rig.key(.return, scriptedReply(commit: "日本", live: live))
        let surviving = applied ? "日本" : "にほん"
        try #require(rig.document.text == "前" + surviving + "後")
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        try rig.key(.return, scriptedReply(commit: "い", live: live))
        #expect(rig.document.text == "前" + surviving + "い後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .key }.count == 4)
        #expect(!rig.log.contains(.submit))
    }

    @Test(arguments: [false, true], [false, true])
    func leavingAnUnconfirmedCommitRevokesItsSpelling(live: Bool, anotherField: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        rig.nextWriteUnconfirmed = true
        rig.nextWriteApplies = false
        try rig.key(.return, scriptedReply(commit: "日本", live: live))
        try #require(doc.markedText == "日本")
        if anotherField { try rig.activate(FakeDocument("別欄")) } else { try rig.deactivate() }
        try doc.replace("東京", cursor: 2..<2)
        doc.secure = true
        let reads = doc.textReads
        let selections = doc.selectedRangeReads
        try rig.activate(doc)
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(doc.text == "前東京い後", "本文 \(doc.text.debugDescription)")
        #expect(doc.mark == 3..<4)
        #expect(doc.textReads == reads)
        #expect(doc.selectedRangeReads == selections)
    }

    @Test(arguments: [false, true], [false, true])
    func returnCannotOverwriteAChangeDuringTheFinalMarkRead(live: Bool, changed: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        try #require(doc.mark == 1..<3)
        rig.clearLog()
        var queried = false
        rig.beforeWrite = { driver in
            doc.onMarkRead = {
                doc.onMarkRead = nil
                queried = true
                guard changed else { return }
                do {
                    try driver.notify(.click(driver.owner))
                    try doc.replace("東京", cursor: 2..<2)
                } catch { Issue.record(error) }
            }
        }
        let answer = try rig.key(.return, scriptedReply(commit: "日本", undoID: 47, live: live))
        doc.onMarkRead = nil
        try #require(queried)
        #expect(answer == .consumed)
        let surviving = changed ? "東京" : "日本"
        #expect(doc.text == "前" + surviving + "後", "Return \(rig.log)")
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == (changed ? 0 : 1))
        if changed {
            #expect(rig.core.phase.undoTarget == nil)
        } else {
            #expect(doc.mark == nil)
        }
        rig.converter.replyIfKeySent = scriptedReply("い", live: live)
        try rig.key(.character, character: "i")
        #expect(doc.text == "前" + surviving + "い後", "次打 \(rig.log)")
        #expect(doc.mark == 3..<4)
    }

    @Test(arguments: [false, true], [false, true])
    func firstCharacterAfterHostCommitSurvivesResetFailure(live: Bool, resetSucceeds: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        try #require(doc.mark == 1..<3)
        doc.mark = nil
        doc.selection = 3..<3
        rig.clearLog()
        rig.converter.resetSucceeds = resetSucceeds
        rig.converter.replyIfKeySent = scriptedReply("い", live: live)
        let answer = try rig.key(.character, character: "i")
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .key }.count == 1)
        #expect(!rig.log.contains(.delegate) && !rig.log.contains(.submit))
        #expect(doc.text == "前日本い後" && doc.mark == 3..<4)
        #expect(doc.selection == 4..<4)
    }

    enum Finish: CaseIterable { case enter, submit, unanswered, direct }

    @Test(arguments: [false, true], Finish.allCases)
    func commitClosesOnlyTheRequestingField(live: Bool, finish: Finish) throws {
        for move in [false, true] {
            let rig = try CoreRig(live: live)
            let first = rig.document
            let other = FakeDocument("別欄")
            try rig.key(.character, shown(finish == .unanswered ? "日本" : "にほん", "日本"))
            let initial = try #require(rig.display.page)
            rig.clearLog()
            var interrupted = false
            rig.afterWrite = { driver in
                interrupted = true
                if move { try driver.activate(other) } else { try driver.notify(.submit(driver.owner)) }
            }
            switch finish {
            case .enter: try rig.key(.return, scriptedReply(commit: "日本"))
            case .submit: try rig.notify(.submit(rig.owner), reply: scriptedReply(commit: "日本"))
            case .unanswered:
                try rig.notify(.submit(rig.owner), reply: scriptedReply(consumed: nil, sent: false, error: nil))
            case .direct:
                rig.converter.nextModeReply = scriptedReply(commit: "日本", mode: nil, consumed: nil)
                try rig.notify(.mode(rig.owner, .direct))
            }
            #expect(interrupted)
            #expect(first.text == "前日本後" && first.mark == nil && first.selection == 3..<3)
            #expect(other.text == "別欄" && other.mark == nil)
            #expect(rig.display.page == nil)
            #expect(rig.log.filter { $0 == .commit }.count == 1)
            let submits = finish == .submit || finish == .unanswered
            #expect(rig.log.filter { $0 == .submit }.count == (submits ? 1 : 0))
            if finish == .submit && !move {
                try rig.key(.character, shown("い", "胃"))
                let current = try #require(rig.display.page)
                let late = CandidateAction(list: initial.list, kind: .select, category: .conversion,
                                           id: 0, value: "日本")
                rig.clearLog()
                try rig.notify(.candidate(initial.token, late))
                #expect(rig.requests.isEmpty && rig.writes.isEmpty && rig.display.page?.list == current.list)
                #expect(first.text == "前日本い後" && first.mark == 3..<4)
            }
        }
    }
}
