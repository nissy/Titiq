// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqReplyFixture
@testable import TitiqInput

// Undo and reconversion change text that is already committed. Each case
// names the old controller test whose order and expected text it follows.
@MainActor
struct UndoSafetyTests {
    private func committed(_ live: Bool, _ text: String = "日本", prefix: String = "",
                           suffix: String = "") throws -> CoreRig {
        let start = prefix.utf16.count
        let rig = try CoreRig(FakeDocument(prefix + suffix, selection: start..<start), live: live)
        try rig.key(.character, scriptedReply(commit: text, undoID: 42, live: live))
        try #require(rig.document.text == prefix + text + suffix)
        try #require(rig.document.mark == nil)
        try #require(rig.core.phase.undoTarget?.id == 42)
        rig.clearLog()
        return rig
    }

    private func preview(_ reading: String = "よみ", count: Int32 = 2) -> Reply {
        scriptedReply(reading, deletion: .init(offset: -count, length: count))
    }

    private func at(_ location: Int, _ length: Int = 0) throws -> ObservedRange {
        .value(try #require(DocumentRange(location: location, length: length)))
    }

    // MockClient.markAtCaret: an application that gives the current caret as
    // the location of its mark, and an empty mark while there is none.
    private func reportMarkAtCaret(_ doc: FakeDocument) {
        doc.onMarkRead = { [unowned doc] in
            doc.reportedMark = DocumentRange(location: doc.selection.lowerBound, length: doc.mark?.count ?? 0)
                .map(ObservedRange.value)
        }
    }

    private func reportActualMark(_ doc: FakeDocument) {
        doc.onMarkRead = nil
        doc.reportedMark = nil
    }

    private func expectUntouched(_ rig: CoreRig, _ text: String,
                                 location: SourceLocation = #_sourceLocation) {
        #expect(rig.document.text == text, sourceLocation: location)
        #expect(rig.document.mark == nil, sourceLocation: location)
        #expect(rig.core.phase.mark == nil, sourceLocation: location)
        #expect(rig.writes.isEmpty, sourceLocation: location)
        #expect(!rig.log.contains(.undo(42)), sourceLocation: location)
        // The old tests allowed no other command, not even a reset.
        #expect(!rig.log.contains(.reset), sourceLocation: location)
    }

    // ExpectNextCommitAtEnd: the declined Undo must not disable typing.
    private func expectTypingAtEnd(_ rig: CoreRig, _ text: String,
                                   location: SourceLocation = #_sourceLocation) throws {
        rig.document.reportedSelection = nil
        rig.document.selection = text.utf16.count..<text.utf16.count
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(rig.document.lastInsertedRange?.location == NSNotFound, sourceLocation: location)
        #expect(rig.document.text == text + "う", sourceLocation: location)
        #expect(rig.document.mark == nil, sourceLocation: location)
    }

    // A nonempty selection is an explicit reconversion in this receiver. See
    // explicitSelectionNeverUndoesThePreviousCommit.
    @Test(arguments: [false, true], 0..<4)
    func undoRejectsInvalidSelectionBeforeRevertingLearning(live: Bool, row: Int) throws {
        let rig = try committed(live, suffix: "日本")
        let reports: [ObservedRange] = [try at(1), .absent, .unavailable, try at(4)]
        rig.document.reportedSelection = reports[row]
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本日本")
        try expectTypingAtEnd(rig, "日本日本")
    }

    // advanceContextRevision in the old controller: once the field was left
    // or submitted, equal text at an equal caret is no longer our last commit.
    enum Expiry: CaseIterable { case submit, deactivate, anotherField, repeatedActivation }

    @Test(arguments: [false, true], Expiry.allCases)
    func leavingOrSubmittingExpiresTheUndoTarget(live: Bool, expiry: Expiry) throws {
        let rig = try committed(live)
        let doc = rig.document
        switch expiry {
        case .submit: try rig.notify(.submit(rig.owner))
        case .deactivate:
            try rig.deactivate()
            try rig.activate(doc)
        case .anotherField:
            try rig.activate(FakeDocument("別", selection: 1..<1))
            try rig.activate(doc)
        case .repeatedActivation: try rig.activate(doc)
        }
        try #require(rig.document === doc && doc.selection == 2..<2)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true])
    func undoCannotReuseAnIdForAnIdenticalUntaggedCommit(live: Bool) throws {
        let rig = try committed(live)
        rig.document.selection = 0..<2
        try rig.key(.character, scriptedReply(commit: "日本", live: live))
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
    }

    @Test(arguments: [false, true], [false, true])
    func undoRequiresTheSameTextAtTheSamePosition(live: Bool, readable: Bool) throws {
        let rig = try committed(live)
        if readable { try rig.document.replace("東京", at: 0..<2) }
        rig.document.readable = readable
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, readable ? "東京" : "日本")
    }

    @Test(arguments: [false, true])
    func undoNeverReadsOrReusesSecureText(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        doc.secure = true
        let reads = doc.textReads
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
        // The word committed under protection is not restorable afterwards.
        doc.selection = 0..<2
        try rig.key(.character, scriptedReply(commit: "東京", undoID: 43, live: live))
        doc.secure = false
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)) && !rig.log.contains(.prepareUndo(43)))
        #expect(doc.textReads == reads)
        #expect(!rig.log.contains(.reset))
        #expect(doc.text == "東京" && doc.mark == nil)
    }

    @Test(arguments: [false, true])
    func undoDoesNotMatchAnotherClientWithTheSameTextAndCaret(live: Bool) throws {
        let rig = try committed(live)
        let first = rig.document
        // The old test asks from another client that was never activated.
        let reads = first.textReads
        let stranger = Owner(controller: rig.owner.controller, field: FieldID(99),
                             activation: rig.owner.activation)
        try rig.notify(.reedit(stranger))
        #expect(rig.log.isEmpty && first.textReads == reads)
        #expect(rig.core.phase.undoTarget?.id == 42)
        let other = FakeDocument("日本", selection: 2..<2)
        try rig.activate(other)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        #expect(other.textReads == 0)
        expectUntouched(rig, "日本")
        // Returning does not revive the old permission to undo either.
        try rig.activate(first)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
    }

    // Read 1 precedes PREPARE_UNDO, 2 follows its reply and 3 is the last
    // check before the preview is marked.
    @Test(arguments: [false, true], [1, 2, 3])
    func undoChecksTheCaretAndPrivacyAfterReadingText(live: Bool, read: Int) throws {
        for secure in [false, true] {
            let rig = try committed(live, suffix: "日本")
            let doc = rig.document
            let before = doc.textReads
            doc.onTextRead = {
                guard doc.textReads - before == read else { return }
                if secure { doc.secure = true } else { doc.selection = 4..<4 }
            }
            try rig.notify(.reedit(rig.owner), reply: read == 1 ? nil : preview())
            doc.onTextRead = nil
            #expect(doc.textReads - before == read)
            #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == (read == 1 ? 0 : 1))
            #expect(!rig.log.contains(.reset))
            expectUntouched(rig, "日本日本")
            doc.secure = false
            try expectTypingAtEnd(rig, "日本日本")
        }
    }

    @Test(arguments: [false, true])
    func undoStopsIfTheClientDeactivatesDuringTheRead(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        let reads = doc.textReads
        doc.onTextRead = {
            do { try rig.deactivate() } catch { Issue.record(error) }
        }
        try rig.notify(.reedit(rig.owner))
        doc.onTextRead = nil
        #expect(doc.textReads == reads + 1)
        #expect(!rig.log.contains(.prepareUndo(42)))
        expectUntouched(rig, "日本")
        try rig.activate(doc)
        try expectTypingAtEnd(rig, "日本")
    }
}

