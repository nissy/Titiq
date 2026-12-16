// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

struct ContractTests {
    @Test func documentEndpointsExcludeMissingAndOverflowingPositions() throws {
        let caret = try #require(DocumentRange(location: 0, length: 0))
        #expect(caret.end == 0)
        #expect(DocumentRange(location: -1, length: 0) == nil)
        #expect(DocumentRange(location: 0, length: -1) == nil)
        #expect(DocumentRange(location: .max, length: 0) == nil)
        #expect(DocumentRange(location: 1, length: Int.max - 1) == nil)
        #expect(DocumentRange(location: 2, length: .max) == nil)
        #expect(DocumentRange(location: 1, length: Int.max - 2)?.end == Int.max - 1)
    }

    @Test func observationKeepsAnEmptySelectionDistinctFromMissingInformation() throws {
        let caret = try #require(DocumentRange(location: 3, length: 0))
        let selection = Observation.normal(mark: .absent, selection: .value(caret))
        #expect(selection != .normal(mark: .absent, selection: .absent))
        #expect(selection != .normal(mark: .absent, selection: .unavailable))
        #expect(selection != .normal(mark: .absent, selection: .forbidden))
        #expect(Observation.protected(mark: .absent) != .protected(mark: .unavailable))
    }

    @Test func onlyTheAbsentMarkSentinelProvesThereIsNoMark() throws {
        #expect(ObservedRange.reportedMark(location: .max, length: 0) == .absent)
        #expect(ObservedRange.reportedMark(location: .max, length: .max) == .unavailable)
        #expect(ObservedRange.reportedMark(location: .max, length: 1) == .unavailable)
        #expect(ObservedRange.reportedMark(location: -1, length: 0) == .unavailable)
        let empty = try #require(DocumentRange(location: 7, length: 0))
        #expect(ObservedRange.reportedMark(location: 7, length: 0) == .value(empty))
    }

    @Test func scalarCursorIsRelativeToTheActualPreedit() throws {
        let preedit = "😀か\u{3099}👩‍💻"
        // The combining mark and zero-width joiner each count as one scalar.
        for (cursor, offset) in [0, 2, 3, 4, 6, 7, 9].enumerated() {
            let range = try #require(MarkedRange(cursor: UInt32(cursor), in: preedit))
            #expect(range.location == offset)
            #expect(range.length == 0)
        }
        #expect(MarkedRange(cursor: 7, in: preedit) == nil)
        #expect(MarkedRange(cursor: 0, in: "")?.end == 0)
        #expect(MarkedRange(cursor: 1, in: "") == nil)
    }

    @Test func neitherEndpointCanSplitASurrogatePair() throws {
        let text = "😀🍎後"
        let first = try #require(MarkedRange(location: 0, length: 2, in: text))
        #expect(first.end == 2)
        #expect(MarkedRange(location: 1, length: 1, in: text) == nil)
        #expect(MarkedRange(location: 0, length: 3, in: text) == nil)
        #expect(MarkedRange(location: 3, length: 0, in: text) == nil)
        #expect(MarkedRange(location: -1, length: 2, in: text) == nil)
        #expect(MarkedRange(location: 2, length: -1, in: text) == nil)
        #expect(MarkedRange(location: 1, length: .max, in: text) == nil)
        #expect(MarkedRange(location: 5, length: 0, in: text)?.end == 5)
        #expect(MarkedRange(location: 6, length: 0, in: text) == nil)
    }

    @Test func selectionRequiresBothThePositionAndExactUTF16() throws {
        let first = try #require(DocumentRange(location: 0, length: 2))
        let next = try #require(DocumentRange(location: 2, length: 2))
        let target = try #require(SelectedText(range: first, text: "日本"))
        #expect(target != SelectedText(range: next, text: "日本"))
        #expect(SelectedText(range: first, text: "😀") != nil)
        #expect(SelectedText(range: first, text: "日") == nil)
        let empty = try #require(DocumentRange(location: 0, length: 0))
        #expect(SelectedText(range: empty, text: "") == nil)

        // A-ring and the Angstrom sign are canonically equivalent and the
        // same length, but their code units differ.
        let original = try #require(SelectedText(range: first, text: "\u{C5}a"))
        let changed = try #require(SelectedText(range: first, text: "\u{212B}a"))
        #expect(original.text == changed.text)
        #expect(original != changed)
    }

