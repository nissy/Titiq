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
        #expect(doc.length == 0 && !doc.readable)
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

    @Test func claudeAnswersTheTextBeforeAMarkJustWritten() throws {
        let field = try FieldModel(.claude, live: false)
        let doc = field.doc
        try doc.replace("T", cursor: 1..<1)
        #expect(doc.underline == range(1, 1) && doc.selectedRange() == range(2, 0) && doc.length == 0)
        #expect(doc.read(try #require(DocumentRange(location: 1, length: 1))) == "\n")
    }
}
