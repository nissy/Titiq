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
    @Test(arguments: [false, true], [false, true])
    func rejectedKeyCannotReplaceTheHeldWord(live: Bool, disconnected: Bool) throws {
        for key in [KeyKind.character, .return, .space, .delete, .backslash, .shiftCharacter] {
            let rig = try converted(.typing, in: .evernote, live: live)
            let doc = rig.document
            try split(rig, .typing, commits: 0)
            try #require(doc.markedText == "今日はい")
            rig.clearLog()
            let reply = disconnected ? scriptedReply(consumed: nil, sent: false, error: nil)
                : scriptedReply(consumed: false)
            let answer = try rig.key(key, reply, character: "u")
            #expect(answer == .consumed)
            #expect(doc.text == "前今日はい後")
            #expect(doc.markedText == "今日はい")
            #expect(!rig.log.contains(.delegate))
            #expect(!rig.log.contains(.reset))
            try rig.key(.character, scriptedReply("いあ", live: live), character: "a")
            #expect(doc.text == "前今日はいあ後")
            #expect(doc.markedText == "今日はいあ")
            #expect(doc.textReads == 0)
        }
    }

    private func check(_ operation: Operation, in field: Field, live: Bool) throws {
        let rig = try converted(operation, in: field, live: live)
        let doc = rig.document
        let original = try #require(rig.core.phase.mark?.version.edit)
        #expect(rig.core.phase.mark?.styling.unspecifiedSelection == live)
        // Only the ordinary field can verify the position of the second
        // clause after committing the first (#211, #214, #348).
        let held = field == .evernote || (field != .ordinary && operation == .clause) ? "今日は" : ""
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

    @Test(arguments: [false, true])
    func newEditKeepsThePreviousSpellingOnEscape(live: Bool) throws {
        let rig = try converted(.clause, in: .evernote, live: live)
        try split(rig, .clause, commits: 0)
        let edit = rig.core.phase.mark?.version.edit
        let next = scriptedReply("あ", commit: "いい天気", live: live, replayKeyAfterCommit: true)
        #expect(try rig.key(.character, next) == .consumed)
        #expect(rig.core.phase.mark?.version.edit != edit)
        #expect(rig.document.markedText == "今日はいい天気あ")
        #expect(!rig.log.contains(.commit))
        #expect(try rig.key(.escape, scriptedReply("", live: live)) == .consumed)
        #expect(rig.document.text == "前今日はいい天気後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.document.textReads == 0)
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
            // Keep targeting the trailing 後 even when the clause stays marked.
            case .evernoteMoved: doc.selection = doc.length..<doc.length
            case .evernoteSelected: doc.selection = (doc.length - 1)..<doc.length
            case .evernoteUnavailable: doc.reportedSelection = .unavailable
            case .evernoteMarkAtEnd: doc.reportedMark = nil
            case .officeStillMarked: break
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
            let held = change.field == .evernote || (operation == .clause && change.field != .ordinary)
            let shown = held ? "今日は" + operation.suffix : operation.converted
            var after: (selections: Int, reads: Int)?
            rig.afterWrite = { _ in
                if change.field == .evernote {
                    // The first write itself must preserve both clauses (#348).
                    #expect(doc.text == "前" + shown + "後")
                    #expect(doc.mark == 1..<(1 + shown.utf16.count))
                }
                change.happen(in: doc)
                after = (doc.selectedRangeReads, doc.textReads)
            }
            try split(rig, operation, commits: held ? 0 : 1)
            let observed = try #require(after)
            #expect(rig.log.filter { $0 == .mark }.count == (held ? 1 : 0))
            #expect(doc.textReads == observed.reads)
            if change.field == .evernote {
                #expect(doc.textReads == 0)
                switch change {
                case .evernoteMoved: #expect(doc.selection == doc.length..<doc.length)
                case .evernoteSelected: #expect(doc.selection == (doc.length - 1)..<doc.length)
                default: break
                }
            } else {
                #expect(doc.selectedRangeReads == observed.selections)
            }
            if held || change == .officeStillMarked {
                #expect(doc.text == "前" + shown + "後")
                #expect(doc.markedText == shown)
            } else {
                // Protection changes after the first write (#257).
                #expect(doc.text == "前今日は後")
                #expect(doc.mark == nil)
                if change != .evernoteMoved && change != .evernoteSelected {
                    #expect(doc.selection == 4..<4)
                }
            }
        }
    }
}

// A typed character has a single answer containing both the old word and
// a new mark. A later key belongs after both parts, never between them.
extension CombinedCommitTests {
    private func appendI(_ rig: CoreRig, live: Bool) throws {
        let reply = scriptedReply("い", commit: "かり", live: live, replayKeyAfterCommit: true)
        let answer = try rig.key(.character, reply, character: "i")
        #expect(answer == .consumed)
    }

