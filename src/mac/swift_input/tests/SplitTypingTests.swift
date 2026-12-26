// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

extension SplitFixture {
    func splitDuringNativeInput(_ rig: CoreRig, live: Bool) throws {
        let reply = scriptedReply("箸", commit: "この",
                                  candidates: samplePage(.conversion, ["箸"], focus: 0), live: live)
        let result = try rig.key(.character, reply)
        #expect(result == .consumed)
        #expect(rig.session.commits == 1)
    }
}

extension SplitReentryTests {
    @Test(arguments: [false, true], [false, true])
    func nativeInputRechecksDestinationAfterEndingTheMark(live: Bool, protected: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        var reads: (selection: Int, text: Int)?
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.markedText == "箸")
                doc.selection = 4..<5
                nested.afterWrite = { _ in
                    try #require(doc.text == "前この箸後" && doc.mark == nil)
                    reads = (doc.selectedRangeReads, doc.textReads)
                    if protected {
                        doc.secure = true
                    } else {
                        doc.selection = 0..<1
                    }
                }
                let answer = try nested.key(.character, character: "x")
                #expect(answer == .consumed)
            }
        }
        try splitDuringNativeInput(rig, live: live)
        let before = try #require(reads)
        #expect(doc.text == "前この箸後")
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.delegate))
        if protected {
            #expect(doc.selectedRangeReads == before.selection)
            #expect(doc.textReads == before.text)
        } else {
            #expect(doc.selection == 0..<1)
        }
    }
}

extension SplitReentryTests {
    enum LastQueryChange: CaseIterable { case none, moved, replaced, changedMark }

    @Test(arguments: [false, true], LastQueryChange.allCases)
    func nativeInputChecksSelectionAfterTheLastMarkQuery(live: Bool, change: LastQueryChange) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        doc.ignoresReplacement = true
        var queried = false
        defer {
            doc.onTextRead = nil
            doc.onMarkRead = nil
        }
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.markedText == "箸")
                doc.selection = 4..<5
                if change != .changedMark {
                    nested.afterWrite = { _ in
                        try #require(doc.text == "前この箸後" && doc.mark == nil)
                        // This field keeps the selection and ignores replacementRange.
                        doc.selection = 4..<5
                    }
                }
                let answer = try nested.key(.character, character: "x")
                #expect(answer == .consumed)
                doc.onTextRead = { [unowned doc = doc] in
                    let preserving = change == .changedMark
                    guard (doc.mark != nil) == preserving, let span = doc.readSpans.last,
                          span.location == (preserving ? 3 : 4), span.length == 1 else { return }
                    doc.onTextRead = nil
                    doc.onMarkRead = { [unowned doc = doc] in
                        doc.onMarkRead = nil
                        queried = true
                        switch change {
                        case .none: break
                        case .moved: doc.selection = 0..<1
                        case .replaced, .changedMark:
                            let mark = doc.mark
                            do { try doc.replace("別") } catch { Issue.record(error) }
                            doc.mark = mark
                            doc.selection = 4..<5
                        }
                    }
                }
            }
        }
        try splitDuringNativeInput(rig, live: live)
        #expect(queried)
        checkDocument(doc, after: change)
        #expect(!rig.log.contains(.delegate))
    }

    private func checkDocument(_ doc: FakeDocument, after change: LastQueryChange) {
        switch change {
        case .none:
            #expect(doc.text == "前この箸x" && doc.selection == 5..<5)
        case .moved:
            #expect(doc.text == "前この箸後" && doc.selection == 0..<1)
        case .replaced:
            #expect(doc.text == "前この箸別")
            #expect(doc.selection == 4..<5)
        case .changedMark:
            #expect(doc.text == "前この別後")
            #expect(doc.selection == 4..<5)
        }
        #expect(doc.mark == (change == .changedMark ? 3..<4 : nil))
    }

    @Test(arguments: [false, true], [false, true])
    func anotherKeyCannotReplaceTheMarkBeingPreserved(live: Bool, during: Bool) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        var interrupted = false
        let second: CoreRig.Hook = { driver in
            try #require(doc.markedText == "箸" && doc.selection == 4..<5)
            interrupted = true
            let answer = try driver.key(.character, character: "y")
            #expect(answer == .consumed)
            #expect(doc.text == "前この箸後")
            #expect(doc.markedText == "箸")
        }
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.markedText == "箸")
                doc.selection = 4..<5
                if during { nested.duringWrite = second } else { nested.beforeWrite = second }
                let answer = try nested.key(.character, character: "x")
                #expect(answer == .consumed)
            }
        }
        try splitDuringNativeInput(rig, live: live)
        #expect(interrupted)
        #expect(doc.text == "前この箸x")
        #expect(doc.mark == nil)
        #expect(doc.selection == 5..<5)
        #expect(!rig.log.contains(.delegate))
        #expect(rig.log.filter { $0 == .key }.count == 1)
    }
}

