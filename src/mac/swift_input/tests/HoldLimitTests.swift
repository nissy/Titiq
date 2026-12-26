// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The edges of a hold: calls in its middle, how long it goes on, and the
// fields and keys that take no part (#478).
@MainActor
struct HoldLimitTests {
    typealias App = SlowField.App

    // A key that comes while the converted word is written.
    enum Late: CaseIterable, Sendable { case enter, submit, click, delete }
    @Test(arguments: [App.textEdit, .safari], Late.allCases)
    func whatComesWhileItIsWritten(app: App, event: Late) throws {
        for during in [false, true] {
            let field = try SlowField.held(app, "kyou", 2)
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
            if field.marked != nil { try field.press(.return) }
            let word = field.text
            #expect(field.marked == nil && texts.contains(word), "\(event) \(during) \(word)")
            try field.type("ha")
            #expect(field.text == word + "は" && field.marked == "は", "\(during) \(field.text)")
        }
    }

    @Test(arguments: App.allCases)
    func aHundredLettersAtMost(app: App) throws {
        let field = try SlowField.held(app, String(repeating: "k", count: 100))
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
        doc.capabilities = [.surroundingText, .explicitReplacement]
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

// The field changes under the letters that are held.
@MainActor
struct HeldFieldTests {
    typealias App = SlowField.App

    // Chrome goes on answering the place of a mark that the page removed, as
    // was measured (#478).
    @Test func whatAPageRemovedStaysAway() throws {
        let field = try SlowField.held(.chrome, "kyou", 3)
        let doc = field.doc
        let caret = doc.reportedSelection ?? .reportedMark(location: doc.selection.lowerBound, length: 0)
        let mark = doc.reportedMark
        (doc.mark, doc.selection) = (0..<5, 0..<5)
        try doc.replace("")
        (doc.reportedMark, doc.reportedSelection) = (mark, caret)
        field.rig.clearLog()
        try field.wait(40)
        #expect(field.text == "" && field.rig.writes.isEmpty, "\(field.text)")
    }

    // The field changes while its letters are sent.
    @Test(arguments: [App.textEdit, .safari])
    func aChangeBeforeTheWriteIsSeen(app: App) throws {
        let field = try SlowField.held(app, "kyou", 2)
        let doc = field.doc
        field.rig.clearLog()
        field.rig.duringSend = { _ in
            (doc.mark, doc.selection) = (1..<5, 1..<5)
            try doc.replace("abcd", cursor: 4..<4)
            (doc.mark, doc.selection) = (1..<5, 5..<5)
        }
        try field.wait(6)
        #expect(field.text == "xabcd" && field.rig.writes.isEmpty, "\(field.text)")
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
        // A caret that only moved is taken for an old answer, as with any mark.
        // Safari answers the length 0, as Chrome does for what stands after
        // the mark: another text of the same length cannot be told from that.
        let goesOn = change == .moved || (change == .otherText && app == .safari)
        #expect(goesOn ? field.text == "xきょうは" : !field.text.contains("きょう"), "\(field.text)")
    }

    // Chrome answers the caret before its first write once more.
    @Test func aSelectionThatIsLateIsWaitedFor() throws {
        let field = try SlowField.troubled(.chrome, .silent, 1.1)
        try field.type("a")
        #expect(field.marked == "a")
        try field.wait(1)
        field.doc.reportedSelection = .reportedMark(location: 0, length: 0)
        try field.type("i")
        #expect(field.marked == "ai" && field.text == "xai", "\(field.text)")
        field.doc.reportedSelection = nil
        try field.type("u")
        #expect(field.text == "xあいう" && field.marked == "あいう", "\(field.text)")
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
