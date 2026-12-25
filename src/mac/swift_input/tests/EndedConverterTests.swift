// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The converter ended while the user was away and can be started again: what
// was typed before goes on as if it had never ended (#478).
@MainActor
struct EndedConverterTests {
    enum Way: CaseIterable, Sendable { case sameField, otherField }
    nonisolated static let keys: [KeyKind] = [.character, .delete, .return, .space, .escape, .tab, .arrow]

    // A word is left, and the converter ends or not before the field is back.
    func leave(_ kind: FieldModel.Kind, _ way: Way = .sameField, live: Bool, probe: Bool = false,
               stop: EndedConverter.Power? = .ended, word: Bool = true) throws -> FieldModel {
        let field = try FieldModel(kind, live: live, probe: probe)
        let ended = EndedConverter()
        field.rig.ended = ended
        if word { try field.show("き", "きょ", "きょう") }
        let doc = field.doc
        try field.leave()
        if way == .otherField { try field.rig.activate(FakeDocument("", selection: 0..<0)) }
        if let stop { ended.stop(stop) }
        if way == .otherField { try field.rig.activate(doc) }
        try field.comeBack()
        field.rig.clearLog()
        ended.clearLog()
        return field
    }

    private struct Course: Equatable {
        var answers: [Disposition?] = [], texts: [String] = [], marks: [Range<Int>?] = []
        var commits = 0
    }

    private func type(_ keys: [KeyKind], in field: FieldModel) throws -> Course {
        var course = Course()
        for key in keys {
            course.answers.append(try field.press(key, key == .space ? scriptedReply("今日", live: field.live) : nil))
            course.texts.append(field.doc.text)
            course.marks.append(field.doc.mark)
        }
        course.commits = field.rig.log.filter { $0 == .commit }.count
        return course
    }

    @Test(arguments: keys, Way.allCases)
    func theWordGoesOnAsIfItHadNotEnded(key: KeyKind, way: Way) throws {
        for kind in FieldModel.Kind.allCases {
            for (live, probe) in [(false, false), (false, true), (true, false), (true, true)] {
                let control = try leave(kind, way, live: live, probe: probe, stop: nil)
                let field = try leave(kind, way, live: live, probe: probe)
                try #require(field.rig.core.settingsUnread && !control.rig.core.settingsUnread)
                let keys = [key, .character, .return]
                let expected = try type(keys, in: control)
                let course = try type(keys, in: field)
                #expect(course == expected, "\(kind) \(live) \(probe)")
                #expect(field.rig.ended?.starts == 1 && field.rig.ended?.waits == 1, "\(kind) \(live) \(probe)")
                #expect(!field.rig.core.settingsUnread && field.rig.core.phase.mark == nil)
            }
        }
    }

    // As with a correction it had before (#489), what is replayed is not the
    // word shown: that ends once, and a letter begins the next one.
    // Delete goes on to the application where the end of the word is proven.
    @Test(arguments: [KeyKind.character, .return, .delete], FieldModel.Kind.allCases)
    func aWordThatIsNotItselfAgainEndsOnce(key: KeyKind, kind: FieldModel.Kind) throws {
        for (live, probe) in [(false, false), (false, true), (true, false), (true, true)] {
            let field = try leave(kind, live: live, probe: probe)
            field.rig.ended?.replays = false
            _ = try field.press(key)
            let left = key == .delete && kind != .safari ? "xきょ" : "xきょう"
            #expect(field.doc.text == (key == .character ? left + "a" : left), "\(live) \(field.doc.text)")
            #expect(field.doc.markedText == (key == .character ? "a" : nil), "\(live)")
            #expect(field.rig.log.filter { $0 == .commit }.count <= 1)
            _ = try field.press(.character, character: "b")
            #expect(field.doc.text == (key == .character ? left + "ab" : left + "b"), "\(live) \(field.doc.text)")
        }
    }

