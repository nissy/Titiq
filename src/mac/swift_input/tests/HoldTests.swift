// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Letters typed while the converter is not there yet are held, shown as they
// were typed, and converted once it answers (#478).
@MainActor
struct HoldTests {
    typealias App = SlowField.App
    enum Trouble: CaseIterable, Sendable { case silent, ended }

    private func field(_ app: App, _ trouble: Trouble = .silent, _ seconds: Double = 5, live: Bool = false,
                       probe: Bool = false) throws -> SlowField {
        let field = try SlowField(app, live: live, probe: probe)
        begin(trouble, seconds, field)
        return field
    }

    private func begin(_ trouble: Trouble, _ seconds: Double, _ field: SlowField) {
        if case .silent = trouble { field.silent(seconds) } else { field.stop(takes: seconds) }
    }

    // Shows "kyou", held.
    private func held(_ app: App, _ letters: String = "kyou", _ seconds: Double = 20) throws -> SlowField {
        let field = try field(app, .silent, seconds)
        try field.type(letters)
        try #require(field.marked == letters.replacing(" ", with: ""), "\(field.text)")
        return field
    }

    @Test(arguments: App.allCases, Trouble.allCases)
    func aWordTypedMeanwhileIsConverted(app: App, trouble: Trouble) throws {
        for (live, probe) in [(false, false), (true, false), (true, true)] {
            for seconds in [2.0, 3.2, 5, 12] {
                let field = try field(app, trouble, seconds, live: live, probe: probe)
                try field.type("kyou")
                try field.wait(seconds + 1)
                #expect(field.text == "xきょう" && field.marked == "きょう", "\(live) \(probe) \(seconds) \(field.text)")
                #expect(field.commits == 0)
                try field.press(.return)
                #expect(field.text == "xきょう" && field.marked == nil && field.commits == 1)
            }
        }
    }

    @Test(arguments: App.allCases, Trouble.allCases)
    func oneLetterIsNeitherLostNorTwice(app: App, trouble: Trouble) throws {
        let field = try field(app, trouble, 3.2)
        try field.type("k")
        #expect(field.text == "xk" && field.marked == "k", "\(field.text)")
        try field.wait(5)
        #expect(field.text == "xk" && field.marked == "k", "\(field.text)")
        try field.type("a")
        #expect(field.text == "xか" && field.marked == "か", "\(field.text)")
    }

    // The next letter finds the converter before the timer does.
    @Test(arguments: App.allCases)
    func theNextLetterConvertsAll(app: App) throws {
        let field = try field(app, .silent, 1.25)
        try field.type("k")
        field.pass(1)
        field.rig.clearLog()
        try field.type("yo")
        #expect(field.text == "xきょ" && field.marked == "きょ", "\(field.text)")
        try field.type("u")
        #expect(field.text == "xきょう" && field.commits == 0)
    }

    // A letter that comes in the middle of a call to the application.
    enum Inside: CaseIterable, Sendable { case looking, beforeWriting, writing, written }
    @Test(arguments: App.allCases, Inside.allCases)
    func aLetterInTheMiddleKeepsItsPlace(app: App, place: Inside) throws {
        for count in [0, 1, 3] {
            let field = try field(app, .silent, 5)
            let word = "kyou"
            let before = word.prefix(count), next = word.dropFirst(count)
            try field.type(String(before))
            let hook: CoreRig.Hook = { _ in try field.press(.character, String(next.dropFirst().first!)) }
            guard next.count > 1 else { continue }
            switch place {
            case .looking: field.rig.duringObservation = hook
            case .beforeWriting: field.rig.beforeWrite = hook
            case .writing: field.rig.duringWrite = hook
            case .written: field.rig.afterWrite = hook
            }
            try field.press(.character, String(next.first!))
            try field.type(String(next.dropFirst(2)))
            try field.wait(6)
            #expect(field.text == "xきょう" && field.marked == "きょう", "\(count) \(field.text)")
        }
    }

    // A word that is shown ends as it is within the time of the application,
    // and what the converter had of it never comes back.
    @Test(arguments: App.allCases, Trouble.allCases)
    func aWordThatIsShownStays(app: App, trouble: Trouble) throws {
        for (key, letter) in [(KeyKind.character, "h"), (.return, ""), (.delete, ""), (.arrow, ""), (.space, " "),
                              (.escape, ""), (.tab, "")] {
            let field = try SlowField(app)
            try field.type("kyou")
            try #require(field.marked == "きょう")
            field.rig.clearLog()
            begin(trouble, 6, field)
            try field.press(key, letter)
            #expect(field.text.hasPrefix("xきょ") && field.commits <= 1, "\(key) \(field.text)")
            let word = key == .delete && field.text == "xきょ" ? "xきょ" : "xきょう"
            #expect(field.text == word + (key == .character ? "h" : ""), "\(key) \(field.text)")
            field.pass(0.1)
            if key == .character { try field.type("a") } else { try field.type("ha") }
            try field.wait(8)
            #expect(field.text == word + "は" && field.marked == "は", "\(key) \(field.text)")
        }
    }

