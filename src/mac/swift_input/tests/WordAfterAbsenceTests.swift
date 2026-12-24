// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A word begun after the application finished the one the user left: the
// field still reports the finished one, and the new one from its start
// (#504). Each key does what it does where nobody left. Not covered: a letter
// that arrives inside the first write of a word (#505).
@MainActor
struct WordAfterAbsenceTests {
    // trueReport: Claude, but with a true report of the new word, which no
    // record shows.
    enum Page: CaseIterable, Sendable { case chromium, chromiumOldCaret, claude, claudeOldCaret, trueReport, safari }
    nonisolated static let ending: [Page] = [.chromium, .chromiumOldCaret, .claude, .claudeOldCaret, .trueReport]
    struct Around: Sendable { let before: String, after: String }
    nonisolated static let around = [Around(before: "", after: ""), Around(before: "x", after: ""),
                                     Around(before: "", after: "y"), Around(before: "x", after: "y")]
    nonisolated static let keys: [KeyKind] = [.return, .space, .escape, .tab, .arrow, .delete, .character,
                                              .directCommand, .other, .eisu, .kana, .shiftCharacter]
    // What the user left: a letter, a converted word, or the second word of a
    // split. Only the last has no known place, so that Claude lets it go, too.
    nonisolated static let second = "テストみ"
    nonisolated static let left = ["か", "今日は", second]

    private func model(_ page: Page, _ text: String, at caret: Int, live: Bool) throws -> FieldModel {
        let kind: FieldModel.Kind = switch page {
        case .chromium, .chromiumOldCaret: .chromium
        case .claude, .claudeOldCaret, .trueReport: .claude
        case .safari: .safari
        }
        let field = try FieldModel(kind, text, at: caret, live: live)
        field.keepsOldStart = page != .trueReport
        field.answersOldCaret = page == .chromiumOldCaret || page == .claudeOldCaret
        return field
    }

    // The field after the user left a word, came back and went on after it.
    private func returned(_ page: Page, _ around: Around, _ word: String, first: KeyKind?, live: Bool) throws
        -> FieldModel {
        let field = try model(page, around.before + around.after, at: around.before.utf16.count, live: live)
        if word == Self.second {
            try field.show("て", "てす", "テスト")
            try field.goOn("テスト", then: "み")
        } else {
            try field.show("か")
            if word != "か" { try field.convert(word) }
        }
        try field.leaveAndComeBack()
        if let first { try field.press(first) }
        try #require(field.doc.text == around.before + word + around.after)
        return field
    }

    // The same text where the word was simply committed.
    private func stayed(_ page: Page, _ around: Around, _ word: String, live: Bool) throws -> FieldModel {
        let start = around.before + word
        return try model(page, start + around.after, at: start.utf16.count, live: live)
    }

    private func reply(_ key: KeyKind, live: Bool) -> Reply? {
        key == .space ? scriptedReply("胃", live: live) : nil
    }

    // Each key in the first letter of the new word, and what follows it.
    @Test(arguments: ending, around)
    func everyKeyDoesWhatItDoesWithoutTheAbsence(page: Page, around: Around) throws {
        for live in [false, true] {
            for (word, first) in Self.left.flatMap({ word in [nil, KeyKind.return].map { (word, $0) } }) {
                // The very text finished before is typed again, too.
                for typed in ["い", "か"] {
                    for key in Self.keys {
                        for next in [KeyKind.character, .return] {
                            let field = try returned(page, around, word, first: first, live: live)
                            let plain = try stayed(page, around, word, live: live)
                            let note = "\(live) \(word) \(String(describing: first)) \(typed) \(key) \(next)"
                            for each in [field, plain] { try each.press(.character, character: typed) }
                            try #require(field.doc.markedText == typed, "\(note)")
                            for pressed in [key, next, .return] {
                                let answer = try field.press(pressed, reply(pressed, live: live), character: "う")
                                let expected = try plain.press(pressed, reply(pressed, live: live), character: "う")
                                #expect(answer == expected, "\(note): \(pressed)")
                                #expect(field.doc.text == plain.doc.text, "\(note): \(pressed)")
                                #expect(field.doc.mark == plain.doc.mark, "\(note): \(pressed)")
                            }
                        }
                    }
                }
            }
        }
    }

