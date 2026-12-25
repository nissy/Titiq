// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// No letter that Titiq took is lost or typed twice, whatever ends the mark
// that shows it, or keeps it from being shown (#478).
@MainActor
struct HoldOwnerTests {
    typealias App = SlowField.App

    static func count(_ part: String, in text: String) -> Int { text.components(separatedBy: part).count - 1 }

    // The first letter comes too late to be written. The ones that came in
    // the middle of it were taken, and are written after it.
    @Test(arguments: App.allCases, ["a", "ai", "aiu"])
    func whatCameInTheMiddleOfALateLetterStays(app: App, inside: String) throws {
        for step in [0.2, 0.4, 0.6, 1] {
            let field = try SlowField.troubled(app, .ended, 8)
            field.rig.slowness = UInt64(step * Double(second))
            field.rig.duringObservation = { _ in for letter in inside { try field.press(.character, String(letter)) } }
            try field.press(.character, "k")
            field.rig.slowness = 0
            field.pass(0.1)
            let kana = Romaji.all(inside), whole = Romaji.all("k" + inside)
            let more = try field.comesBack(12, writes: true)
            #expect(["xk" + kana + more, "x" + whole + more].contains(field.text), "\(step) \(field.text)")
        }
    }

    // The application ends the mark by itself and says nothing.
    enum End: CaseIterable, Sendable { case committed, cleared }
    @Test(arguments: [App.textEdit, .safari], End.allCases)
    func whatTheApplicationEndedIsNotWrittenAgain(app: App, end: End) throws {
        for key in [KeyKind.character, .return, .space, .delete, .arrow] {
            for inside in [false, true] {
                let field = try SlowField.held(app, "kyou", 8)
                let doc = field.doc
                if end == .committed { doc.mark = nil } else {
                    (doc.mark, doc.selection) = (0..<5, 0..<5)
                    try doc.replace("x")
                    doc.mark = nil
                }
                let left = end == .committed ? "xkyou" : "x"
                if inside { field.rig.duringObservation = { _ in try field.press(.character, "a") } }
                try field.press(key, key == .character ? "h" : key == .space ? " " : "")
                try field.wait(1)
                #expect(field.commits <= (inside ? 1 : 0), "\(key) \(field.text)")
                #expect(Self.count("kyou", in: field.text) <= 1, "\(key) \(field.text)")
                if key == .character {
                    if !inside { try field.type("a") }
                    try field.wait(12)
                    #expect(field.text == left + "は" && field.marked == "は", "\(inside) \(field.text)")
                } else if inside {
                    try field.wait(12)
                    #expect(field.text.hasSuffix("a") || field.text.hasSuffix("あ"), "\(key) \(field.text)")
                }
            }
        }
    }

    // A letter that is not shown yet is a part of what ends.
    enum Ending: CaseIterable, Sendable { case enter, submit }
    @Test(arguments: App.allCases, Ending.allCases)
    func whatIsNotShownYetIsCommittedToo(app: App, ending: Ending) throws {
        for late in [false, true] {
            let field = try SlowField.held(app, "kyo", 1000)
            for letter in ["u", "a"] {
                field.rig.slowness = second
                try field.press(.character, letter)
                field.rig.slowness = 0
            }
            guard field.marked == "kyo" else { continue }
            if late {
                field.rig.slowness = second
                if ending == .enter { try field.press(.return) } else { try field.submit() }
                field.rig.slowness = 0
            }
            if ending == .enter { try field.press(.return) } else { try field.submit() }
            #expect(Self.count("kyoua", in: field.text) == 1 && field.marked == nil, "\(late) \(field.text)")
        }
    }

    // A letter in the middle of what commits the others.
    @Test(arguments: App.allCases, Ending.allCases)
    func aLetterInTheMiddleOfTheCommitStays(app: App, ending: Ending) throws {
        for place in 0..<3 {
            let field = try SlowField.held(app, "kyou", 1000)
            let hook: CoreRig.Hook = { _ in try field.press(.character, "a") }
            switch place {
            case 0: field.rig.beforeWrite = hook
            case 1: field.rig.duringWrite = hook
            default: field.rig.afterWrite = hook
            }
            if ending == .enter { try field.press(.return) } else { try field.submit() }
            try field.wait(1)
            #expect(field.text == "xkyoua", "\(place) \(field.text)")
        }
    }