extension InitialCharacterTests {
    // Inject a split reply before the first mark appears. The next key
    // uses the session's actual remaining reading, not a scripted reply.
    enum SplitTarget: CaseIterable { case same, moved, protected }

    @Test(arguments: [false, true], SplitTarget.allCases)
    func splitReplyRequiresTheOriginalCaret(live: Bool, target: SplitTarget) throws {
        let rig = try CoreRig(live: live)
        let doc = rig.document
        var sent = false
        rig.beforeWrite = { driver in
            driver.duringSend = { _ in
                sent = true
                switch target {
                case .same: break
                case .moved: doc.selection = 2..<2
                case .protected: doc.secure = true
                }
            }
            let reply = scriptedReply("い", commit: "か", live: live)
            let answer = try driver.key(.character, reply, character: "i")
            #expect(answer == .consumed)
        }
        let outer = try rig.press(.text("か"), character: "k")
        try #require(sent && outer == .consumed)
        if target == .same {
            #expect(doc.text == "前かい後" && doc.mark == 1..<3 && rig.writes.count == 1)
            #expect(rig.core.phase.mark?.heldText == "か" && rig.session.reading == "い")
        } else {
            #expect(doc.text == "前後" && doc.mark == nil && rig.writes.isEmpty)
            #expect(doc.protectedReads == 0 && !rig.core.hasRemainder)
            doc.secure = false
        }
        try rig.press(.text("う"), character: "u")
        let text = target == .same ? "前かいう後" : (target == .moved ? "前後う" : "前う後")
        #expect(doc.text == text && doc.markedText == (target == .same ? "かいう" : "う"))
        if target == .same {
            #expect(rig.core.phase.mark?.heldText == "か" && rig.session.reading == "いう")
        }
        rig.clearLog()
        try rig.press(.enter)
        #expect(doc.text == text && doc.mark == nil && rig.session.reading.isEmpty)
        #expect(rig.writes.count == 1 && rig.log.contains(.commit))
    }
}

extension SplitReentryTests {
    enum EndReport: CaseIterable, Sendable { case present, unknown, ended }

