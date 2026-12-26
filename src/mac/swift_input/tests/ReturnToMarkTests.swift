// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The user leaves a word unfinished for another application and comes back
// (#435, #477). Where the application finished it, the first key that only
// commits does nothing more, and no key writes the word again.
@MainActor
struct ReturnToMarkTests {
    nonisolated static let committing: [KeyKind] = [.return, .space, .escape, .tab, .arrow, .other, .directCommand]

    // The word left: typed, or converted with its first clause highlighted.
    enum Word: CaseIterable, Sendable {
        case oneKey, typed, clause, clauses

        var text: String {
            switch self {
            case .oneKey: "あ"
            case .typed: "きょう"
            case .clause: "今日は"
            case .clauses: "今日はいい天気"
            }
        }
        var converted: Bool { self == .clause || self == .clauses }
    }

    private func written(_ word: Word, live: Bool, kind: FieldModel.Kind = .chromium) throws -> FieldModel {
        let field = try FieldModel(kind, live: live)
        if word == .oneKey {
            try field.show("あ")
        } else {
            try field.show("き", "きょ", "きょう")
        }
        if word.converted { try field.convert(word.text, selecting: 1..<4) }
        try #require(field.doc.text == "x" + word.text)
        field.rig.clearLog()
        return field
    }

    private func finishes(_ field: FieldModel, _ key: KeyKind, _ text: String,
                          _ note: String = "") throws {
        #expect(try field.press(key) == .consumed, "\(key) \(note)")
        #expect(field.doc.text == text && field.rig.writes.isEmpty, "\(key) \(note)")
        #expect(field.rig.core.phase.mark == nil, "\(key) \(note)")
        #expect(try field.press(.return) == .passThrough, "\(key) \(note)")
    }

    @Test(arguments: Word.allCases, committing)
    func aCommittingKeyOnlyCommits(word: Word, key: KeyKind) throws {
        for live in [false, true] {
            let field = try written(word, live: live)
            try field.leaveAndComeBack()
            try finishes(field, key, "x" + word.text)
        }
    }

    // A mode that changes while coming back writes nothing.
    @Test(arguments: Word.allCases, [InputMode.halfASCII, .fullKatakana])
    func theModeChangesWithoutAWrite(word: Word, mode: InputMode) throws {
        for live in [false, true] {
            let field = try written(word, live: live)
            try field.leaveAndComeBack(mode: mode)
            #expect(field.rig.core.mode == mode && field.rig.writes.isEmpty)
            try finishes(field, .return, "x" + word.text)
        }
    }

    // Shift alone, or a shortcut the application takes, leaves the word as
    // it is for the next key.
    @Test(arguments: [false, true], Word.allCases)
    func aKeyThatReplacesNothingDoesNotCount(live: Bool, word: Word) throws {
        for shortcut in [false, true] {
            let field = try written(word, live: live)
            try field.leaveAndComeBack()
            let event: Event.Kind = shortcut ? .key(field.rig.owner, .unmapped) : .modifier(field.rig.owner, .other)
            #expect(try field.rig.drive(event, reply: nil, then: nil) == .passThrough)
            #expect(field.rig.core.phase.mark != nil)
            try finishes(field, .return, "x" + word.text, "\(shortcut)")
        }
    }

    // Typing goes where the application has its caret: a clause it kept
    // selected is replaced, and nothing before it.
    @Test(arguments: [false, true], Word.allCases)
    func typingGoesOnAtTheCaret(live: Bool, word: Word) throws {
        let field = try written(word, live: live)
        try field.leaveAndComeBack()
        #expect(try field.press(.character, scriptedReply("い", live: live)) == .consumed)
        try field.show("いろ", "色")
        let kept = switch word {
        case .oneKey, .typed: "x" + word.text + "色"
        case .clause: "x色"
        case .clauses: "x色いい天気"
        }
        #expect(field.doc.text == kept && field.doc.markedText == "色")
        #expect(try field.press(.return, scriptedReply(commit: "色", live: live)) == .consumed)
        #expect(field.doc.text == kept && field.doc.mark == nil)
    }

    // The next word begun by a split has no place of its own.
    @Test(arguments: [false, true], FieldModel.Kind.allCases)
    func theRestOfASplitIsNotWrittenAgain(live: Bool, kind: FieldModel.Kind) throws {
        for typing in [false, true] {
            let field = try FieldModel(kind, live: live)
            try field.show("て", "てす", "テスト")
            try field.goOn("テスト", then: "T")
            try field.show("Te", "Tes", "Test")
            try #require(field.doc.text == "xテストTest")
            try field.leaveAndComeBack()
            if typing {
                // The session answers: in Safari the word may simply go on.
                #expect(try field.press(.character, character: "い") == .consumed)
                #expect(field.doc.text == "xテストTestい" && field.doc.mark != nil)
            } else {
                #expect(try field.press(.return) == .consumed)
                #expect(field.doc.text == "xテストTest" && field.doc.mark == nil)
                #expect(try field.press(.return) == .passThrough)
            }
        }
    }

