// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The converter ended while the user was away: back in the field its settings
// cannot be read (#478). A key given to the application would replace the mark
// that Safari kept, and the word written again would stand twice where Chrome
// and Claude finished it.
@MainActor
struct UnreadSettingsTests {
    enum Way: CaseIterable, Sendable { case sameField, otherField }
    enum Word: CaseIterable, Sendable { case oneKey, typed, clause, clauses, second }
    nonisolated static let replacing: [KeyKind] = [.character, .delete, .return, .space, .tab]
    nonisolated static let committing: [KeyKind] = [.return, .space, .tab, .escape, .arrow, .other]
    nonisolated static let finished: [FieldModel.Kind] = [.chromium, .claude]

    func model(_ kind: FieldModel.Kind, _ text: String = "x", at caret: Int = 1,
               live: Bool) throws -> FieldModel {
        let field = try FieldModel(kind, text, at: caret, live: live)
        field.typesTab = true
        return field
    }

    func write(_ word: Word, in field: FieldModel) throws -> String {
        switch word {
        case .oneKey: try field.show("あ")
        case .typed: try field.show("き", "きょ", "きょう")
        case .clause:
            try field.show("き", "きょ", "きょう")
            try field.convert("今日は", selecting: 1..<4)
        case .clauses:
            try field.show("き", "きょ", "きょう")
            try field.convert("今日はいい天気", selecting: 1..<4)
        case .second:
            try field.show("て", "てす", "テスト")
            try field.goOn("テスト", then: "T")
            try field.show("Te", "Test")
        }
        return field.doc.text
    }

    func comeBack(_ field: FieldModel, _ way: Way = .sameField) throws {
        switch way {
        case .sameField:
            try field.leave()
            field.rig.preparedSettings = nil
            try field.comeBack()
        case .otherField:
            let doc = field.doc
            try field.leave()
            try field.rig.activate(FakeDocument("", selection: 0..<0))
            field.rig.preparedSettings = nil
            try field.rig.activate(doc)
            try field.comeBack()
        }
        field.rig.clearLog()
    }

    private func returned(_ kind: FieldModel.Kind, _ word: Word = .typed, _ way: Way = .sameField,
                          live: Bool) throws -> (FieldModel, String) {
        let field = try model(kind, live: live)
        let text = try write(word, in: field)
        try comeBack(field, way)
        return (field, text)
    }

    // Nothing is asked of the converter, which could start it and wait.
    private func expectQuiet(_ field: FieldModel, _ note: String) {
        #expect(field.rig.requests.isEmpty && !field.rig.log.contains(.reset), "\(note)")
        #expect(field.rig.display.modes.isEmpty, "\(note)")
    }

    // The whole text, the writes and the answer.
    @Test(arguments: [KeyKind.character, .delete, .return, .space], Way.allCases)
    func theWordStaysOnce(key: KeyKind, way: Way) throws {
        for (kind, live) in FieldModel.Kind.allCases.flatMap({ [($0, false), ($0, true)] }) {
            let (field, _) = try returned(kind, .typed, way, live: live)
            let answer = try field.press(key)
            let note = "\(kind) \(live) \(field.doc.text)"
            switch key {
            case .character: #expect(field.doc.text == "xきょうa" && answer == .passThrough, "\(note)")
            case .delete: #expect(field.doc.text == "xきょ" && answer == .passThrough, "\(note)")
            default:
                #expect(field.doc.text == "xきょう" && answer == .consumed, "\(note)")
                #expect(try field.press(.return) == .passThrough, "\(note)")
                #expect(field.doc.text == "xきょう\n", "\(note)")
            }
            #expect(field.doc.mark == nil && field.rig.core.phase.mark == nil, "\(note)")
            #expect(field.rig.writes.count == (kind == .safari ? 1 : 0), "\(note)")
            expectQuiet(field, note)
        }
    }

    @Test(arguments: Word.allCases, committing)
    func aCommittingKeyOnlyCommits(word: Word, key: KeyKind) throws {
        for (kind, live) in FieldModel.Kind.allCases.flatMap({ [($0, false), ($0, true)] }) {
            let (field, text) = try returned(kind, word, live: live)
            let note = "\(kind) \(live) \(field.doc.text)"
            #expect(try field.press(key) == .consumed, "\(note)")
            #expect(field.doc.text == text && field.doc.mark == nil, "\(note) \(field.doc.text)")
            #expect(field.rig.core.phase.mark == nil, "\(note)")
            expectQuiet(field, note)
        }
    }

