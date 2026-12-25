// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// How long ago the application gave Titiq a key (#478, #542).
@MainActor
struct KeyAgeTests {
    typealias App = SlowField.App

    @Test(arguments: [App.textEdit, .chrome], ["", "kyou"])
    func aKeyThatWaitedForAnotherFieldIsNotWrittenLate(app: App, word: String) throws {
        for seconds in [1.0, 2.2, 2.8, 3.5] {
            let field = try SlowField(app)
            try field.type(word)
            let shown = Romaji.all(word)
            let sent = field.now
            try field.busy(seconds)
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

    // The application typed the key itself while Titiq was busy elsewhere.
    // What TextEdit typed over comes back with the next key, as measured.
    @Test(arguments: [App.textEdit, .chrome], ["", "k", "a", "kyo", "kyou"])
    func aKeyTheApplicationTypedIsNotTypedAgain(app: App, word: String) throws {
        for (key, tail) in [(KeyKind.character, ""), (.space, ""), (.character, "後ろの文"), (.space, "後ろの文")] {
            let field = try SlowField(app, tail: tail)
            try field.type(word)
            let shown = Romaji.all(word), letter = key == .space ? " " : "a"
            let sent = field.now
            try field.busy(4)
            try field.press(key, letter, sent: sent)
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
            // Chrome tells that the mark is as it was, and the word goes on. One
            // of a single letter may end there.
            #expect(app == .textEdit || shown.count == 1 || field.commits == 0, "\(text)")
        }
    }

    // And once more, right after.
    @Test(arguments: [App.textEdit, .chrome], ["k", "kyou"])
    func twoKeysTheApplicationTypedAreNotTypedAgain(app: App, word: String) throws {
        let field = try SlowField(app)
        try field.type(word)
        for _ in 0..<2 {
            let sent = field.now
            try field.busy(4)
            try field.press(.character, "a", sent: sent)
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

    private func office(_ app: App = .textEdit) throws -> SlowField {
        let field = try SlowField(app)
        let doc = FakeDocument("", selection: 0..<0)
        doc.capabilities = [.surroundingText, .explicitReplacement]
        try field.rig.activate(doc)
        return field
    }

    // Office answers no caret: nothing tells, and the word stays.
    @Test(arguments: [false, true])
    func whereNothingTellsTheWordStays(secure: Bool) throws {
        let field = try secure ? SlowField(.safari) : office(.safari)
        try field.type("kyou")
        let shown = field.text
        field.doc.secure = secure
        let sent = field.now
        try field.busy(4)
        try field.press(.character, "a", sent: sent)
        field.doc.secure = false
        #expect(field.text == shown && field.doc.protectedReads == 0, "\(field.text)")
        try field.type("ii")
        #expect(field.text.hasPrefix(shown) && field.text.utf16.count <= shown.utf16.count + 2, "\(field.text)")
    }

    // The application keeps the key that Titiq gave it, as Cmd+A: the caret
    // may be anywhere, and nothing is written there.
    @Test func afterAnotherKeyNothingIsWrittenBlindly() throws {
        let field = try office(.safari)
        try field.type("kyou")
        field.rig.duringSend = { _ in field.pass(3.5) }
        try field.press(.character, "a")
        #expect(try field.press(.unmapped) == .passThrough)
        field.rig.clearLog()
        try field.press(.character, "i")
        #expect(field.commits == 0, "\(field.text)")
    }

    // TextEdit asks for the word when it gave up waiting, as measured.
    @Test(arguments: ["", "後ろの文"], [KeyKind.character, .space, .delete])
    func theRequestAfterATimeoutWritesOnce(tail: String, key: KeyKind) throws {
        for before in [false, true] {
            let field = try SlowField(.textEdit, tail: tail)
            try field.type("kyou")
            field.rig.duringSend = { _ in
                field.pass(3.5)
                if before { try field.submit() }
            }
            try field.press(key, key == .character ? "a" : key == .space ? " " : "")
            if !before { try field.submit() }
            field.pass(0.1)
            try field.type("ii")
            let text = field.text
            #expect(HoldOwnerTests.count("きょう", in: text) == (tail.isEmpty ? 1 : 0), "\(text)")
            #expect(text.hasSuffix(tail) && (tail.isEmpty || HoldOwnerTests.count("後", in: text) == 1), "\(text)")
        }
    }

    // A slow key that the application did not type leaves the word as it is,
    // whatever comes next.
    @Test(arguments: App.allCases)
    func aSlowKeyThatWasNotTypedChangesNothing(app: App) throws {
        for seconds in [2.7, 5] where app == .safari || seconds < 3 {
            let field = try SlowField(app)
            try field.type("kyo")
            field.rig.afterWrite = { _ in field.pass(seconds) }
            try field.press(.character, "u")
            try field.rig.notify(.cursor(field.rig.owner))
            _ = try field.rig.drive(.input(field.rig.owner, .modifier(.other)),
                                          reply: scriptedReply(consumed: false), then: nil)
            try field.type("a")
            #expect(field.text == "xきょうあ" && field.marked == "きょうあ", "\(field.text)")
        }
    }

    // Letters that are not shown yet stay when a late key says nothing.
    @Test(arguments: [App.textEdit, .chrome])
    func aLateKeyKeepsWhatIsNotShown(app: App) throws {
        let field = try SlowField.held(app, "kyou", 1000)
        field.rig.slowness = second * (app == .chrome ? 6 : 3) / 10
        try field.press(.character, "u")
        field.rig.slowness = 0
        try #require(field.marked == "kyou")
        let sent = field.now
        try field.busy(4)
        try field.press(.character, "a", sent: sent)
        try field.press(.return)
        try field.type("i")
        try field.press(.return)
        let text = field.text
        #expect(HoldOwnerTests.count("u", in: text) == 2 && HoldOwnerTests.count("i", in: text) == 1, "\(text)")
        // The application typed the late one: it is not kept too.
        #expect(HoldOwnerTests.count("a", in: text) == 1, "\(text)")
    }

    // Also with no mark. The late key is the application's, and not kept too.
    @Test(arguments: [App.textEdit, .chrome])
    func aLateKeyIsNotKeptWithWhatIsNotShown(app: App) throws {
        var met = 0
        for step in [0.2, 0.4, 0.6, 1] {
            let field = try SlowField.troubled(app, .ended, 1000)
            field.rig.slowness = UInt64(step * Double(second))
            field.rig.duringObservation = { _ in try field.press(.character, "a") }
            try field.press(.character, "k")
            field.rig.slowness = 0
            guard field.marked == nil, field.rig.core.unsent?.hasUnseen == true else { continue }
            met += 1
            let sent = field.now
            try field.busy(4)
            try field.press(.character, "o", sent: sent)
            try field.wait(1)
            try field.press(.return)
            let text = field.text
            #expect(HoldOwnerTests.count("o", in: text) == 1 && HoldOwnerTests.count("a", in: text) == 1, "\(text)")
        }
        #expect(met > 0)
    }

    // A click or Cmd ends them too when it cannot be told whether the mark is
    // still there: what comes next may stand on text selected elsewhere.
    @Test(arguments: [App.textEdit, .chrome], [false, true])
    func whatIsNotShownBehindADoubtedMarkIsNotWrittenElsewhere(app: App, clicks: Bool) throws {
        let field = try SlowField.held(app, "kyou", 1000)
        field.rig.slowness = second * (app == .chrome ? 6 : 3) / 10
        try field.press(.character, "u")
        field.rig.slowness = 0
        try #require(field.marked == "kyou")
        let sent = field.now
        try field.busy(4)
        try field.press(.character, "a", sent: sent)
        if clicks { try field.rig.notify(.click(field.rig.owner)) } else { try field.press(.unmapped) }
        #expect(field.rig.core.unsent == nil)
        // The application ends the mark and selects all.
        let text = field.text
        field.doc.mark = nil
        field.doc.selection = 0..<text.utf16.count
        try field.wait(1)
        #expect(field.text == text, "\(field.text)")
        // The application has this one, and only this one.
        try field.press(.return)
        try field.wait(1)
        #expect(HoldOwnerTests.count("u", in: field.text) <= HoldOwnerTests.count("u", in: text), "\(field.text)")
    }

    // Titiq answered too late there to write.
    @Test(arguments: [KeyKind.character, .space, .return, .delete])
    func aLateAnswerKeepsTheWordWhereNothingTells(key: KeyKind) throws {
        let field = try office(.safari)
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
        #expect(field.text == "xきょうあいい", "\(field.text)")
    }

    // Only the application was busy: the keys are as good as new, also where
    // the field tells nothing.
    enum Place: CaseIterable, Sendable { case textEdit, safari, chrome, office }
    @Test(arguments: Place.allCases, ["", "x"])
    func keysOfABusyApplicationAreConverted(place: Place, text: String) throws {
        for word in ["", "kyou"] {
            let field = switch place {
            case .textEdit: try SlowField(.textEdit, text: text)
            case .safari: try SlowField(.safari, text: text)
            case .chrome: try SlowField(.chrome, text: text)
            case .office: try office()
            }
            let before = field.text
            try field.type(word)
            // A clause is selected.
            if place == .chrome, !word.isEmpty { field.doc.selection = field.doc.mark ?? 0..<0 }
            let pressed = field.now
            field.pass(3)
            for letter in "kyoua" { try field.press(.character, String(letter), pressed: pressed) }
            #expect(field.text == before + Romaji.all(word) + "きょうあ", "\(field.text)")
        }
    }

    // Titiq was busy, and free again long before the key came.
    @Test func whatWasOverBeforeTheKeyCameDoesNotCount() throws {
        let field = try SlowField(.chrome, text: "")
        let pressed = field.now
        try field.busy(4)
        field.pass(3)
        try field.press(.character, "a", pressed: pressed)
        #expect(field.text == "あ", "\(field.text)")
    }
}

extension KeyAgeTests {
    // Titiq is busy twice, and Chrome types both keys before the word: that is
    // how far its caret moved, and the next key ends the word where it is.
    @Test(arguments: [KeyKind.return, .arrow, .character, .space, .escape], [false, true])
    func theWordEndsWhereTwoLateKeysMovedIt(key: KeyKind, comesBack: Bool) throws {
        let field = try movedTwice()
        if comesBack { field.pass(12) }
        for _ in 0..<2 {
            try field.press(key, key == .character ? "o" : key == .space ? " " : "")
            try field.wait(1)
            #expect(HoldOwnerTests.count("kyou", in: field.text) == 1, "\(field.text)")
        }
    }

    // The field reports another length, so nothing may end the word. The key
    // that gives it up leaves it, and no letter not shown yet takes its place.
    @Test(arguments: [false, true])
    func whatIsNotShownNeverTakesThePlaceOfAWordGivenUp(comesBack: Bool) throws {
        let field = try movedTwice()
        field.doc.reportedMark = .value(try #require(DocumentRange(location: 0, length: 2)))
        if comesBack { field.pass(12) }
        for _ in 0..<3 {
            try field.press(.tab)
            try field.wait(1)
            #expect(field.text == "xaikyou" && field.commits == 0, "\(field.text)")
        }
        #expect(field.rig.core.unsent == nil && field.rig.core.phase.mark == nil)
    }

    private func movedTwice() throws -> SlowField {
        let field = try SlowField.held(.chrome, "kyou", 12)
        field.rig.duringObservation = { _ in field.pass(3.5) }
        try field.press(.character, "a")
        let sent = field.now
        try field.busy(4)
        try field.press(.character, "i", sent: sent)
        try #require(field.text == "xaikyou" && field.rig.core.unsent?.hasUnseen == true, "\(field.text)")
        return field
    }
}
