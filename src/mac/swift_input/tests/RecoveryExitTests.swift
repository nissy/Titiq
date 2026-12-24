// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// #435: a mark, or a split's rest, that cannot be settled stops one key at
// most. The answers of Chrome are those of the VM traces of 2026-12-23.
@MainActor
struct RecoveryExitTests: RemainderFixture {
    // The keys that commit an interrupted word and do nothing more.
    nonisolated static let committing: [KeyKind] = [.return, .space, .escape, .tab, .arrow, .other]

    // Chrome answers no text and the length 0 while a mark is shown. After a
    // switch of applications it keeps the highlighted clause selected.
    // finished: it ends the word as the user leaves, and goes on reporting the
    // mark until the next write (VM trace s6cl/s6one2-chrome/pre-ce-a1r:
    // compositionend at line 17 of the events, the mark {0, 1} without a
    // selection at 157 and 163 of the trace).
    private func chrome(_ live: Bool, clause: Range<Int>, finished: Bool = false) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        doc.readable = false
        doc.reportedLength = 0
        try rig.key(.space, scriptedReply("今日は晴れ", live: live))
        try #require(doc.mark == 1..<6)
        doc.selection = clause
        try rig.deactivate()
        if finished {
            doc.mark = nil
            doc.reportedSelection = .absent
            doc.reportedMark = .reportedMark(location: 1, length: 5)
            doc.onReplaced = { [unowned doc] _, _ in doc.reportedMark = nil }
        }
        try rig.activate(doc)
        doc.reportedSelection = nil
        rig.clearLog()
        rig.afterWrite = { _ in
            doc.readable = true
            if !clause.isEmpty { doc.selection = clause }
        }
        return rig
    }

    // It then names the start of the word as the place of the next mark,
    // which really stands after it. The clause is reported as selected only
    // while the word is marked: after a first part committed from {1, 3} the
    // caret {4, 0} came back (VM trace cS-chrome/mid-ce-cont, 1597 and 1619).
    private func reportAtStart(_ doc: FakeDocument) {
        doc.onMarkRead = { [unowned doc] in
            doc.reportedMark = doc.mark.map { .reportedMark(location: 1, length: $0.count) }
        }
        doc.reportedSelection = .reportedMark(location: 6, length: 1)
        doc.onReplaced = { [unowned doc] _, _ in
            if doc.mark == nil { doc.reportedSelection = nil }
        }
    }

    @Test(arguments: [false, true], [1..<4, 4..<6, 1..<6, 6..<6])
    func chromeGoesOnAfterTheWord(live: Bool, clause: Range<Int>) throws {
        let rig = try chrome(live, clause: clause, finished: true)
        let doc = rig.document
        #expect(try rig.key(.character, scriptedReply("い", live: live)) == .consumed)
        #expect(doc.text == "前今日は晴れい後" && doc.mark == 6..<7)
        // With nothing selected the place cannot be told, and Titiq lets go
        // of the word the application finished.
        #expect(rig.log.filter { $0 == .commit }.count == (clause.isEmpty ? 0 : 1))
        if !clause.isEmpty { reportAtStart(doc) }
        #expect(try rig.key(.character, scriptedReply("いろ", live: live)) == .consumed)
        #expect(doc.text == "前今日は晴れいろ後" && doc.mark == 6..<8)
        #expect(try rig.key(.space, scriptedReply("色", live: live)) == .consumed)
        #expect(doc.text == "前今日は晴れ色後" && doc.mark == 6..<7)
        #expect(try rig.key(.return, scriptedReply(commit: "色", live: live)) == .consumed)
        #expect(doc.text == "前今日は晴れ色後" && doc.mark == nil)
        #expect(!rig.log.contains(.delegate))
    }

    // A part of that next word is committed while its place is not known.
    @Test(arguments: [false, true], [false, true])
    func chromeSplitsTheNextWord(live: Bool, replay: Bool) throws {
        let rig = try chrome(live, clause: 1..<4)
        let doc = rig.document
        try rig.key(.character, scriptedReply("い", live: live))
        reportAtStart(doc)
        try rig.key(.character, scriptedReply("色見本", live: live))
        let reply = scriptedReply("見本", commit: "色", live: live, replayKeyAfterCommit: replay)
        try rig.key(replay ? .character : .other, reply)
        #expect(doc.text == "前今日は晴れ色見本後")
        if replay {
            let next = scriptedReply("い", commit: "見本", live: live, replayKeyAfterCommit: true)
            try rig.key(.character, next)
            #expect(doc.text == "前今日は晴れ色見本い後" && !rig.core.hasRemainder)
            return
        }
        try rig.key(.return, scriptedReply(commit: "見本", live: live))
        #expect(doc.text == "前今日は晴れ色見本後" && doc.mark == nil)
    }

    @Test(arguments: [false, true], Self.committing)
    func chromeCommitsTheWordAndNoMore(live: Bool, key: KeyKind) throws {
        for clause in [1..<4, 6..<6] {
            let rig = try chrome(live, clause: clause, finished: true)
            let doc = rig.document
            #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .consumed)
            #expect(doc.text == "前今日は晴れ後" && doc.mark == nil && rig.core.phase.mark == nil)
            #expect(rig.writes.count == (clause.isEmpty ? 0 : 1) && !rig.log.contains(.key))
            // The part still selected is Titiq's own word, not the user's choice.
            #expect(try rig.key(.character, scriptedReply("い", live: live)) == .consumed)
            #expect(doc.text == "前今日は晴れい後" && doc.mark == 6..<7)
        }
    }

    // Not seen in Chrome: a field that keeps the word marked, and answers all
    // else as Chrome does. Its selection stayed with the word while the user
    // was away, so the word is still Titiq's to commit.
    @Test(arguments: [false, true], Self.committing)
    func aWordStillMarkedIsCommitted(live: Bool, key: KeyKind) throws {
        let rig = try chrome(live, clause: 6..<6)
        let doc = rig.document
        #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .consumed)
        #expect(doc.text == "前今日は晴れ後" && doc.mark == nil && rig.writes.count == 1)
        #expect(!rig.log.contains(.delegate) && rig.core.phase.mark == nil)
        #expect(try rig.key(.character, scriptedReply("い", live: live)) == .consumed)
        #expect(doc.text == "前今日は晴れい後" && doc.mark == 6..<7)
    }

    @Test(arguments: [false, true])
    func aLetterAfterAWordStillMarkedFollowsIt(live: Bool) throws {
        let rig = try chrome(live, clause: 6..<6)
        #expect(try rig.key(.character, scriptedReply("い", live: live)) == .consumed)
        #expect(rig.document.text == "前今日は晴れい後" && rig.document.mark == 6..<7)
        #expect(rig.writes.count == 2)
    }

    // After a click, or a caret elsewhere, the selection is the user's own.
    @Test(arguments: [false, true], [false, true])
    func aSelectionMadeLaterIsReplaced(live: Bool, click: Bool) throws {
        let rig = try chrome(live, clause: 1..<4)
        let doc = rig.document
        _ = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
        rig.afterWrite = nil
        if click { try rig.notify(.click(rig.owner)) } else { doc.selection = 0..<4 }
        try rig.key(.character, scriptedReply("い", live: live))
        #expect(doc.text == (click ? "前い晴れ後" : "い晴れ後"))
    }

    // The next word has no known place: another click must not hand its
    // underline to the application with the key.
    @Test(arguments: [false, true])
    func theNextWordSurvivesAClick(live: Bool) throws {
        let rig = try chrome(live, clause: 1..<4)
        let doc = rig.document
        try rig.key(.character, scriptedReply("い", live: live))
        rig.afterWrite = nil
        reportAtStart(doc)
        try rig.notify(.click(rig.owner))
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .consumed)
        rig.beforeWrite = { [unowned doc] _ in doc.reportedSelection = nil }
        try rig.key(.character, scriptedReply("ろ", live: live))
        #expect(doc.text == "前今日は晴れいろ後" && !rig.log.contains(.delegate))
    }

    // The mode keys leave what a stopped key left, and still switch.
    @Test(arguments: [false, true], [Trouble.reportedElsewhere, .contradicted])
    func aModeKeyLeavesAfterAStoppedKey(live: Bool, trouble: Trouble) throws {
        let rig = try unsettled(live, trouble)
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .consumed)
        try #require(rig.core.phase.stopped)
        _ = try rig.drive(.key(rig.owner, .eisu), reply: nil, then: nil)
        #expect(rig.core.phase.mark == nil && rig.core.mode == .direct, "\(rig.core.mode)")
    }

    // One that can end the word where it stands does so first.
    @Test(arguments: [false, true])
    func aModeKeyCommitsTheWordItCanPlace(live: Bool) throws {
        let rig = try chrome(live, clause: 6..<6)
        let doc = rig.document
        doc.reportedLength = nil
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .consumed)
        try #require(rig.core.phase.stopped && rig.writes.isEmpty)
        _ = try rig.drive(.key(rig.owner, .eisu), reply: nil, then: nil)
        #expect(doc.text == "前今日は晴れ後" && doc.mark == nil && rig.writes.count == 1)
        #expect(rig.core.phase.mark == nil && rig.core.mode == .direct)
    }

    // The word was written, but the underline is still reported. The key that
    // only finishes the word does not reach the application as well.
    @Test(arguments: [false, true], Self.committing)
    func aFinishingKeyIsNotUsedTwice(live: Bool, key: KeyKind) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        try rig.deactivate()
        try rig.activate(doc)
        doc.readable = false
        doc.reportedLength = nil
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .consumed)
        rig.afterWrite = { _ in doc.reportedMark = .reportedMark(location: 1, length: 2) }
        #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .consumed)
        #expect(doc.text == "前日本後" && rig.core.phase.mark == nil && !rig.log.contains(.delegate))
    }

    // Only a field silent about its whole document is taken by the place of
    // the mark; one that answers a length may answer its text later.
    @Test(arguments: [false, true])
    func anUnreadableWordStopsOneKeyAndIsThenCommitted(live: Bool) throws {
        let rig = try chrome(live, clause: 6..<6)
        let doc = rig.document
        doc.reportedLength = nil
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .consumed)
        #expect(rig.writes.isEmpty && doc.mark == 1..<6)
        #expect(try rig.key(.character, scriptedReply("い", live: live)) == .consumed)
        #expect(doc.text == "前今日は晴れい後" && doc.mark == 6..<7)
    }

    enum Trouble: CaseIterable { case reportedElsewhere, contradicted, hidden }

    private func unsettled(_ live: Bool, _ trouble: Trouble) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        try rig.deactivate()
        try rig.activate(doc)
        switch trouble {
        // The place Chrome names, beside a mark that really is elsewhere.
        case .reportedElsewhere: doc.reportedMark = .reportedMark(location: 0, length: 2)
        case .contradicted: doc.answersRange = { NSRange(location: $0.location + 1, length: $0.length) }
        case .hidden: doc.reportedMark = .unavailable
        }
        rig.clearLog()
        return rig
    }

    // Nothing is written where the mark is not proven, and no key after the
    // first is stopped. Known limitation: the application still shows the
    // mark, so the key that goes on replaces it as it would a selection.
    @Test(arguments: [false, true], Trouble.allCases)
    func oneKeyAtMostIsStopped(live: Bool, trouble: Trouble) throws {
        for key in [KeyKind.character, .return, .space, .delete, .escape, .tab, .arrow] {
            let rig = try unsettled(live, trouble)
            var stopped = 0
            for _ in 0..<3 where rig.core.phase.mark != nil {
                rig.converter.replyIfKeySent = key == .character ? scriptedReply("い", live: live)
                    : scriptedReply(consumed: false)
                let requests = rig.requests.count
                let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
                guard answer == .consumed, !rig.requests[requests...].contains(where: \.isKey) else { break }
                stopped += 1
                #expect(rig.writes.allSatisfy { $0.target == .selection(DocumentRange(location: 1, length: 2)!) })
            }
            #expect(stopped <= 1, "\(key) stopped \(stopped)")
            #expect(!rig.log.contains(.commit) || rig.document.text.contains("日本"), "\(key)")
        }
    }

    // Shift alone, a shortcut and a click do not count as the stopped key.
    @Test(arguments: [false, true])
    func onlyAStoppedKeyCounts(live: Bool) throws {
        let rig = try unsettled(live, .reportedElsewhere)
        _ = try rig.drive(.modifier(rig.owner, .other), reply: nil, then: nil)
        _ = try rig.drive(.key(rig.owner, .unmapped), reply: nil, then: nil)
        try rig.notify(.click(rig.owner))
        #expect(rig.core.phase.mark != nil && !rig.core.phase.stopped)
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .consumed)
        #expect(rig.core.phase.stopped)
    }

    // The rest of a split is given up only when it still has no place.
    @Test(arguments: [false, true], [KeyKind.return, .space, .delete, .tab, .other])
    func theRestIsKeptWhileItCanBePlaced(live: Bool, key: KeyKind) throws {
        for (hidden, placed) in [(false, true), (true, true), (false, false)] {
            let rig = try unplaced(live)
            let doc = rig.document
            #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .consumed)
            #expect(pending(rig) == "箸" && rig.writes.isEmpty)
            if placed { doc.reportedSelection = nil }
            if hidden { doc.reportedMark = .unavailable }
            // Delete goes on once it has committed the hidden rest.
            let goesOn = hidden && key == .delete
            rig.converter.replyIfKeySent = goesOn ? scriptedReply(consumed: false)
                : scriptedReply(commit: "箸", live: live)
            let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(answer == (placed && !goesOn ? .consumed : .passThrough), "\(hidden) \(placed)")
            #expect(doc.text == (placed ? "前この箸後" : "前この後") && !rig.core.hasRemainder, "\(hidden) \(placed)")
        }
    }
}

