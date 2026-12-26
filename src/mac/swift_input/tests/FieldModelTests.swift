// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The models answer as the traces did, whatever Titiq makes of it.
@MainActor
struct FieldModelTests {
    private func range(_ location: Int, _ length: Int) -> ObservedRange {
        .reportedMark(location: location, length: length)
    }

    @Test func chromiumNamesItsOwnCopyOfTheCaret() throws {
        let field = try FieldModel(.chromium, live: false)
        let doc = field.doc
        try doc.replace("き", cursor: 1..<1)
        #expect(doc.text == "xき" && doc.mark == 1..<2)
        #expect(doc.underline == range(0, 1) && doc.selectedRange() == range(1, 0))
        try doc.replace("きょう", cursor: 3..<3)
        #expect(doc.underline == range(0, 3) && doc.selectedRange() == range(4, 0))
        #expect(doc.length == 0 && doc.reportedText == "x")
        try doc.replace("今日", cursor: nil)
        #expect(doc.text == "x今日" && doc.underline == .unavailable)
    }

    @Test(arguments: FieldModel.Kind.allCases)
    func leavingEndsTheMarkButNotItsReport(kind: FieldModel.Kind) throws {
        let field = try FieldModel(kind, live: false)
        let doc = field.doc
        try field.show("き", "きょ", "きょう")
        try field.leave()
        #expect(doc.text == "xきょう")
        #expect((doc.mark == nil) == (kind != .safari))
        #expect(doc.underline == range(kind == .chromium ? 0 : 1, 3))
        #expect(doc.selectedRange() == (kind == .safari ? range(4, 0) : .absent))
        try field.comeBack()
        #expect(doc.selectedRange() == range(4, 0))
        #expect(doc.text == "xきょう")
    }

    // #504: a word written without a place while the finished one is still
    // reported has that one's start, until a commit ends it.
    @Test(arguments: [FieldModel.Kind.chromium, .claude], [false, true])
    func theNextWordIsReportedFromTheFinishedOne(kind: FieldModel.Kind, old: Bool) throws {
        let field = try FieldModel(kind, live: false)
        field.answersOldCaret = old
        let doc = field.doc
        try field.show("き", "きょ")
        try field.leave()
        try field.comeBack()
        let start = kind == .chromium ? 0 : 1
        try doc.replace("い", cursor: 1..<1)
        #expect(doc.text == "xきょい" && doc.mark == 3..<4)
        #expect(doc.underline == range(start, 1) && doc.selectedRange() == range(old ? 3 : 4, 0))
        try doc.replace("いろ", cursor: 2..<2)
        #expect(doc.underline == range(start, 2) && doc.selectedRange() == range(5, 0))
        try doc.replace("色", cursor: nil)
        #expect(doc.text == "xきょ色" && doc.mark == nil)
        try doc.replace("に", cursor: 1..<1)
        #expect(doc.underline == range(4, 1))
    }

    @Test func claudeAnswersTheTextBeforeAMarkJustWritten() throws {
        let field = try FieldModel(.claude, live: false)
        let doc = field.doc
        try doc.replace("T", cursor: 1..<1)
        #expect(doc.underline == range(1, 1) && doc.selectedRange() == range(2, 0) && doc.length == 0)
        #expect(doc.read(try #require(DocumentRange(location: 1, length: 1))) == "\n")
    }
}
