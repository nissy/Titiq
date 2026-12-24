// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// A word without a place of its own, left unfinished, or whose underline
// alone ended: no key writes it again (#435, #477, #499).
@MainActor
struct EndedAwayTests {
    struct Around: Sendable { let before: String, after: String }
    nonisolated static let around = [Around(before: "", after: ""), Around(before: "x", after: ""),
                                     Around(before: "x", after: "y")]
    nonisolated static let keys: [KeyKind] = [.return, .character, .space, .delete]
    nonisolated static let word = "今日はいい天気"

    // The second word: converted, with its first clause highlighted.
    private func converted(_ kind: FieldModel.Kind, _ around: Around, live: Bool) throws -> (FieldModel, String) {
        let start = around.before.utf16.count
        let field = try FieldModel(kind, around.before + around.after, at: start, live: live)
        try field.show("て", "てす", "テスト")
        try field.goOn("テスト", then: "き")
        try field.show("きょう")
        try field.convert(Self.word, selecting: (start + 3)..<(start + 6))
        let first = around.before + "テスト"
        try #require(field.doc.text == first + Self.word + around.after)
        return (field, first)
    }

    private func reply(_ key: KeyKind, live: Bool) -> Reply? {
        key == .character ? scriptedReply("い", live: live) : nil
    }

    // In Safari the word simply goes on, as the converter answers.
    private func going(_ key: KeyKind, live: Bool) -> Reply {
        switch key {
        case .return: scriptedReply(commit: Self.word, live: live)
        case .character: scriptedReply("い", commit: Self.word, live: live, replayKeyAfterCommit: true)
        default: scriptedReply(Self.word, live: live)
        }
    }

    // Only the first word may go: a clause that Chrome kept selected is what
    // the user's own key replaces.
    @Test(arguments: FieldModel.Kind.allCases, around)
    func aSecondWordOfClausesIsNotWrittenTwice(kind: FieldModel.Kind, around: Around) throws {
        for (live, first) in [false, true].flatMap({ live in Self.keys.indices.map { (live, $0) } }) {
            for second in Self.keys {
                let key = Self.keys[first]
                let (field, start) = try converted(kind, around, live: live)
                let note = "\(live) \(key) \(second)"
                try field.leaveAndComeBack()
                field.rig.clearLog()
                let answer = kind == .safari ? going(key, live: live) : reply(key, live: live)
                #expect(try field.press(key, answer) != nil)
                let whole = start + Self.word + around.after
                if key == .return || key == .space { #expect(field.doc.text == whole, "\(note)") }
                // Deleting twice takes a character of what is left, and a
                // letter in Safari has already begun the next word.
                if key == .delete, second == .delete { continue }
                if kind == .safari, key == .character { continue }
                let goesOn = kind == .safari && key != .return
                _ = try field.press(second, goesOn ? going(second, live: live) : reply(second, live: live))
                let text = field.doc.text
                #expect(text.hasPrefix(start) && text.hasSuffix(around.after), "\(note) \(text)")
                #expect(text.components(separatedBy: "いい天").count == 2, "\(note) \(text)")
                #expect(text.components(separatedBy: "今日は").count <= 2, "\(note) \(text)")
            }
        }
    }

    enum Protected: CaseIterable, Sendable { case during, over }

    // Under protection, or after it, a word without a place is let go.
    @Test(arguments: [FieldModel.Kind.chromium, .claude], Protected.allCases)
    func protectionWritesNoSecondWord(kind: FieldModel.Kind, protected: Protected) throws {
        for (live, long) in [(false, false), (false, true), (true, false), (true, true)] {
            for key in Self.keys {
                let field = try FieldModel(kind, live: live)
                try field.show("て", "てす", "テスト")
                try field.goOn("テスト", then: "T")
                if long, kind == .chromium { try field.show("Te", "Test") }
                let whole = field.doc.text
                if protected == .over { field.doc.secure = true }
                try field.leaveAndComeBack()
                field.doc.secure = protected == .during
                field.rig.clearLog()
                _ = try field.press(key, reply(key, live: live))
                let note = "\(live) \(long) \(key) \(field.doc.text)"
                switch key {
                case .character: #expect(field.doc.text == whole + "い", "\(note)")
                case .delete: #expect(field.doc.text == String(whole.dropLast()), "\(note)")
                default: #expect(field.doc.text == whole, "\(note)")
                }
                // Claude's place is known again once protection is over.
                #expect(field.rig.writes.allSatisfy { if case .implicitMark = $0.target { false } else { true } })
                #expect(field.doc.protectedReads == 0)
            }
        }
    }

    // The input comes back in the mode without conversion: that writes
    // nothing either, not even the empty text that ends a mark.
    @Test(arguments: FieldModel.Kind.allCases, [InputMode.direct, .halfASCII, .fullKatakana])
    func aModeChangeWritesNothing(kind: FieldModel.Kind, mode: InputMode) throws {
        guard kind != .safari else { return }
        for (live, second) in [(false, false), (false, true), (true, false), (true, true)] {
            let field = try FieldModel(kind, live: live)
            try field.show("て", "てす", "テスト")
            if second {
                try field.goOn("テスト", then: "T")
            } else {
                try field.convert("今日はいい天気", selecting: 1..<4)
            }
            let whole = field.doc.text
            field.rig.clearLog()
            try field.leaveAndComeBack(mode: mode)
            #expect(field.doc.text == whole && field.rig.writes.isEmpty, "\(live) \(second)")
            #expect(field.rig.core.mode == mode, "\(live) \(second)")
        }
    }

    // The page has another field, where the caret stands now.
    @Test(arguments: [false, true], [KeyKind.return, .character])
    func theCaretInAnotherPlaceOfThePageGetsNoWord(live: Bool, key: KeyKind) throws {
        let field = try FieldModel(.chromium, "y", at: 0, live: live)
        try field.show("て", "てす", "テスト")
        try field.goOn("テスト", then: "T")
        try field.show("Te", "Test")
        try field.leaveAndComeBack()
        field.doc.selection = 8..<8
        field.rig.clearLog()
        #expect(try field.press(key, reply(key, live: live)) == .consumed)
        #expect(field.doc.text == "テストTesty" + (key == .return ? "" : "い"))
    }
}

// The user stayed, and only the underline ended.
extension EndedAwayTests {
    private func underlineEnds(_ field: FieldModel, caret: Int) throws {
        let doc = field.doc
        guard case .value(let report) = doc.underline else { throw CoreRig.Failure.extraKeyAnswer }
        doc.reportedMark = .value(report)
        doc.mark = nil
        doc.selection = caret..<caret
        doc.reportedSelection = nil
        try field.rig.notify(.click(field.rig.owner))
        field.rig.clearLog()
    }