    @Test(arguments: [false, true], [false, true])
    func typingBeforeThePrefixKeepsBothCharacters(live: Bool, nested: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        var inner: Disposition?
        let typeU: CoreRig.Hook = { driver in
            if nested {
                try #require(driver.document.markedText == "かり" && driver.writes.isEmpty)
                try #require(driver.session.reading == "い")
            }
            inner = try driver.press(.text("う"), character: "u")
        }
        if nested { rig.beforeWrite = typeU }
        try appendI(rig, live: live)
        if !nested { try typeU(rig) }
        #expect(inner == .consumed && !rig.log.contains(.delegate))
        #expect(rig.document.text == "前かりいう後" && rig.document.markedText == "いう")
        #expect(rig.log.filter { $0 == .commit }.count == 1 && rig.log.filter { $0 == .key }.count == 2)
        try rig.press(.text("え"), character: "e")
        try rig.press(.enter)
        #expect(rig.document.text == "前かりいうえ後" && rig.document.mark == nil)
        #expect(rig.session.commits == 2 && rig.session.reading.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func aChangedTargetAfterThePrefixCannotReceiveQueuedTyping(live: Bool, protects: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("かり"))
        rig.clearLog()
        var changed = false
        rig.beforeWrite = { driver in
            let inner = try driver.press(.text("う"), character: "u")
            #expect(inner == .consumed)
        }
        rig.afterWrite = { driver in
            try #require(driver.document.text == "前かり後" && driver.document.mark == nil)
            changed = true
            if protects { driver.document.secure = true } else { driver.document.selection = 4..<4 }
        }
        try appendI(rig, live: live)
        try #require(changed)
        #expect(rig.document.text == "前かり後" && rig.document.mark == nil)
        #expect(rig.document.protectedReads == 0 && !rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }
}

// Both characters arrive in the very same callback, before any field
// mutation. Compare them with the same keys after the preceding edit.
extension CombinedCommitTests {
    enum PrecedingEdit: CaseIterable { case split, tool }

    @Test(arguments: [false, true], PrecedingEdit.allCases)
    func twoKeysBeforeOneWriteKeepTheirOrder(live: Bool, edit: PrecedingEdit) throws {
        for nested in [false, true] {
            let rig = try CoreRig(live: live)
            try rig.press(.text("かり"))
            rig.clearLog()
            var answers: [Disposition] = []
            let pair: CoreRig.Hook = { driver in
                if nested { try #require(driver.document.markedText == "かり" && driver.writes.isEmpty) }
                answers.append(try driver.press(.text("う"), character: "u"))
                if nested { #expect(driver.document.markedText == "かり" && driver.writes.isEmpty) }
                answers.append(try driver.press(.text("え"), character: "e"))
            }
            if nested { rig.beforeWrite = pair }
            switch edit {
            case .split: try appendI(rig, live: live)
            case .tool: try rig.notify(.toolResult(rig.owner, scriptedReply(commit: "日本", consumed: nil)))
            }
            if !nested { try pair(rig) }
            #expect(answers == [.consumed, .consumed])
            #expect(!rig.log.contains(.delegate) && !rig.log.contains(.finish(.passThrough)))
            #expect(rig.log.filter { $0 == .key }.count == (edit == .split ? 3 : 2))
            #expect(rig.log.filter { $0 == .commit }.count == 1)
            let prefix = edit == .split ? "前かり" : "前日本"
            let mark = edit == .split ? "いうえ" : "うえ"
            #expect(rig.document.text == prefix + mark + "後" && rig.document.markedText == mark)
            #expect(rig.session.reading == mark)
            let next = try rig.press(.text("お"), character: "o")
            #expect(next == .consumed && rig.document.markedText == mark + "お")
            let enter = try rig.press(.enter)
            #expect(enter == .consumed && rig.document.text == prefix + mark + "お後")
            #expect(rig.document.mark == nil && rig.session.reading.isEmpty)
            #expect(rig.log.filter { $0 == .commit }.count == 2)
        }
    }
}

extension CombinedCommitTests {
    enum PrefixChange: CaseIterable { case hidden, unreadable, raised, clicked }

    @Test(arguments: [false, true], PrefixChange.allCases)
    func theRestNeedsPermissionAfterThePrefix(live: Bool, change: PrefixChange) throws {
        // Only these paths insert a separate prefix and enter the callback (#348).
        for (field, operation) in [(Field.ordinary, Operation.typing), (.ordinary, .clause),
                                    (.office, .typing), (.secure, .typing)] {
            if change == .unreadable && field != .ordinary { continue }
            let rig = try converted(operation, in: field, live: live)
            let doc = rig.document
            rig.afterWrite = { driver in
                try #require(doc.text == "前今日は後" && doc.mark == nil)
                switch change {
                case .hidden: doc.reportedMark = .unavailable
                case .unreadable: doc.readable = false
                case .raised: driver.markQueryRaises = { true }
                case .clicked:
                    doc.selection = 5..<5
                    try driver.notify(.click(driver.owner))
                }
            }
            try split(rig, operation)
            if change == .hidden {
                doc.reportedMark = nil
                let word = "前今日は" + operation.suffix + "後"
                #expect(doc.text == word && doc.markedText == operation.suffix)
                #expect(try rig.press(.enter) == .consumed)
                #expect(doc.text == word && doc.mark == nil)
            } else {
                #expect(doc.text == "前今日は後" && doc.mark == nil)
                #expect(!rig.log.contains(.mark))
                #expect(doc.selection == (change == .clicked ? 5..<5 : 4..<4))
                if field == .office && change == .clicked {
                    #expect(try rig.press(.enter) == .passThrough)
                    #expect(doc.text == "前今日は後\n" && doc.mark == nil)
                }
            }
            if field != .ordinary { #expect(doc.selectedRangeReads == 0 && doc.textReads == 0) }
        }
    }
    @Test(arguments: [false, true])
    func movingTheMarkDuringTheLengthReadRevokesTheSplit(live: Bool) throws {
        let doc = FakeDocument("前後続文")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("この箸", live: live))
        rig.clearLog()
        rig.duringSend = { [unowned doc] _ in
            doc.onLengthRead = { [unowned doc] in
                doc.onLengthRead = nil; doc.mark = 3..<6
            }
        }
        #expect(try rig.key(.character, scriptedReply("箸", commit: "この", live: live)) == .consumed)
        #expect(doc.text == "前この箸後続文" && doc.mark == 3..<6 && doc.selection == 4..<4)
        #expect(rig.writes.isEmpty && rig.log.filter { $0 == .reset }.count == 1)
    }
}