    @Test func returningToAFieldDoesNotReuseItsToken() {
        let controller = ControllerID(1)
        let field = FieldID(1)
        let owner = Owner(controller: controller, field: field, activation: ActivationID(1))
        let returned = Owner(controller: controller, field: field, activation: ActivationID(3))
        let edit = EditVersion(edit: EditID(1), revision: RevisionID(1))
        let newer = EditVersion(edit: EditID(1), revision: RevisionID(2))
        let operation = OperationID(1)
        let token = Token(owner: owner, operation: operation, edit: edit)
        #expect(token != Token(owner: returned, operation: operation, edit: edit))
        #expect(token != Token(owner: owner, operation: operation, edit: newer))
        #expect(token != Token(owner: owner, operation: operation, edit: nil))
        #expect(token != Token(owner: owner, operation: OperationID(2), edit: edit))
    }

    @Test func protectionAndLearningDeclarationsRemainIndependent() {
        let settings = InputSettings(mode: .hiragana, liveConversion: false,
                                     correctionContext: true, yenAsBackslash: false)
        let readable: FieldCapabilities = [.selectedRange, .surroundingText]
        let prefix = RequestContext.Text.normal(preceding: "", correctionPreceding: "")
        let normal = RequestContext(settings: settings, capabilities: readable, text: prefix, privateInput: true)
        #expect(normal.text == prefix)
        #expect(normal.privateInput == true)
        let secure = RequestContext(settings: settings, capabilities: readable, text: .protected, privateInput: nil)
        #expect(secure.text == .protected)
        #expect(secure.privateInput == nil)
        for unavailable in [FieldCapabilities.selectedRange, .surroundingText] {
            let context = RequestContext(settings: settings, capabilities: unavailable,
                                         text: prefix, privateInput: false)
            #expect(context.text == .normal(preceding: nil, correctionPreceding: nil))
            #expect(context.privateInput == false)
        }
    }

    @Test func disablingCorrectionRetainsTheOrdinaryPrefix() {
        let settings = InputSettings(mode: .hiragana, liveConversion: true,
                                     correctionContext: false, yenAsBackslash: false)
        let context = RequestContext(settings: settings, capabilities: [.selectedRange, .surroundingText],
                                     text: .normal(preceding: "前", correctionPreceding: "直前"), privateInput: nil)
        #expect(context.text == .normal(preceding: "前", correctionPreceding: nil))
    }

    @Test func splitCommitNeedsAnIndependentAnchorAndAnExactCaret() throws {
        let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
        let edit = EditVersion(edit: EditID(1), revision: RevisionID(1))
        let token = Token(owner: owner, operation: OperationID(1), edit: edit)
        let original = try #require(DocumentRange(location: 1, length: 4))
        let reported = try #require(DocumentRange(location: original.end, length: 4))
        func expected(_ anchor: WriteAnchor?) -> ExpectedChange? {
            WritePlan(token: token, ordinal: WriteOrdinal(1), protection: .normal,
                      target: .mark(reported), action: .commit("😀後"), anchor: anchor).expectedChange
        }
        #expect(expected(nil) == nil)
        let anchor = WriteAnchor(original: original, documentLength: 6, commitCursorOffset: -1)
        let change = try #require(expected(anchor))
        #expect(change.written == DocumentRange(location: 1, length: 3))
        #expect(change.selection == DocumentRange(location: 3, length: 0))
        #expect(change.documentLength == 5)
        #expect(expected(WriteAnchor(original: original, documentLength: 4, commitCursorOffset: 0)) == nil)
        #expect(expected(WriteAnchor(original: original, documentLength: 6, commitCursorOffset: -3)) == nil)
    }
}