extension UndoSafetyTests {
    @Test(arguments: [false, true])
    func undoResponseCannotReplaceOrResetANewerCommit(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            // The same range, caret and deletion describe both commits.
            doc.selection = 0..<2
            try driver.key(.character, scriptedReply(commit: "東京", undoID: 43, live: live))
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        #expect(!rig.log.contains(.undo(42)) && !rig.log.contains(.reset) && !rig.log.contains(.mark))
        #expect(doc.text == "東京" && doc.mark == nil)
        #expect(rig.core.phase.mark == nil && rig.core.phase.undoTarget?.id == 43)
        // Only a new request for the latest commit may restore its reading.
        try rig.notify(.reedit(rig.owner), reply: preview(), then: preview())
        #expect(rig.log.filter { $0 == .undo(43) }.count == 1)
        #expect(doc.text == "よみ" && doc.mark == 0..<2)
    }

    @Test(arguments: [false, true])
    func undoResponseCannotReplaceOrResetANewerComposition(live: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            try driver.key(.character, scriptedReply("あ", live: live))
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        #expect(!rig.log.contains(.undo(42)) && !rig.log.contains(.reset))
        #expect(doc.text == "日本あ" && doc.mark == 2..<3)
        #expect(rig.core.phase.mark?.text == "あ")
        try rig.key(.return, scriptedReply(commit: "あ", live: live))
        #expect(doc.text == "日本あ" && doc.mark == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func undoDiscardsTheResponseIfOnlyTheInputFieldChanged(live: Bool, deactivates: Bool) throws {
        let rig = try committed(live)
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            if deactivates { try driver.deactivate() } else { try driver.notify(.click(driver.owner)) }
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        expectUntouched(rig, "日本")
        if deactivates { try rig.activate(rig.document) }
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true], 0..<4)
    func undoChecksSelectionAgainWhenTheResponseArrives(live: Bool, row: Int) throws {
        let rig = try committed(live, suffix: "日本")
        let reports: [ObservedRange] = [.absent, .unavailable, try at(1), try at(4)]
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            driver.document.reportedSelection = reports[row]
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        expectUntouched(rig, "日本日本")
        try expectTypingAtEnd(rig, "日本日本")
    }

    @Test(arguments: [false, true], [false, true])
    func reconvertResponseCannotReplaceOrResetANewerEdit(live: Bool, composing: Bool) throws {
        let doc = FakeDocument("前日本後", selection: 1..<3)
        let rig = try CoreRig(doc, live: live)
        rig.duringSend = { driver in
            try #require(driver.log.last == .reconvert)
            let newer = composing ? scriptedReply("あ", live: live) : scriptedReply(commit: "東京", live: live)
            try driver.key(.character, newer)
        }
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("にほん", live: live))
        #expect(!rig.log.contains(.reset))
        #expect(rig.writes.count == 1)
        #expect(doc.text == (composing ? "前あ後" : "前東京後"))
        #expect(doc.mark == (composing ? 1..<2 : nil))
        #expect(rig.core.phase.mark?.text == (composing ? "あ" : nil))
        // The late reading must not surface with the next key either.
        try rig.key(.character, scriptedReply(composing ? "あい" : "い", live: live), character: "i")
        #expect(doc.text == (composing ? "前あい後" : "前東京い後"))
        #expect(doc.markedText == (composing ? "あい" : "い"))
    }
}