    // The recorded case, and longer: か, away, い, Return, う.
    @Test(arguments: Page.allCases, around)
    func returnCommitsTheWord(page: Page, around: Around) throws {
        for live in [false, true] {
            for readings in [["い"], ["い", "いろ"], ["い", "いろ", "いろは"]] {
                // Safari keeps the word, and a letter would go on in it.
                let field = try returned(page, around, "か", first: page == .safari ? .return : nil, live: live)
                for reading in readings { try field.show(reading) }
                #expect(try field.press(.return, scriptedReply(commit: readings.last, live: live)) == .consumed)
                let whole = around.before + "か" + (readings.last ?? "")
                #expect(field.doc.text == whole + around.after && field.doc.mark == nil, "\(live) \(readings)")
                try field.show("う")
                #expect(field.doc.text == whole + "う" + around.after && field.doc.markedText == "う")
            }
        }
    }

    // A clause Chrome kept selected is what the new word replaces (Q1), and
    // the word then ends as any other.
    @Test(arguments: [false, true], [KeyKind.return, .escape])
    func theWordOverAKeptClauseEndsToo(live: Bool, key: KeyKind) throws {
        let field = try model(.chromium, "xy", at: 1, live: live)
        try field.show("か", "今日は")
        try field.convert("今日は", selecting: 1..<4)
        try field.leaveAndComeBack()
        try field.press(.character, character: "い")
        #expect(field.doc.text == "xいy")
        #expect(try field.press(key) == .consumed)
        #expect(field.doc.text == (key == .return ? "xいy" : "xy") && field.doc.mark == nil)
    }

    // Left again and again: each word is finished once and stays. It was so
    // before #504 too: no key but the first is pressed in a new word.
    @Test(arguments: ending, [false, true])
    func leavingAgainAndAgainWritesNothingTwice(page: Page, live: Bool) throws {
        let field = try model(page, "xy", at: 1, live: live)
        for word in ["か", "い", "う"] {
            try field.press(.character, character: word)
            try field.leaveAndComeBack()
        }
        #expect(field.doc.text == "xかいうy")
        #expect(try field.press(.return) == .consumed)
        #expect(field.doc.text == "xかいうy" && field.doc.mark == nil)
        #expect(try field.press(.return) == .passThrough)
    }

    // A split in the new word, and protection met in it.
    @Test(arguments: ending, [false, true])
    func theNewWordMaySplitOrMeetProtection(page: Page, live: Bool) throws {
        let split = try returned(page, Around(before: "x", after: "y"), "か", first: nil, live: live)
        try split.show("て", "てす", "テスト")
        try split.goOn("テスト", then: "T")
        #expect(split.doc.text == "xかテストTy" && split.doc.markedText == "T")
        #expect(try split.press(.return) == .consumed)
        #expect(split.doc.text == "xかテストTy" && split.doc.mark == nil)

        let secure = try returned(page, Around(before: "x", after: "y"), Self.second, first: nil, live: live)
        try secure.show("い")
        secure.doc.secure = true
        #expect(try secure.press(.return) == .consumed)
        #expect(secure.doc.text == "xテストみいy" && secure.doc.protectedReads == 0)
        #expect(secure.doc.mark == nil && secure.rig.core.phase.mark == nil)
    }

    // A click in the page ends the new word where it stands, and the one
    // typed there is as any other.
    @Test(arguments: ending, [0, 2, 4])
    func aClickEndsTheNewWord(page: Page, caret: Int) throws {
        for live in [false, true] {
            let around = Around(before: "x", after: "y")
            let field = try returned(page, around, "か", first: nil, live: live)
            let plain = try stayed(page, around, "か", live: live)
            for each in [field, plain] {
                try each.show("い")
                try each.pageClick(at: caret)
                #expect(each.doc.text == "xかいy" && each.doc.mark == nil, "\(live) \(each.doc.text)")
                try each.show("う")
                #expect(each.doc.markedText == "う" && each.doc.text.count == 5, "\(live) \(each.doc.text)")
                #expect(try each.press(.return) == .consumed)
                #expect(each.doc.mark == nil)
            }
            #expect(field.doc.text == plain.doc.text, "\(live)")
        }
    }

    // The word left was the second of a split, whose place is not known: Claude
    // lets that one go, too.
    @Test(arguments: ending, [false, true])
    func theWordAfterASecondWordEndsToo(page: Page, live: Bool) throws {
        for key in [KeyKind.return, .escape, .delete, .space] {
            let field = try model(page, "xy", at: 1, live: live)
            try field.show("て", "てす", "テスト")
            try field.goOn("テスト", then: "み")
            try field.leaveAndComeBack()
            try field.press(.character, character: "い")
            #expect(field.doc.text == "xテストみいy" && field.doc.markedText == "い")
            #expect(try field.press(key, reply(key, live: live)) == .consumed)
            let rest = switch key {
            case .return: "い"
            case .space: "胃"
            default: ""
            }
            #expect(field.doc.text == "xテストみ" + rest + "y", "\(key)")
            #expect(field.doc.markedText == (key == .space ? "胃" : nil), "\(key)")
        }
    }
}
