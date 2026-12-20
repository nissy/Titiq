// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// #312: the mark report right after a write that ends an interrupted mark.
// Both recovery writes go through EditProof.recoveryEnd. Each row pairs a
// field that applies the write with one that ignores it and keeps its mark,
// and only the reports after the write differ. eachAnswer adds the answers no
// fake field can give, such as a range that is not one.
@MainActor
struct RecoveryEndTests: InterruptedFixture {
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
            rig.converter.replyIfKeySent = scriptedReply("い", live: live)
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