// The application accepted the restored mark but reports its position as a
// caret. The original absolute range is the only safe destination.
extension UndoSafetyTests {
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
        rig.resetSucceeds = resetSucceeds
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
        rig.resetSucceeds = true
        if route == .leaveAndReturn {
            try rig.deactivate()
            try rig.activate(doc)
        }
        try rig.press(.enter)
        #expect(!doc.text.contains("とうきょう") && !doc.text.contains("日本"), note)
        #expect(doc.text.hasPrefix("にほん") && doc.mark == nil, note)
        if route == .inPlace {
            // The recovered preview is committed as shown. The session has no
            // reading left, so Enter then goes to the application.
            #expect(doc.text == (answer == .sameReading ? "にほん" : "にほん\n"), note)
        }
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

    @Test(arguments: [false, true])
    func undoChecksALongerReadingInASizeLimitedClient(live: Bool) throws {
        let rig = try committed(live, prefix: "前", suffix: "後")
        rig.document.readLimit = 2
        try rig.notify(.reedit(rig.owner), reply: preview("にほん"), then: preview("にほん"))
        #expect(rig.log.filter { $0 == .undo(42) }.count == 1)
        #expect(rig.document.text == "前にほん後" && rig.document.mark == 1..<4)
        try rig.key(.return, scriptedReply(commit: "ニホン", live: live))
        #expect(rig.document.text == "前ニホン後" && rig.document.mark == nil)
        try expectTypingAtEnd(rig, "前ニホン後")
    }
}