extension RecoveryExitTests {
    // A key that types, deletes or switches the mode still does so at the
    // second key; Shift alone neither commits the rest nor ends its wait.
    @Test(arguments: [false, true], [KeyKind.character, .delete, .eisu, .kana])
    func theKeyAfterTheStoppedOneStillWorks(live: Bool, key: KeyKind) throws {
        for readable in [true, false] {
            let rig = try unplaced(live)
            let doc = rig.document
            doc.reportedMark = .unavailable
            doc.reportedSelection = readable ? nil : .unavailable
            _ = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil)
            _ = try rig.drive(.modifier(rig.owner, .other), reply: nil, then: nil)
            try #require(pending(rig) == "箸" && rig.writes.isEmpty)
            let requests = rig.requests.count
            rig.converter.replyIfKeySent = key == .character ? scriptedReply("い", live: live)
                : scriptedReply(consumed: false)
            let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(!rig.core.hasRemainder && doc.text.hasPrefix("前この"), "\(readable) \(doc.text)")
            let sent = rig.requests[requests...].contains { if case .resetContext = $0.kind { false } else { true } }
            // Kana in its own mode asks for nothing.
            #expect(sent || answer == .passThrough || key == .kana, "\(readable)")
            if key == .character, readable { #expect(doc.text == "前この箸い後") }
        }
    }
}

private extension Request {
    var isKey: Bool {
        if case .key = kind { return true }
        return false
    }
}
