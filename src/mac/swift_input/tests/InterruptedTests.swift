// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

extension CoreRig {
    func resolve(_ query: RecoveryQuery) -> RecoveryResult {
        let sender = document
        return host.recover(query, client: DocumentClient(sender)) { self.document === sender }
    }
}

// Cases from mozc_imk_input_controller_test.mm at 1c4a350f6. All host
// edits below use UTF-16 positions independently of the IMK range report.
@MainActor
struct InterruptedTests {
    private var failed: Reply { scriptedReply(consumed: nil, sent: false, error: .restoreFailed) }

    private func interrupted(_ live: Bool, moved: Range<Int>? = nil) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        rig.duringSend = { driver in
            driver.document.secure = true
            if let moved {
                driver.document.mark = nil
                driver.document.selection = moved
            }
        }
        let answer = try rig.key(.return, failed)
        try #require(answer == .consumed)
        try #require(rig.document.text == "前きょうは後")
        try #require(rig.document.mark == (moved == nil ? 1..<5 : nil))
        try #require(rig.requests.count == 1)
        try #require(rig.writes.isEmpty)
        try #require(rig.document.protectedReads == 0)
        try #require(rig.core.candidate == nil)
        rig.clearLog()
        return rig
    }

    // #259: hiding the window of an interrupted mark keeps its edit, so a
    // stated writing direction lasts for the key that resumes it.
    @Test(arguments: [false, true])
    func interruptedMarkHidesUnderItsEdit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        let edit = try #require(rig.core.phase.mark?.version.edit)
        rig.presentedEdits = []
        rig.duringSend = { $0.document.secure = true }
        try #require(try rig.key(.return, failed) == .consumed)
        try #require(rig.document.mark == 1..<5)
        #expect(rig.presentedEdits == [edit])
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
}

extension InterruptedTests {
    @Test(arguments: [false, true], [false, true])
    func failedReplayDuringModeSwitchPreservesTheDisplayedText(live: Bool, direct: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        let mode: InputMode = direct ? .direct : .fullKatakana
        rig.nextModeReply = failed
        try rig.notify(.mode(rig.owner, mode))
        #expect(rig.requests.count == 1)
        #expect(rig.core.mode == mode)
        #expect(rig.document.text == "前きょうは後")
        #expect(rig.document.mark == nil)
        #expect(rig.core.phase.mark == nil)
        #expect(rig.core.candidate == nil)
    }

    @Test(arguments: [false, true])
    func failedReplayKeepsTextChangedInsideTheApplicationsMark(live: Bool) throws {
        enum Report { case normal, atCaret, hidden, extended, missingStart }
        let rows: [(Report, Int, Int)] = [
            (.normal, 2, 2), (.atCaret, 2, 2), (.atCaret, 1, 2), (.atCaret, 1, 1),
            (.normal, 0, 0), (.hidden, 2, 2), (.extended, 2, 2), (.missingStart, 2, 2)
        ]
        for (report, requested, actual) in rows {
            let doc = FakeDocument("前後段")
            let rig = try CoreRig(doc, live: live)
            if report == .missingStart { doc.reportedSelection = .unavailable }
            try rig.key(.character, scriptedReply("日本", preeditCursor: UInt32(requested)))
            doc.reportedSelection = nil
            let position = (1 + actual)..<(1 + actual)
            doc.selection = position
            if report == .atCaret { doc.reportedMark = .reportedMark(location: 1 + actual, length: 2) }
            if report == .hidden { doc.reportedMark = .unavailable }
            let updated = report == .extended ? "東京駅" : "東京"
            rig.duringSend = { _ in
                try doc.replace(updated, at: 1..<3, cursor: requested..<requested)
                doc.selection = position
            }
            try rig.key(.return, failed)
            doc.reportedMark = nil
            #expect(doc.text == "前" + updated + "後段")
            #expect(doc.mark == nil)
            // The client still reported a nonempty span after insertion.
            // Keep the proof obligation until the next observation.
            if report == .atCaret {
                guard case .recovering = rig.core.phase else { Issue.record("Lost unverified mark"); continue }
            } else {
                #expect(rig.core.phase.mark == nil)
            }
            try rig.key(.character, scriptedReply("う"), character: "u")
            #expect(doc.text == "前" + updated + "う後段")
            let end = 1 + updated.utf16.count
            #expect(doc.mark == end..<(end + 1))
        }
    }

    @Test(arguments: [false, true])
    func failedReplayFollowsAMarkMovedByTheApplication(live: Bool) throws {
        let doc = FakeDocument("前後段")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.duringSend = { _ in
            try doc.replace("追東京", at: 1..<3)
            doc.mark = 2..<4
            doc.selection = 3..<3
        }
        try rig.key(.return, failed)
        #expect(doc.mark == nil)
        #expect(doc.text == "前追東京後段")
        doc.selection = 6..<6
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(doc.text == "前追東京後段う")
    }