// commitComposition in the old controller advances the context, which ends the
// permission to undo at every step that still has only the committed word.
// The old controller also lost the key being handled. This receiver keeps it,
// as submitDuringInitialObservationKeepsTheFirstKey requires.
extension UndoSafetyTests {
    enum UndoStep: CaseIterable { case observation, selection, firstCheck, prepare, secondCheck, lastCheck }

    @Test(arguments: [false, true], UndoStep.allCases)
    func submitDuringUndoKeepsTheCommittedWord(live: Bool, step: UndoStep) throws {
        let rig = try committed(live)
        let doc = rig.document
        let before = doc.textReads
        var submits = 0
        let submit: CoreRig.Hook = { driver in
            submits += 1
            try driver.notify(.submit(driver.owner))
        }
        let read: Int
        switch step {
        case .observation:
            read = 0
            doc.onMarkRead = {
                doc.onMarkRead = nil
                do { try submit(rig) } catch { Issue.record(error) }
            }
        case .selection:
            read = 0
            rig.duringSelectionRead = submit
        case .prepare:
            read = 1
            rig.duringSend = { driver in
                try #require(driver.log.last == .prepareUndo(42))
                try submit(driver)
            }
        case .firstCheck: read = 1
        case .secondCheck: read = 2
        case .lastCheck: read = 3
        }
        if read > 0 && step != .prepare {
            doc.onTextRead = {
                guard doc.textReads - before == read else { return }
                do { try submit(rig) } catch { Issue.record(error) }
            }
        }
        let prepares = read > 1 || step == .prepare
        let revision = rig.core.revision
        try rig.notify(.reedit(rig.owner), reply: prepares ? preview() : nil)
        doc.onTextRead = nil
        #expect(submits == 1)
        #expect(rig.core.revision != revision)
        #expect(doc.textReads - before == read)
        #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == (prepares ? 1 : 0))
        #expect(rig.core.phase.undoTarget == nil)
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true])
    func submitDuringTwoKanaTapsAnswersTheKeyOnce(live: Bool) throws {
        let rig = try committed(live)
        try rig.key(.kana)
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            try driver.notify(.submit(driver.owner))
        }
        let second = try rig.key(.kana, preview())
        #expect(second == .consumed)
        #expect(rig.log.filter { $0 == .prepareUndo(42) }.count == 1)
        #expect(rig.log.filter { $0 == .finish(.consumed) }.count == 2)
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    @Test(arguments: [false, true], [false, true])
    func submitDuringTheKeyAfterACommitKeepsThatKey(live: Bool, sending: Bool) throws {
        let rig = try committed(live)
        let doc = rig.document
        var submits = 0
        let submit: CoreRig.Hook = { driver in
            submits += 1
            try driver.notify(.submit(driver.owner))
        }
        if sending {
            rig.duringSend = submit
        } else {
            doc.onMarkRead = {
                doc.onMarkRead = nil
                do { try submit(rig) } catch { Issue.record(error) }
            }
        }
        let revision = rig.core.revision
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(submits == 1)
        #expect(rig.core.revision == revision &+ 1)
        #expect(rig.log.filter { $0 == .key || $0 == .submit || $0 == .reset || $0 == .delegate } == [.key])
        #expect(doc.text == "日本い" && doc.mark == 2..<3)
        try rig.key(.return, scriptedReply(commit: "い", undoID: 43, live: live))
        #expect(doc.text == "日本い" && doc.mark == nil)
        // The next commit is undoable as usual.
        let restored = preview("い", count: 1)
        try rig.notify(.reedit(rig.owner), reply: restored, then: restored)
        #expect(rig.log.filter { $0 == .undo(43) }.count == 1)
        #expect(doc.text == "日本い" && doc.mark == 2..<3)
    }
}

// KeysThatGoToTheApplicationChangeTheRevision, and the keys Titiq uses. The
// converter drops the words before the caret when the revision changes and the
// application gives no text. As in the old controller, a commit by Titiq keeps
// it, and an input that can move the caret away from that commit changes it.
extension UndoSafetyTests {
    enum Between: CaseIterable {
        case nothing, partialCommit
        case unmapped, unused, unanswered, directCharacter, directYen, click, submit, repeatedActivation, departure
        case toolResult
    }