    // The field refuses a write: nothing is taken back, and nothing is lost.
    @Test(arguments: [App.textEdit, .safari], [KeyKind.character, .return])
    func aRefusedWriteLosesNothing(app: App, key: KeyKind) throws {
        let field = try SlowField.held(app, "kyou", 1000)
        field.rig.beforeWrite = { _ in field.doc.reportedMark = .reportedMark(location: 0, length: 9) }
        try field.press(key, key == .character ? "a" : "")
        field.doc.reportedMark = nil
        #expect(field.text == "xkyou")
        try field.press(.return)
        #expect(field.text == (key == .character ? "xkyoua" : "xkyou") && field.marked == nil && field.commits == 1,
                "\(field.text)")
    }

    // Chrome: only a letter writes, so it may take longer than thirty seconds.
    @Test func chromeWaitsForALetterAndNotForThirtySeconds() throws {
        for seconds in [2.0, 40] {
            let field = try SlowField.held(.chrome, "kyou", seconds)
            field.rig.clearLog()
            try field.wait(38)
            #expect(field.rig.writes.isEmpty && field.marked == "kyou")
            try field.type("ha")
            field.pass(3)
            if seconds == 2 {
                #expect(field.text == "xきょうは" && field.marked == "きょうは", "\(field.text)")
                // Nothing is asked again and again meanwhile.
                #expect(field.rig.timer.fire == nil)
            } else { #expect(field.text.hasPrefix("xkyou"), "\(field.text)") }
        }
    }
}

// What else can be held, or ends it, in the middle of the way (#478).
@MainActor
struct HeldContentTests {
    typealias App = SlowField.App

    // Protection begins while they are sent.
    @Test(arguments: [App.textEdit, .safari], [1, 3])
    func protectionInTheMiddleSendsNoMore(app: App, count: Int) throws {
        let field = try SlowField.held(app, "kyou", 2)
        field.pass(3)
        var sent = 0
        func watch() {
            field.rig.duringSend = { _ in
                sent += 1
                if sent == count { field.doc.secure = true } else { watch() }
            }
        }
        watch()
        field.rig.clearLog()
        field.ended.clearLog()
        try field.wait(1)
        let received = field.ended.received.count
        #expect(sent == count && field.text == "xkyou" && field.rig.writes.isEmpty, "\(sent) \(field.text)")
        #expect(received <= count && field.rig.core.unsent == nil)
        field.doc.secure = false
        try field.wait(5)
        #expect(field.ended.received.count == received && field.text == "xkyou")
    }

    // In Kana input the key K shows what it types.
    @Test(arguments: App.allCases)
    func kanaInputShowsKana(app: App) throws {
        let field = try SlowField(app)
        field.rig.shows = { ["t": "か", "[": "゛"][$0] ?? $0 }
        field.silent(1000)
        try field.type("t[")
        #expect(field.marked == "か゛", "\(field.text)")
        try field.press(.delete)
        #expect(field.marked == "か")
        try field.press(.return)
        #expect(field.text == "xか" && field.marked == nil && field.commits == 1)
    }