    // The caret is elsewhere: the word does not follow it there.
    @Test(arguments: [false, true], [KeyKind.return, .character])
    func aWordWithoutItsUnderlineIsNotWrittenAtTheCaret(live: Bool, key: KeyKind) throws {
        for second in [false, true] {
            let field = try FieldModel(.chromium, "xyz", at: 1, live: live)
            try field.show("き", "きょ", "きょう")
            if second {
                try field.goOn("きょう", then: "み")
                try field.show("みほ", "みほん")
            }
            let whole = field.doc.text
            try underlineEnds(field, caret: second ? 9 : 0)
            for _ in 0..<2 { _ = try field.press(key, reply(key, live: live)) }
            let text = field.doc.text
            let word = second ? "みほん" : "きょう"
            #expect(text.components(separatedBy: word).count == 2, "\(whole) \(text)")
        }
    }

    // After a click a word whose text is withheld is not named over what the
    // page put in its place while the caret stands elsewhere.
    @Test(arguments: [false, true])
    func aClickedWordIsNotNamedOverAnotherText(live: Bool) throws {
        let field = try FieldModel(.chromium, "後", at: 0, live: live)
        try field.show("き", "きょ", "きょう")
        try underlineEnds(field, caret: 0)
        field.doc.onReplaced = nil
        try field.doc.replace("あいう", at: 0..<3)
        field.doc.selection = 4..<4
        for _ in 0..<2 { _ = try field.press(.return) }
        #expect(field.doc.text.hasPrefix("あいう後"), "\(field.doc.text)")
    }
}

// Rarer fields and ways to come back.
extension EndedAwayTests {
    // Not seen in Chrome: the second word is still marked after the absence,
    // and is Titiq's to commit, as the first is
    // (RecoveryExitTests.aWordStillMarkedIsCommitted).
    @Test(arguments: [false, true], keys)
    func aSecondWordStillMarkedIsCommitted(live: Bool, key: KeyKind) throws {
        for around in Self.around {
            let start = around.before.utf16.count
            let field = try FieldModel(.chromium, around.before + around.after, at: start, live: live)
            try field.show("て", "てす", "テスト")
            try field.goOn("テスト", then: "み")
            try field.show("みほ", "みほん")
            try field.rig.deactivate()
            try field.rig.activate(field.doc)
            #expect(try field.press(key, reply(key, live: live)) != nil)
            guard key != .delete else {
                let text = field.doc.text
                #expect(text.hasPrefix(around.before + "テストみほ") && text.hasSuffix(around.after), "\(text)")
                continue
            }
            if key != .character { _ = try field.press(.character, reply(.character, live: live)) }
            #expect(field.doc.text == around.before + "テストみほんい" + around.after, "\(field.doc.text)")
        }
    }