    @Test(arguments: App.allCases, [KeyKind.return, .tab, .escape, .arrow, .other, .directCommand])
    func aKeyThatEndsItWritesWhatIsShownOnce(app: App, key: KeyKind) throws {
        for letters in ["kyou", "kyou "] {
            let field = try held(app, letters)
            #expect(try field.press(key) == .consumed)
            #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1, "\(field.text)")
            try field.submit()
            try field.wait(25)
            #expect(field.text == "xkyou" && field.commits == 1)
            try field.type("ha")
            #expect(field.text == "xkyouは" && field.marked == "は", "\(field.text)")
        }
    }

    @Test(arguments: App.allCases)
    func aRequestToCommitWritesItOnce(app: App) throws {
        let field = try held(app)
        try field.submit()
        try field.submit()
        #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1)
    }

    @Test(arguments: App.allCases)
    func deleteTakesTheLastLetter(app: App) throws {
        var field = try held(app, "kyoua", 5)
        try field.press(.delete)
        #expect(field.marked == "kyou" && field.text == "xkyou")
        try field.wait(6)
        #expect(field.text == "xきょう" && field.marked == "きょう", "\(field.text)")

        field = try held(app, "ky")
        for _ in 0..<2 { #expect(try field.press(.delete) == .consumed) }
        #expect(field.text == "x" && field.marked == nil && field.commits == 0, "\(field.text)")
        try field.type("h")
        #expect(field.text == "xh" && field.marked == "h", "\(field.text)")
        try field.press(.delete)
        // With nothing held it is the application's.
        #expect(try field.press(.delete) == .passThrough)
        #expect(field.text == "", "\(field.text)")
    }

    @Test(arguments: App.allCases)
    func oneSpaceIsKept(app: App) throws {
        for (keys, shown, all) in [("kyou ", "今日", "x今日"), ("kyou  ", "今日", "x今日"),
                                   ("kyou 2", "2", "xkyou2"), ("kyou ha", "は", "xkyouは")] {
            let field = try field(app, .silent, 5)
            try field.type(keys)
            try field.wait(6)
            #expect(field.text == all && field.marked == shown, "\(keys) \(field.text)")
        }
        let field = try held(app, "kyou ", 5)
        try field.press(.delete)
        #expect(field.marked == "kyo")
        try field.type("u")
        try field.wait(6)
        #expect(field.text == "xきょう" && field.marked == "きょう", "\(field.text)")
    }

    // The application's, with nothing written: the word waits for the next key.
    @Test(arguments: App.allCases, [false, true])
    func aClickOrAShortcutWritesNothing(app: App, click: Bool) throws {
        let field = try held(app, "kyou", 3)
        field.rig.clearLog()
        if click { try field.rig.notify(.click(field.rig.owner)) } else {
            #expect(try field.press(.unmapped) == .passThrough)
        }
        try field.wait(6)
        #expect(field.text == "xkyou" && field.marked == "kyou" && field.rig.writes.isEmpty)
        try field.press(.return)
        #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1, "\(field.text)")
        try field.type("ha")
        #expect(field.text == "xkyouは" && field.marked == "は", "\(field.text)")
    }

    @Test(arguments: App.allCases)
    func theModeKeys(app: App) throws {
        var field = try held(app)
        #expect(try field.press(.kana) == .consumed)
        #expect(field.marked == "kyou" && field.rig.core.mode == .hiragana)
        #expect(try field.press(.eisu) == .consumed)
        #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1)
        #expect(field.rig.core.mode == .direct && field.rig.core.modes.owed == .direct)

        field = try held(app)
        try field.rig.notify(.mode(field.rig.owner, .fullKatakana))
        #expect(field.text == "xkyou" && field.marked == nil && field.rig.core.mode == .fullKatakana)
    }

    @Test(arguments: App.allCases)
    func whatDoesNothing(app: App) throws {
        let field = try held(app, "kyou", 5)
        #expect(try field.rig.drive(.modifier(field.rig.owner, .other), reply: nil, then: nil, input: .modifier)
                == .passThrough)
        try field.rig.notify(.cursor(field.rig.owner))
        try field.rig.notify(.activate(field.rig.owner, live: field.rig.liveFields))
        try field.wait(6)
        #expect(field.text == "xきょう" && field.marked == "きょう", "\(field.text)")
    }