    @Test(arguments: [false, true], FieldModel.Kind.allCases)
    func aConvertedSecondWordIsNotWrittenTwice(live: Bool, kind: FieldModel.Kind) throws {
        let field = try FieldModel(kind, live: live)
        try field.show("て", "てす", "テスト")
        try field.goOn("テスト", then: "み")
        try field.show("みほん")
        try field.convert("見本", selecting: 4..<6)
        try #require(field.doc.text == "xテスト見本")
        try field.leaveAndComeBack()
        #expect(try field.press(.return) == .consumed)
        #expect(field.doc.text == "xテスト見本" && field.doc.mark == nil)
    }
}

extension ReturnToMarkTests {
    // The field answered another text at the place it reports, while it was
    // away: that text is not the word, and is not written back.
    @Test(arguments: [false, true], [false, true])
    func anotherTextAtThePlaceIsNotWrittenBack(live: Bool, typing: Bool) throws {
        let field = try FieldModel(.chromium, "y", at: 0, live: live)
        try field.show("あ")
        try field.leaveAndComeBack()
        try field.show("い")
        try #require(field.doc.text == "あいy")
        // Until the key, the text without the word being typed.
        field.doc.reportedText = "あy"
        field.doc.readable = true
        try field.leaveAndComeBack()
        field.doc.readable = true
        let answer = try field.press(typing ? .character : .return,
                                     typing ? scriptedReply("う", live: live) : nil)
        #expect(answer == .consumed)
        #expect(field.doc.text == (typing ? "あいうy" : "あいy"))
    }

    // The same where the place reported is right, with text on both sides.
    @Test(arguments: [false, true], [false, true])
    func aWordWithItsCaretAtTheEndIsLeftAsItStands(live: Bool, typing: Bool) throws {
        let field = try FieldModel(.claude, "前後", at: 1, live: live)
        try field.show("今日は晴れ")
        try field.leaveAndComeBack()
        field.doc.readable = false
        field.rig.clearLog()
        #expect(try field.press(typing ? .character : .return,
                                typing ? scriptedReply("い", live: live) : nil) == .consumed)
        #expect(field.doc.text == (typing ? "前今日は晴れい後" : "前今日は晴れ後"))
        #expect(field.rig.writes.count == (typing ? 1 : 0))
    }

    // A word in another field of the same input leaves the record alone.
    @Test(arguments: [false, true], Word.allCases)
    func theRecordWaitsWhileAnotherFieldIsUsed(live: Bool, word: Word) throws {
        let field = try written(word, live: live)
        let doc = field.doc
        try field.leave()
        let other = FakeDocument("", selection: 0..<0)
        try field.rig.activate(other)
        try field.rig.key(.character, scriptedReply("う", live: live))
        try field.rig.key(.return, scriptedReply(commit: "う", live: live))
        #expect(other.text == "う" && other.mark == nil)
        field.rig.clearLog()
        try field.rig.activate(doc)
        try field.comeBack()
        try finishes(field, .return, "x" + word.text)
    }

    // Before leaving, a request to commit still ends the word.
    @Test(arguments: [false, true], FieldModel.Kind.allCases)
    func aRequestBeforeLeavingCommits(live: Bool, kind: FieldModel.Kind) throws {
        let field = try FieldModel(kind, "", at: 0, live: live)
        try field.show("き", "きょう")
        try field.submit()
        #expect(field.doc.text == "きょう" && field.doc.mark == nil && field.rig.core.phase.mark == nil)
    }

    // The word after a word let go is not placed by it.
    @Test(arguments: [false, true])
    func theNextWordHasNoPlaceFromTheOld(live: Bool) throws {
        let field = try written(.typed, live: live)
        try field.leaveAndComeBack()
        try field.press(.return)
        field.doc.selection = 0..<0
        try field.press(.character, scriptedReply("い", live: live))
        #expect(field.doc.text == "いxきょう")
        #expect(field.rig.writes.allSatisfy { if case .selection = $0.target { false } else { true } })
    }

    // Protection: nothing is written once the application finished the word.
    // Before that the word itself ends it, where it stands.
    @Test(arguments: [false, true], [false, true])
    func protectionNeverNamesTheReportedPlace(live: Bool, away: Bool) throws {
        let field = try written(.typed, live: live)
        try field.press(.character, scriptedReply("きょうは", live: live))
        field.rig.clearLog()
        if away { try field.leaveAndComeBack() }
        field.doc.secure = true
        #expect(try field.press(.return, scriptedReply(commit: "きょうは", live: live)) == .consumed)
        #expect(field.doc.text == "xきょうは" && field.doc.mark == nil)
        #expect(field.rig.writes.count == (away ? 0 : 1) && field.doc.protectedReads == 0)
    }

    // A field whose text may not be read is not read to find this out.
    @Test(arguments: [false, true])
    func aFieldThatMayNotBeReadIsNotRead(live: Bool) throws {
        let doc = FakeDocument("x", selection: 1..<1)
        doc.capabilities.remove(.surroundingText)
        doc.reportedLength = 0
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("き", live: live))
        doc.reportedSelection = .reportedMark(location: 4, length: 0)
        rig.converter.replyIfKeySent = scriptedReply("きょ", live: live)
        _ = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        #expect(doc.textReads == 0)
    }
}