    private func perform(_ between: Between, _ rig: CoreRig) throws {
        let doc = rig.document
        switch between {
        case .nothing, .partialCommit: break
        case .directYen, .directCharacter: try performDirect(between, rig)
        case .unmapped: try rig.key(.unmapped)
        case .unused: try rig.key(.delete, scriptedReply(consumed: false))
        case .unanswered: try rig.key(.delete, scriptedReply(consumed: nil, sent: false, error: nil))
        case .repeatedActivation: try rig.activate(doc)
        case .departure:
            try rig.deactivate()
            try rig.activate(doc)
        case .click: try rig.notify(.click(rig.owner))
        case .submit: try rig.notify(.submit(rig.owner))
        case .toolResult:
            // A tool's text reaches the application without the converter (#328).
            try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "着", consumed: nil)))
            #expect(doc.text == "服を着")
        }
    }

    // A key in direct input: Titiq writes the yen sign, the application the rest.
    private func performDirect(_ between: Between, _ rig: CoreRig) throws {
        rig.core.mode = .direct
        if between == .directYen {
            try rig.key(.backslash)
            try #require(rig.document.text == "服を\\")
        } else {
            let answer = try rig.key(.character)
            #expect(answer == .passThrough)
        }
        rig.core.mode = .hiragana
    }

    @Test(arguments: [false, true], Between.allCases)
    func onlyInputOutsideTitiqSeparatesTheNextWord(live: Bool, between: Between) throws {
        let rig = try CoreRig(live: live)
        rig.preparedSettings = InputSettings(mode: .hiragana, liveConversion: live,
                                             correctionContext: false, yenAsBackslash: true)
        try rig.activate(FakeDocument("", selection: 0..<0))
        func revision() throws -> UInt32 { try #require(rig.requests.last).revision }
        try rig.key(.character, scriptedReply("ふくを", live: live))
        let first = try revision()
        switch between {
        case .partialCommit:
            try rig.key(.character, scriptedReply("を", commit: "服", live: live))
            try rig.key(.return, scriptedReply(commit: "を", undoID: 42, live: live))
        default: try rig.key(.return, scriptedReply(commit: "服を", undoID: 42, live: live))
        }
        try #require(rig.document.text == "服を" && rig.document.mark == nil)
        #expect(rig.core.revision == first)
        try perform(between, rig)
        try rig.key(.character, scriptedReply("きる", live: live))
        let separated = between != .nothing && between != .partialCommit
        let last = try #require(rig.requests.last)
        guard case .key = last.kind else { Issue.record("The next word sent no key."); return }
        #expect((last.revision != first) == separated)
    }
}

// The old controller gives up a reconversion, an undo and a pair of Kana
// presses once the context it began with has changed. A submit, a repeated
// activation and a key for the application all change it.
extension UndoSafetyTests {
    enum Notice: CaseIterable { case submit, activation, shortcut }
    enum ReconversionStep: CaseIterable { case selection, request, response, check, write }

    private func notify(_ notice: Notice, _ rig: CoreRig) throws {
        switch notice {
        case .submit: try rig.notify(.submit(rig.owner))
        case .activation: try rig.notify(.activate(rig.owner))
        case .shortcut:
            let answer = try rig.key(.unmapped)
            #expect(answer == .passThrough)
        }
    }

    struct Path: CustomStringConvertible {
        let live: Bool, kana: Bool, notice: Notice
        var description: String { "live=\(live) kana=\(kana) \(notice)" }
        static let all = [false, true].flatMap { live in
            [false, true].flatMap { kana in Notice.allCases.map { Path(live: live, kana: kana, notice: $0) } }
        }
    }

