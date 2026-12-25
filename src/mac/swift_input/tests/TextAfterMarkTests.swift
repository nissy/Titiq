// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Typing before other text. Chrome answers the text of a mark from a copy that
// has no mark in it, so what stands after the mark (#478, seen on 2026-12-26).
@MainActor
struct TextAfterMarkTests {
    typealias App = SlowField.App
    // Also the same letters as are typed: one, some and all of them.
    nonisolated static let tails = ["きょうkyou", "。", "k", "kyo", "kyou", "kyouto", "き", "きょう", "きょうと"]
    nonisolated static let heads = ["", "x", "前の"]

    private func each(_ app: App, _ body: (SlowField, _ head: String, _ tail: String) throws -> Void) throws {
        for head in Self.heads {
            for tail in Self.tails { try body(try SlowField(app, text: head, tail: tail), head, tail) }
        }
    }

    // As recorded: held, converted, typed on and ended.
    @Test(arguments: App.allCases)
    func heldLettersAreConverted(app: App) throws {
        try each(app) { field, head, tail in
            field.silent(8)
            for (index, letter) in "kyo".enumerated() {
                try field.type(String(letter))
                #expect(field.text == head + "kyo".prefix(index + 1) + tail, "\(field.text)")
            }
            try field.wait(9)
            try field.type("u")
            #expect(field.text == head + "きょう" + tail, "\(field.text)")
            try field.press(.return)
            #expect(field.text == head + "きょう" + tail && field.marked == nil, "\(field.text)")
        }
    }

    // Held, and ended by a key before the converter is there.
    @Test(arguments: App.allCases, [KeyKind.return, .arrow, .escape])
    func heldLettersEndAsShown(app: App, key: KeyKind) throws {
        try each(app) { field, head, tail in
            field.silent(1000)
            try field.type("kyou")
            try field.press(key)
            #expect(field.text == head + "kyou" + tail && field.marked == nil, "\(field.text)")
        }
    }

    // Given up after 30 seconds, and ended by the next key. After its first
    // letter Chrome reports a mark, and the caret, where the caret was before:
    // ended by that place, the word would take the text there.
    @Test(arguments: App.allCases, [KeyKind.character, .return, .arrow])
    func lettersGivenUpEndAsShown(app: App, key: KeyKind) throws {
        for letters in ["k", "kyou"] {
            try each(app) { field, head, tail in
                field.silent(1000)
                try field.type(letters)
                try field.wait(40)
                try field.press(key, key == .character ? "a" : "")
                let next = key == .character ? "a" : ""
                #expect(field.text == head + letters + next + tail, "\(field.text)")
            }
        }
    }

    // No trouble but one answer that is lost, with nothing held.
    @Test(arguments: App.allCases, [KeyKind.character, .return, .arrow])
    func aLostAnswerLeavesTheWord(app: App, key: KeyKind) throws {
        for (letters, word) in [("u", "う"), ("kyou", "きょう")] {
            try each(app) { field, head, tail in
                try field.type(letters)
                field.stop(takes: 1000)
                try field.press(key, key == .character ? "a" : "")
                let next = key == .character ? "a" : ""
                #expect(field.text == head + word + next + tail, "\(field.text)")
                try field.press(.return)
                #expect(field.text.replacing("\n", with: "") == head + word + next + tail, "\(field.text)")
            }
        }
    }