    @Test(arguments: [false, true])
    func failedReplayDoesNotReadPastAnUnknownCaret(live: Bool) throws {
        let doc = FakeDocument("前後段")
        doc.reportedSelection = .unavailable
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("日本"))
        doc.reportedMark = .reportedMark(location: 3, length: 2)
        try rig.key(.return, failed)
        #expect(doc.textReads == 0)
        #expect(doc.mark == nil)
        doc.reportedMark = nil
        doc.reportedSelection = nil
        doc.selection = 5..<5
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(doc.text == "前日本後段う")
    }

    @Test(arguments: [false, true], [false, true])
    func failedReplayLeavesAChangedSelectionOrCaretAlone(live: Bool, submit: Bool) throws {
        for position in [5..<7, 7..<7] {
            for hidden in [false, true] {
                let doc = FakeDocument("前後段")
                let rig = try CoreRig(doc, live: live)
                try rig.key(.character, scriptedReply("きょうは"))
                rig.clearLog()
                rig.duringSend = { _ in
                    doc.mark = nil
                    doc.selection = position
                    if hidden {
                        doc.reportedMark = .unavailable
                        doc.readable = false
                    }
                }
                if submit {
                    try rig.notify(.submit(rig.owner), reply: failed)
                } else {
                    try rig.key(.character, failed, character: "i")
                }
                #expect(rig.requests.count == 1)
                #expect(rig.writes.isEmpty)
                #expect(doc.text == "前きょうは後段")
                #expect(doc.selection == position)
                #expect(doc.mark == nil)
                if hidden {
                    guard case .recovering = rig.core.phase else { Issue.record("Lost hidden mark"); continue }
                    doc.reportedMark = nil
                    doc.readable = true
                    try rig.key(.character, scriptedReply("う"), character: "u")
                    #expect(doc.text == (position.isEmpty ? "前きょうは後段う" : "前きょうはう"))
                } else {
                    #expect(rig.core.phase.mark == nil)
                }
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func failedReplayDoesNotReinsertAnAlreadyProtectedMark(live: Bool, selected: Bool) throws {
        let position = selected ? 5..<7 : 7..<7
        let doc = FakeDocument("前後段")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        let reads = doc.selectedRangeReads
        doc.secure = true
        rig.duringSend = { _ in
            doc.mark = nil
            doc.selection = position
        }
        let answer = try rig.key(.return, failed)
        #expect(answer == .consumed)
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(rig.writes.isEmpty)
        #expect(doc.selectedRangeReads == reads)
        #expect(doc.protectedReads == 0)
        #expect(doc.text == "前きょうは後段")
        #expect(doc.selection == position)
        #expect(doc.mark == nil)
    }

    @Test(arguments: [false, true])
    func failedReplayDoesNotReadOrEditAfterSecureInputStarts(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        rig.duringSend = { $0.document.secure = true }
        let answer = try rig.key(.character, failed, character: "i")
        #expect(answer == .consumed)
        #expect(rig.requests.count == 1)
        #expect(rig.document.protectedReads == 0)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前きょうは後")
        #expect(rig.document.mark == 1..<5)
    }

    @Test(arguments: [false, true], [false, true])
    func protectedReturnCannotReplaceAnUnverifiableMark(live: Bool, unsupported: Bool) throws {
        let doc = FakeDocument()
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょう"))
        try rig.deactivate()
        try doc.replace("あした", cursor: 3..<3)
        let reads = doc.selectedRangeReads
        doc.secure = true
        if unsupported { doc.capabilities.remove(.explicitReplacement) } else { rig.nextWriteApplies = false }
        rig.clearLog()
        try rig.activate(doc)
        let answer = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(answer == .passThrough)
        #expect(rig.log.filter { $0 == .reset || $0 == .key } == [.reset])
        #expect(rig.writes.count == (unsupported ? 0 : 1))
        #expect(doc.text == "前あした後")
        #expect(doc.mark == 1..<4)
        #expect(doc.selectedRangeReads == reads)
        #expect(doc.protectedReads == 0)
    }
}

extension InterruptedTests {
    enum Host: CaseIterable {
        case select, end, inside, secure, noSelection, noText, unsupported
        case moved, rewritten, newMark, changeBeforeSend, changeDuringCheck, lostSupport, reactivate
        case oldMark, oldMarkAtEnd, oldMarkMoves, markEnded, otherMark, endReport
    }

    @Test(arguments: [false, true], Host.allCases.filter { $0 != .reactivate })
    func returningToASeparateSelectionRequiresAnExplicitTarget(live: Bool, host: Host) throws {
        try checkSeparateSelection(live: live, host: host)
    }

    fileprivate func checkSeparateSelection(live: Bool, host: Host) throws {
        let marks = host == .select || host == .end ? [false, true] : [host != .markEnded]
        for stillMarked in marks {
            let doc = FakeDocument()
            let rig = try CoreRig(doc, live: live)
            try rig.key(.character, scriptedReply("きょう"))
            try rig.deactivate()
            let old = host == .oldMark || host == .oldMarkAtEnd || host == .oldMarkMoves
            if !old && host != .otherMark && host != .endReport { doc.reportedMark = .unavailable }
            if host == .otherMark { doc.mark = 4..<5 }
            if host == .endReport { doc.reportedMark = .reportedMark(location: 4, length: 3) }
            if !stillMarked { doc.mark = nil }
            let priorMark = doc.mark
            let atEnd = host == .end || host == .oldMarkAtEnd
            let selected = host == .inside ? 2..<2 : atEnd ? 5..<5 : 4..<5
            doc.selection = selected
            if host == .noSelection { doc.reportedSelection = .unavailable }
            if host == .noText { doc.readable = false }
            if host == .unsupported { doc.capabilities.remove(.explicitReplacement) }
            doc.secure = host == .secure
            let reads = doc.selectedRangeReads
            let body = doc.textReads
            let apply = [Host.select, .end, .oldMark, .oldMarkAtEnd, .endReport].contains(host)
            let stale = [Host.moved, .rewritten, .newMark, .changeDuringCheck, .lostSupport, .reactivate,
                         .oldMarkMoves, .markEnded].contains(host)
            rig.clearLog()
            try rig.activate(doc)
            let changeDuringMarkQuery: CoreRig.Hook = { driver in
                doc.onMarkRead = {
                    doc.onMarkRead = nil
                    #expect(driver.log.contains(.key) == (host == .changeDuringCheck))
                    do {
                        try doc.replace("新", at: selected)
                        doc.mark = priorMark
                        doc.selection = 5..<5
                    } catch { Issue.record(error) }
                }
            }
            if host == .changeBeforeSend { rig.beforeSend = changeDuringMarkQuery }
            rig.duringSend = { driver in
                switch host {
                case .moved: doc.selection = 5..<5
                case .rewritten:
                    try doc.replace("新", at: selected)
                    doc.mark = priorMark
                    doc.selection = selected
                case .changeDuringCheck: try changeDuringMarkQuery(driver)
                case .lostSupport: doc.capabilities.remove(.explicitReplacement)
                case .reactivate: try driver.activate(doc)
                case .markEnded: doc.reportedMark = nil
                case .newMark, .oldMarkMoves:
                    doc.reportedMark = nil
                    doc.mark = selected
                default: break
                }
            }
            let answer = try rig.drive(.key(rig.owner, .character),
                                       reply: apply || stale ? scriptedReply("い") : nil, then: nil)
            #expect(answer == (apply || stale || host == .changeBeforeSend ? .consumed : .passThrough))
            #expect(rig.log.filter { $0 == .reset }.count == (stale ? 2 : 1))
            #expect(rig.log.filter { $0 == .key }.count == (apply || stale ? 1 : 0))
            #expect(!rig.log.contains(.commit))
            if apply {
                let range = try #require(DocumentRange(location: selected.lowerBound, length: selected.count))
                #expect(rig.writes.map(\.target) == [.selection(range)])
                #expect(doc.text == (atEnd ? "前きょう後い" : "前きょうい"))
                #expect(doc.mark == selected.lowerBound..<(selected.lowerBound + 1))
                #expect(rig.core.phase.mark?.text == "い")
            } else {
                #expect(rig.writes.isEmpty)
                let changed = host == .changeBeforeSend || host == .changeDuringCheck
                #expect(doc.text == (host == .rewritten || changed ? "前きょう新" : "前きょう後"))
                #expect(doc.mark == (host == .newMark || host == .oldMarkMoves ? selected : priorMark))
                #expect(doc.selection == (host == .moved || changed ? 5..<5 : selected))
            }
            if doc.secure {
                #expect(doc.selectedRangeReads == reads)
                #expect(doc.textReads == body)
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func failedReplayKeepsOrphanedMarkThroughTheNextKey(live: Bool, commit: Bool) throws {
        enum State { case marked, moved, selected, otherField, rewritten, shifted, refused }
        let rows: [(State, String, Int)] = [
            (.marked, "前きょうはあ後", 5), (.moved, "前きょうは後あ", 6), (.selected, "前きょうはあ", 5),
            (.otherField, "別あの欄", 1), (.rewritten, "前あしたはあ後", 5),
            (.shifted, "前追きょうはあ後", 6), (.refused, "前きょうはあ後", 5)
        ]
        for (state, expected, start) in rows {
            for secure in [false, true] {
                if secure && (state == .rewritten || state == .shifted) { continue }
                if !secure && state == .refused { continue }
                let moved = state == .moved ? 6..<6 : state == .selected ? 5..<6 : nil
                let rig = try interrupted(live, moved: moved)
                let doc = rig.document
                let reads = doc.selectedRangeReads
                doc.secure = secure
                switch state {
                case .otherField:
                    let field = FakeDocument("別の欄")
                    field.secure = secure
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
                default: break
                }
                rig.clearLog()
                let target = rig.document
                let response = commit ? scriptedReply(commit: "あ") : scriptedReply("あ")
                try rig.key(.character, response)
                #expect(rig.requests.count == 1)
                #expect(target.text == expected)
                #expect(target.mark == (commit ? nil : start..<(start + 1)))
                if secure {
                    #expect(rig.requests.map(\.context.text) == [.protected])
                    #expect(doc.selectedRangeReads == reads)
                    #expect(target.protectedReads == 0)
                    if doc !== target { #expect(target.selectedRangeReads == 0) }
                }
                if moved != nil || doc !== target {
                    #expect(rig.log.filter { $0 == .commit }.count == (commit ? 1 : 0))
                }
                if doc !== target {
                    #expect(doc.text == "前きょうは後")
                    if commit {
                        try rig.activate(doc)
                        try rig.key(.character, response)
                        #expect(rig.log.filter { $0 == .key }.count == 2)
                        #expect(doc.text == "前きょうはあ後")
                        #expect(doc.mark == nil)
                        #expect(target.text == expected)
                        if secure {
                            #expect(doc.selectedRangeReads == reads)
                            #expect(doc.protectedReads == 0)
                        }
                    }
                }
            }
        }
    }
}

extension InterruptedTests {
    @Test(arguments: [false, true])
    func failedReplayKeepsTextWhenTheApplicationCannotReportItsMark(live: Bool) throws {
        enum Report { case normal, missingRange, missingText, missingBoth, atCaret }
        enum Action { case enter, select, toggle, submit }
        let cases: [(Report, Int)] = [(.normal, 4), (.missingRange, 4), (.missingText, 4),
                                      (.atCaret, 4), (.missingBoth, 4), (.missingRange, 2), (.missingBoth, 2)]
        for (report, cursor) in cases {
            for action in [Action.enter, .select, .toggle, .submit] {
                let doc = FakeDocument()
                let rig = try CoreRig(doc, live: live)
                let page = samplePage(.conversion, ["きょうは", "今日は"], focus: 0)
                try rig.key(.character, scriptedReply("きょうは", candidates: page, preeditCursor: UInt32(cursor)))
                if report == .missingRange || report == .missingBoth { doc.reportedMark = .unavailable }
                if report == .missingText || report == .missingBoth { doc.readable = false }
                if report == .atCaret { doc.reportedMark = .reportedMark(location: 1 + cursor, length: 4) }
                rig.clearLog()
                switch action {
                case .enter: try rig.key(.return, failed)
                case .select:
                    let (token, list, _) = try #require(rig.page)
                    let row = CandidateAction(list: list, kind: .select, category: .conversion, id: 1, value: "今日は")
                    try rig.notify(.candidate(token, row), reply: failed)
                case .toggle:
                    try rig.key(.kana)
                    try rig.key(.kana, failed)
                    #expect(rig.log.contains(.toggle))
                case .submit: try rig.notify(.submit(rig.owner), reply: failed)
                }
                #expect(rig.requests.count == 1)
                #expect(doc.text == "前きょうは後")
                doc.reportedMark = nil
                doc.readable = true
                try rig.key(.character, scriptedReply("う"), character: "u")
                #expect(doc.text == "前きょうはう後")
                #expect(doc.mark == 5..<6)
            }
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

    @Test(arguments: [false, true])
    func failedReplayStopsWhenProtectionStartsDuringCaretRead(live: Bool) throws {
        let doc = FakeDocument("前後段")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        // A protection transition revokes the selection before dispatch. The
        // field is looked at once more under the new protection (#257).
        doc.secure = true
        guard case .perform(.observe(let again)) = rig.step(.host(token, .observed(.changed))),
              case .perform(.send(let request)) = rig.step(.host(again, .observed(doc.observation))),
              case .key = request.kind, rig.core.beginRequest(request) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        #expect(request.context.text == .protected)
        doc.mark = nil
        doc.selection = 5..<7
        let result = rig.accept(failed, for: request, protection: .protected)
        let answer = try rig.drive(result, reply: nil, then: nil)
        #expect(answer == .consumed)
        #expect(doc.text == "前きょうは後段")
        #expect(doc.selection == 5..<7)
        #expect(doc.mark == nil)
        #expect(doc.protectedReads == 0)
        #expect(rig.writes.isEmpty)
        #expect(!rig.log.contains(.check))
    }

    // #282: a mark whose text the application answers for another range is
    // not written back as shown, nor taken from that answer.
    @Test(arguments: [false, true])
    func recoveryNeverCommitsAContradictedRead(live: Bool) throws {
        for contradicted in [false, true] {
            let rig = try interrupted(live)
            let doc = rig.document
            doc.secure = false
            if contradicted {
                doc.answersRange = { NSRange(location: $0.location + 1, length: $0.length) }
            }
            guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
                  case .perform(.recover(_, let query)) = rig.step(.host(token, .observed(doc.observation)))
            else { throw CoreRig.Failure.unexpectedCommand }
            let result = rig.resolve(query)
            if case .commit = result {
                #expect(!contradicted)
            } else {
                #expect(contradicted)
            }
        }
    }

    // #282: when the mark moved inside the original span, a contradicted
    // read of that span stops the recovery: the moved mark is not read and
    // committed instead.
    @Test(arguments: [false, true])
    func aContradictedOriginalDoesNotFallBackToTheMovedMark(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.duringSend = { $0.document.secure = true }
        try #require(try rig.key(.return, failed) == .consumed)
        let doc = rig.document
        try #require(doc.mark == 1..<3)
        doc.secure = false
        doc.mark = 2..<4
        doc.selection = 3..<3
        doc.answersRange = { span in
            span == DocumentRange(location: 1, length: 2) ? NSRange(location: 0, length: 2) : span.native
        }
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.recover(_, let query)) = rig.step(.host(token, .observed(doc.observation)))
        else { throw CoreRig.Failure.unexpectedCommand }
        if case .commit = rig.resolve(query) { Issue.record("committed a contradicted mark") }
    }

    // #360: an anchored mark whose original range cannot be read is not
    // looked for elsewhere, even where the moved mark shows the same text.
    @Test(arguments: [false, true])
    func anUnreadableAnchoredMarkIsNotReadWhereItMoved(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.duringSend = { $0.document.secure = true }
        try #require(try rig.key(.return, failed) == .consumed)
        let doc = rig.document
        try #require(doc.mark == 1..<3)
        doc.secure = false
        try doc.replace("日本", at: 3..<3)
        doc.mark = 3..<5
        doc.selection = 3..<3
        let original = try #require(DocumentRange(location: 1, length: 2))
        doc.onTextRead = { doc.readable = doc.readSpans.last != original }
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.recover(_, let query)) = rig.step(.host(token, .observed(doc.observation)))
        else { throw CoreRig.Failure.unexpectedCommand }
        if case .commit = rig.resolve(query) { Issue.record("committed the moved mark of an unread original") }
        #expect(!doc.readSpans.contains { $0.location == 3 && $0.length == 2 })
    }

    // #360: when an interruption shifted the mark and neither the original
    // range nor the moved mark shows the text, nothing is committed.
    @Test(arguments: [false, true])
    func aShiftedMarkShowingOtherTextIsNotCommitted(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.duringSend = { $0.document.secure = true }
        try #require(try rig.key(.return, failed) == .consumed)
        let doc = rig.document
        try #require(doc.mark == 1..<3)
        doc.secure = false
        try doc.replace("東京西京", at: 1..<3)
        doc.mark = 3..<5
        doc.selection = 3..<3
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.recover(_, let query)) = rig.step(.host(token, .observed(doc.observation)))
        else { throw CoreRig.Failure.unexpectedCommand }
        if case .commit = rig.resolve(query) { Issue.record("committed a shifted mark showing other text") }
        #expect(doc.readSpans.contains { $0.location == 3 && $0.length == 2 })
    }

    @Test(arguments: [false, true])
    func failedReplayLeavesANewerEditDuringMarkLookupAlone(live: Bool) throws {
        let rig = try interrupted(live)
        let doc = rig.document
        let reads = doc.selectedRangeReads
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.recover(let verified, let query)) = rig.step(.host(token, .observed(doc.observation)))
        else { throw CoreRig.Failure.unexpectedCommand }
        let previous = rig.resolve(query)
        doc.mark = nil
        try rig.key(.character, scriptedReply("新"))
        guard case .finish(.consumed) = rig.step(.host(verified, .recovered(previous)))
        else { throw CoreRig.Failure.noKeyAnswer }
        #expect(rig.requests.count == 1)
        #expect(doc.text == "前きょうは新後")
        #expect(doc.mark == 5..<6)
        #expect(rig.core.phase.mark?.text == "新")
        #expect(!rig.log.contains(.commit))
        #expect(doc.selectedRangeReads == reads)
        #expect(doc.protectedReads == 0)
    }
}

extension InterruptedTests {
    // The successful protected rows of ReturningWithAMarkResumesOnlyTheSameReading.
    // A replacement-capable client must finish even an edited mark without
    // disclosing it to the IME or replacing it with its former spelling.
    @Test(arguments: [false, true], [false, true])
    func protectedReturnEndsOnlyTheOriginalMark(live: Bool, changed: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう"))
        try rig.deactivate()
        let current = changed ? "あした" : "きょう"
        if changed { try doc.replace(current, cursor: 3..<3) }
        let reads = doc.selectedRangeReads
        doc.secure = true
        rig.clearLog()
        try rig.activate(doc)
        #expect(rig.writes.isEmpty)
        try rig.key(.character, scriptedReply("い"), character: "i")
        let end = try #require(DocumentRange(location: 4, length: 0))
        #expect(rig.writes.first?.target == .selection(end))
        #expect(rig.log.filter { $0 == .reset || $0 == .commit || $0 == .key || $0 == .mark }
                == [.reset, .commit, .key, .mark])
        #expect(doc.text == "前" + current + "い後")
        #expect(doc.mark == 4..<5)
        #expect(doc.selectedRangeReads == reads)
        #expect(doc.protectedReads == 0)
    }
}

extension InterruptedTests {
    @Test(arguments: [false, true], [false, true])
    func protectionDuringFailedReplayPreservesTheApplicationsSpelling(live: Bool, changed: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("日本"))
        try #require(doc.mark == 1..<3)
        rig.clearLog()
        rig.duringSend = { driver in
            try #require(driver.log.last == .key)
            if changed { try doc.replace("東京", cursor: 2..<2) }
            doc.secure = true
        }
        let answer = try rig.key(.return, failed)
        #expect(answer == .consumed)
        let surviving = changed ? "前東京" : "前日本"
        try #require(doc.text == surviving + "後" && doc.mark == 1..<3)
        #expect(rig.writes.isEmpty)
        let reads = (doc.selectedRangeReads, doc.textReads)
        let next = try rig.press(.text("い"), character: "i")
        #expect(next == .consumed)
        #expect(rig.requests.last?.context.text == .protected)
        #expect(doc.text == surviving + "い後")
        #expect(doc.mark == 3..<4)
        #expect(doc.selection == 4..<4)
        try rig.press(.enter)
        #expect(doc.text == surviving + "い後")
        #expect(doc.mark == nil)
        #expect(doc.selectedRangeReads == reads.0)
        #expect(doc.textReads == reads.1)
        #expect(rig.session.commits == 1)
        #expect(rig.session.lastCommit == nil)
        #expect(rig.log.filter { $0 == .key }.count == 3)
    }
}

extension ResilienceTests {
    @Test(arguments: [false, true])
    func reactivationDuringSendInvalidatesTheSeparateSelection(live: Bool) throws {
        try InterruptedTests().checkSeparateSelection(live: live, host: .reactivate)
    }

    @Test(arguments: [false, true])
    func keyDuringFailedReplayStartsAnotherMark(live: Bool) throws {
        try InterruptedTests().checkReplay(live: live, changed: true)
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

    enum AfterFinish: CaseIterable { case ended, unavailable, protectionChanged }

    @Test(arguments: [false, true], AfterFinish.allCases)
    func firstCharacterRequiresAnEndAfterAStaleMark(live: Bool, report: AfterFinish) throws {
        for reconnect in [false, true] {
            let rig = try CoreRig(live: live)
            let doc = rig.document
            try rig.press(.text("日本"))
            if reconnect {
                rig.replyIfKeySent = failed
            } else {
                try rig.activate(FakeDocument("別欄"))
                try rig.activate(doc)
            }
            try #require(doc.mark == 1..<3)
            let old = doc.underline
            rig.clearLog()
            rig.nextWriteApplies = report != .unavailable
            rig.afterWrite = { _ in
                doc.reportedMark = old
                doc.onMarkRead = {
                    doc.onMarkRead = {
                        doc.onMarkRead = nil
                        doc.reportedMark = report == .unavailable ? .unavailable : nil
                        if report == .protectionChanged { doc.secure = true }
                    }
                }
            }
            let answer = try rig.press(.text("い"), character: "i")
            doc.onMarkRead = nil
            doc.reportedMark = nil
            #expect(answer == .consumed)
            #expect(!rig.log.contains(.delegate))
            let actions = rig.log.filter { $0 == .commit || $0 == .key || $0 == .mark }
            let start: [CoreRig.Action] = reconnect ? [.key, .commit] : [.commit]
            if report == .ended {
                #expect(actions == start + [.key, .mark])
                try #require(doc.text == "前日本い後" && doc.mark == 3..<4 && doc.selection == 4..<4)
                try rig.press(.text("う"), character: "u")
                #expect(doc.text == "前日本いう後" && doc.mark == 3..<5 && doc.selection == 5..<5)
                try rig.press(.enter)
                #expect(doc.text == "前日本いう後" && doc.mark == nil)
                #expect(rig.session.commits == 1)
            } else {
                #expect(actions == start)
                #expect(rig.outcomes == [report == .unavailable ? .unconfirmed : .targetChanged])
                #expect(doc.text == "前日本後")
                #expect(doc.mark == (report == .unavailable ? 1..<3 : nil))
                #expect(rig.session.commits == 0)
            }
        }
    }

    @Test(arguments: [false, true])
    func protectedRemainderDoesNotRestoreAnUnconfirmedSpelling(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.press(.text("この箸"))
        rig.afterWrite = { rig in
            rig.afterWrite = { _ in
                try #require(doc.markedText == "箸")
                try doc.replace("橋", at: 3..<4, cursor: 1..<1)
                doc.secure = true
            }
        }
        try rig.key(.other, scriptedReply("箸", commit: "この"))
        try #require(doc.text == "前この橋後" && doc.markedText == "橋")
        let reads = (doc.selectedRangeReads, doc.textReads)
        try rig.press(.text("い"), character: "i")
        #expect(doc.text == "前この橋い後")
        #expect(doc.selectedRangeReads == reads.0 && doc.textReads == reads.1)
    }
}

extension InterruptedTests {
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

    // Re-read the field after the protected write has completed, not while
    // the SDK is still carrying out or verifying that write.
    @Test(arguments: [false, true], [false, true])
    func retryKeepsProtectionObservedByTheFailedKey(live: Bool, releases: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("あい", live: live))
        try #require(doc.secure && doc.text == "前あい後" && doc.mark == 1..<3)
        try #require(rig.requests.map(\.context.text) == [.protected])
        let originalReads = (selection: doc.selectedRangeReads, text: doc.textReads)
        rig.clearLog()

        let observe = try finishProtectedReplayMark(in: rig)
        try #require(doc.secure && doc.text == "前あい後" && doc.mark == nil && doc.selection == 3..<3)
        #expect(doc.selectedRangeReads == originalReads.selection && doc.textReads == originalReads.text)
        doc.secure = !releases
        let observation = doc.observation
        switch (releases, observation) {
        case (true, .normal(.absent, .value)), (false, .protected(.absent)): break
        default: throw CoreRig.Failure.unexpectedCommand
        }
        guard case .perform(.send(let retry)) = rig.step(.host(observe, .observed(observation))),
              case .key = retry.kind, rig.core.beginRequest(retry) else { throw CoreRig.Failure.invalidRequest }
        #expect(rig.requests.first?.token == retry.token && rig.requests.first?.id != retry.id)
        #expect(retry.context.text == .protected && retry.precedingLength == nil)
        let response = rig.accept(scriptedReply("う", live: live), for: retry,
                                  protection: doc.secure ? .protected : .normal)
        let answer = try rig.drive(response, reply: nil, then: nil)
        #expect(answer == .consumed)
        #expect(rig.requests.map(\.context.text) == [.protected, .protected])
        #expect(rig.requests.allSatisfy { $0.context.settings.liveConversion == live && $0.precedingLength == nil })
        #expect(rig.log.filter { $0 == .mark || $0 == .commit || $0 == .delegate } == [.mark])
        #expect(doc.text == "前あいう後" && doc.mark == 3..<4 && doc.selection == 4..<4)
        #expect(doc.textReads == originalReads.text)
        if !releases { #expect(doc.selectedRangeReads == originalReads.selection) }
    }

    private func finishProtectedReplayMark(in rig: CoreRig) throws -> Token {
        let doc = rig.document
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.send(let request)) = rig.step(.host(token, .observed(doc.observation))),
              case .key = request.kind, rig.core.beginRequest(request) else { throw CoreRig.Failure.invalidRequest }
        try #require(request.context.text == .protected)
        let result = rig.accept(failed, for: request, protection: .protected)
        guard case .perform(.recover(let owner, let query)) = rig.step(result),
              case .perform(.write(let plan)) = rig.step(.host(owner, .recovered(rig.resolve(query)))) else {
            throw CoreRig.Failure.unexpectedCommand
        }
        let span = try #require(DocumentRange(location: 1, length: 2))
        try #require(plan.target == .selection(span) && plan.protection == .protected)
        // Use the same protected destination proof and controlled document
        // write as CoreRig, without changing the process's actual protection.
        let host = HostAdapter(capabilities: rig.core.capabilities) { doc.secure }
        let destination = host.recoveryDestination(plan, client: DocumentClient(doc)) {
            rig.core.isCurrent(plan.token) && doc.secure
        }
        guard case .some(.protected) = destination, case .commit("あい") = plan.action,
              case .issued(let permit) = rig.core.issuePermit(plan) else { throw CoreRig.Failure.unauthorizedWrite }
        try doc.write(permit)
        try #require(doc.secure && EditProof.noMark(doc.underline))
        var next = rig.step(.wrote(plan, .confirmed))
        if case .perform(.present(let token, .hideCandidates)) = next {
            next = rig.step(.host(token, .presented(succeeded: true)))
        }
        guard case .perform(.observe(let retry)) = next else { throw CoreRig.Failure.unexpectedCommand }
        return retry
    }
}

// #312: the mark report right after a write that ends an interrupted mark.
// Both recovery writes go through EditProof.recoveryEnd. Each row pairs a
// field that applies the write with one that ignores it and keeps its mark,
// and only the reports after the write differ.
extension InterruptedTests {
    enum EndAnswer: CaseIterable { case raises, positiveThenEnded, positiveThenRaises, hidden, hiddenThenOwn }

    // The answers after the write. A raising query stands for a host whose
    // markedRange throws (TitiqFaultClient); FakeDocument can only
    // answer, and its unavailable answer is both NSNotFound (hidden).
    // Returns how many queries raised, to show the raising rows reached it.
    private func answerAfterWrite(_ rig: CoreRig, _ answer: EndAnswer, length: Int) -> () -> Int {
        let doc = rig.document
        var raising = false
        var raised = 0
        rig.markQueryRaises = {
            defer { raising = false }
            if raising { raised += 1 }
            return raising
        }
        rig.afterWrite = { _ in
            switch answer {
            case .raises:
                raising = true
            case .positiveThenEnded:
                // The first answer still names a mark of the old length; the
                // second is the field's own answer.
                doc.reportedMark = .reportedMark(location: 1, length: length)
                doc.onMarkRead = {
                    doc.onMarkRead = { doc.onMarkRead = nil; doc.reportedMark = nil }
                }
            case .positiveThenRaises:
                doc.reportedMark = .reportedMark(location: 1, length: length)
                doc.onMarkRead = { doc.onMarkRead = nil; raising = true }
            case .hidden:
                doc.reportedMark = .unavailable
            case .hiddenThenOwn:
                // Hidden once, then the field's own answer: the mark it kept
                // when it ignored the write.
                doc.reportedMark = .unavailable
                doc.onMarkRead = {
                    doc.onMarkRead = { doc.onMarkRead = nil; doc.reportedMark = nil }
                }
            }
        }
        return { raised }
    }

    private func stopAnswering(_ rig: CoreRig) {
        rig.afterWrite = nil
        rig.markQueryRaises = nil
        rig.document.onMarkRead = nil
        rig.document.reportedMark = nil
    }

    // .finish: the first character after a field switch commits the old mark
    // explicitly. Only an ended mark proves it went. Both NSNotFound twice,
    // the answer of TextEdit after a correct write, is still taken (the limit
    // in docs/titiq_swift_design.md); an ignored write with the same answers
    // cannot be told apart and is left to #297.
    @Test(arguments: [false, true], EndAnswer.allCases)
    func finishingAMarkNeedsAnEndedReport(live: Bool, answer: EndAnswer) throws {
        for (applies, next) in [(true, "う"), (false, "う"), (true, "い"), (false, "い")] {
            if answer == .hidden && !applies { continue }
            let rig = try CoreRig(live: live)
            let doc = rig.document
            try rig.press(.text("日本"))
            try rig.activate(FakeDocument("別欄"))
            try rig.activate(doc)
            try #require(doc.mark == 1..<3)
            rig.clearLog()
            rig.nextWriteApplies = applies
            let raised = answerAfterWrite(rig, answer, length: 2)
            let first = try rig.press(.text("い"), character: "i")
            #expect(raised() == (answer == .raises || answer == .positiveThenRaises ? 1 : 0))
            stopAnswering(rig)
            #expect(first == .consumed)
            #expect(!rig.log.contains(.delegate))
            let ended = answer == .hidden || ([EndAnswer.positiveThenEnded, .hiddenThenOwn].contains(answer) && applies)
            // The first outcome is the recovery write; a mark may follow.
            #expect(rig.outcomes.first == (ended ? .confirmed : .unconfirmed), "\(applies) \(next)")
            if ended {
                #expect(doc.text == "前日本い後" && doc.mark == 3..<4)
            } else {
                // Nothing follows the unproven end: no "い" is written over
                // or after a mark that may still be there.
                #expect(rig.log.filter { $0 == .key || $0 == .mark } == [])
                #expect(doc.text == "前日本後")
                #expect(doc.mark == (applies ? nil : 1..<3))
                #expect(rig.session.commits == 0)
            }
            let typed = (ended ? "い" : "") + (next == "う" ? "う" : "い")
            try rig.press(.text(next), character: next == "う" ? "u" : "i")
            #expect(doc.text == "前日本" + typed + "後", "\(applies) \(next)")
            #expect(doc.mark == 3..<(3 + typed.utf16.count))
            try rig.press(.enter)
            #expect(doc.text == "前日本" + typed + "後" && doc.mark == nil, "\(applies) \(next)")
        }
    }

    // .endProtected: the first protected character after a click ends the
    // anchored mark with an empty insertion. The same answers decide it, but
    // both NSNotFound twice was never its end. Unproven, the key goes to the
    // application (Recovery.recoveryWritten), unlike .finish.
    @Test(arguments: [false, true], EndAnswer.allCases)
    func endingAProtectedMarkNeedsAnEndedReport(live: Bool, answer: EndAnswer) throws {
        for applies in [true, false] {
            let rig = try CoreRig(live: live)
            let doc = rig.document
            try rig.key(.character, scriptedReply("きょう", live: live))
            try rig.notify(.click(rig.owner))
            try #require(doc.mark == 1..<4)
            rig.clearLog()
            doc.secure = true
            rig.nextWriteApplies = applies
            let raised = answerAfterWrite(rig, answer, length: 3)
            rig.replyIfKeySent = scriptedReply("い", live: live)
            // Inspect the answer before the host handles a native key.
            let first = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
            stopAnswering(rig)
            #expect(raised() == (answer == .raises || answer == .positiveThenRaises ? 1 : 0))
            let ended = [EndAnswer.positiveThenEnded, .hiddenThenOwn].contains(answer) && applies
            #expect(rig.outcomes.first == (ended ? .confirmed : .unconfirmed), "\(applies)")
            if ended {
                #expect(first == .consumed)
                #expect(doc.text == "前きょうい後" && doc.mark == 4..<5)
            } else {
                #expect(first == .passThrough)
                #expect(!rig.log.contains(.key))
                #expect(doc.text == "前きょう後")
                #expect(doc.mark == (applies ? nil : 1..<4))
            }
            #expect(rig.requests.allSatisfy { $0.context.text == .protected })
        }
    }
}

// #312: answers no fake field can give, such as a range that is not one.
struct RecoveryEndTests {
    private let none = NSNotFound
    private func end(_ raw: NSRange?, finish: Bool = true, after first: NSRange? = nil) -> EditProof.RecoveryEnd {
        EditProof.recoveryEnd(raw, takesHidden: finish, after: first)
    }

    @Test(arguments: [false, true])
    func eachAnswer(finish: Bool) {
        let ended = NSRange(location: none, length: 0)
        let hidden = NSRange(location: none, length: none)
        let mark = NSRange(location: 1, length: 2)
        let invalid = NSRange(location: none, length: 5)
        #expect(end(nil, finish: finish) == .open)
        #expect(end(invalid, finish: finish) == .open)
        #expect(end(ended, finish: finish) == .ended)
        #expect(end(NSRange(location: 3, length: 0), finish: finish) == .ended)
        #expect(end(mark, finish: finish) == .askAgain)
        #expect(end(hidden, finish: finish) == .askAgain)
        for first in [mark, hidden] {
            #expect(end(ended, finish: finish, after: first) == .ended)
            #expect(end(mark, finish: finish, after: first) == .open)
            #expect(end(nil, finish: finish, after: first) == .open)
            #expect(end(invalid, finish: finish, after: first) == .open)
        }
        #expect(end(hidden, finish: finish, after: mark) == .open)
        #expect(end(hidden, finish: finish, after: hidden) == (finish ? .ended : .open))
    }
}