    // Option gives a character that is not typed as text here. It goes to the
    // application only where the mark is known to have ended
    // (OptionCharacterDuringRemainderRequiresAnEndedMarkToDelegate).
    @Test(arguments: [false, true], EndReport.allCases)
    func anOptionCharacterNeedsAnEndedMark(live: Bool, report: EndReport) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        var inner: Disposition?
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.markedText == "箸")
                doc.selection = 4..<5
                switch report {
                case .present: break
                case .unknown: doc.reportedMark = .unavailable
                case .ended: doc.mark = nil
                }
                inner = try nested.drive(.key(nested.owner, .character), reply: nil, then: nil)
                if inner == .passThrough { try doc.replace("å") }
            }
        }
        try splitDuringNativeInput(rig, live: live)
        #expect(inner == (report == .ended ? .passThrough : .consumed))
        #expect(doc.text == (report == .ended ? "前この箸å" : "前この箸後"))
        #expect(doc.mark == (report == .ended ? nil : 3..<4))
        #expect(doc.selection == (report == .ended ? 5..<5 : 4..<5))
    }

    enum Following: CaseIterable, Sendable { case clause, selectedText, caret }

    // The key ends the rest first. What it was to replace changed meanwhile
    // (NativeKeyDuringRemainderCannotReplaceChangedTextOrFollowACaret).
    @Test(arguments: [false, true], Following.allCases)
    func aKeyDuringTheRestLeavesWhatChangedAlone(live: Bool, change: Following) throws {
        let rig = try start(live, replyLive: live)
        let doc = rig.document
        func rewrite(_ text: String, _ mark: Range<Int>?) throws {
            doc.mark = nil
            try doc.replace(text, at: 0..<doc.length)
            (doc.mark, doc.selection) = (mark, 4..<5)
        }
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                doc.selection = 4..<5
                #expect(try nested.key(.character, character: "a") == .consumed)
                if change == .clause { return try rewrite("前この別後", 3..<4) }
                nested.afterWrite = { _ in
                    try #require(doc.text == "前この箸後" && doc.mark == nil)
                    if change == .selectedText {
                        try rewrite("前この箸新", nil)
                    } else {
                        doc.selection = 0..<0
                    }
                }
            }
        }
        try splitDuringNativeInput(rig, live: live)
        #expect(rig.log.filter { $0 == .commit }.count == (change == .clause ? 1 : 2))
        switch change {
        case .clause: #expect(doc.text == "前この別後" && doc.mark == 3..<4 && doc.selection == 4..<5)
        case .selectedText: #expect(doc.text == "前この箸新" && doc.mark == nil && doc.selection == 4..<5)
        case .caret: #expect(doc.text == "前この箸後" && doc.mark == nil && doc.selection == 0..<0)
        }
        #expect(!rig.log.contains(.delegate))
    }
}

extension SplitReentryTests {
    enum Replacement: CaseIterable { case honors, ignores, unsupported }

    @Test(arguments: [false, true], Replacement.allCases)
    func typingAndUndoAfterASplitRespectTheFieldsReplacementSupport(live: Bool, host: Replacement) throws {
        let doc = FakeDocument()
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("この箸", live: live))
        rig.clearLog()
        rig.afterWrite = { driver in
            driver.afterWrite = { nested in
                try #require(doc.text == "前この箸後" && doc.mark == 3..<4)
                doc.selection = 4..<5
                if host == .unsupported { doc.capabilities.remove(.explicitReplacement) }
                doc.ignoresReplacement = host != .honors
                #expect(try nested.key(.character, character: "a") == .consumed)
                try #require(doc.text == "前この箸後" && doc.mark == 3..<4 && doc.selection == 4..<5)
                if host != .unsupported {
                    nested.afterWrite = { _ in
                        try #require(doc.text == "前この箸後" && doc.mark == nil && doc.selection == 4..<4)
                        if host == .honors { doc.selection = 4..<5 }
                    }
                }
            }
        }
        try splitDuringNativeInput(rig, live: live)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == (host == .unsupported ? 1 : 3))
        if host == .unsupported {
            try #require(doc.text == "前この箸後" && doc.mark == 3..<4 && doc.selection == 4..<5)
            rig.clearLog()
            // #435 ends the hold on the next key. It may never type
            // over the unconfirmed suffix or lose the following text.
            #expect(try rig.press(.text("あ"), character: "a") == .consumed)
            #expect(doc.text == "前この箸あ後")
            #expect(doc.mark == 4..<5 && doc.selection == 5..<5)
            #expect(rig.log.filter { $0 == .key }.count == 1)
            return
        }
        let tail = host == .ignores ? "後" : ""
        try #require(doc.text == "前この箸a" + tail && doc.mark == nil && doc.selection == 5..<5)
        try rig.press(.text("い"), character: "i")
        let expected = "前この箸aい" + tail
        #expect(doc.text == expected && doc.mark == 5..<6 && doc.selection == 6..<6)
        try rig.press(.enter)
        #expect(doc.text == expected && doc.mark == nil && doc.selection == 6..<6)
        try rig.undoLastCommit()
        #expect(doc.text == expected && doc.mark == (host == .honors ? 5..<6 : nil))
        #expect(doc.selection == 6..<6 && rig.session.undos == (host == .honors ? 1 : 0))
    }
}
