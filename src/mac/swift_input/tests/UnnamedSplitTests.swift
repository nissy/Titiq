// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A key commits a word and begins the next one in a field that answers the
// document length 0 (#435, #477).
@MainActor
struct UnnamedSplitTests {
    struct Place: Sendable {
        let text: String, caret: Int
        // The document with `word` typed at the caret.
        func with(_ word: String) -> String {
            String(text.prefix(caret)) + word + String(text.dropFirst(caret))
        }
    }
    nonisolated static let places = [Place(text: "", caret: 0), Place(text: "x", caret: 1),
                                     Place(text: "xy", caret: 1), Place(text: "y", caret: 0)]

    private func typed(_ kind: FieldModel.Kind, _ place: Place, live: Bool) throws -> FieldModel {
        let field = try FieldModel(kind, place.text, at: place.caret, live: live)
        try field.show("て", "てす", "てすと", "テスト")
        return field
    }

    @Test(arguments: FieldModel.Kind.allCases, places)
    func bothWordsStay(kind: FieldModel.Kind, place: Place) throws {
        for live in [false, true] {
            let field = try typed(kind, place, live: live)
            field.rig.clearLog()
            try field.goOn("テスト", then: "T")
            #expect(field.doc.text == place.with("テストT"))
            #expect(field.doc.markedText == "T" && !field.rig.log.contains(.reset))
            try field.show("Te", "Tes", "Test")
            #expect(field.doc.text == place.with("テストTest"))
            #expect(try field.press(.return, scriptedReply(commit: "Test", live: live)) == .consumed)
            #expect(field.doc.text == place.with("テストTest") && field.doc.mark == nil)
        }
    }

    // Each word is committed as the next one begins: the underline never
    // grows over the words before.
    @Test(arguments: FieldModel.Kind.allCases, places)
    func everyLaterWordIsCommittedToo(kind: FieldModel.Kind, place: Place) throws {
        for (live, long) in [(false, false), (false, true), (true, false), (true, true)] {
            let field = try typed(kind, place, live: live)
            try field.goOn("テスト", then: "み")
            if long { try field.show("みほ", "見本") }
            let second = long ? "見本" : "み"
            try field.goOn(second, then: "T")
            #expect(field.doc.text == place.with("テスト\(second)T") && field.doc.markedText == "T")
            try field.show("Te")
            try field.goOn("Te", then: "い")
            #expect(field.doc.text == place.with("テスト\(second)Teい") && field.doc.markedText == "い")
        }
    }

    // The commit of a word begun this way can still be undone where the field
    // says where it stands. Chrome does not: its reports place neither the
    // word nor its caret, so Titiq keeps no place to undo at and none is
    // begun. Splitting by name (before #435) did begin one in this model of
    // Chrome; none was ever begun in the traces of the real one.
    @Test(arguments: [false, true], [FieldModel.Kind.claude, .safari])
    func theSecondWordCanBeUndone(live: Bool, kind: FieldModel.Kind) throws {
        let field = try typed(kind, Self.places[1], live: live)
        try field.goOn("テスト", then: "み")
        try field.show("みほん")
        try field.press(.return, scriptedReply(commit: "見本", undoID: 42, live: live))
        try #require(field.doc.text == "xテスト見本" && field.doc.mark == nil)
        // An undo needs the length, which some fields withhold only under a mark.
        field.doc.onReplaced = nil
        field.doc.reportedLength = nil
        try field.rig.undoLastCommit()
        #expect(field.rig.session.undos == 1)
        #expect(field.doc.text == "xテスト見本" && field.doc.mark == 4..<6)
    }

    // Ctrl+N commits a clause of the same word: all of it stays marked.
    @Test(arguments: [false, true], FieldModel.Kind.allCases)
    func aClauseStaysInOneMark(live: Bool, kind: FieldModel.Kind) throws {
        let field = try typed(kind, Self.places[1], live: live)
        try field.convert("今日はいい天気")
        try field.press(.other, scriptedReply("いい天気", commit: "今日は", live: live))
        #expect(field.doc.text == "x今日はいい天気" && field.doc.mark == 1..<8)
    }
}

// The guards that a write without a place must keep.
extension UnnamedSplitTests {
    // A fast second letter arrives inside the write of the first part.
    @Test(arguments: [false, true], FieldModel.Kind.allCases)
    func aLetterTypedDuringTheSplitIsKept(live: Bool, kind: FieldModel.Kind) throws {
        let field = try FieldModel(kind, live: live)
        try field.rig.press(.text("かり"))
        field.rig.beforeWrite = { driver in
            let answer = try driver.press(.text("う"), character: "u")
            #expect(answer == .consumed)
        }
        let reply = scriptedReply("い", commit: "かり", live: live, replayKeyAfterCommit: true)
        #expect(try field.rig.key(.character, reply, character: "i") == .consumed)
        #expect(field.doc.text == "xかりいう" && field.doc.markedText == "いう")
    }

    enum Obstacle: CaseIterable, Sendable { case selected, stillMarked, protected }

    // #174, #215: the rest never replaces what the page selected, nor joins
    // a mark that is still there.
    @Test(arguments: FieldModel.Kind.allCases, Obstacle.allCases)
    func theRestIsNotWrittenOverAnythingElse(kind: FieldModel.Kind, obstacle: Obstacle) throws {
        for live in [false, true] {
            let field = try typed(kind, Self.places[2], live: live)
            let doc = field.doc
            field.rig.afterWrite = { _ in
                switch obstacle {
                case .selected:
                    doc.selection = 0..<1
                    doc.reportedSelection = nil
                case .stillMarked: doc.reportedMark = .reportedMark(location: 1, length: 3)
                case .protected: doc.secure = true
                }
            }
            try field.goOn("テスト", then: "T")
            #expect(doc.text == "xテストy" && doc.mark == nil, "\(live)")
        }
    }

    // #264: the page moves the mark between the key's look and the write.
    @Test(arguments: [false, true], [FieldModel.Kind.claude, .safari])
    func aMarkThatMovedIsNotSplit(live: Bool, kind: FieldModel.Kind) throws {
        let field = try typed(kind, Self.places[1], live: live)
        let doc = field.doc
        field.rig.clearLog()
        field.rig.beforeWrite = { _ in
            doc.onReplaced = nil
            try doc.replace("前", at: 0..<0)
            doc.mark = 2..<5
            doc.selection = 5..<5
        }
        try field.goOn("テスト", then: "T")
        #expect(doc.text == "前xテスト" && field.rig.writes.isEmpty)
    }
}
