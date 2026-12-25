// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Letters typed while the converter is not there yet are held, shown as they
// were typed, and converted once it answers (#478).
@MainActor
struct HoldTests {
    typealias App = SlowField.App
    typealias Trouble = SlowField.Trouble

    @Test(arguments: App.allCases, Trouble.allCases)
    func aWordTypedMeanwhileIsConverted(app: App, trouble: Trouble) throws {
        for (live, probe) in [(false, false), (true, false), (true, true)] {
            for seconds in [2.0, 3.2, 5, 12] {
                let field = try SlowField.troubled(app, trouble, seconds, live: live, probe: probe)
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
        let field = try SlowField.troubled(app, trouble, 3.2)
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
        let field = try SlowField.troubled(app, .silent, 1.25)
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
            let field = try SlowField.troubled(app, .silent, 5)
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
            field.begin(trouble, 6)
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
            let field = try SlowField.held(app, letters)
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
        let field = try SlowField.held(app)
        try field.submit()
        try field.submit()
        #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1)
    }

    @Test(arguments: App.allCases)
    func deleteTakesTheLastLetter(app: App) throws {
        var field = try SlowField.held(app, "kyoua", 5)
        try field.press(.delete)
        #expect(field.marked == "kyou" && field.text == "xkyou")
        try field.wait(6)
        #expect(field.text == "xきょう" && field.marked == "きょう", "\(field.text)")

        field = try SlowField.held(app, "ky")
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
            let field = try SlowField.troubled(app, .silent, 5)
            try field.type(keys)
            try field.wait(6)
            #expect(field.text == all && field.marked == shown, "\(keys) \(field.text)")
        }
        let field = try SlowField.held(app, "kyou ", 5)
        try field.press(.delete)
        #expect(field.marked == "kyo")
        try field.type("u")
        try field.wait(6)
        #expect(field.text == "xきょう" && field.marked == "きょう", "\(field.text)")
    }

    // The application's, with nothing written: the word waits for the next key.
    @Test(arguments: App.allCases, [false, true])
    func aClickOrAShortcutWritesNothing(app: App, click: Bool) throws {
        let field = try SlowField.held(app, "kyou", 3)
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
        var field = try SlowField.held(app)
        #expect(try field.press(.kana) == .consumed)
        #expect(field.marked == "kyou" && field.rig.core.mode == .hiragana)
        #expect(try field.press(.eisu) == .consumed)
        #expect(field.text == "xkyou" && field.marked == nil && field.commits == 1)
        #expect(field.rig.core.mode == .direct && field.rig.core.modes.owed == .direct)

        field = try SlowField.held(app)
        try field.rig.notify(.mode(field.rig.owner, .fullKatakana))
        #expect(field.text == "xkyou" && field.marked == nil && field.rig.core.mode == .fullKatakana)
    }

    @Test(arguments: App.allCases)
    func whatDoesNothing(app: App) throws {
        let field = try SlowField.held(app, "kyou", 5)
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
        let field = try SlowField.held(app, "kyou", 3)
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
        let field = try SlowField.held(app, "kyou", 1000)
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
        let field = try SlowField.held(app, "kyou", 3)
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
        let field = try SlowField.troubled(.chrome, .silent, 1.1)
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
            let field = try SlowField.held(app, "kyou", 3)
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
        let field = try SlowField.held(app, "kyou", 2)
        field.rig.clearLog()
        field.delay.dies = count
        try field.wait(8)
        #expect(field.text == "xきょう" && field.marked == "きょう" && field.commits == 0, "\(field.text)")
        #expect(field.rig.writes.count == 1)
    }
}