    // The punctuation converts the word before it: a letter follows neither.
    enum Known: CaseIterable, Sendable { case yes, off, late }
    @Test(arguments: [App.textEdit, .safari], Known.allCases)
    func punctuationThatConverts(app: App, known: Known) throws {
        let field = try SlowField(app)
        func set(_ ends: String) {
            var settings = InputSettings(mode: .hiragana, liveConversion: false, correctionContext: false,
                                         yenAsBackslash: false)
            settings.wordEnds = ends
            field.rig.core.settingsRead(settings)
        }
        if known == .yes { set("。") }
        field.silent(8)
        try field.type("kyou。ha")
        if known == .yes {
            #expect(field.text == "xkyou。ha" && field.marked == "ha" && field.commits == 1, "\(field.text)")
        } else { #expect(field.marked == "kyou。ha" && field.commits == 0, "\(field.text)") }
        if known == .late { set("。") }
        try field.wait(12)
        // Never what the user did not see.
        let expected = switch known {
        case .yes: "xkyou。は"
        case .off: "xきょう。は"
        case .late: "xkyou。ha"
        }
        #expect(field.text == expected && field.commits == (known == .yes ? 1 : 0), "\(field.text)")
    }

    // What is kept after a refused write does not keep the keys for good.
    @Test func aFieldThatRefusesEveryWriteStopsNoKeyForGood() throws {
        let field = try SlowField.held(.textEdit, "kyou", 1000)
        field.doc.reportedMark = .reportedMark(location: 0, length: 9)
        var passed = false
        for _ in 0..<6 { passed = try field.press(.return) == .passThrough || passed }
        #expect(passed && HoldOwnerTests.count("kyou", in: field.text) <= 1, "\(field.text)")
    }
}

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
            #expect(word.isEmpty || HoldOwnerTests.count(shown, in: field.text) == (whole ? 1 : 0),
                    "\(seconds) \(field.text)")
        }
    }

    // The application typed the key itself long ago, and Titiq was not busy.
    @Test(arguments: [App.textEdit, .chrome], [KeyKind.character, .space])
    func aKeyTheApplicationTypedIsNotTypedAgain(app: App, key: KeyKind) throws {
        for word in ["", "kyou"] {
            let field = try SlowField(app)
            try field.type(word)
            let shown = Romaji.all(word), letter = key == .space ? " " : "a"
            field.pass(4)
            try field.press(key, letter, sent: field.now - 4 * second)
            let expected = app == .textEdit || word.isEmpty ? "x" + letter : "x" + letter + shown
            #expect(field.text == expected, "\(field.text)")
            field.pass(0.1)
            try field.type("i")
            #expect(field.text.hasPrefix("x" + letter) && HoldOwnerTests.count("い", in: field.text)
                    + HoldOwnerTests.count("i", in: field.text) <= 1, "\(field.text)")
            let stays = !word.isEmpty && app == .chrome
            #expect(!stays || HoldOwnerTests.count(shown, in: field.text) == 1, "\(field.text)")
        }
    }

    // The application was busy, and gives the keys only now.
    @Test(arguments: App.allCases)
    func keysOfABusyApplicationAreConverted(app: App) throws {
        let field = try SlowField(app)
        let pressed = field.now
        field.pass(5)
        for letter in "kyoua" { try field.press(.character, String(letter), pressed: pressed) }
        #expect(field.text == "xきょうあ" && field.marked == "きょうあ", "\(field.text)")
    }
}

// The application ends a word while its key waits for the converter (#542).
@MainActor
struct EndedMeanwhileTests {
    typealias App = SlowField.App

    enum Report: CaseIterable, Sendable { case none, hidden, raises }
    @Test(arguments: App.allCases, Report.allCases)
    func aWordThatEndedMeanwhileIsNotWrittenAgain(app: App, report: Report) throws {
        for key in [KeyKind.character, .return] {
            for office in [false, true] where !office || app == .textEdit {
                let field = try SlowField(app)
                if office {
                    let doc = FakeDocument("", selection: 0..<0)
                    doc.capabilities = [.surroundingText, .explicitReplacement]
                    try field.rig.activate(doc)
                }
                try field.type("kyou")
                try #require(field.marked == "きょう")
                let doc = field.doc
                field.silent(1000)
                field.actsAt = field.now + second / 2
                let rig = field.rig
                field.meanwhile = {
                    doc.mark = nil
                    doc.readable = true
                    doc.reportedMark = report == .none ? .absent : .unavailable
                    if report == .raises { rig.markQueryRaises = { true } }
                }
                try field.press(key, key == .character ? "h" : "")
                #expect(HoldOwnerTests.count("きょう", in: field.text) == 1, "\(key) \(office) \(field.text)")
            }
        }
    }
}