extension ReturnToMarkTests {
    // #543, old 1779/1888/1912. Chrome ended the actual mark while away,
    // still reports the old one, and can answer text from either copy.
    enum Request: CaseIterable { case mode, submit, letter, enter }

    private func returned(_ head: String, _ word: String, _ tail: String, live: Bool,
                          copied: Bool, stale: Bool = false, allowsText: Bool = true) throws -> CoreRig {
        let offset = head.utf16.count
        let doc = FakeDocument(head + tail, selection: offset..<offset)
        doc.reportedLength = 0
        doc.reportedText = head + tail
        if !allowsText { doc.capabilities.remove(.surroundingText) }
        if stale { doc.reportedSelection = .reportedMark(location: 0, length: 0) }
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply(word, live: live))
        try #require(doc.text == head + word + tail && doc.markedText == word)
        try rig.deactivate()
        doc.reportedMark = .reportedMark(location: stale ? 0 : offset, length: word.utf16.count)
        doc.mark = nil
        if stale { doc.reportedSelection = .reportedMark(location: word.utf16.count, length: 0) }
        if copied { doc.reportedText = nil }
        rig.clearLog()
        try rig.activate(doc)
        try #require(doc.text == head + word + tail)
        return rig
    }

    @Test(arguments: [false, true], Request.allCases)
    func chromeKeepsTheTextAfterTheWord(live: Bool, request: Request) throws {
        for (head, word, tail) in [("", "きょう", "にほn"), ("", "きょう", "にほnご"), ("", "きょう", "に"),
                                   ("", "きょう", ""), ("前", "きょう", ""),
                                   ("前", "きょう", "にほn"), ("テスト", "T", "y"), ("テスト", "T", "")] {
            for copied in [false, true] {
                let rig = try returned(head, word, tail, live: live, copied: copied)
                switch request {
                case .mode: try rig.notify(.mode(rig.owner, .hiragana))
                case .submit: _ = try rig.drive(.submit(rig.owner), reply: nil, then: nil, input: .enter)
                case .letter: #expect(try rig.press(.text("い"), character: "i") == .consumed)
                case .enter: _ = try rig.drive(.key(rig.owner, .return), reply: nil, then: nil, input: .enter)
                }
                let expected = head + word + (request == .letter ? "い" : "") + tail
                #expect(rig.document.text == expected, "copied \(copied) expected \(expected)")
            }
        }
    }

    // The copied text itself starts with the same word. A new i must leave
    // the second occurrence alone. The actual session chooses the reading.
    @Test(arguments: [false, true])
    func chromeKeepsTheIdenticalFollowingWord(live: Bool) throws {
        let rig = try returned("", "きょう", "きょうは", live: live, copied: false)
        #expect(try rig.press(.text("い"), character: "i") == .consumed)
        #expect(rig.document.text == "きょういきょうは")
        #expect(rig.document.mark == 0..<4)
    }

    // The printed word starts one unit after its reported location. The
    // selection is never seen absent, unlike the recorded sequence (#477).
    @Test(arguments: [false, true], [false, true])
    func aRequestAtAnOldPlaceWritesNothing(live: Bool, submit: Bool) throws {
        for allowsText in [true, false] {
            try checkOldPlace(live: live, submit: submit, allowsText: allowsText)
        }
    }

    private func checkOldPlace(live: Bool, submit: Bool, allowsText: Bool) throws {
        let rig = try returned("前", "きょう", "にほn", live: live, copied: false, stale: true, allowsText: allowsText)
        let reads = rig.document.textReads
        #expect(rig.writes.isEmpty)
        if submit {
            _ = try rig.drive(.submit(rig.owner), reply: nil, then: nil, input: .enter)
        } else {
            try rig.notify(.mode(rig.owner, .hiragana))
        }
        #expect(rig.document.text == "前きょうにほn")
        #expect(rig.writes.isEmpty)

        // A real switch, including one whose session could not be restored,
        // must leave the same word for the next key, even after another submit.
        if submit { rig.converter.nextModeReply = scriptedReply(consumed: nil, sent: false, error: .restoreFailed) }
        try rig.notify(.mode(rig.owner, .fullKatakana))
        #expect(rig.core.mode == .fullKatakana)
        _ = try rig.drive(.submit(rig.owner), reply: nil, then: nil, input: .enter)
        #expect(rig.core.phase.mark?.left == true)
        if !allowsText { #expect(rig.document.textReads == reads) }
        #expect(rig.document.text == "前きょうにほn")
        #expect(rig.writes.isEmpty)
    }
}
