// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import TitiqReplyFixture
@testable import TitiqInput

// A mark left behind by a replay that failed. The application's edits use
// UTF-16 positions, independently of the range it reports to IMK.
@MainActor
protocol InterruptedFixture {}

extension InterruptedFixture {
    var failed: Reply { scriptedReply(consumed: nil, sent: false, error: .restoreFailed) }

    func interrupted(_ live: Bool, moved: Range<Int>? = nil) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("きょうは"))
        rig.clearLog()
        rig.duringSend = { driver in
            driver.document.secure = true
            if let moved {
                driver.document.mark = nil
                driver.document.selection = moved
            }
        }
        let answer = try rig.key(.return, failed)
        try #require(answer == .consumed)
        try #require(rig.document.text == "前きょうは後")
        try #require(rig.document.mark == (moved == nil ? 1..<5 : nil))
        try #require(rig.requests.count == 1)
        try #require(rig.writes.isEmpty)
        try #require(rig.document.protectedReads == 0)
        try #require(rig.core.candidate == nil)
        rig.clearLog()
        return rig
    }
}

// A committed word and the reply that previews its undo.
@MainActor
protocol RecoveryFixture {}

extension RecoveryFixture {
    func committed(_ text: String = "日本", live: Bool = false) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply(text))
        try rig.key(.return, scriptedReply(commit: text, undoID: 42))
        try #require(rig.document.mark == nil)
        try #require(rig.document.text == "前" + text + "後")
        try #require(rig.document.selection == 3..<3)
        rig.clearLog()
        return rig
    }

    func preview(_ reading: String = "にほん", count: Int32 = 2, live: Bool? = nil) -> Reply {
        scriptedReply(reading, deletion: .init(offset: -count, length: count), live: live)
    }

    func commitForUndo(_ text: String = "日本", live: Bool) throws -> CoreRig {
        let rig = try CoreRig(FakeDocument("", selection: 0..<0), live: live)
        try rig.key(.character, scriptedReply(commit: text, undoID: 42))
        try #require(rig.document.text == text)
        try #require(rig.document.mark == nil)
        try #require(rig.document.selection == text.utf16.count..<text.utf16.count)
        try #require(rig.core.phase.undoTarget?.id == 42)
        rig.clearLog()
        return rig
    }

    func waiting(live: Bool, reading: String = "にほん") throws -> CoreRig {
        let rig = try CoreRig(live: live)
        let callback = try #require(Reply(TitiqCorrectionReply(reading)).callback)
        if !live { try rig.key(.character, scriptedReply(reading)) }
        try rig.key(live ? .character : .space, scriptedReply(reading, callback: callback))
        try #require(rig.timer.reservation != nil)
        rig.clearLog()
        return rig
    }
}

// A committed word, its preview, and what the field must still show.
@MainActor
protocol UndoFixture {}

extension UndoFixture {
    func committed(_ live: Bool, _ text: String = "日本", prefix: String = "",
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

    func preview(_ reading: String = "よみ", count: Int32 = 2) -> Reply {
        scriptedReply(reading, deletion: .init(offset: -count, length: count))
    }

    func at(_ location: Int, _ length: Int = 0) throws -> ObservedRange {
        .value(try #require(DocumentRange(location: location, length: length)))
    }

    // MockClient.markAtCaret: an application that gives the current caret as
    // the location of its mark, and an empty mark while there is none.
    func reportMarkAtCaret(_ doc: FakeDocument) {
        doc.onMarkRead = { [unowned doc] in
            doc.reportedMark = DocumentRange(location: doc.selection.lowerBound, length: doc.mark?.count ?? 0)
                .map(ObservedRange.value)
        }
    }

    func reportActualMark(_ doc: FakeDocument) {
        doc.onMarkRead = nil
        doc.reportedMark = nil
    }

    func expectUntouched(_ rig: CoreRig, _ text: String,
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
    func expectTypingAtEnd(_ rig: CoreRig, _ text: String,
                           location: SourceLocation = #_sourceLocation) throws {
        rig.document.reportedSelection = nil
        rig.document.selection = text.utf16.count..<text.utf16.count
        try rig.key(.character, scriptedReply(commit: "う"))
        #expect(rig.document.lastInsertedRange?.location == NSNotFound, sourceLocation: location)
        #expect(rig.document.text == text + "う", sourceLocation: location)
        #expect(rig.document.mark == nil, sourceLocation: location)
    }
}

// A reply that shows a page of candidates.
@MainActor
protocol WriteFixture {}

extension WriteFixture {
    func shown(_ text: String, _ label: String) -> Reply {
        scriptedReply(text, candidates: samplePage(.conversion, [label], focus: 0))
    }
}

extension CoreRig {
    func resolve(_ query: RecoveryQuery) -> RecoveryResult {
        let sender = document
        return host.recover(query, client: DocumentClient(sender)) { self.document === sender }
    }

    func reactivate() throws {
        owner = Owner(controller: owner.controller, field: owner.field,
                      activation: ActivationID(owner.activation.rawValue + 1))
        try notify(.activate(owner, live: liveFields))
    }
}