    // A click in the mark, which the application says nothing of.
    @Test(arguments: App.allCases, [KeyKind.character, .return])
    func aClickInTheMarkLeavesTheWord(app: App, key: KeyKind) throws {
        for held in [false, true] {
            try each(app) { field, head, tail in
                if held { field.silent(1000) }
                try field.type("kyou")
                try field.rig.notify(.click(field.rig.owner))
                try field.press(key, key == .character ? "a" : "")
                try field.press(.return)
                let word = (held ? "kyou" : "きょう") + (key == .character ? "a" : "")
                #expect(field.text.replacing("\n", with: "") == head + word + tail
                        || field.text.replacing("\n", with: "") == head + Romaji.all(word) + tail, "\(field.text)")
            }
        }
    }

    // The document begins with the very letters. Chrome reports the mark there
    // at first, so it reads as ours at a place that is not its own: they may
    // stay unconverted, and a key may be stopped, but no text goes.
    @Test(arguments: App.allCases, [false, true])
    func theSameWordBeforeItStays(app: App, clicks: Bool) throws {
        for tail in Self.tails {
            let field = try SlowField(app, text: "kyou", tail: tail)
            field.silent(8)
            try field.type("kyou")
            if clicks { try field.rig.notify(.click(field.rig.owner)) }
            try field.wait(9)
            for key in [KeyKind.character, .return] { try field.press(key, key == .character ? "a" : "") }
            let text = field.text.replacing("\n", with: "")
            let words = ["kyou", "きょう"].flatMap { [$0, $0 + "a", $0 + "あ"] }
            #expect(words.contains { text == "kyou" + $0 + tail }, "\(text)")
        }
    }

    @Test(arguments: App.allCases)
    func ordinaryTypingIsAsAnywhere(app: App) throws {
        try each(app) { field, head, tail in
            try field.type("kyou")
            #expect(field.text == head + "きょう" + tail, "\(field.text)")
            try field.press(.return)
            try field.type("ka")
            #expect(field.text == head + "きょうか" + tail, "\(field.text)")
            try field.press(.return)
            #expect(field.text == head + "きょうか" + tail, "\(field.text)")
        }
    }

    // Chrome ends the word while the user is away, and goes on reporting it.
    @Test(arguments: FieldModel.Kind.allCases, [KeyKind.character, .return])
    func aWordFinishedMeanwhileStandsOnce(kind: FieldModel.Kind, key: KeyKind) throws {
        for head in Self.heads {
            for tail in Self.tails {
                let field = try FieldModel(kind, head + tail, at: head.utf16.count, live: false)
                try field.show("k", "き", "きょう")
                try field.leaveAndComeBack()
                try field.press(key, key == .character ? scriptedReply(kind == .safari ? "きょうか" : "か", live: false)
                    : nil)
                let next = key == .character ? "か" : ""
                #expect(field.doc.text == head + "きょう" + next + tail, "\(field.doc.text)")
            }
        }
    }

    // The same, of letters held.
    @Test(arguments: App.allCases, [KeyKind.character, .return])
    func heldLettersFinishedMeanwhileStandOnce(app: App, key: KeyKind) throws {
        guard app != .textEdit else { return }
        try each(app) { field, head, tail in
            field.silent(1000)
            try field.type("kyou")
            try field.leaveAndComeBack()
            try field.press(key, key == .character ? "a" : "")
            let next = key == .character ? "a" : ""
            #expect(field.text.replacing("\n", with: "") == head + "kyou" + next + tail, "\(field.text)")
        }
    }

    // The page removes the mark and says nothing: where these letters stand
    // after it, the timer does not take them for the mark.
    @Test(arguments: tails)
    func theTimerNeverWritesInChrome(tail: String) throws {
        for head in Self.heads + ["kyou"] {
            let field = try SlowField(.chrome, text: head, tail: tail)
            field.silent(3)
            try field.type("kyou")
            let report = field.doc.underline
            field.doc.mark = nil
            field.doc.reportedMark = report
            field.rig.clearLog()
            try field.wait(9)
            #expect(field.rig.writes.isEmpty, "\(field.text)")
        }
    }

    // Safari converts them without a further letter, but not before the same
    // letter: there it cannot be told from Chrome.
    @Test(arguments: tails)
    func theTimerConvertsInSafari(tail: String) throws {
        let field = try SlowField(.safari, text: "", tail: tail)
        field.silent(3)
        try field.type("kyou")
        try field.wait(9)
        #expect(field.text == (tail.hasPrefix("k") ? "kyou" : "きょう") + tail, "\(field.text)")
        try field.type("ka")
        #expect(field.text == "きょうか" + tail, "\(field.text)")
    }
}