    @Test(arguments: Path.all, ReconversionStep.allCases)
    func reconversionStopsWhenItsContextChanges(path: Path, step: ReconversionStep) throws {
        let live = path.live
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        let doc = rig.document
        if path.kana { try rig.key(.kana) }
        rig.clearLog()
        var notices = 0
        let interrupt: CoreRig.Hook = { driver in
            notices += 1
            try self.notify(path.notice, driver)
        }
        switch step {
        case .selection: rig.duringSelectionRead = interrupt
        case .request: rig.beforeSend = interrupt
        case .response: rig.duringSend = interrupt
        case .check:
            // The receiver also reads before sending; the check follows the reply.
            rig.duringSend = { _ in
                doc.onTextRead = {
                    doc.onTextRead = nil
                    do { try interrupt(rig) } catch { Issue.record(error) }
                }
            }
        case .write: rig.beforeWrite = interrupt
        }
        let sent = step != .selection && step != .request
        let reply = sent ? scriptedReply("よみ", live: live) : nil
        if path.kana {
            let answer = try rig.key(.kana, reply)
            #expect(answer == .consumed)
        } else {
            try rig.notify(.reedit(rig.owner), reply: reply)
        }
        doc.onTextRead = nil
        #expect(notices == 1)
        #expect(rig.log.filter { $0 == .reconvert || $0 == .reset } == (sent ? [.reconvert, .reset] : []))
        #expect(rig.writes.isEmpty)
        #expect(doc.text == "前読み後" && doc.mark == nil && doc.selection == 1..<3)
        #expect(rig.core.phase.mark == nil)
        // The interrupted pair is over: the next press is a first press.
        rig.clearLog()
        try rig.key(.kana)
        #expect(!rig.log.contains(.readSelection))
        try rig.key(.kana, scriptedReply("よみ", live: live))
        #expect(rig.log.filter { $0 == .reconvert }.count == 1)
        #expect(doc.text == "前よみ後" && doc.mark == 1..<3)
    }

    // A submit finishes a composition, so only the activation keeps one.
    enum Pair: CaseIterable { case selectionThenSubmit, selectionThenActivation, compositionThenActivation }

    @Test(arguments: [false, true], Pair.allCases)
    func contextChangeEndsAPairOfKanaPresses(live: Bool, pair: Pair) throws {
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        let composing = pair == .compositionThenActivation
        if composing { try rig.key(.character, scriptedReply("よみ", live: live)) }
        try rig.key(.kana)
        try notify(pair == .selectionThenSubmit ? .submit : .activation, rig)
        try rig.key(.kana)
        #expect(!rig.log.contains(.readSelection) && !rig.log.contains(.toggle))
        try rig.key(.kana, scriptedReply(composing ? "ヨミ" : "よみ", live: live))
        #expect(rig.log.filter { $0 == .toggle || $0 == .reconvert } == [composing ? .toggle : .reconvert])
        #expect(rig.document.text == (composing ? "前ヨミ後" : "前よみ後"))
    }

    @Test(arguments: [false, true], Notice.allCases)
    func interruptedKanaUndoCannotStartTheNextPair(live: Bool, notice: Notice) throws {
        let rig = try committed(live)
        try rig.key(.kana)
        rig.duringSend = { driver in
            try #require(driver.log.last == .prepareUndo(42))
            try self.notify(notice, driver)
        }
        try rig.key(.kana, preview())
        expectUntouched(rig, "日本")
        rig.clearLog()
        try rig.key(.kana)
        #expect(!rig.log.contains(.readSelection))
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }

    // Only a declined restoration can start a retry: the reset that drops its
    // answer is our own, not a change of context by the application.
    @Test(arguments: [false, true])
    func declinedReconversionStillStartsTheNextPair(live: Bool) throws {
        let rig = try CoreRig(FakeDocument("前読み後", selection: 1..<3), live: live)
        try rig.key(.kana)
        rig.duringSend = { driver in driver.document.selection = 3..<4 }
        try rig.key(.kana, scriptedReply("よみ", live: live))
        #expect(rig.log.filter { $0 == .reconvert || $0 == .reset } == [.reconvert, .reset])
        #expect(rig.document.text == "前読み後" && rig.document.mark == nil && rig.writes.isEmpty)
        rig.clearLog()
        try rig.key(.kana, scriptedReply("あと", live: live))
        #expect(rig.log.filter { $0 == .reconvert } == [.reconvert])
        #expect(rig.document.text == "前読みあと" && rig.document.mark == 3..<5)
    }

