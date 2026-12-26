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

    // The first letter kept the application waiting, and the others come while
    // the timer asks it (seen in Chrome): no key of their own writes them.
    enum After: CaseIterable, Sendable { case nothing, away, returned, letter, converter }
    @Test(arguments: App.allCases, After.allCases)
    func lettersThatMeetTheTimerAreShown(app: App, after: After) throws {
        for head in Self.heads {
            for tail in Self.tails + [""] {
                let field = try SlowField(app, text: head, tail: tail)
                field.silent(after == .converter ? 1.2 : 1000)
                try field.type("k")
                field.rig.duringObservation = { _ in
                    for letter in "you" { try field.press(.character, String(letter)) }
                }
                try field.wait(0.4)
                #expect(field.rig.duringObservation == nil)
                if after != .converter {
                    #expect(field.text == head + "kyou" + tail && field.marked == "kyou", "\(field.text)")
                }
                var word = "kyou"
                switch after {
                case .nothing: try field.wait(3)
                case .away:
                    guard app != .textEdit else { continue }
                    try field.leaveAndComeBack()
                    try field.press(.character, "a")
                    word += "a"
                case .returned: try field.press(.return)
                case .letter:
                    try field.press(.character, "a")
                    word += "a"
                case .converter:
                    try field.wait(1)
                    try field.press(.character, "a")
                    word = "きょうあ"
                }
                #expect(field.text == head + word + tail, "\(field.text)")
            }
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

    // A click in the mark, which the application says nothing of. After its
    // first letter Chrome reports the mark and the caret where the caret was
    // before: named there, the word would take a letter of the text.
    @Test(arguments: App.allCases, [KeyKind.character, .return])
    func aClickInTheMarkLeavesTheWord(app: App, key: KeyKind) throws {
        for (held, letters) in [(false, "k"), (false, "u"), (false, "kyou"), (true, "k"), (true, "u"), (true, "kyou")] {
            try each(app) { field, head, tail in
                if held { field.silent(1000) }
                try field.type(letters)
                try field.rig.notify(.click(field.rig.owner))
                try field.press(key, key == .character ? "a" : "")
                try field.press(.return)
                let word = held ? letters : Romaji.all(letters), next = key == .character ? "a" : ""
                let shown = [word + next, Romaji.all(word + next), word + Romaji.all(next)]
                #expect(shown.contains { field.text.replacing("\n", with: "") == head + $0 + tail },
                        "CL \(held) \(letters) \(head)|\(tail): \(field.text)")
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
                // One write, some, and a word converted, which stays selected:
                // in Chrome a letter then takes its place, as before.
                for word in ["う", "きょう", "今日"] where word != "今日" || kind != .chromium || key == .return {
                    let field = try FieldModel(kind, head + tail, at: head.utf16.count, live: false)
                    if word == "う" { try field.show(word) } else { try field.show("k", "き", "きょう") }
                    if word == "今日" { try field.convert(word, selecting: head.utf16.count..<(head.utf16.count + 2)) }
                    try field.leaveAndComeBack()
                    let reply = scriptedReply(kind == .safari ? word + "か" : "か", live: false)
                    try field.press(key, key == .character ? reply : nil)
                    let next = key == .character ? "か" : ""
                    #expect(field.doc.text.replacing("\n", with: "") == head + word + next + tail,
                            "AW \(word) \(head)|\(tail): \(field.doc.text)")
                }
            }
        }
    }

    // The same, of letters held.
    @Test(arguments: App.allCases, [KeyKind.character, .return])
    func heldLettersFinishedMeanwhileStandOnce(app: App, key: KeyKind) throws {
        guard app != .textEdit else { return }
        try each(app) { _, head, tail in
            for letters in ["k", "kyou"] {
                let field = try SlowField(app, text: head, tail: tail)
                field.silent(1000)
                try field.type(letters)
                try field.leaveAndComeBack()
                try field.press(key, key == .character ? "a" : "")
                let next = key == .character ? "a" : ""
                #expect(field.text.replacing("\n", with: "") == head + letters + next + tail,
                        "HA \(letters) \(head)|\(tail): \(field.text)")
            }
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

    // The page takes the mark as its text and says nothing, before the timer
    // looks. With no letter to show nothing is written; one that came meanwhile
    // is written as its own key would write it, and only once.
    @Test(arguments: [false, true])
    func aLookWritesOnlyForALetter(comes: Bool) throws {
        for (head, tail) in Self.heads.flatMap({ head in (Self.tails + [""]).map { (head, $0) } }) {
            func taken() throws -> SlowField {
                let field = try SlowField(.chrome, text: head, tail: tail)
                field.silent(1000)
                try field.type("k")
                return field
            }
            func take(_ field: SlowField) {
                let report = field.doc.underline
                field.doc.mark = nil
                field.doc.reportedMark = report
            }
            let field = try taken()
            field.rig.clearLog()
            field.rig.duringObservation = { [unowned field] _ in
                if comes { try field.press(.character, "y") }
                take(field)
            }
            try field.wait(3)
            #expect(field.rig.writes.count == (comes ? 1 : 0), "\(field.text)")
            let other = try taken()
            take(other)
            if comes { try other.press(.character, "y") }
            #expect(field.text == other.text, "\(field.text) \(other.text)")
        }
    }

    // The page takes the letters as its text, and only then the copy has them:
    // a field that withheld the mark once is not believed later.
    @Test(arguments: ["", "。", "x"])
    func theTimerNeverWritesOverWhatThePageTook(tail: String) throws {
        for head in Self.heads {
            let field = try SlowField(.chrome, text: head, tail: tail)
            field.silent(6)
            try field.type("kyou")
            try field.wait(1)
            let report = field.doc.underline
            (field.doc.mark, field.doc.reportedText) = (nil, nil)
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

extension TextAfterMarkTests {
    // FailedReplayInChromeKeepsTheWordAndTheTextAfterIt (#543). The user
    // never left. The old direct injection of a converted reply is not
    // a nested keystroke (#258). Check the failed restore itself here.
    @Test(arguments: [false, true], [false, true])
    func chromeReplayFailureKeepsTheWordAndTail(live: Bool, submit: Bool) throws {
        for head in ["", "前"] {
            for tail in ["", "に", "にほn", "にほnご"] {
                try replayFailure(head, tail, live: live, submit: submit)
                if head == "前" && tail == "にほn" {
                    try replayFailure(head, tail, live: live, submit: submit, edited: true)
                }
            }
        }
    }

    private func replayFailure(_ head: String, _ tail: String, live: Bool, submit: Bool,
                               edited: Bool = false) throws {
        let offset = head.utf16.count
        let doc = FakeDocument(head + tail, selection: offset..<offset)
        doc.reportedLength = 0
        doc.reportedText = head + tail
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("きょう", live: live))
        try #require(doc.markedText == "きょう")
        // The field itself replaces the mark during the length query.
        // This is a new edit, not a key that might be declined by the IME.
        var changed = false
        if edited {
            rig.duringSend = { [unowned doc] _ in
                doc.onTextRead = { [unowned doc] in
                    doc.onTextRead = nil
                    doc.onLengthRead = { [unowned doc] in
                        doc.onLengthRead = nil
                        do {
                            try doc.replace("東京", at: offset..<(offset + 3), cursor: 2..<2)
                            doc.reportedText = nil
                            changed = true
                        } catch { Issue.record(error) }
                    }
                }
            }
        }
        let failed = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
        if submit {
            try rig.notify(.submit(rig.owner), reply: failed)
        } else {
            #expect(try rig.key(.return, failed) == .consumed)
        }
        #expect(changed == edited)
        #expect(doc.text == head + (edited ? "東京" : "きょう") + tail)
        #expect(doc.mark == (edited ? offset..<(offset + 2) : nil))
    }
}
