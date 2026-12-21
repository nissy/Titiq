// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// One reply commits the first part and shows the rest, in each kind of field.
@MainActor
struct CombinedCommitTests: CombinedCommitFixture {
    @Test(arguments: [false, true], Field.allCases)
    func typingAfterConversion(live: Bool, field: Field) throws {
        try check(.typing, in: field, live: live)
    }

    @Test(arguments: [false, true], Field.allCases)
    func ctrlNRetainsTheRemainingClause(live: Bool, field: Field) throws {
        try check(.clause, in: field, live: live)
    }

    private func check(_ operation: Operation, in field: Field, live: Bool) throws {
        let rig = try converted(operation, in: field, live: live)
        let doc = rig.document
        let original = try #require(rig.core.phase.mark?.version.edit)
        #expect(rig.core.phase.mark?.styling.unspecifiedSelection == live)
        // Without a usable length (#211) or permission to read the caret
        // (#214), keep the prefix only for the same edit.
        let keepsPrefix = field == .webkit || field == .secure || field == .office
        let held = keepsPrefix && operation == .clause ? "今日は" : ""
        try split(rig, operation, commits: held.isEmpty ? 1 : 0)
        #expect(rig.core.phase.mark?.styling.unspecifiedSelection == live)
        var suffix = operation.suffix
        let start = 4 - held.utf16.count
        #expect(doc.text == "前今日は" + suffix + "後")
        #expect(doc.markedText == held + suffix)
        #expect(doc.mark == start..<(4 + suffix.utf16.count))
        #expect(rig.core.phase.mark?.held == held.utf16.count)
        #expect(rig.log.filter { $0 == .mark }.count == 1)
        let current = try #require(rig.core.phase.mark?.version.edit)
        #expect((current != original) == (operation == .typing))
        if operation == .typing {
            let next = try rig.press(.text("う"), character: "u")
            suffix += "う"
            #expect(next == .consumed)
            #expect(doc.text == "前今日はいう後")
            #expect(doc.markedText == held + suffix)
            #expect(rig.core.phase.mark?.version.edit == current)
        }
        let enter = try rig.press(.enter)
        #expect(enter == .consumed)
        #expect(doc.text == "前今日は" + suffix + "後")
        #expect(doc.mark == nil)
        let end = 4 + suffix.utf16.count
        #expect(doc.selection == end..<end)
        #expect(rig.log.filter { $0 == .commit }.count == (held.isEmpty ? 2 : 1))
        #expect(rig.log.filter { $0 == .key }.count == (operation == .typing ? 3 : 2))
        #expect(!rig.log.contains(.delegate))
        #expect(!rig.log.contains(.reset))
        #expect(rig.requests.allSatisfy { $0.context.settings.liveConversion == live })
        if field == .secure || field == .office {
            #expect(doc.selectedRangeReads == 0)
            #expect(doc.selectionReads == 0)
        }
        if field != .ordinary && field != .webkit { #expect(doc.textReads == 0) }
        if field == .secure { #expect(rig.requests.allSatisfy { $0.context.text == .protected }) }
    }

    @Test(arguments: [false, true], [Field.ordinary, Field.evernote])
    func splitCommitRequiresTheWholeOriginalMarkBeforeInserting(live: Bool, field: Field) throws {
        for changed in [1..<3, 2..<5] {
            let rig = try converted(.typing, in: field, live: live)
            let doc = rig.document
            rig.duringSend = { _ in doc.mark = changed }
            let reply = scriptedReply("い", commit: "今日は", live: live, replayKeyAfterCommit: true)
            _ = try rig.key(.character, reply, character: "i")
            #expect(doc.text == "前今日は後")
            #expect(doc.mark == changed)
            #expect(!rig.log.contains(.commit))
            #expect(!rig.log.contains(.mark))
        }
    }

    enum ProtectionChange: CaseIterable { case starts, ends, onlyDuringSend }

    @Test(arguments: [false, true], ProtectionChange.allCases)
    func protectionChangesDuringSend(live: Bool, change: ProtectionChange) throws {
        for operation in Operation.allCases {
            // Keep a known origin even when the key starts under protection.
            let rig = try converted(operation, in: .ordinary, live: live)
            let doc = rig.document
            try #require(rig.core.phase.mark?.range?.location == 1)
            doc.secure = change == .ends
            if change == .onlyDuringSend {
                // Protected only from the send to the reply.
                rig.beforeSend = { _ in doc.secure = true }
            }
            var selections = 0
            var reads = 0
            rig.duringSend = { driver in
                try #require(driver.log.last == .key)
                #expect((driver.requests.last?.context.text == .protected) == (change != .starts))
                selections = doc.selectedRangeReads
                reads = doc.textReads
                doc.secure = change == .starts
            }
            // The rest has no proven place, so all of it is committed (#257).
            try split(rig, operation)
            let whole = "今日は" + operation.suffix
            let end = 1 + whole.utf16.count
            #expect(doc.text == "前" + whole + "後")
            #expect(doc.mark == nil)
            #expect(doc.selection == end..<end)
            #expect(!rig.log.contains(.mark))
            #expect(rig.core.phase.undoTarget == nil)
            #expect(doc.textReads == reads)
            if doc.secure { #expect(doc.selectedRangeReads == selections) }

            doc.secure = false
            let enter = try rig.key(.return, scriptedReply(consumed: false))
            #expect(enter == .passThrough)
            #expect(doc.text == "前" + whole + "\n後")
            #expect(doc.mark == nil)
            #expect(doc.selection == (end + 1)..<(end + 1))
            #expect(rig.log.filter { [.key, .commit, .mark, .reset, .delegate].contains($0) } ==
                    [.key, .commit, .reset, .key, .delegate], "\(rig.log)")
        }
    }

    enum Change: CaseIterable {
        case protectionStarts, protectionEnds, evernoteMoved, evernoteSelected, evernoteUnavailable
        case evernoteMarkAtEnd, officeStillMarked

        var field: Field {
            switch self {
            case .protectionStarts: .ordinary
            case .protectionEnds: .secure
            case .evernoteMoved, .evernoteSelected, .evernoteUnavailable, .evernoteMarkAtEnd: .evernote
            case .officeStillMarked: .office
            }
        }

        // What the application does once the first write returns.
        @MainActor func happen(in doc: FakeDocument) {
            switch self {
            case .protectionStarts: doc.secure = true
            case .protectionEnds: doc.secure = false
            case .evernoteMoved: doc.selection = 5..<5
            case .evernoteSelected: doc.selection = 4..<5
            case .evernoteUnavailable: doc.reportedSelection = .unavailable
            case .evernoteMarkAtEnd: doc.reportedMark = nil
            case .officeStillMarked: break
            }
        }

        // The application's own selection, or the end of the first part.
        var selection: Range<Int> {
            switch self {
            case .evernoteMoved: 5..<5
            case .evernoteSelected: 4..<5
            default: 4..<4
            }
        }
    }

    @Test(arguments: [false, true], Change.allCases)
    func firstWriteCannotGrantPermissionAfterAChange(live: Bool, change: Change) throws {
        for operation in Operation.allCases {
            let rig = try converted(operation, in: change.field, live: live)
            let doc = rig.document
            if change == .officeStillMarked { rig.nextWriteApplies = false }
            if change == .evernoteMarkAtEnd {
                let mark = try #require(doc.mark)
                let end = try #require(DocumentRange(location: mark.upperBound, length: mark.count))
                doc.reportedMark = .value(end)
            }
            var selections = 0
            var reads = 0
            rig.afterWrite = { _ in
                selections = doc.selectedRangeReads
                reads = doc.textReads
                change.happen(in: doc)
            }
            let held = operation == .clause && (change.field == .secure || change.field == .office)
            try split(rig, operation, commits: held ? 0 : 1)
            #expect(rig.log.filter { $0 == .mark }.count == (held ? 1 : 0))
            #expect(doc.textReads == reads)
            if change.field != .evernote { #expect(doc.selectedRangeReads == selections) }
            if held || change == .officeStillMarked {
                #expect(doc.text == "前" + operation.converted + "後")
                #expect(doc.markedText == operation.converted)
            } else {
                // Known limit: the rest (operation.suffix: い while typing,
                // いい天気 for a clause) is lost. Protection that starts or
                // ends here is #257; the other changes are #348.
                #expect(doc.text == "前今日は後")
                #expect(doc.mark == nil)
                #expect(doc.selection == change.selection)
            }
        }
    }
}