    // A letter goes after the word Safari kept, whichever word it is.
    @Test(arguments: Word.allCases, [false, true])
    func aLetterFollowsTheWord(word: Word, live: Bool) throws {
        let (field, text) = try returned(.safari, word, live: live)
        #expect(try field.press(.character) == .passThrough)
        #expect(try field.press(.character, character: "b") == .passThrough)
        #expect(field.doc.text == text + "ab" && field.rig.writes.count == 1, "\(field.doc.text)")
        expectQuiet(field, field.doc.text)
    }

    // The Kana key would put a control character in the text (#478).
    @Test(arguments: FieldModel.Kind.allCases)
    func theKanaKeyNeverReachesTheWord(kind: FieldModel.Kind) throws {
        for (live, way) in [(false, Way.sameField), (true, .sameField), (false, .otherField), (true, .otherField)] {
            let (field, text) = try returned(kind, .typed, way, live: live)
            for _ in 0..<2 { #expect(try field.press(.kana) == .consumed) }
            #expect(field.doc.text == text && field.rig.writes.isEmpty)
            #expect(field.rig.core.phase.mark != nil && field.rig.core.mode == .hiragana)
            expectQuiet(field, "\(live) \(way)")
            #expect(try field.press(.return) == .consumed)
            #expect(field.doc.text == text && field.doc.mark == nil && field.rig.core.phase.mark == nil)
        }
    }

    // Eisu switches as with the converter running: the word stays as it is.
    @Test(arguments: FieldModel.Kind.allCases, Way.allCases)
    func eisuSwitchesAndKeepsTheWord(kind: FieldModel.Kind, way: Way) throws {
        for (live, word) in [false, true].flatMap({ live in [Word.oneKey, .typed, .clause].map { (live, $0) } }) {
            let (field, text) = try returned(kind, word, way, live: live)
            let mark = field.doc.mark
            for _ in 0..<2 {
                #expect(try field.press(.eisu) == .consumed, "\(live) \(word)")
                #expect(field.doc.text == text && field.doc.mark == mark, "\(live) \(word) \(field.doc.text)")
                #expect(field.rig.core.phase.mark != nil && field.rig.writes.isEmpty)
                #expect(field.rig.core.mode == .halfASCII && field.rig.display.modes == [.halfASCII])
            }
            #expect(field.rig.requests.isEmpty && !field.rig.log.contains(.observe))
        }
    }

    // Nothing tells whether the word ended: Eisu switches all the same,
    // however often it is pressed, and nothing is written.
    enum Untold: CaseIterable, Sendable {
        case selectionNotRead, reportHidden, placeUnknown, placeUnknownProtected, selectionUnread
    }
    @Test(arguments: Untold.allCases, [false, true])
    func eisuNeedsNoProofOfTheWord(untold: Untold, live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", live: live))
        if untold == .placeUnknown || untold == .placeUnknownProtected {
            rig.core.changeMark { $0.place = .unknown(.once) }
        }
        try rig.deactivate()
        switch untold {
        case .selectionNotRead: doc.capabilities = [.surroundingText]
        case .reportHidden: doc.reportedMark = .unavailable
        case .placeUnknown: doc.selection = 2..<3
        case .placeUnknownProtected: doc.secure = true
        case .selectionUnread:
            doc.reportedLength = 0
            doc.reportedSelection = .unavailable
        }
        rig.preparedSettings = nil
        try rig.activate(doc)
        rig.clearLog()
        for _ in 0..<2 {
            #expect(try rig.drive(.key(rig.owner, .eisu), reply: nil, then: nil) == .consumed)
        }
        #expect(rig.core.mode == .halfASCII && rig.core.phase.mark?.stopped != true)
        #expect(doc.text == "前きょう後" && rig.writes.isEmpty && rig.requests.isEmpty && doc.protectedReads == 0)
    }

    // The field goes on reporting the word, whatever becomes of it.
    @Test(arguments: [false, true])
    func eisuAsksForNoReport(live: Bool) throws {
        let (field, text) = try returned(.safari, live: live)
        field.doc.reportedMark = .reportedMark(location: 1, length: 3)
        for _ in 0..<3 { #expect(try field.press(.eisu) == .consumed) }
        #expect(field.doc.text == text && field.rig.writes.isEmpty && field.rig.core.mode == .halfASCII)
    }

    // A shortcut, or a modifier alone, leaves the word for the next key.
    @Test(arguments: FieldModel.Kind.allCases, [false, true])
    func aShortcutLeavesTheWord(kind: FieldModel.Kind, live: Bool) throws {
        let (field, text) = try returned(kind, live: live)
        let owner = field.rig.owner
        for event in [Event.Kind.key(owner, .unmapped), .modifier(owner, .other)] {
            #expect(try field.rig.drive(event, reply: nil, then: nil) == .passThrough)
        }
        #expect(field.doc.text == text && field.rig.core.phase.mark != nil && field.rig.writes.isEmpty)
        #expect(try field.press(.return) == .consumed)
        #expect(field.doc.text == text && field.doc.mark == nil)
    }

    // The other inputs do as in a field that could not be prepared, but for
    // the menu, which only switches.
    @Test(arguments: FieldModel.Kind.allCases, [false, true])
    func nothingButAKeyStarts(kind: FieldModel.Kind, live: Bool) throws {
        let (field, text) = try returned(kind, live: live)
        let (rig, owner) = (field.rig, field.rig.owner)
        try rig.notify(.mode(owner, .halfASCII))
        #expect(rig.core.mode == .halfASCII && rig.display.modes == [.halfASCII])
        rig.clearLog()
        for event in [Event.Kind.submit(owner), .reedit(owner), .input(owner, .cursor), .click(owner)] {
            try rig.notify(event)
        }
        #expect(field.doc.text == text && rig.writes.isEmpty && rig.core.mode == .halfASCII)
        #expect(rig.core.phase.mark != nil)
        expectQuiet(field, "\(rig.log)")
        #expect(try field.press(.return) == .consumed)
        #expect(field.doc.text == text && field.doc.mark == nil)
    }
}

// The caret is not at the word any more: nothing is written where the word
// was, and each key works where the user put the caret, as before (#478).
extension UnreadSettingsTests {
    @Test(arguments: finished, [KeyKind.character, .delete])
    func theCaretElsewhereIsWhereTheKeyWorks(kind: FieldModel.Kind, key: KeyKind) throws {
        for (live, early) in [(false, false), (false, true), (true, false), (true, true)] {
            let field = try model(kind, "xyz", at: 3, live: live)
            try field.show("き", "きょう")
            // early: the converter had already ended as the user left.
            if early { field.rig.preparedSettings = nil }
            try comeBack(field)
            field.doc.selection = 1..<1
            #expect(try field.press(key) == .passThrough)
            #expect(try field.press(key, character: "b") == .passThrough)
            let text = key == .character ? "xabyzきょう" : "yzきょう"
            if key == .character { #expect(field.doc.text == text, "\(live) \(early) \(field.doc.text)") }
            #expect(field.doc.text.hasSuffix("yzきょう") && field.rig.writes.isEmpty, "\(live) \(early)")
            expectQuiet(field, "\(live) \(early)")
        }
    }

    // The converter had ended before the user left: what the application
    // showed meanwhile was not seen.
    @Test(arguments: FieldModel.Kind.allCases, replacing)
    func theWordStaysOnceWhenNothingWasSeen(kind: FieldModel.Kind, key: KeyKind) throws {
        for live in [false, true] {
            let field = try model(kind, live: live)
            try field.show("き", "きょ", "きょう")
            field.rig.preparedSettings = nil
            try comeBack(field)
            _ = try field.press(key)
            let text = switch key {
            case .character: "xきょうa"
            case .delete: "xきょ"
            default: "xきょう"
            }
            #expect(field.doc.text == text && field.doc.mark == nil, "\(live) \(field.doc.text)")
            expectQuiet(field, "\(live)")
        }
    }

    // The same with several clauses, the first of them selected.
    @Test(arguments: FieldModel.Kind.allCases, committing)
    func severalClausesStayOnceWhenNothingWasSeen(kind: FieldModel.Kind, key: KeyKind) throws {
        for live in [false, true] {
            let field = try model(kind, live: live)
            let text = try write(.clauses, in: field)
            field.rig.preparedSettings = nil
            try comeBack(field)
            #expect(try field.press(key) == .consumed, "\(live)")
            #expect(field.doc.text == text && field.doc.mark == nil, "\(live) \(field.doc.text)")
        }
    }

    // Where the word is still marked, too, its record goes with the caret:
    // the letter replaces it in a field that lets it, as before. A limit.
    @Test(arguments: [false, true])
    func theCaretElsewhereLeavesTheMarkInSafari(live: Bool) throws {
        let field = try model(.safari, "xyz", at: 3, live: live)
        try field.show("き", "きょう")
        try comeBack(field)
        field.doc.selection = 1..<1
        #expect(try field.press(.character) == .passThrough)
        #expect(field.doc.text == "xyza" && field.rig.writes.isEmpty && field.rig.core.phase.mark == nil)
    }

    // As in Office, whose selection is not asked for, or where the report is
    // hidden: whether the word is still marked cannot be told. Nothing is
    // written, and no key is stopped, as before.
    @Test(arguments: [false, true], [KeyKind.character, .return, .space, .delete])
    func aFieldThatShowsTooLittleIsLeftAsBefore(live: Bool, key: KeyKind) throws {
        for (hidden, stopped) in [(false, false), (false, true), (true, false), (true, true)] {
            let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
            let doc = rig.document
            try rig.key(.character, scriptedReply("日本", live: live))
            if stopped { rig.core.changeMark { $0.stopped = true } }
            try rig.deactivate()
            if hidden { doc.reportedMark = .unavailable } else { doc.capabilities = [.surroundingText] }
            doc.mark = nil
            rig.preparedSettings = nil
            try rig.activate(doc)
            rig.clearLog()
            for _ in 0..<2 { #expect(try rig.key(key) == .passThrough, "\(hidden) \(stopped)") }
            let text = switch key {
            case .character: "日本aa"
            case .return: "日本\n\n"
            case .space: "日本  "
            default: ""
            }
            #expect(doc.text == text && rig.writes.isEmpty && rig.requests.isEmpty, "\(hidden) \(doc.text)")
        }
    }

    @Test(arguments: [false, true], [KeyKind.character, .return, .arrow, .eisu])
    func protectionEndsTheWordAtOnce(live: Bool, key: KeyKind) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("きょう", live: live))
        try rig.deactivate()
        rig.preparedSettings = nil
        doc.secure = true
        let reads = doc.selectedRangeReads
        try rig.activate(doc)
        rig.clearLog()
        let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
        #expect(answer == (key == .character ? .passThrough : .consumed))
        // Eisu only switches, there too.
        #expect(doc.text == "前きょう後" && (doc.mark == nil) == (key != .eisu))
        #expect((rig.core.phase.mark == nil) == (key != .eisu))
        #expect(doc.protectedReads == 0 && doc.selectedRangeReads == reads && rig.requests.isEmpty)
    }
}

// Safari as it was measured, 2026-12-25: with the converter ended the other
// keys did nothing and the word stayed marked, until the Kana key put U+0010
// in its place.
extension UnreadSettingsTests {
    private func measured(live: Bool) throws -> FieldModel {
        let field = try model(.safari, live: live)
        field.ignoresKeysOverMark = true
        try field.show("き", "きょう")
        try comeBack(field)
        return field
    }

    @Test(arguments: [false, true], [KeyKind.character, .delete, .return, .space])
    func theFirstKeyEndsTheWordInSafari(live: Bool, key: KeyKind) throws {
        let field = try measured(live: live)
        try field.press(key)
        let text = switch key {
        case .character: "xきょうa"
        case .delete: "xきょ"
        default: "xきょう"
        }
        #expect(field.doc.text == text && field.doc.mark == nil, "\(field.doc.text)")
        try field.press(.kana)
        #expect(field.doc.text == text && field.rig.core.phase.mark == nil, "\(field.doc.text)")
    }

    // The word is still there for the key after it.
    @Test(arguments: [false, true])
    func theKanaKeyKeepsTheWordInSafari(live: Bool) throws {
        let field = try measured(live: live)
        #expect(try field.press(.kana) == .consumed)
        #expect(field.doc.text == "xきょう" && field.doc.markedText == "きょう", "\(field.doc.text)")
        try field.press(.character)
        #expect(field.doc.text == "xきょうa" && field.doc.mark == nil, "\(field.doc.text)")
    }
}
