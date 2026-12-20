// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// The application accepted the restored mark but reports its position as a
// caret. The original absolute range is the only safe destination.
@MainActor
struct UndoSpanTests: UndoFixture {
    @Test(arguments: [false, true], [false, true])
    func recommitUsesTheVerifiedSpanAtAnInteriorCaret(live: Bool, settled: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        let interior: CoreRig.Hook = { _ in doc.selection = 2..<2 }
        reportMarkAtCaret(doc)
        rig.afterWrite = interior
        try rig.notify(.reedit(rig.owner), reply: preview("にほん"), then: preview("にほん"))
        try #require(rig.log.contains(.undo(42)) && doc.mark == 0..<3)
        #expect(doc.underline == (try at(2, 3)))
        if settled {
            reportActualMark(doc)
            doc.selection = 3..<3
        }
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 43, live: live))
        #expect(doc.text == "日本" && doc.mark == nil)
        // The fake document would replace its mark without an explicit range.
        #expect(doc.lastInsertedRange == NSRange(location: 0, length: 3))
        reportMarkAtCaret(doc)
        rig.afterWrite = interior
        try rig.notify(.reedit(rig.owner), reply: preview("にほん"), then: preview("にほん"))
        #expect(rig.log.filter { $0 == .undo(43) }.count == 1)
        #expect(doc.text == "にほん" && doc.mark == 0..<3)
    }

    enum Ambiguity: CaseIterable {
        case moved, noStart, changed, noSurrounding, protectedAtInsert, protectedAtRead
    }

    @Test(arguments: [false, true], Ambiguity.allCases)
    func undoNeverGuessesBetweenIdenticalSpans(live: Bool, route: Ambiguity) throws {
        let doc = FakeDocument("日本", selection: 0..<0)
        if route == .noSurrounding { doc.capabilities.remove(.surroundingText) }
        let rig = try CoreRig(doc, live: live)
        if route == .noStart { doc.reportedSelection = .unavailable }
        try rig.key(.character, scriptedReply("日本", live: live))
        doc.reportedSelection = nil
        try #require(doc.text == "日本日本" && doc.mark == 0..<2)
        if route == .moved {
            // The host moved the mark to the identical word at the old caret.
            doc.mark = 2..<4
        } else {
            reportMarkAtCaret(doc)
        }
        rig.afterWrite = { _ in
            if route == .changed { try doc.replace("東京", at: 0..<2) }
            if route == .protectedAtInsert { doc.secure = true }
        }
        if route == .protectedAtRead { doc.onTextRead = { doc.secure = true } }
        let reads = doc.textReads
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 42, live: live))
        #expect(doc.textReads - reads == (route == .protectedAtRead || route == .changed ? 1 : 0))
        doc.onTextRead = nil
        doc.secure = false
        if route == .changed { try doc.replace("日本", at: 0..<2) }
        try #require(doc.text == "日本日本" && doc.mark == nil)
        // protectedAtInsert leaves that commit unconfirmed and resets here.
        // The next requests stop before either caret is compared.
        rig.clearLog()
        for caret in [2, 4] {
            doc.selection = caret..<caret
            try rig.notify(.reedit(rig.owner))
        }
        #expect(!rig.log.contains(.prepareUndo(42)) && !rig.log.contains(.reset))
        #expect(doc.text == "日本日本" && doc.mark == nil)
    }

    @Test(arguments: [false, true])
    func undoWithMarkAtOldCaretKeepsTextOnNextKey(live: Bool) throws {
        let word = live ? "きょうはい" : "い"
        let count = word.utf16.count
        let rig = try committed(live, word, prefix: live ? "" : "きょうは")
        let doc = rig.document
        // TextEdit reports the previous caret as the start of its mark.
        reportMarkAtCaret(doc)
        let restored = preview(word, count: Int32(count))
        try rig.notify(.reedit(rig.owner), reply: restored, then: restored)
        try #require(doc.mark == (5 - count)..<5)
        #expect(doc.underline == (try at(5, count)))
        try rig.key(.character, scriptedReply(word + "い", live: live), character: "i")
        #expect(doc.text == "きょうはいい")
        #expect(doc.markedText == word + "い")
        #expect(!rig.log.contains(.reset) && !rig.log.contains(.delegate))
        try rig.key(.return, scriptedReply(commit: word + "い", live: live))
        #expect(doc.text == "きょうはいい" && doc.mark == nil)
    }

    enum UndoAnswer: CaseIterable { case sameReading, otherReading }

    // How the preview is later recovered: in place, at a position the
    // application reported at the caret, or after leaving the field.
    enum UndoRoute: CaseIterable { case inPlace, markAtCaret, leaveAndReturn }

    // #339: UNDO is approved by its deletion and by the previewed reading.
    // A reply restoring another reading writes nothing more: the preview
    // stays to be recovered and the session is reset. Even if that reset
    // fails, or the preview is recovered by position, Enter commits only
    // what was shown: neither the reading never shown nor the old word.
    @Test(arguments: [false, true], UndoRoute.allCases)
    func undoReplyMustReadAsTheShownMark(live: Bool, route: UndoRoute) throws {
        for answer in UndoAnswer.allCases {
            for resetSucceeds in [true, false] {
                try undoReply(live: live, answer: answer, route: route, resetSucceeds: resetSucceeds)
            }
        }
    }

    private func undoReply(live: Bool, answer: UndoAnswer, route: UndoRoute, resetSucceeds: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        if route == .markAtCaret { reportMarkAtCaret(doc) }
        rig.converter.resetSucceeds = resetSucceeds
        let restored = answer == .sameReading ? "にほん" : "とうきょう"
        try rig.notify(.reedit(rig.owner), reply: preview("にほん"), then: preview(restored))
        let note = Comment(rawValue: "\(answer) \(route) reset \(resetSucceeds)")
        #expect(rig.log.contains(.undo(42)), note)
        #expect(rig.log.filter { $0 == .mark || $0 == .commit } == [.mark], note)
        #expect(doc.markedText == "にほん", note)
        #expect(rig.log.contains(.reset) == (answer == .otherReading), note)
        // The session keeps only a reading the user saw: a reset forgets
        // the other one even when it fails, as EnsureCallCommand does.
        #expect(rig.session.reading == (answer == .sameReading ? "にほん" : ""), note)
        #expect(rig.session.failedResets == (answer == .otherReading && !resetSucceeds ? 1 : 0), note)
        rig.converter.resetSucceeds = true
        if route == .leaveAndReturn {
            try rig.deactivate()
            try rig.activate(doc)
        }
        try rig.press(.enter)
        // Every route commits the recovered preview as shown, once. The
        // session has no reading left, so Enter then goes to the application.
        #expect(doc.text == (answer == .sameReading ? "にほん" : "にほん\n") && doc.mark == nil, note)
    }

    // Canonically equivalent is not the same text: が and か with a voiced
    // mark are different units, as every proof of text compares them.
    @Test(arguments: [false, true])
    func undoReplyReadingIsComparedUnitByUnit(live: Bool) throws {
        let rig = try committed(live)
        try rig.notify(.reedit(rig.owner), reply: preview("が"), then: preview("か\u{3099}"))
        #expect(rig.document.markedText == "が")
        #expect(rig.log.contains(.reset))
        #expect(rig.session.reading.isEmpty)
    }

    enum Detour: CaseIterable { case none, suspended, protected }

    // The old test fed a reply after the suspension without a reset. A
    // suspension while UNDO is in flight now retires that session, so its
    // next character is a new edit after the restored word.
    @Test(arguments: [false, true], Detour.allCases)
    func undoChangesOnlyTheVerifiedWordWhenTheNextMarkLooksIdentical(live: Bool, route: Detour) throws {
        let rig = try committed(live, suffix: "日本")
        let doc = rig.document
        rig.afterWrite = { _ in
            // The start of the next word and the end of the requested mark
            // have exactly the same reported coordinates.
            doc.mark = 2..<4
            doc.selection = 2..<2
        }
        rig.duringSend = { preparing in
            preparing.duringSend = { confirming in
                try #require(confirming.log.last == .undo(42))
                if route == .suspended { try confirming.deactivate() }
                if route == .protected { doc.secure = true }
            }
        }
        try rig.notify(.reedit(rig.owner), reply: preview("日本"), then: preview("日本"))
        doc.secure = false
        if route == .suspended {
            try rig.activate(doc)
            try rig.key(.character, scriptedReply("い", live: live), character: "i")
            #expect(doc.text == "日本い日本", "操作 \(rig.log)")
            #expect(doc.mark == 2..<3)
        } else {
            try rig.key(.other, scriptedReply("ニホン", live: live))
            #expect(doc.text == "ニホン日本", "操作 \(rig.log)")
            #expect(doc.mark == 0..<3)
        }
    }

    @Test(arguments: [false, true])
    func returningToSelectedRestoredWordKeepsTheFirstKey(live: Bool) throws {
        let rig = try committed(live, suffix: "日本")
        let doc = rig.document
        rig.afterWrite = { _ in
            doc.reportedMark = .value(try #require(DocumentRange(location: 2, length: 2)))
            doc.selection = 0..<2
        }
        try rig.notify(.reedit(rig.owner), reply: preview("日本"), then: preview("日本"))
        try #require(rig.log.contains(.undo(42)))
        try rig.activate(FakeDocument("", selection: 0..<0))
        try rig.activate(doc)
        rig.afterWrite = { _ in doc.reportedMark = nil }
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(doc.text == "日本い日本", "操作 \(rig.log)")
        #expect(doc.mark == 2..<3)
    }

    enum Evidence: CaseIterable { case noText, noSelection, changedText }

    @Test(arguments: [false, true], Evidence.allCases)
    func undoNeedsTextAndCaretToVerifyAnInferredMark(live: Bool, missing: Evidence) throws {
        let rig = try committed(live, prefix: "前", suffix: "後")
        let doc = rig.document
        doc.readLimit = 2
        rig.afterWrite = { _ in
            self.reportMarkAtCaret(doc)
            doc.readable = missing == .noSelection
            if missing == .noSelection { doc.reportedSelection = .unavailable }
        }
        try rig.notify(.reedit(rig.owner), reply: preview("にほん"))
        #expect(!rig.log.contains(.undo(42)) && !rig.log.contains(.reset))
        try #require(doc.text == "前にほん後")
        doc.readable = true
        doc.reportedSelection = nil
        // A failed preview may only be rolled back over the unchanged mark.
        if missing == .changedText {
            reportActualMark(doc)
            doc.readLimit = .max
            try doc.replace("あした", at: 1..<4, cursor: 3..<3)
        }
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(doc.text == (missing == .changedText ? "前あしたい後" : "前日本い後"), "操作 \(rig.log)")
        #expect(doc.markedText == "い")
    }

    @Test(arguments: [false, true], [false, true])
    func firstKeySurvivesWhenTheAppEndsTheRestoredMark(live: Bool, secure: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        reportMarkAtCaret(doc)
        try rig.notify(.reedit(rig.owner), reply: preview("日本"), then: preview("日本"))
        try #require(rig.log.contains(.undo(42)))
        rig.clearLog()
        // The same field explicitly ends the mark before the next key.
        doc.secure = secure
        doc.mark = nil
        let reads = doc.textReads
        let selections = doc.selectedRangeReads
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(rig.log.filter { $0 == .reset || $0 == .key } == [.reset, .key])
        #expect(doc.text == "日本い" && doc.mark == 2..<3)
        if secure {
            #expect(doc.textReads == reads)
            #expect(doc.selectedRangeReads == selections)
        }
    }
}