    // Away without a request to commit: it ends with the first key after that.
    @Test(arguments: [App.textEdit, .safari])
    func leavingWritesNothing(app: App) throws {
        let field = try held(app, "kyou", 3)
        let doc = field.doc
        field.rig.clearLog()
        try field.rig.deactivate()
        #expect(field.rig.writes.isEmpty && field.text == "xkyou")
        field.pass(4)
        try field.rig.activate(doc)
        #expect(field.rig.writes.isEmpty)
        try field.press(.return)
        #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1, "\(field.text)")
        try field.type("ha")
        #expect(field.text == "xkyouは" && field.marked == "は", "\(field.text)")
    }

    // It never comes: nothing is written by itself, and what follows is not held.
    @Test(arguments: App.allCases)
    func afterThirtySecondsTheNextKeyEndsIt(app: App) throws {
        let field = try held(app, "kyou", 1000)
        field.rig.clearLog()
        try field.wait(40)
        #expect(field.rig.writes.isEmpty && field.marked == "kyou" && field.rig.timer.fire == nil)
        try field.press(.return)
        #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1)
    }

    // What the application did with it meanwhile is never written over.
    enum Change: CaseIterable, Sendable { case committed, cleared, moved, otherText }
    @Test(arguments: Change.allCases, [App.textEdit, .safari])
    func aChangedFieldIsLeftAlone(change: Change, app: App) throws {
        let field = try held(app, "kyou", 3)
        let doc = field.doc
        switch change {
        case .committed: doc.mark = nil
        case .cleared: (doc.mark, doc.selection) = (0..<5, 0..<5); try doc.replace("")
        case .moved: doc.selection = 0..<0
        case .otherText: (doc.mark, doc.selection) = (1..<5, 1..<5); try doc.replace("abcd", cursor: 4..<4)
        }
        let text = field.text
        field.rig.clearLog()
        try field.wait(6)
        #expect(field.text == text && field.rig.writes.isEmpty, "\(field.text)")
        try field.type("ha")
        #expect(!field.text.contains("きょう"), "\(field.text)")
    }

    // Chrome answers the caret before its first write once more.
    @Test func aSelectionThatIsLateIsWaitedFor() throws {
        let field = try field(.chrome, .silent, 1.1)
        try field.type("a")
        #expect(field.marked == "a")
        field.doc.reportedSelection = .reportedMark(location: 0, length: 0)
        try field.wait(1)
        #expect(field.marked == "a" && field.text == "xa")
        field.doc.reportedSelection = nil
        try field.wait(1)
        #expect(field.text == "xあ" && field.marked == "あ", "\(field.text)")
    }

    @Test(arguments: App.allCases)
    func protectionSendsNothing(app: App) throws {
        for key in [KeyKind.character, .return] {
            let field = try held(app, "kyou", 3)
            field.pass(4)
            field.ended.clearLog()
            field.doc.secure = true
            let reads = field.doc.protectedReads
            try field.wait(1)
            #expect(field.ended.received.isEmpty && field.doc.protectedReads == reads)
            _ = try field.press(key, key == .character ? "a" : "")
            #expect(field.doc.protectedReads == reads && !field.text.contains("きょう"), "\(field.text)")
        }
    }

    // It ends again before all was converted.
    @Test(arguments: App.allCases, [1, 2, 4])
    func anotherEndChangesNothing(app: App, count: Int) throws {
        let field = try held(app, "kyou", 2)
        field.rig.clearLog()
        field.delay.dies = count
        try field.wait(8)
        #expect(field.text == "xきょう" && field.marked == "きょう" && field.commits == 0, "\(field.text)")
        #expect(field.rig.writes.count == 1)
    }

    // A key that comes while the converted word is written.
    enum Late: CaseIterable, Sendable { case enter, submit, click, delete }
    @Test(arguments: [App.textEdit, .safari], Late.allCases)
    func whatComesWhileItIsWritten(app: App, event: Late) throws {
        for during in [false, true] {
            let field = try held(app, "kyou", 2)
            let hook: CoreRig.Hook = { rig in
                switch event {
                case .enter: try field.press(.return)
                case .submit: try rig.notify(.submit(rig.owner))
                case .click: try rig.notify(.click(rig.owner))
                case .delete: try field.press(.delete)
                }
            }
            if during { field.rig.afterWrite = hook } else { field.rig.beforeWrite = hook }
            try field.wait(3)
            let texts = event == .delete ? ["xkyo", "xきょ", "xきょう"] : during ? ["xきょう"] : ["xkyou"]
            #expect(texts.contains(field.text), "\(during) \(field.text)")
            #expect(field.commits <= 1)
            // Nothing of it is in what is typed next.
            try field.press(.return)
            let word = field.text
            #expect(field.marked == nil && texts.contains(word), "\(during) \(word)")
            try field.type("ha")
            #expect(field.text == word + "は" && field.marked == "は", "\(during) \(field.text)")
        }
    }