    // The first letter is already converted.
    @Test(arguments: Way.allCases, [false, true])
    func aLetterWithNoWordIsConverted(way: Way, live: Bool) throws {
        for kind in FieldModel.Kind.allCases {
            let field = try leave(kind, way, live: live, word: false)
            #expect(try field.press(.character) == .consumed)
            #expect(field.doc.text == "xa" && field.doc.markedText == "a", "\(kind) \(field.doc.text)")
            #expect(field.rig.ended?.waits == 1 && field.rig.layouts == 1)
        }
    }

    // It ends while the word is still being typed.
    @Test(arguments: [KeyKind.character, .delete, .return], FieldModel.Kind.allCases)
    func theWordBeingTypedGoesOn(key: KeyKind, kind: FieldModel.Kind) throws {
        for live in [false, true] {
            let fields = try [nil, EndedConverter.Power.ended].map { stop in
                let field = try FieldModel(kind, live: live)
                field.rig.ended = EndedConverter()
                try field.show("き", "きょう")
                if let stop { field.rig.ended?.stop(stop) }
                return field
            }
            let courses = try fields.map { try type([key, .character, .return], in: $0) }
            #expect(courses[0] == courses[1])
        }
    }

    // Nothing is waited for where there is nothing to convert: the key is the
    // application's, and the converter is there for the letter after it.
    @Test(arguments: [KeyKind.return, .space, .delete], [false, true])
    func aKeyWithNoWordOnlyAsksForTheStart(key: KeyKind, returns: Bool) throws {
        for live in [false, true] {
            let field = try leave(.safari, live: live, stop: returns ? .ended : nil, word: false)
            let ended = try #require(field.rig.ended)
            if !returns { ended.stop() }
            #expect(try field.press(key) == .passThrough)
            #expect(ended.starts == 1 && ended.waits == 0)
            #expect(try field.press(.character) == .consumed)
            #expect(field.doc.markedText == "a" && ended.starts == 1)
        }
    }

    // Both settings hold from the first key: it is mapped again with them.
    @Test func theKeyIsMappedWithTheSettingsRead() throws {
        let field = try leave(.safari, live: false, word: false)
        let rig = field.rig
        rig.preparedSettings = InputSettings(mode: .hiragana, liveConversion: true, correctionContext: false,
                                             yenAsBackslash: true)
        var maps = 0
        let answer = try rig.scripted([]) {
            rig.executor.press(rig.owner, rig.client(rig.document)) {
                maps += 1
                #expect(rig.core.settings.yenAsBackslash == (maps == 2))
                return (.character, .text("ち"))
            }
        }
        #expect(answer == .consumed && maps == 2 && rig.document.markedText == "ち")
    }

    // Reading the settings asks nothing of the application, and only a key
    // that needs them reads them.
    @Test func onlyAKeyThatNeedsTheSettingsReadsThem() throws {
        for key in [KeyKind.unmapped, .kana, .eisu] {
            let field = try leave(.safari, live: false)
            _ = try field.rig.drive(.key(field.rig.owner, key), reply: nil, then: nil)
            #expect(field.rig.ended?.reads == 0 && field.rig.ended?.starts == 0, "\(key)")
            #expect(field.rig.core.settingsUnread)
        }
        let field = try leave(.safari, live: false, stop: .refused)
        let asked = (field.doc.selectedRangeReads, field.doc.textReads)
        var during: (Int, Int)?
        _ = try field.rig.scripted([]) {
            field.rig.executor.press(field.rig.owner, field.rig.client(field.doc)) {
                during = (field.doc.selectedRangeReads, field.doc.textReads)
                return (.character, .text("a"))
            }
        }
        #expect(during?.0 == asked.0 && during?.1 == asked.1 && field.rig.ended?.reads == 1)
    }

