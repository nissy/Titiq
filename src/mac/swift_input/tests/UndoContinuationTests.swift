// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// #499: TextEdit goes on naming the end of a restored word as the start of
// its mark while the word is typed on, with the length of the mark now. The
// place it was proven at stays evidence for the same edit.
@MainActor
struct UndoContinuationTests {
    nonisolated static let tail = "後ろに十字以上ある本文。"

    private func restored(_ live: Bool, _ before: String) throws -> CoreRig {
        let start = before.utf16.count
        let doc = FakeDocument(before + Self.tail, selection: start..<start)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply(commit: "日本語", undoID: 42))
        let end = start + 3
        doc.onReplaced = { [unowned doc] _, _ in
            doc.reportedMark = doc.mark.map { .reportedMark(location: end, length: $0.count) }
        }
        try rig.undoLastCommit()
        try #require(rig.session.undos == 1 && doc.mark == start..<end)
        rig.clearLog()
        return rig
    }

    // A letter typed on; live conversion corrects it after the same key.
    private func typeOn(_ rig: CoreRig, _ live: Bool, _ reading: String, _ corrected: String) throws -> String {
        guard live else {
            try rig.key(.character, scriptedReply(reading, live: false))
            return reading
        }
        let poll = Reply.Callback(action: .correction, generation: 1, reading: reading, delayMilliseconds: 10)
        try rig.key(.character, scriptedReply(reading, callback: poll, live: true))
        try rig.fireTimer(scriptedReply(corrected, live: true))
        return corrected
    }

    @Test(arguments: [false, true], ["", "x"])
    func typingGoesOnInTheRestoredWord(live: Bool, before: String) throws {
        let rig = try restored(live, before)
        let doc = rig.document
        let words = [("日本語あ", "日本語亜"), ("日本語あい", "日本語愛"), ("日本語あいう", "日本語藍鵜")]
        for (reading, corrected) in words {
            let shown = try typeOn(rig, live, reading, corrected)
            #expect(doc.text == before + shown + Self.tail && doc.markedText == shown)
            #expect(!rig.log.contains(.reset), "\(reading)")
        }
        #expect(try rig.key(.return, scriptedReply(commit: "日本語愛", live: live)) == .consumed)
        #expect(doc.text == before + "日本語愛" + Self.tail && doc.mark == nil)
    }

    @Test(arguments: [KeyKind.return, .character, .delete, .space, .escape], ["", "x"])
    func eachKeyAfterOneLetterStillWorks(key: KeyKind, before: String) throws {
        for live in [false, true] {
            let rig = try restored(live, before)
            let doc = rig.document
            let shown = try typeOn(rig, live, "日本語あ", "日本語亜")
            let next = switch key {
            case .return: ""
            case .character: "日本語あい"
            case .space: "日本語阿"
            default: "日本語"
            }
            rig.converter.replyIfKeySent = key == .return ? scriptedReply(commit: shown, live: live)
                : scriptedReply(next, live: live)
            #expect(try rig.drive(.key(rig.owner, key), reply: nil, then: nil) == .consumed)
            #expect(doc.text == before + (key == .return ? shown : next) + Self.tail, "\(live)")
            #expect(doc.markedText == (key == .return ? nil : next) && !rig.log.contains(.reset), "\(live)")
            if key == .return {
                #expect(try rig.key(.return, scriptedReply(consumed: false)) == .passThrough)
            }
        }
    }

    // Only the correction is refused, as the caret is elsewhere for a moment:
    // the word stays, and the next Return only commits it.
    @Test(arguments: ["", "x"])
    func aRefusedCorrectionKeepsTheWord(before: String) throws {
        let rig = try restored(true, before)
        let doc = rig.document
        let poll = Reply.Callback(action: .correction, generation: 1, reading: "日本語あ", delayMilliseconds: 10)
        try rig.key(.character, scriptedReply("日本語あ", callback: poll, live: true))
        rig.beforeWrite = { _ in doc.reportedSelection = .reportedMark(location: 9, length: 0) }
        try rig.fireTimer(scriptedReply("日本語亜", live: true))
        doc.reportedSelection = nil
        #expect(doc.text == before + "日本語あ" + Self.tail)
        rig.converter.replyIfKeySent = scriptedReply(consumed: false)
        #expect(try rig.drive(.key(rig.owner, .return), reply: nil, then: nil) == .consumed)
        #expect(doc.text == before + "日本語あ" + Self.tail && doc.mark == nil)
        rig.converter.replyIfKeySent = nil
        #expect(try rig.key(.return, scriptedReply(consumed: false)) == .passThrough)
    }

    // The place it was proven at is named only while it still reads as ours.
    @Test(arguments: [false, true])
    func theProvenPlaceIsNotNamedOverAnotherText(withheld: Bool) throws {
        let rig = try restored(true, "x")
        let doc = rig.document
        let poll = Reply.Callback(action: .correction, generation: 1, reading: "日本語あ", delayMilliseconds: 10)
        try rig.key(.character, scriptedReply("日本語あ", callback: poll, live: true))
        rig.beforeWrite = { _ in doc.reportedSelection = .reportedMark(location: 9, length: 0) }
        try rig.fireTimer(scriptedReply("日本語亜", live: true))
        doc.reportedSelection = nil
        if withheld { doc.readable = false } else { doc.reportedText = "x別の文字" + Self.tail }
        rig.clearLog()
        #expect(try rig.drive(.key(rig.owner, .return), reply: nil, then: nil) == .consumed)
        #expect(rig.writes.isEmpty && doc.text == "x日本語あ" + Self.tail)
    }

    // #264: from the proven place too, a mark whose caret did not follow is
    // not the same edit.
    @Test(arguments: [false, true])
    func aMarkWhoseCaretIsElsewhereIsNotContinued(live: Bool) throws {
        let rig = try restored(live, "x")
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本語あ", live: live))
        doc.reportedSelection = .reportedMark(location: 0, length: 0)
        rig.converter.replyIfKeySent = scriptedReply("日本語あい", live: live)
        _ = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(doc.text == "x日本語あ" + Self.tail)
    }
}