    // Eisu has no text to restore, so its pair outlives the context.
    @Test(arguments: [false, true])
    func contextChangeKeepsAPairOfEisuPresses(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("あ", live: live))
        try rig.key(.eisu)
        try notify(.activation, rig)
        rig.clearLog()
        try rig.key(.eisu, scriptedReply(commit: "a", live: live))
        #expect(rig.requests.contains { if case .commitRaw = $0.kind { true } else { false } })
        #expect(rig.document.text == "前a後" && rig.document.mark == nil)
    }

    // The same key first settles a mark left by an earlier edit. That is
    // part of this operation, not a change of context by the application.
    @Test(arguments: [false, true])
    func reconversionStartsAfterTheInterruptedMarkEnded(live: Bool) throws {
        let doc = FakeDocument("前後日本", selection: 1..<1)
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("あ", live: live))
        try rig.activate(FakeDocument("別", selection: 1..<1))
        try rig.activate(doc)
        try #require(rig.core.phase.mark != nil)
        doc.mark = nil
        doc.selection = 3..<5
        rig.clearLog()
        let command = try #require(Reply(TitiqImmediateReply(true)).callback)
        try rig.key(.other, scriptedReply(callback: command, live: live), then: scriptedReply("にほん", live: live))
        #expect(rig.log.filter { $0 == .reconvert } == [.reconvert])
        #expect(doc.text == "前あ後にほん" && doc.mark == 3..<6)
    }

    // checkingMark_ in the old controller: an activation that only answers our
    // own question about the mark is not a change of context.
    @Test(arguments: [false, true])
    func activationWhileCheckingTheMarkKeepsTheUndo(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("にほん", live: live))
        let revision = rig.core.revision
        rig.beforeWrite = { driver in try self.notify(.activation, driver) }
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 42, live: live))
        #expect(rig.document.text == "前日本後" && rig.document.mark == nil)
        #expect(rig.core.revision == revision)
        #expect(rig.core.phase.undoTarget?.id == 42)
    }

    @Test(arguments: [false, true])
    func activationWhileObservingTheMarkKeepsThePairOfKana(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("よみ", live: live))
        try rig.key(.kana)
        var revision = rig.core.revision
        let interrupt: CoreRig.Hook = { driver in
            revision = driver.core.revision
            try self.notify(.activation, driver)
        }
        rig.duringObservation = interrupt
        try rig.key(.kana, scriptedReply("ヨミ", live: live))
        #expect(rig.duringObservation == nil && rig.core.revision == revision)
        #expect(rig.log.contains(.toggle) && rig.document.text == "前ヨミ後")
        // The same holds while the mark is checked on return to the field.
        try rig.notify(.deactivate(rig.owner))
        rig.duringObservation = interrupt
        try rig.activate(rig.document)
        #expect(rig.duringObservation == nil && rig.core.revision == revision)
        #expect(rig.core.phase.mark != nil && rig.document.text == "前ヨミ後")
    }

    // The text is committed once, but after either of these it is no longer
    // known to be right before the caret.
    @Test(arguments: [false, true], [Notice.activation, .shortcut])
    func contextChangeDuringACommitLeavesNothingToUndo(live: Bool, notice: Notice) throws {
        let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
        try rig.key(.character, scriptedReply("にほん", live: live))
        let revision = rig.core.revision
        rig.duringWrite = { driver in try self.notify(notice, driver) }
        try rig.key(.return, scriptedReply(commit: "日本", undoID: 42, live: live))
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.core.revision != revision)
        #expect(rig.core.phase.undoTarget == nil)
        rig.clearLog()
        try rig.notify(.reedit(rig.owner))
        expectUntouched(rig, "日本")
        try expectTypingAtEnd(rig, "日本")
    }
}

// commitComposition in the old controller is ignored only while insertText
// runs. Before or after that call it ends the right to undo the commit,
// which itself goes on.
extension UndoSafetyTests {
    enum SubmitPoint: CaseIterable { case beforeTheCall, insideTheCall, checkAfterTheCall }