    // Back in direct input, the first Return only lets the word go.
    @Test(arguments: [FieldModel.Kind.chromium, .claude], [false, true])
    func theFirstReturnInDirectInputOnlyCommits(kind: FieldModel.Kind, live: Bool) throws {
        for second in [false, true] {
            let field = try FieldModel(kind, live: live)
            try field.show("て", "てす", "テスト")
            if second {
                try field.goOn("テスト", then: "T")
            } else {
                try field.convert(Self.word, selecting: 1..<4)
            }
            let whole = field.doc.text
            field.rig.clearLog()
            try field.leaveAndComeBack(mode: .direct)
            #expect(try field.press(.return) == .consumed, "\(second)")
            // Claude's place is known: the same word may be written over itself.
            #expect(field.doc.text == whole, "\(second) \(field.doc.text)")
            #expect(kind == .claude || field.rig.writes.isEmpty, "\(second)")
            #expect(field.rig.core.phase.mark == nil && field.rig.core.mode == .direct)
        }
    }

    // The page moves the caret and tells no click: the word is still written
    // over its mark, not at the caret.
    @Test(arguments: [false, true], [KeyKind.return, .character])
    func aCaretMovedWithoutAClickLeavesTheWordInPlace(live: Bool, key: KeyKind) throws {
        let field = try FieldModel(.chromium, "xyz", at: 1, live: live)
        try field.show("て", "てす", "テスト")
        try field.goOn("テスト", then: "み")
        try field.show("みほ", "みほん")
        field.doc.selection = 8..<8
        for _ in 0..<2 {
            _ = try field.press(key, key == .return ? scriptedReply(commit: "みほん", live: live)
                : scriptedReply("い", commit: "みほん", live: live, replayKeyAfterCommit: true))
            #expect(field.doc.text.hasPrefix("xテストみほん"), "\(field.doc.text)")
            #expect(field.doc.text.components(separatedBy: "みほん").count == 2, "\(field.doc.text)")
            guard key == .return, field.doc.mark != nil else { break }
        }
    }

    // A field whose selection is not asked for, as in Office, still shows the
    // word marked: it stays before the next one, and at most one letter is
    // stopped for it. Return and Space go to the application, as they did.
    @Test(arguments: [false, true], [KeyKind.return, .character, .space])
    func aWordStillMarkedWithoutASelectionStays(live: Bool, key: KeyKind) throws {
        let doc = FakeDocument("", selection: 0..<0)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("日本", live: live))
        try #require(rig.core.phase.mark?.range != nil)
        try rig.deactivate()
        doc.capabilities = [.surroundingText]
        try rig.activate(doc)
        rig.clearLog()
        for _ in 0..<2 where rig.core.phase.mark?.text == "日本" {
            rig.converter.replyIfKeySent = key == .character ? scriptedReply("い", live: live) : nil
            let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(answer == (key == .character ? .consumed : .passThrough))
        }
        #expect(doc.text == "日本" + (key == .character ? "い" : ""), "\(doc.text)")
        #expect(key == .character || rig.writes.isEmpty)
    }
}

// The correction of live conversion, asked for within the key.
extension EndedAwayTests {
    // The letter is shown, its correction is refused: the next Returns
    // commit the word, and never replace it (#499).
    @Test(arguments: [false, true], ["", "x"])
    func aRefusedCorrectionInsideTheKeyKeepsTheWord(undone: Bool, before: String) throws {
        let start = before.utf16.count
        let doc = FakeDocument(before + UndoContinuationTests.tail, selection: start..<start)
        let rig = try CoreRig(doc, live: true)
        if undone {
            try rig.key(.character, scriptedReply(commit: "日本語", undoID: 42))
            try rig.undoLastCommit()
        } else {
            try rig.key(.character, scriptedReply("日本語", live: true))
        }
        let poll = Reply.Callback(action: .correction, generation: 1, reading: "日本語あ", delayMilliseconds: 0)
        rig.afterWrite = { hooked in
            doc.reportedMark = .reportedMark(location: start + 3, length: 4)
            hooked.beforeSend = { _ in doc.reportedSelection = .reportedMark(location: start + 9, length: 0) }
        }
        try rig.key(.character, scriptedReply("日本語あ", callback: poll, live: true),
                    then: scriptedReply("日本語亜", live: true))
        doc.reportedSelection = nil
        try #require(doc.text == before + "日本語あ" + UndoContinuationTests.tail && doc.mark != nil)
        var consumed = 0
        for _ in 0..<2 where doc.mark != nil {
            rig.converter.replyIfKeySent = scriptedReply(consumed: false)
            if try rig.drive(.key(rig.owner, .return), reply: nil, then: nil) == .consumed { consumed += 1 }
            rig.afterWrite = { _ in doc.reportedMark = nil }
        }
        #expect(consumed > 0 && doc.mark == nil)
        #expect(doc.text == before + "日本語あ" + UndoContinuationTests.tail && !rig.log.contains(.delegate))
    }
}
