// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A field with no usable length keeps the committed first part marked with
// the rest (#211): one edit, committed once.
@MainActor
struct HeldPrefixTests: CombinedCommitFixture {
    // A: WebKit answers the length 0 (#211). The committed prefix stays
    // marked with the rest; Return commits all of it once.
    @Test(arguments: [false, true])
    func webkitKeepsTheWholeTextMarked(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        let reply = scriptedReply("いい天気", commit: "今日は", live: live)
        #expect(try rig.key(.other, reply, character: "n") == .consumed)
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.markedText == "今日はいい天気")
        #expect(!rig.log.contains(.commit))
        // The rest can still be converted.
        #expect(try rig.key(.space, scriptedReply("いい転機", live: live)) == .consumed)
        #expect(doc.markedText == "今日はいい転機")
        #expect(try rig.key(.return, scriptedReply("", commit: "いい転機", live: live)) == .consumed)
        #expect(doc.text == "前今日はいい転機後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    // A length change can be a real edit. Even an unchanged mark range
    // is insufficient to hold the prefix over someone else's text (#348).
    @Test(arguments: [false, true])
    func changedTextAtTheOriginalMarkStopsTheWholeSplit(live: Bool) throws {
        let rig = try converted(.clause, in: .ordinary, live: live)
        rig.beforeWrite = { field in
            let original = field.document.mark
            try field.document.replace("別の文章です。追加", cursor: 7..<7)
            field.document.mark = original
        }
        try split(rig, .clause, commits: 0)
        #expect(!rig.log.contains(.mark))
        #expect(rig.document.text == "前別の文章です。追加後")
    }

