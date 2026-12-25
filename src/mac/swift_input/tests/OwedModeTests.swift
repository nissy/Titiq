// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The mode the user chose while the converter could not be told (#478): it
// holds at once, and the converter is told before it could answer with its own.
@MainActor
struct OwedModeTests {
    enum Switch: CaseIterable, Sendable {
        case eisu, kana, eisuThenKana, katakana, halfASCII, fullASCII, halfKatakana, hiragana
    }
    enum Ended: CaseIterable, Sendable { case away, here }

    private func change(_ change: Switch, in field: FieldModel) throws {
        func choose(_ mode: InputMode) throws { try field.rig.notify(.mode(field.rig.owner, mode)) }
        switch change {
        case .eisu: #expect(try field.press(.eisu) == .consumed)
        case .kana: #expect(try field.press(.kana) == .consumed)
        case .eisuThenKana: for key in [KeyKind.eisu, .kana] { #expect(try field.press(key) == .consumed) }
        case .katakana: try choose(.fullKatakana)
        case .halfASCII: try choose(.halfASCII)
        case .fullASCII: try choose(.fullASCII)
        case .halfKatakana: try choose(.halfKatakana)
        case .hiragana: try choose(.hiragana)
        }
    }

    // The converter ends while the user is away, or here, or not at all.
    private func field(_ ended: Ended?, kind: FieldModel.Kind = .safari, live: Bool, word: Bool) throws -> FieldModel {
        let field = try EndedConverterTests().leave(kind, live: live, stop: ended == .away ? .ended : nil, word: word)
        if ended == .here { field.rig.ended?.stop() }
        return field
    }

    @Test(arguments: Switch.allCases, Ended.allCases)
    func theModeChangesAndTheWordStays(change: Switch, ended: Ended) throws {
        for (live, word) in [(false, false), (false, true), (true, false), (true, true)] {
            let control = try field(nil, live: live, word: word)
            let field = try field(ended, live: live, word: word)
            let (text, mark) = (field.doc.text, field.doc.mark)
            for field in [control, field] { try self.change(change, in: field) }
            #expect(field.rig.core.mode == control.rig.core.mode, "\(live) \(word)")
            #expect(field.rig.display.modes == control.rig.display.modes, "\(live) \(word)")
            #expect(field.doc.text == text && field.doc.mark == mark)
            #expect(field.rig.writes.allSatisfy { $0.action.isMark })
            #expect(field.rig.ended?.starts == 0 && field.rig.core.phase.mark?.stopped != true)
            // What follows is as if it had been told at once.
            for key in [KeyKind.character, .return, .character] {
                #expect(try field.press(key) == control.press(key), "\(live) \(word) \(key)")
                #expect(field.doc.text == control.doc.text, "\(live) \(word) \(key)")
                #expect(field.doc.mark == control.doc.mark, "\(live) \(word) \(key)")
                #expect(field.rig.core.mode == control.rig.core.mode, "\(live) \(word) \(key)")
            }
        }
    }

    private func told(_ field: FieldModel) -> [CoreRig.Action] {
        (field.rig.ended?.received ?? []).map(CoreRig.Action.init)
    }

    // Return and Space bring no mode of their own.
    @Test(arguments: [KeyKind.return, .delete, .character, .space], Ended.allCases)
    func theConverterIsToldOnceBeforeTheKey(key: KeyKind, ended: Ended) throws {
        for live in [false, true] {
            let field = try field(ended, live: live, word: true)
            try change(.katakana, in: field)
            field.rig.ended?.clearLog()
            _ = try field.press(key, key == .space ? scriptedReply("今日", mode: .fullKatakana) : nil)
            #expect(told(field) == [.mode(.fullKatakana), .key], "\(live)")
            #expect(field.rig.core.mode == .fullKatakana && field.rig.session.mode == .fullKatakana)
            _ = try field.press(.character)
            #expect(field.rig.core.mode == .fullKatakana && told(field).filter { $0 != .key }.count == 1)
        }
    }

    // The word ends first and its session is dropped: the mode is still owed.
    @Test(arguments: [false, true])
    func itOutlivesAReset(live: Bool) throws {
        let field = try field(.away, live: live, word: true)
        field.rig.ended?.stop(.refused)
        try change(.katakana, in: field)
        #expect(try field.press(.return) == .consumed)
        #expect(field.doc.text == "xきょう" && field.doc.mark == nil)
        field.rig.ended?.stop(.ended)
        field.rig.ended?.clearLog()
        #expect(try field.press(.character) == .consumed)
        #expect(field.rig.core.mode == .fullKatakana && field.doc.markedText == "a")
        #expect(told(field).suffix(2) == [.mode(.fullKatakana), .key])
    }

    // A choice in the list does not bring the old mode back.
    @Test(arguments: [false, true])
    func aChoiceKeepsTheMode(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let ended = EndedConverter()
        rig.ended = ended
        let page = samplePage(.conversion, ["日", "火"], focus: 0)
        try rig.key(.character, scriptedReply("日", candidates: page))
        ended.stop()
        try rig.notify(.mode(rig.owner, .fullKatakana))
        #expect(rig.core.mode == .fullKatakana && ended.starts == 0)
        ended.clearLog()
        let shown = try #require(rig.core.candidateTarget)
        let action = CandidateAction(list: shown.list, kind: .select, category: .conversion, id: page.rows[1].id ?? 0,
                                     value: page.rows[1].value)
        try rig.notify(.candidate(shown.token, action), reply: scriptedReply("火", mode: .fullKatakana))
        #expect(rig.document.markedText == "火" && rig.core.mode == .fullKatakana)
        #expect(ended.received.map(CoreRig.Action.init) == [.mode(.fullKatakana), .candidate])
    }

    // An ordinary switch that worked is all the converter needs.
    @Test(arguments: [false, true])
    func aSwitchThatWorksPaysIt(live: Bool) throws {
        let field = try field(.here, live: live, word: true)
        try change(.katakana, in: field)
        #expect(field.rig.core.modes.owed == .fullKatakana)
        field.rig.ended?.recover()
        try change(.halfKatakana, in: field)
        #expect(field.rig.core.modes.owed == nil)
        field.rig.ended?.clearLog()
        _ = try field.press(.character)
        #expect(told(field) == [.key] && field.rig.core.mode == .halfKatakana)
    }

    // What asks for no start may be answered by a converter that runs again,
    // in the mode it had: that is not the one the user chose.
    @Test(arguments: [false, true])
    func anAnswerDoesNotReplaceTheModeOwed(live: Bool) throws {
        let field = try field(.here, live: live, word: true)
        try change(.katakana, in: field)
        field.rig.ended?.recover()
        field.rig.clearLog()
        try field.submit()
        #expect(field.doc.text == "xきょう" && field.doc.mark == nil)
        #expect(field.rig.core.mode == .fullKatakana && field.rig.core.modes.owed == .fullKatakana)
        _ = try field.press(.character)
        #expect(field.rig.core.mode == .fullKatakana && field.rig.core.modes.owed == nil)
    }

    // Direct input is told too, or the assigned key would turn it off again.
    @Test(arguments: Ended.allCases, [false, true])
    func theAssignedKeyTurnsDirectInputOn(ended: Ended, live: Bool) throws {
        let field = try field(ended, live: live, word: false)
        let (rig, model) = (field.rig, try #require(field.rig.ended))
        model.toggles = true
        try change(.eisu, in: field)
        #expect(rig.core.mode == .direct)
        func press() throws -> Disposition? { try rig.drive(.key(rig.owner, .directCommand), reply: nil, then: nil) }
        #expect(try press() == .passThrough && model.starts == 1 && model.waits == 0)
        #expect(try press() == .consumed)
        #expect(rig.core.mode == .hiragana && model.received.map(CoreRig.Action.init) == [.mode(.direct), .key])
    }

    // Turning off would commit the reading: with a mark it waits.
    @Test func directInputIsNotToldOverAWord() throws {
        let field = try field(.here, live: false, word: true)
        field.rig.core.modes.owed = .direct
        field.rig.ended?.recover()
        _ = try field.press(.character)
        #expect(told(field) == [.key] && field.rig.core.modes.owed == .direct)
        #expect(field.rig.core.mode == .hiragana && field.doc.text == "xきょうa")
    }

    // The switch alone got no answer in time, and the converter took it later.
    @Test(arguments: [false, true], [false, true])
    func aSwitchAnsweredLateGoesOn(live: Bool, probe: Bool) throws {
        for next in [nil, Switch.halfKatakana] {
            let field = try EndedConverterTests().leave(.safari, live: live, probe: probe, stop: nil)
            let model = try #require(field.rig.ended)
            model.late = { if case .mode = $0 { true } else { false } }
            try change(.katakana, in: field)
            #expect(field.rig.core.mode == .fullKatakana && field.doc.markedText == "きょう")
            model.late = nil
            if let next { try change(next, in: field) }
            field.rig.clearLog()
            #expect(try field.press(.character) == .consumed)
            #expect(field.doc.text == "xきょうa" && field.doc.markedText == "きょうa")
            #expect(field.rig.core.mode == (next == nil ? .fullKatakana : .halfKatakana))
            #expect(!field.rig.log.contains(.commit) && model.starts == 0)
        }
    }
}

// What the converter would have done, had it been there (#478).
@MainActor
struct UntoldModeTests {
    enum End: CaseIterable, Sendable { case enterUnread, enter, submit }

    // Half-width Latin is for a word. Where the word ends without the
    // converter, the mode ends as it does with it. A field whose settings
    // are unread refuses a request to commit, and keeps both.
    @Test(arguments: End.allCases, [false, true])
    func halfASCIIEndsWithItsWord(end: End, live: Bool) throws {
        var fields: [FieldModel] = []
        for power in [nil, EndedConverter.Power.refused] {
            let field = try EndedConverterTests().leave(.safari, live: live, stop: end == .enterUnread ? power : nil)
            if let power, end != .enterUnread { field.rig.ended?.stop(power) }
            #expect(try field.press(.eisu) == .consumed && field.rig.core.mode == .halfASCII)
            switch end {
            case .enter, .enterUnread: #expect(try field.press(.return) == .consumed)
            case .submit: try field.submit()
            }
            fields.append(field)
        }
        let (control, field) = (fields[0], fields[1])
        #expect(field.doc.mark == control.doc.mark && field.doc.text == control.doc.text)
        #expect(field.rig.core.mode == control.rig.core.mode)
        #expect(field.rig.display.modes.last == control.rig.display.modes.last)
        #expect(control.rig.core.modes.owed == nil)
        for key in [KeyKind.character, .return] {
            #expect(try field.press(key) == control.press(key), "\(key)")
            #expect(field.doc.text == control.doc.text && field.doc.mark == control.doc.mark, "\(key)")
            #expect(field.rig.core.mode == control.rig.core.mode, "\(key)")
        }
        // Kana brings Japanese back once the converter runs again.
        field.rig.ended?.recover()
        #expect(try field.press(.kana) == .consumed && field.press(.character) == .consumed)
        #expect(field.rig.core.mode == .hiragana && field.doc.markedText == "a")
    }

    // Shift and the converter itself switch for a while, and the mode before
    // comes back with the end of the word.
    @Test(arguments: [(InputMode.halfASCII, InputMode.hiragana), (.halfASCII, .fullKatakana),
                      (.fullKatakana, .hiragana), (.fullASCII, .hiragana), (.fullASCII, .fullASCII)], [false, true])
    func aTemporaryModeEndsWithItsWord(modes: (during: InputMode, before: InputMode), live: Bool) throws {
        for submits in [false, true] {
            var fields: [FieldModel] = []
            for power in [nil, EndedConverter.Power.refused] {
                let field = try EndedConverterTests().leave(.safari, live: live, stop: nil)
                try field.press(.shiftCharacter, scriptedReply("きょうA", mode: modes.during, comeback: modes.before))
                #expect(field.rig.core.mode == modes.during && field.doc.markedText == "きょうA")
                if let power { field.rig.ended?.stop(power) }
                if submits { try field.submit() } else { #expect(try field.press(.return) == .consumed) }
                #expect(field.doc.text == "xきょうA" && field.doc.mark == nil)
                #expect(field.rig.core.mode == modes.before && field.rig.core.modes.owed == nil)
                field.rig.ended?.recover()
                #expect(try field.press(.character) == .consumed)
                #expect(field.doc.markedText == "a" && field.rig.core.mode == modes.before)
                fields.append(field)
            }
            #expect(fields[0].rig.display.modes.last == fields[1].rig.display.modes.last, "\(submits)")
        }
    }

    // The answer itself, whichever request brought it.
    @Test func anAnswerLeavesTheModeOwed() throws {
        for owed in [nil, InputMode.fullKatakana] {
            let rig = try CoreRig()
            let core = rig.core
            core.mode = .fullKatakana
            core.modes.owed = owed
            let token = Token(owner: rig.owner, operation: OperationID(99), edit: nil)
            let frame = InputContext(token: token, trigger: .key(.character), time: 1, revision: core.revision)
            _ = core.apply(scriptedReply("あ", mode: .hiragana), frame)
            #expect(core.mode == (owed ?? .hiragana) && core.modes.owed == owed)
        }
    }
}

// The menu shows what the user chose, whether or not Titiq went along (#478).
@MainActor
struct RefusedModeTests {
    enum Moment: CaseIterable, Sendable { case preparing, writing, sending }

    @Test(arguments: Moment.allCases, [false, true])
    func aModeRefusedIsShownBackOnce(moment: Moment, live: Bool) throws {
        let rig = try CoreRig(live: live)
        let choose: CoreRig.Hook = { try $0.notify(.mode($0.owner, .fullKatakana)) }
        switch moment {
        case .preparing:
            rig.duringPrepare = choose
            try rig.activate(FakeDocument("別欄"))
        case .writing:
            rig.duringWrite = choose
            try rig.press(.text("あ"))
        case .sending:
            rig.duringSend = choose
            try rig.press(.text("あ"))
        }
        #expect(rig.core.mode == .hiragana && rig.display.modes == [.hiragana])
        // What Titiq shows comes back, and asks for nothing.
        try rig.notify(.mode(rig.owner, .hiragana))
        try rig.press(.text("い"))
        #expect(rig.core.mode == .hiragana && rig.display.modes == [.hiragana])
    }

    // Word shows no mode: it is left for a field that does (#403).
    @Test func aFieldThatShowsNoModeIsNotAsked() throws {
        let word = FakeDocument("別欄")
        word.capabilities = EditProof.capabilities(bundle: "com.microsoft.Word", prefix: "test")
        let rig = try CoreRig()
        let first = rig.document
        rig.duringPrepare = { try $0.notify(.mode($0.owner, .fullKatakana)) }
        try rig.activate(word)
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.display.modes.isEmpty)
        try rig.activate(first)
        #expect(rig.display.modes == [.hiragana])
    }
}

private extension WriteAction {
    var isMark: Bool { if case .mark = self { true } else { false } }
}
