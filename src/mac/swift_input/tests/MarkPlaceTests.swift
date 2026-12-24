// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// What Titiq keeps about the place of a mark, and what ends it (#435, #477).
@MainActor
struct MarkPlaceTests {
    // A word whose reported place the field has contradicted: "xきょうは".
    private func contradicted(live: Bool) throws -> FieldModel {
        let field = try FieldModel(.chromium, live: live)
        try field.show("き", "きょ", "きょう")
        try field.show("きょうは")
        try #require(field.rig.core.phase.mark?.place.isUnreliable == true)
        try #require(field.doc.text == "xきょうは")
        field.rig.clearLog()
        return field
    }

    // The unreliable place names no write, and reads as no caret outside.
    @Test(arguments: [Protection.normal, .protected])
    func anUnreliableMarkIsNeverNamed(protection: Protection) throws {
        let field = try contradicted(live: false)
        let client = ProofClient()
        client.document = "xきょうは"
        client.mark = NSRange(location: 0, length: 4)
        client.selection = NSRange(location: 5, length: 0)
        client.withholds = { _ in true }
        var secure = false
        let normal = try client.preparedHost()
        let host = HostAdapter(capabilities: normal.capabilities, secureInput: { secure })
        secure = protection == .protected
        let mark = try #require(field.rig.core.phase.mark)
        let selection = DocumentRange(location: 5, length: 0)
        for (last, typing) in [(false, false), (false, true), (true, false), (true, true)] {
            let query = RecoveryQuery(mark: mark, protection: protection, selection: selection, interrupted: true,
                                      typing: typing, replacing: true, last: last,
                                      initialReport: .reportedMark(location: 0, length: 4))
            guard case .commit("きょうは", nil, nil, _) = host.recover(query, client: client, current: { true })
            else { Issue.record("last \(last), typing \(typing)"); continue }
            #expect(HostAdapter.newTypingTarget(query, client: client, current: { true }) == nil)
            // Once it was tried, nothing more is written.
            var spent = mark
            spent.place = mark.place.spent
            let again = RecoveryQuery(mark: spent, protection: protection, selection: selection, interrupted: true,
                                      typing: typing, replacing: true, last: last, initialReport: .unavailable)
            guard case .unresolved = host.recover(again, client: client, current: { true })
            else { Issue.record("again: last \(last), typing \(typing)"); continue }
        }
    }

    // A split's refused first part gives the mark back without a name.
    @Test(arguments: [false, true])
    func aRefusedSplitEndsWithoutAName(live: Bool) throws {
        let field = try contradicted(live: live)
        let doc = field.doc
        doc.onReplaced = nil
        field.rig.beforeWrite = { [unowned doc] _ in doc.onReplaced = { [unowned doc] _, _ in
            // The application puts the whole mark back.
            doc.onReplaced = nil
            doc.mark = nil
            try? doc.replace("xきょうは", at: 0..<doc.text.utf16.count)
            doc.mark = 1..<5
            doc.selection = 5..<5
            doc.reportedMark = .reportedMark(location: 0, length: 4)
        } }
        try field.goOn("きょうは", then: "T")
        for _ in 0..<2 { try field.press(.return) }
        #expect(doc.text == "xきょうは", "\(doc.text)")
        #expect(field.rig.core.phase.mark == nil, "\(field.rig.log)")
        #expect(field.rig.writes.allSatisfy { if case .selection = $0.target { false } else { true } })
    }
}

// Protection, and a mark whose place is contradicted.
extension MarkPlaceTests {
    enum Meeting: CaseIterable, Sendable { case during, over }

    // The user stayed: the word itself ends it, once.
    @Test(arguments: [false, true], Meeting.allCases)
    func protectionWhileStayingCommitsTheWordOnce(live: Bool, meeting: Meeting) throws {
        let field = try contradicted(live: live)
        field.doc.secure = true
        if meeting == .over {
            field.rig.converter.replyIfKeySent = scriptedReply(consumed: false)
            _ = try field.rig.drive(.modifier(field.rig.owner, .other), reply: nil, then: nil)
            field.doc.secure = false
        }
        #expect(try field.press(.return, scriptedReply(commit: "きょうは", live: live)) == .consumed)
        #expect(field.doc.text == "xきょうは" && field.doc.mark == nil && field.rig.core.phase.mark == nil)
        #expect(field.rig.writes.count == 1 && field.doc.protectedReads == 0)
    }

    // The user left: the application finished the word, and nothing is
    // written, not even the empty text that ends a mark under protection.
    @Test(arguments: [false, true], Meeting.allCases)
    func protectionAfterLeavingWritesNothing(live: Bool, meeting: Meeting) throws {
        let field = try contradicted(live: live)
        if meeting == .over { field.doc.secure = true }
        try field.leaveAndComeBack()
        field.doc.secure = meeting == .during
        #expect(try field.press(.return) == .consumed)
        #expect(field.doc.text == "xきょうは" && field.rig.writes.isEmpty && field.rig.core.phase.mark == nil)
        #expect(field.doc.protectedReads == 0)
    }

    // Reported with another length, or not at all: no text goes there.
    @Test(arguments: [false, true], [ObservedRange.reportedMark(location: 0, length: 2), .absent])
    func protectionWithAnotherReportWritesNothing(live: Bool, report: ObservedRange) throws {
        for away in [false, true] {
            let field = try contradicted(live: live)
            if away { try field.leaveAndComeBack() }
            field.doc.secure = true
            field.doc.reportedMark = report
            // A mark reported as ended is over: the key goes on without it.
            let reply = report == .absent ? nil : scriptedReply(commit: "きょうは", live: live)
            _ = try field.press(.return, reply)
            #expect(field.rig.writes.isEmpty && field.doc.protectedReads == 0, "\(away)")
        }
    }
}