    @Test(arguments: [false, true], SubmitPoint.allCases)
    func submitOutsideTheCommitCallEndsItsUndo(live: Bool, point: SubmitPoint) throws {
        let doc = FakeDocument()
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("かっこ", live: live))
        var submits = 0
        let submit = { submits += 1; do { try rig.notify(.submit(rig.owner)) } catch { Issue.record(error) } }
        switch point {
        case .beforeTheCall: rig.beforeWrite = { _ in submit() }
        case .insideTheCall: rig.duringWrite = { _ in submit() }
        case .checkAfterTheCall: break
        }
        // The caret between the brackets; reading it is the check after the call.
        rig.afterWrite = { _ in
            doc.selection = 2..<2
            if point == .checkAfterTheCall {
                doc.onSelectedRangeRead = {
                    doc.onSelectedRangeRead = nil
                    submit()
                }
            }
        }
        let revision = rig.core.revision
        try rig.key(.return, scriptedReply(commit: "「」", undoID: 42, cursorOffset: -1, live: live))
        doc.onSelectedRangeRead = nil
        #expect(submits == 1 && doc.text == "前「」後" && doc.mark == nil && doc.selection == 2..<2)
        #expect(!rig.log.contains(.submit))
        let ends = point != .insideTheCall
        #expect((rig.core.revision != revision) == ends)
        #expect(rig.core.phase.undoTarget?.id == (ends ? nil : 42))
    }

    // An unmapped key during the preview stopped the old undo. The word comes
    // back only while the mark and its text, read again before the write, are ours.
    enum KeyPoint: CaseIterable { case insideTheCall, checkAfterTheCall }
    enum AppAction: CaseIterable { case none, endsTheMark, changesTheText, changesBeforeTheWrite, changesTwice }

    @Test(arguments: [false, true], KeyPoint.allCases)
    func unmappedKeyDuringTheUndoMarkStopsTheUndo(live: Bool, point: KeyPoint) throws {
        for app in AppAction.allCases {
            let rig = try undoStoppedByUnmappedKey(live, point)
            let doc = rig.document
            // What the application did with the key.
            switch app {
            case .none: break
            case .endsTheMark: doc.mark = nil
            case .changesTheText: try doc.replace("よむ", at: 0..<2, cursor: 2..<2)
            case .changesBeforeTheWrite, .changesTwice:
                if app == .changesTwice { try doc.replace("よむ", at: 0..<2, cursor: 2..<2) }  // Read, then changed.
                rig.beforeWrite = { _ in
                    rig.beforeWrite = nil
                    try doc.replace(app == .changesTwice ? "よめ" : "よむ", at: 0..<2, cursor: 2..<2)
                }
            }
            rig.clearLog()
            doc.selection = 2..<2
            guard app != .changesBeforeTheWrite && app != .changesTwice else {
                // Refused like any recovery target that moved; the key goes on.
                try rig.key(.character)
                #expect(rig.outcomes == [.notAttempted])
                #expect(rig.log.suffix(2).elementsEqual([.finish(.passThrough), .delegate]), "\(rig.log)")
                let lost = ["日本", "よむ"].contains(where: doc.text.contains)
                #expect(!rig.log.contains(.undo(42)) && !lost, "\(doc.text)")
                continue
            }
            try rig.key(.character, scriptedReply("う", live: live))
            let kept = app == .none ? "日本" : (app == .endsTheMark ? "よみ" : "よむ")
            #expect(!rig.log.contains(.undo(42)) && doc.text == kept + "う" && doc.mark == 2..<3, "\(app)")
        }
    }

    private func undoStoppedByUnmappedKey(_ live: Bool, _ point: KeyPoint) throws -> CoreRig {
        let rig = try committed(live)
        let doc = rig.document
        var answer: Disposition?
        let press: CoreRig.Hook = { rig in
            answer = try rig.drive(.key(rig.owner, .unmapped), reply: nil, then: nil)
        }
        switch point {
        case .insideTheCall: rig.duringWrite = press
        case .checkAfterTheCall:
            // The preview write has returned; its check reads the document.
            rig.afterWrite = { rig in
                let once = {
                    doc.onMarkRead = nil
                    doc.onSelectedRangeRead = nil
                    do { try press(rig) } catch { Issue.record(error) }
                }
                doc.onMarkRead = once
                doc.onSelectedRangeRead = once
            }
        }
        try rig.notify(.reedit(rig.owner), reply: preview())
        rig.duringWrite = nil
        rig.afterWrite = nil
        #expect(answer == .passThrough && doc.onMarkRead == nil && doc.onSelectedRangeRead == nil)
        #expect(rig.log.contains(.prepareUndo(42)) && !rig.log.contains(.undo(42)) && doc.mark == 0..<2)
        #expect(doc.text == "よみ")
        return rig
    }
}
