// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// How long ago the application gave Titiq a key (#478, #542).
@MainActor
struct KeyAgeTests {
    typealias App = SlowField.App

    // Another field of this input method, in which a key takes that long.
    private func busy(_ field: SlowField, _ seconds: Double) throws {
        let other = try SlowField(.safari)
        other.rig.clock = field.now
        other.rig.duringObservation = { _ in other.pass(seconds) }
        try other.press(.character, "a")
        field.rig.clock = other.now
    }

    @Test(arguments: [App.textEdit, .chrome], ["", "kyou"])
    func aKeyThatWaitedForAnotherFieldIsNotWrittenLate(app: App, word: String) throws {
        for seconds in [1.0, 2.2, 2.8, 3.5] {
            let field = try SlowField(app)
            try field.type(word)
            let shown = Romaji.all(word)
            let sent = field.now
            try busy(field, seconds)
            field.rig.slowness = second / 100
            try field.press(.character, "a", sent: sent)
            field.rig.slowness = 0
            let text = field.text
            let count = text.filter { "aあ".contains($0) }.count
            let whole = word.isEmpty || text.contains(shown)
            #expect(count <= 1 && (word.isEmpty ? count == 1 : true), "\(seconds) \(text)")
            // TextEdit itself types over the mark after three seconds.
            #expect(whole || (app == .textEdit && seconds > 3), "\(seconds) \(text)")
            field.pass(0.1)
            try field.type("i")
            #expect(HoldOwnerTests.count("い", in: field.text) + HoldOwnerTests.count("i", in: field.text) <= 1)
            #expect(word.isEmpty || HoldOwnerTests.count(shown, in: field.text) <= 1
                        && (!whole || field.text.contains(shown)), "\(seconds) \(field.text)")
        }
    }

    // The application typed the key itself long ago, and Titiq was not busy.
    // What TextEdit typed over comes back with the next key, as measured.
    @Test(arguments: [App.textEdit, .chrome], ["", "k", "a", "kyo", "kyou"])
    func aKeyTheApplicationTypedIsNotTypedAgain(app: App, word: String) throws {
        for (key, tail) in [(KeyKind.character, ""), (.space, ""), (.character, "後ろの文"), (.space, "後ろの文")] {
            let field = try SlowField(app, tail: tail)
            try field.type(word)
            let shown = Romaji.all(word), letter = key == .space ? " " : "a"
            field.pass(4)
            try field.press(key, letter, sent: field.now - 4 * second)
            let stays = app == .textEdit ? "" : shown
            #expect(field.text == "x" + letter + stays + tail, "\(field.text)")
            // Where another text reads in its place, that is the application's,
            // and the word is not written again.
            let back = app == .textEdit && (!tail.isEmpty || shown.count == 1) ? "" : shown
            field.pass(0.1)
            try field.type("ii")
            let text = field.text
            #expect(text.hasPrefix("x" + letter + back) && text.hasSuffix(tail), "\(text)")
            #expect(text.utf16.count <= ("x" + letter + back + tail).utf16.count + 2, "\(text)")
        }
    }

    // And once more, right after.
    @Test(arguments: [App.textEdit, .chrome], ["k", "kyou"])
    func twoKeysTheApplicationTypedAreNotTypedAgain(app: App, word: String) throws {
        let field = try SlowField(app)
        try field.type(word)
        for _ in 0..<2 {
            field.pass(4)
            try field.press(.character, "a", sent: field.now - 4 * second)
        }
        #expect(field.text.hasPrefix("xaa") && !field.text.contains("あ"), "\(field.text)")
        try field.type("i")
        #expect(app == .textEdit || HoldOwnerTests.count(Romaji.all(word), in: field.text) == 1, "\(field.text)")
        #expect(HoldOwnerTests.count("い", in: field.text) <= 1, "\(field.text)")
    }

    // Titiq answers a key after the application typed it. What that adds is
    // the same as measured, whatever the key; the next one was not typed.
    @Test(arguments: [App.textEdit, .chrome], [KeyKind.character, .space, .delete, .arrow, .return])
    func theKeyAfterOneThatWasTypedIsNotTakenForTyped(app: App, key: KeyKind) throws {
        for (writing, tail) in [(false, ""), (false, "後ろの文"), (true, "")] {
            let field = try SlowField(app, tail: tail)
            try field.type("kyou")
            if writing { field.rig.duringWrite = { _ in field.pass(3.5) } } else {
                field.rig.duringSend = { _ in field.pass(3.5) }
            }
            try field.press(key, key == .character ? "a" : key == .space ? " " : "")
            field.pass(3)
            let before = field.text
            let pressed = field.now
            field.pass(5)
            try field.press(.character, "i", pressed: pressed)
            try field.type("ha")
            field.pass(1)
            let text = field.text
            #expect(text.hasPrefix("x") && text.hasSuffix(tail), "\(before) \(text)")
            #expect(HoldOwnerTests.count("きょ", in: text) + HoldOwnerTests.count("今日", in: text)
                        == (app == .textEdit && !tail.isEmpty ? 0 : 1), "\(before) \(text)")
        }
    }

    // Office answers no caret: nothing tells, and the word stays.
    @Test(arguments: [false, true])
    func whereNothingTellsTheWordStays(secure: Bool) throws {
        let field = try SlowField(.textEdit)
        let doc = FakeDocument("", selection: 0..<0)
        if !secure { doc.capabilities = [.surroundingText, .explicitReplacement] }
        try field.rig.activate(doc)
        try field.type("kyou")
        doc.secure = secure
        let pressed = field.now
        field.pass(5)
        try field.press(.character, "a", pressed: pressed)
        doc.secure = false
        #expect(field.text == "きょう" && doc.protectedReads == 0, "\(field.text)")
        try field.type("ii")
        #expect(field.text.hasPrefix("きょう") && field.text.utf16.count <= 5, "\(field.text)")
    }

    // Titiq answered too late there to write.
    @Test(arguments: [KeyKind.character, .space, .return, .delete])
    func aLateAnswerKeepsTheWordWhereNothingTells(key: KeyKind) throws {
        let field = try SlowField(.safari)
        let doc = FakeDocument("", selection: 0..<0)
        doc.capabilities = [.surroundingText, .explicitReplacement]
        try field.rig.activate(doc)
        try field.type("kyou")
        field.rig.duringSend = { _ in field.pass(3.5) }
        try field.press(key, key == .character ? "a" : key == .space ? " " : "")
        field.pass(1)
        try field.type("ii")
        #expect(HoldOwnerTests.count("きょう", in: field.text) == 1, "\(field.text)")
    }

    // The application was busy, and gives the key after an arrow only now.
    @Test(arguments: App.allCases)
    func theKeyAfterAnArrowIsNotTakenForTyped(app: App) throws {
        let field = try SlowField(app)
        try field.type("kyou")
        try field.press(.arrow)
        let pressed = field.now
        field.pass(5)
        try field.press(.character, "a", pressed: pressed)
        try field.type("ii")
        #expect(HoldOwnerTests.count("きょう", in: field.text) == 1 && !field.text.contains("a"), "\(field.text)")
    }

    // The application was busy, and gives the keys only now. Chrome answers no
    // true caret before its first word: there the first letter is typed.
    @Test(arguments: App.allCases)
    func keysOfABusyApplicationAreConverted(app: App) throws {
        for first in [true, false] {
            let field = try SlowField(app)
            if !first {
                try field.type("i")
                try field.press(.return)
            }
            let pressed = field.now
            field.pass(5)
            for letter in "kyoua" { try field.press(.character, String(letter), pressed: pressed) }
            let expected = first ? app == .chrome ? "xkyおうあ" : "xきょうあ" : "xいきょうあ"
            #expect(field.text == expected, "\(field.text)")
        }
    }
}