    // It cannot be started: a key does as it did, once for each press.
    @Test(arguments: FieldModel.Kind.allCases, [false, true])
    func withoutAConverterTheWordEndsAndTheLetterIsTyped(kind: FieldModel.Kind, live: Bool) throws {
        let field = try leave(kind, live: live, stop: .refused)
        for letter in ["a", "b"] { #expect(try field.press(.character, character: letter) == .passThrough) }
        #expect(field.doc.text == "xきょうab" && field.doc.mark == nil, "\(field.doc.text)")
        #expect(field.rig.ended?.received.isEmpty == true && field.rig.core.settingsUnread)
        // The word that ended does not come back with the converter.
        field.rig.ended?.stop(.ended)
        #expect(try field.press(.character, character: "c") == .consumed)
        #expect(field.doc.text == "xきょうabc" && field.doc.markedText == "c", "\(field.doc.text)")
    }

    // The application asks for the word: it is written once, with or without
    // the converter, and what is typed next begins a new one.
    @Test(arguments: [false, true], [false, true])
    func aRequestToCommitWritesWhatIsShown(live: Bool, probe: Bool) throws {
        for stops in [false, true] {
            let field = try FieldModel(.safari, live: live, probe: probe)
            let ended = EndedConverter()
            field.rig.ended = ended
            try field.show("き", "きょう")
            if stops { ended.stop() }
            field.rig.clearLog()
            try field.submit()
            #expect(field.doc.text == "xきょう" && field.doc.mark == nil && ended.starts == 0)
            #expect(field.rig.log.filter { $0 == .commit }.count == 1)
            #expect(try field.press(.character) == .consumed)
            #expect(field.doc.text == "xきょうa" && field.doc.markedText == "a")
        }
    }

    // Letters typed directly need no converter, and no settings either.
    @Test(arguments: FieldModel.Kind.allCases, [false, true])
    func directInputNeedsNoSettings(kind: FieldModel.Kind, live: Bool) throws {
        let field = try leave(kind, live: live, word: false)
        #expect(try field.press(.eisu) == .consumed)
        try #require(field.rig.core.mode == .direct)
        for letter in ["a", "b"] {
            #expect(try field.press(.unmapped, character: letter) == .passThrough)
        }
        #expect(field.rig.ended?.reads == 0 && field.rig.ended?.starts == 0 && field.doc.mark == nil)
    }

    // The model answers as the client does (client_wait_test).
    @Test func theModelKeepsToTheSharedTable() throws {
        let lines = endedConverterTable.split(separator: "\n").filter { !$0.hasPrefix("#") }
        #expect(lines.count == 20)
        for line in lines {
            let row = line.split(separator: "\t").map(String.init)
            try #require(row.count == 7)
            let model = EndedConverter()
            var session = FakeSession(live: false, mode: .hiragana)
            let kinds: [String: Request.Kind] = [
                "key": .key, "mode": .mode(.halfASCII), "submit": .submit, "reset": .resetContext,
                "correct": .correct(.init(action: .correction, generation: 1, reading: nil, delayMilliseconds: nil)),
                "candidate": .candidate(CandidateAction(list: ListID(1), kind: .select, category: .conversion,
                                                        id: 0, value: "a"))
            ]
            let (first, request) = (request(.key), request(try #require(kinds[row[2]])))
            if row[3] == "yes" { session.apply(scriptedReply("a"), to: first) }
            model.stop(row[0] == "refused" ? .refused : .ended)
            let answer: Patience.Answer = row[1] == "wait" ? .wait : row[1] == "ask" ? .ask : .leave
            model.allow(Patience(answer: answer, deadline: 1, cutShort: false, full: true, typed: false,
                                 newSession: true, replaces: false))
            let failure = model.failure(of: request, nil, &session)
            let reply = failure ?? scriptedReply(row[2] == "key" ? session.reading + "b" : session.reading)
            session.apply(reply, to: request)
            #expect(reply.sent == (row[4] == "yes"), "\(line)")
            let error: Reply.Error = row[5] == "success" ? .success : row[5] == "failure" ? .failure : .restoreFailed
            #expect(reply.error == error, "\(line)")
            #expect(session.reading.hasPrefix("a") == (row[6] == "yes"), "\(line)")
        }
    }

    private func request(_ kind: Request.Kind) -> Request {
        let settings = InputSettings(mode: .hiragana, liveConversion: false, correctionContext: false,
                                     yenAsBackslash: false)
        let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
        return Request(token: Token(owner: owner, operation: OperationID(1), edit: nil), id: RequestID(1),
                       kind: kind, revision: 0,
                       context: RequestContext(settings: settings, capabilities: [],
                                               text: .normal(preceding: nil, correctionPreceding: nil),
                                               privateInput: nil))
    }
}