// Whether the user left the mark.
extension MarkPlaceTests {
    @Test func leavingIsKeptWithTheMarkUntilItsTextIsReadAgain() throws {
        let field = try FieldModel(.safari, live: false)
        let rig = field.rig
        func left() -> Bool? { rig.core.phase.mark?.left }
        try field.show("き", "きょう")
        #expect(left() == false)
        // A second activation of the field still held is no departure.
        try rig.notify(.activate(rig.owner, live: rig.liveFields))
        #expect(left() == false)
        try rig.deactivate()
        #expect(left() == true)
        try rig.activate(field.doc)
        try rig.notify(.mode(rig.owner, .hiragana))
        try field.press(.character, scriptedReply("きょうは"))
        #expect(left() == false && field.doc.text == "xきょうは")
        try field.submit()
        #expect(field.doc.text == "xきょうは" && field.doc.mark == nil && rig.core.phase.mark == nil)
    }

    // Without a deactivation too, and for the mark kept for the old field.
    @Test func anotherFieldTakenDirectlyIsADeparture() throws {
        let rig = try CoreRig()
        let first = rig.document, id = rig.owner.field
        try rig.key(.character, scriptedReply("にほん"))
        try rig.activate(FakeDocument("次欄"), deactivateFirst: false)
        #expect(rig.core.interruptedMark(id)?.left == true)
        try rig.activate(first)
        #expect(rig.core.phase.mark?.left == true)
    }

    // It leaves again before the field was prepared: what it can do is not
    // known yet, and the record stays as it was.
    @Test(arguments: [false, true])
    func leavingBeforeTheFieldIsReadyKeepsTheRecord(live: Bool) throws {
        let field = try contradicted(live: live)
        try field.leave()
        field.rig.beforeHostCall = { try $0.deactivate() }
        try field.rig.activate(field.doc)
        #expect(field.rig.core.phase.mark?.place.isUnreliable == true && field.rig.core.phase.mark?.left == true)
        try field.comeBack()
        #expect(try field.press(.return) == .consumed)
        #expect(field.doc.text == "xきょうは" && field.rig.writes.isEmpty)
    }

    // A request to commit while recovery goes on in the same visit.
    @Test(arguments: [false, true])
    func aRequestDuringRecoveryStillCommits(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        try rig.key(.character, scriptedReply("日本", live: live))
        rig.beforeWrite = { _ in doc.reportedMark = .reportedMark(location: 0, length: 2) }
        try rig.key(.character, scriptedReply("日本語", live: live))
        doc.reportedMark = nil
        guard case .recovering(let mark) = rig.core.phase, !mark.left else {
            Issue.record("\(rig.core.phase)")
            return
        }
        try rig.notify(.submit(rig.owner))
        #expect(doc.text == "前日本後" && doc.mark == nil && rig.core.phase.mark == nil)
    }
}

// Marks whose place is not contradicted go on as before.
extension MarkPlaceTests {
    // #264: the mark moves over the text before it, with the caret or not.
    @Test(arguments: [false, true], [FieldModel.Kind.claude, .safari])
    func aMarkMovedOverAnotherTextDoesNotReplaceIt(live: Bool, kind: FieldModel.Kind) throws {
        for caret in [1, 2] {
            let field = try FieldModel(kind, "前", at: 1, live: live)
            try field.show("か")
            field.rig.clearLog()
            field.doc.mark = 0..<1
            field.doc.selection = caret..<caret
            // One key is stopped, as in any field (RecoveryExitTests).
            #expect(try field.press(.character, scriptedReply("かい", live: live)) == .consumed)
            #expect(field.doc.text == "前か" && field.rig.writes.isEmpty, "\(caret)")
        }
    }

    // #284: the caret really left the mark, in a field that answers its text.
    @Test(arguments: [false, true])
    func aCaretReallyOutsideIsNoContradiction(live: Bool) throws {
        let field = try FieldModel(.safari, live: live)
        try field.show("き", "きょう")
        field.doc.selection = 0..<0
        try field.press(.character, scriptedReply("きょうは", live: live))
        #expect(field.rig.core.phase.mark?.place.isUnreliable != true)
        #expect(field.doc.text == "xきょうは")
    }

    // TextEdit tells of no click; the mark and typing go on.
    @Test(arguments: [false, true])
    func aCaretMovedInsideTheMarkGoesOn(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かい", live: live))
        rig.document.selection = 2..<2
        try rig.key(.character, scriptedReply("かいう", live: live))
        #expect(rig.document.text == "前かいう後" && rig.document.markedText == "かいう")
        #expect(!rig.log.contains(.reset))
    }

    // The place is right in an empty field, or before other text: a word left
    // converted stays when the user types on (it is still selected).
    @Test(arguments: [false, true], ["", "y"])
    func aConvertedWordAtTheStartStays(live: Bool, after: String) throws {
        for key in [KeyKind.character, .return] {
            let field = try FieldModel(.chromium, after, at: 0, live: live)
            try field.show("き")
            try field.convert("今日は", selecting: 0..<3)
            try field.leaveAndComeBack()
            let reply = key == .character ? scriptedReply("い", live: live) : nil
            #expect(try field.press(key, reply) == .consumed)
            #expect(field.doc.text == (key == .return ? "今日は" : "今日はい") + after)
        }
    }
}