    // The application asks for a commit, e.g. when it loses focus: the
    // session returns only the rest, and the held prefix goes ahead of it.
    @Test(arguments: [false, true])
    func webkitSubmitKeepsTheCommittedPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        try rig.notify(.submit(rig.owner), reply: scriptedReply("", commit: "いい天気", live: live))
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
    }

    // Protection turns on or off while the second Ctrl+N is sent: the
    // split is blocked, so the held prefix and the rest commit once (#257).
    @Test(arguments: [false, true], [false, true])
    func webkitHeldSplitBlockedByProtectionCommitsOnce(live: Bool, startsSecure: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(doc.markedText == "今日はいい天気")
        doc.secure = startsSecure
        rig.clearLog()
        rig.duringSend = { _ in doc.secure = !startsSecure }
        _ = try rig.key(.other, scriptedReply("天気", commit: "いい", live: live), character: "n")
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.log.contains(.reset))
    }

    // The candidate window and the ruby are measured after the held prefix.
    @Test(arguments: [false, true])
    func webkitCandidatesAreShownAfterTheHeldPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.space, scriptedReply("いい転機", live: live))
        #expect(rig.display.held.last == 3)
        _ = try rig.key(.return, scriptedReply("", commit: "いい転機", live: live))
        _ = try rig.key(.character, scriptedReply("あ", live: live), character: "a")
        #expect(rig.display.held.last == 0)
    }

    // Returning to the field redraws the list after the held prefix too.
    @Test(arguments: [false, true])
    func webkitRedisplayAfterReturningKeepsTheHeldOffset(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.space, scriptedReply("いい転機", live: live))
        try rig.deactivate()
        rig.display.held.removeAll()
        try rig.activate(rig.document)
        #expect(!rig.display.held.isEmpty)
        #expect(rig.display.held.allSatisfy { $0 == 3 })
    }

    // A commit the application asks for, with no reply, writes the whole
    // held mark only over the original mark (#211).
    @Test(arguments: [false, true])
    func webkitUnansweredSubmitRequiresTheWholeOriginalMark(live: Bool) throws {
        for changed in [1..<3, 2..<5] {
            let rig = try converted(.clause, in: .webkit, live: live)
            let doc = rig.document
            _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
            #expect(doc.markedText == "今日はいい天気")
            rig.clearLog()
            rig.duringSend = { _ in doc.mark = changed }
            try rig.notify(.submit(rig.owner), reply: scriptedReply(sent: false, error: nil))
            #expect(doc.text == "前今日はいい天気後")
            #expect(doc.mark == changed)
            #expect(!rig.log.contains(.commit))
        }
    }

    // Backspace that empties the rest commits the held prefix alone.
    @Test(arguments: [false, true])
    func webkitEmptiedRestCommitsTheHeldPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(try rig.key(.delete, scriptedReply("", live: live)) == .consumed)
        #expect(doc.text == "前今日は後")
        #expect(doc.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
    }

    // A tool's result while a prefix is held commits after the prefix.
    @Test(arguments: [false, true])
    func webkitToolResultKeepsTheHeldPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        try rig.notify(.toolResult(rig.owner, scriptedReply("", commit: "いい天気", live: live)))
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
    }

    // Undo after a held commit takes back only the session's last commit,
    // as after Ctrl+N and Return in a field with a length.
    @Test(arguments: [false, true])
    func webkitUndoTargetsOnlyTheLastCommit(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.return, scriptedReply("", commit: "いい天気", undoID: 7, live: live))
        let target = try #require(rig.core.phase.undoTarget)
        #expect(target.text == "いい天気")
        #expect(target.span == DocumentRange(location: 4, length: 4))
    }

    // Backspace continues learning rollback only in the last clause (#442).
    @Test(arguments: [false, true], [nil, UInt64(7)])
    func webkitDeleteCannotContinueInTheHeldPrefix(live: Bool, undoID: UInt64?) throws {
        for moved in [false, true] {
            let rig = try converted(.clause, in: .webkit, live: live)
            let doc = rig.document
            try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
            try #require(doc.markedText == "今日はいい天気")
            try rig.key(.return, scriptedReply(commit: "いい天気", undoID: undoID, live: live))
            try #require(doc.mark == nil && doc.text == "前今日はいい天気後")
            try #require(rig.key(.delete, scriptedReply(consumed: false)) == .passThrough)
            try #require(doc.text == "前今日はいい天後" && doc.selection == 7..<7)
            let announced = rig.core.revision
            if moved { doc.selection = 3..<3 }
            try rig.key(.character, scriptedReply("あ", live: live))
            let sent = try #require(rig.requests.last)
            #expect((sent.revision != announced) == moved)
            #expect(doc.text == (moved ? "前今日あはいい天後" : "前今日はいい天あ後"))
        }
    }

    // A held prefix belongs to its edit: after leaving the field, typing
    // over a separate selection starts a new edit without it.
    @Test(arguments: [false, true])
    func webkitHeldPrefixStaysWithItsEdit(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(rig.core.phase.mark?.held == 3)
        try rig.deactivate()
        doc.reportedMark = .unavailable
        doc.selection = 8..<9
        rig.clearLog()
        try rig.activate(doc)
        let answer = try rig.drive(.key(rig.owner, .character), reply: scriptedReply("い", live: live), then: nil)
        #expect(answer == .consumed)
        let range = try #require(DocumentRange(location: 8, length: 1))
        #expect(rig.writes.map(\.target) == [.selection(range)])
        #expect(doc.text == "前今日はいい天気い")
        #expect(rig.core.phase.mark?.text == "い")
        #expect(rig.core.phase.mark?.held == 0)
    }

    // Two prefixes in a row, then the last clause changes and commits.
    @Test(arguments: [false, true])
    func webkitHeldPrefixesAccumulate(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        _ = try rig.key(.other, scriptedReply("天気", commit: "いい", live: live), character: "n")
        #expect(doc.markedText == "今日はいい天気")
        _ = try rig.key(.space, scriptedReply("転機", live: live))
        #expect(doc.markedText == "今日はいい転機")
        _ = try rig.key(.return, scriptedReply("", commit: "転機", live: live))
        #expect(doc.text == "前今日はいい転機後")
    }

    // Escape cancels only the rest; the session committed the prefix.
    @Test(arguments: [false, true])
    func webkitEscapeKeepsTheCommittedPrefix(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        #expect(try rig.key(.escape, scriptedReply("", live: live)) == .consumed)
        #expect(doc.text == "前今日は後")
        #expect(doc.mark == nil)
    }

    // Keeping the prefix marked still replaces only the original mark: one
    // the application cut or moved during the call is left alone (#211).
    @Test(arguments: [false, true])
    func webkitHoldRequiresTheWholeOriginalMark(live: Bool) throws {
        for changed in [1..<3, 2..<5] {
            let rig = try converted(.clause, in: .webkit, live: live)
            let doc = rig.document
            rig.duringSend = { _ in doc.mark = changed }
            _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
            #expect(doc.text == "前今日はいい天気後")
            #expect(doc.mark == changed)
            #expect(!rig.log.contains(.commit))
            #expect(!rig.log.contains(.mark))
        }
    }

    // A new key after Ctrl+N starts a new edit: the held prefix ends with
    // the old one, and Escape in the new edit leaves it committed.
    @Test(arguments: [false, true])
    func webkitNewKeyEndsTheHeldEdit(live: Bool) throws {
        let rig = try converted(.clause, in: .webkit, live: live)
        let doc = rig.document
        _ = try rig.key(.other, scriptedReply("いい天気", commit: "今日は", live: live), character: "n")
        let edit = rig.core.phase.mark?.version.edit
        let typed = scriptedReply("あ", commit: "いい天気", live: live, replayKeyAfterCommit: true)
        #expect(try rig.key(.character, typed, character: "a") == .consumed)
        #expect(doc.text == "前今日はいい天気あ後")
        #expect(doc.markedText == "あ")
        #expect(rig.core.phase.mark?.held == 0)
        #expect(rig.core.phase.mark?.version.edit != edit)
        #expect(try rig.key(.escape, scriptedReply("", live: live)) == .consumed)
        #expect(doc.text == "前今日はいい天気後")
        #expect(doc.mark == nil)
    }
}
