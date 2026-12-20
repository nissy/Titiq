// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// What a field shows after the preview "にほん" replaced the commit "日本", and
// what that allows: to accept the preview, and to put the commit back over
// it. The preview stands at 1..<4 in every case; only the reports differ.
@MainActor
struct UndoMarkTests {
    private let client = ProofClient()

    init() {
        client.document = "前にほん後の文字列"
        client.mark = NSRange(location: 1, length: 3)
        client.selection = NSRange(location: 4, length: 0)
    }

    private func range(_ location: Int, _ length: Int) throws -> DocumentRange {
        try #require(DocumentRange(location: location, length: length))
    }

    private func cursor() throws -> MarkedRange {
        try #require(MarkedRange(location: 3, length: 0, in: "にほん"))
    }

    private func check() throws -> UndoMarkResult {
        let commit = try range(1, 2)
        var plan = WritePlan(token: StageScript.token(), ordinal: WriteOrdinal(1), protection: .normal,
                             target: .selection(commit), action: .mark("にほん", selection: try cursor()),
                             anchor: WriteAnchor(original: commit, documentLength: nil, commitCursorOffset: 0,
                                                 priorText: "日本", priorSelection: try range(3, 0)))
        plan.verification = .undoPreview
        let before = Observation.normal(mark: .absent, selection: .value(try range(3, 0)))
        return HostAdapter.checkUndoMark(plan, client: client, before: before) { true }
    }

    private func rollback(_ text: String = "日本", inferred: DocumentRange? = nil) throws -> Observation? {
        var plan = WritePlan(token: StageScript.token(), ordinal: WriteOrdinal(2), protection: .normal,
                             target: .selection(try range(1, 3)), action: .commit(text),
                             anchor: WriteAnchor(original: try range(1, 3), documentLength: nil,
                                                 commitCursorOffset: 0, priorText: "にほん",
                                                 priorSelection: inferred))
        plan.undoRollback = (original: Committed(id: 7, text: "日本", span: try range(1, 2),
                                                 caret: try range(3, 0), cursorOffset: 0), cursor: try cursor())
        return HostAdapter.rollbackDestination(plan, client: client) { true }
    }

    private func offset(to location: Int) {
        client.reportedMark = NSRange(location: location, length: 3)
        client.selection = NSRange(location: location, length: 0)
    }

    @Test func aPreviewWhereItWasWrittenIsAccepted() throws {
        #expect(try check() == UndoMarkResult(accepted: true, onFailure: "日本"))
        #expect(try rollback() != nil)
        #expect(try rollback("別") == nil, "only the commit goes back")
    }

    // A mark of another length is another edit, whatever the text says.
    @Test func aMarkOfAnotherLengthIsNotThePreview() throws {
        client.mark.length = 2
        #expect(try check() == UndoMarkResult())
        #expect(try rollback() == nil)
    }

    // A mark reported at the end of the preview is the preview only while
    // its selection says the same before and after the text is read.
    @Test func anOffsetMarkNeedsItsSelectionToStay() throws {
        offset(to: 4)
        let caret = try range(4, 0)
        #expect(try check() == UndoMarkResult(accepted: true, onFailure: "日本", inferredCaret: caret))
        #expect(try rollback(inferred: caret) != nil)
        client.onRead = { [unowned client] in client.selection = NSRange(location: 1, length: 0) }
        #expect(try check() == UndoMarkResult(inferredCaret: caret))
        client.selection = NSRange(location: 4, length: 0)
        #expect(try rollback(inferred: caret) == nil)
    }

    // A mark reported at any other place is another edit; one at the end of
    // the preview whose selection cannot be read is only a caret to ask again.
    @Test func anOffsetMarkElsewhereInfersNoCaret() throws {
        offset(to: 4)
        client.selection = NSRange(location: NSNotFound, length: NSNotFound)
        #expect(try check() == UndoMarkResult(inferredCaret: try range(4, 0)))
        client.reportedMark = NSRange(location: 6, length: 3)
        #expect(try check() == UndoMarkResult())
    }

    // A field that withholds its text confirms the preview by its mark, but
    // nothing may be written over text no one has read.
    @Test func unreadableTextAllowsNoRollback() throws {
        client.limit = 0
        #expect(try check() == UndoMarkResult(accepted: true))
        #expect(try rollback() == nil)
    }

    // A preview the application changed is not accepted, and what it became
    // is kept, not overwritten with the commit.
    @Test func aChangedPreviewIsKept() throws {
        client.document = "前にほの後の文字列"
        #expect(try check() == UndoMarkResult(onFailure: "にほの"))
        #expect(try rollback() == nil)
        #expect(try rollback("にほの") != nil, "the control: what it became may be committed")
    }
}
