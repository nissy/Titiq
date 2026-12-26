// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import Carbon
import Testing
import TitiqBridge
@testable import TitiqInput

// The application changed, moved or hid the interrupted mark: its own text
// stays, and nothing is read or written at a place no longer proven.
@MainActor
struct InterruptedMarkTests: InterruptedFixture {
    @Test(arguments: [false, true])
    func failedReplayKeepsTextChangedInsideTheApplicationsMark(live: Bool) throws {
        enum Report { case normal, atCaret, hidden, extended, missingStart }
        // The caret the reply asked for, and the one the application shows.
        struct Row { let report: Report; var requested = 2, actual = 2 }
        let rows = [
            Row(report: .normal), Row(report: .atCaret), Row(report: .atCaret, requested: 1),
            Row(report: .atCaret, requested: 1, actual: 1), Row(report: .normal, requested: 0, actual: 0),
            Row(report: .hidden), Row(report: .extended), Row(report: .missingStart)
        ]
        for row in rows {
            let (report, requested, actual) = (row.report, row.requested, row.actual)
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
                    let page = try #require(rig.display.page)
                    try rig.notify(.candidate(page.token, .init(list: page.list, kind: .select, category: .conversion,
                                                                id: 1, value: "今日は")), reply: failed)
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

    enum AfterFinish: CaseIterable { case ended, unavailable, protectionChanged }
}

extension InterruptedMarkTests {
    @Test(arguments: [false, true], AfterFinish.allCases)
    func firstCharacterRequiresAnEndAfterAStaleMark(live: Bool, report: AfterFinish) throws {
        for reconnect in [false, true] {
            let rig = try CoreRig(live: live)
            let doc = rig.document
            try rig.press(.text("日本"))
            if reconnect {
                rig.converter.replyIfKeySent = failed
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
}

extension InterruptedMarkTests {
    @Test(arguments: [false, true])
    func aNewEditInsideTheRecoveryQuerySurvives(live: Bool) throws {
        let rig = try interrupted(live)
        let doc = rig.document
        let reads = doc.selectedRangeReads
        rig.beforeHostCall = { [unowned doc] driver in
            doc.onMarkRead = { [unowned doc, unowned driver] in
                doc.onMarkRead = nil
                doc.mark = nil
                do { try driver.key(.character, scriptedReply("新", live: live)) } catch { Issue.record(error) }
            }
        }
        #expect(try rig.key(.character) == .consumed)
        #expect(doc.text == "前きょうは新後" && doc.mark == 5..<6)
        #expect(rig.core.phase.mark?.text == "新")
        #expect(rig.log.filter { $0 == .key }.count == 1 && !rig.log.contains(.commit))
        #expect(doc.selectedRangeReads == reads && doc.protectedReads == 0)
    }

    @Test(arguments: [false, true])
    func aStaleCandidateCannotChangeTheInterruptedWord(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        let page = samplePage(.conversion, ["今日は"], focus: 0)
        try rig.key(.character, scriptedReply("きょうは", candidates: page, live: live))
        let old = try #require(rig.display.page)
        let action = CandidateAction(list: old.list, kind: .select, category: .conversion, id: 0, value: "今日は")
        rig.duringSend = { _ in doc.secure = true }
        try rig.key(.return, failed)
        try #require(doc.mark == 1..<5 && rig.display.page == nil)
        let reads = doc.selectedRangeReads
        rig.clearLog()
        try rig.notify(.candidate(old.token, action))
        #expect(rig.requests.isEmpty && rig.display.page == nil)
        #expect(doc.text == "前きょうは後" && doc.markedText != "今日は")
        #expect(doc.selectedRangeReads == reads && doc.protectedReads == 0)
        try rig.notify(.submit(rig.owner))
        #expect(doc.text == "前きょうは後" && doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1 && !rig.log.contains(.candidate))
    }
}

extension InterruptedMarkTests {
    @Test(arguments: [false, true])
    func onlyReleasingShiftFinishesTheInterruptedWord(live: Bool) throws {
        final class Sink: NSObject, TitiqRendererSink {
            func receiveCandidate(_ action: TitiqCandidateAction, client: Any) {}
            func receiveToolResult(_ reply: TitiqKeyReply, client: Any) {}
        }
        let sink = Sink()
        let link = MozcLink(sink: sink)
        let rig = try interrupted(live)
        let doc = rig.document
        let reads = doc.selectedRangeReads
        func mapped(_ flags: NSEvent.ModifierFlags) throws -> KeyKind? {
            let event = NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: UInt16(kVK_Shift))
            return link.classify(link.map(try #require(event), mode: .hiragana))
        }
        #expect(try mapped(.shift) == nil)
        let release = try #require(try mapped([]))
        let result = try rig.drive(.modifier(rig.owner, release), reply: scriptedReply(consumed: true), then: nil)
        #expect(result == .consumed && rig.requests.map(\.context.text) == [.protected])
        #expect(doc.text == "前きょうは後" && doc.mark == nil)
        #expect(rig.writes.count == 1 && doc.selectedRangeReads == reads && doc.protectedReads == 0)
    }
}