    @Test(arguments: App.allCases)
    func aHundredLettersAtMost(app: App) throws {
        let field = try held(app, String(repeating: "k", count: 100))
        try field.type("m")
        #expect(field.text == "x" + String(repeating: "k", count: 100) + "m" && field.marked == nil)
        #expect(field.commits == 1)
        try field.type("n")
        #expect(field.text.hasSuffix("kmn") && field.marked == nil)
        try field.wait(25)
        try field.type("ha")
        #expect(field.text.hasSuffix("kmnは") && field.marked == "は")
    }

    // Where the caret cannot be read nothing is held, and one time is waited.
    @Test func officeTakesTheLetters() throws {
        let field = try SlowField(.textEdit)
        let doc = FakeDocument("", selection: 0..<0)
        doc.capabilities = [.displayModeSwitch, .explicitReplacement]
        try field.rig.activate(doc)
        field.silent(20)
        let start = field.now
        try field.type("kyou")
        #expect(field.text == "kyou" && field.marked == nil, "\(field.text)")
        #expect(field.now - start < 3 * second)
    }

    // The field was never read, or was left with a word.
    @Test(arguments: [App.textEdit, .safari], [false, true])
    func inAFieldWhoseSettingsAreUnread(app: App, word: Bool) throws {
        let field = try SlowField(app)
        if word { try field.type("kyou") }
        let doc = field.doc
        try field.rig.deactivate()
        field.stop(takes: 8)
        try field.rig.activate(doc)
        try #require(field.rig.core.settingsUnread)
        try field.type("ha")
        let before = word ? "xきょう" : "x"
        #expect(field.text == before + "ha" && field.marked == "ha", "\(field.text)")
        try field.wait(10)
        #expect(field.text == before + "は" && field.marked == "は", "\(field.text)")
        #expect(!field.rig.core.settingsUnread)
    }

    // What each application takes for a question is not the converter's, but
    // no first write begins once the application may have acted itself.
    @Test(arguments: [App.textEdit, .chrome])
    func aSlowApplicationNeverGetsALetterTwice(app: App) throws {
        for step in [0.3, 0.6, 0.9, 1.2, 3.5] {
            let field = try SlowField(app)
            field.rig.slowness = UInt64(step * Double(second))
            try field.press(.character, "a")
            field.rig.slowness = 0
            #expect(["xあ", "xa"].contains(field.text), "\(step) \(field.text)")
            try field.type("i")
            #expect(["xあい", "xaい"].contains(field.text), "\(step) \(field.text)")
        }
    }

    // Keys that do not need the converter do not stop for one that is silent.
    @Test func whatCanGoOnHardlyStops() throws {
        let field = try SlowField(.textEdit)
        field.silent(1000)
        let start = field.now
        for _ in 0..<10 { try field.press(.arrow) }
        #expect(field.now - start < 2 * second)
        let doc = field.doc
        for _ in 0..<5 {
            try field.rig.deactivate()
            try field.rig.activate(doc)
        }
        #expect(field.now - start < 3 * second)
    }
}

// Not a part of the hold: a word that holds a committed part ends the same
// way with a converter that does not answer.
@MainActor
struct SilentPrefixTests {
    @Test(arguments: [false, true])
    func aCommittedPartEndsWithTheWord(live: Bool) throws {
        let field = try FieldModel(.safari, live: live)
        try field.show("きょうは")
        try field.convert("今日は")
        try field.press(.other, scriptedReply("は", commit: "今日", live: live))
        try #require((field.rig.core.phase.mark?.held ?? 0) > 0)
        let ended = EndedConverter()
        field.rig.ended = ended
        ended.stop(.refused)
        field.rig.clearLog()
        for letter in ["a", "b", "c", "d", "e"] { _ = try field.press(.character, character: letter) }
        #expect(field.doc.text == "x今日はabcde" && field.rig.log.filter { $0 == .commit }.count == 1,
                "\(field.doc.text)")
    }
}
