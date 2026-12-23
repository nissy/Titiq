// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A field protected from the start: where its mark stands was never proven,
// and its text is not read. An operation stopped before its write must leave
// the text, for the next key to end the mark without naming a place (#401).
@MainActor
struct ProtectedInterruptionTests {
    enum Ending: CaseIterable { case hostCommit, enter }
    enum Interruption: CaseIterable { case none, click, sameField, otherField }
    // With no operation under way, right after the text was typed.
    enum Idle: CaseIterable { case click, sameField, otherField }
    // Where the application says the mark is: an application can give its
    // caret as the start of the mark, every time or as it was when typed.
    enum Report: CaseIterable { case mark, caret, oldCaret }

    private func typed(_ live: Bool, _ report: Report) throws -> CoreRig {
        let document = FakeDocument("前後続文", selection: 1..<1)
        document.secure = true
        if report != .mark {
            document.onMarkRead = { [unowned document] in
                document.reportedMark = document.mark.map {
                    .reportedMark(location: report == .caret ? document.selection.lowerBound : 3, length: $0.count)
                }
            }
        }
        let rig = try CoreRig(document, live: live)
        try rig.press(.text("かり"))
        try #require(document.text == "前かり後続文" && document.mark == 1..<3)
        rig.clearLog()
        return rig
    }

    private func end(_ rig: CoreRig, _ ending: Ending, _ interruption: Interruption) throws {
        switch interruption {
        case .none: break
        case .click: rig.beforeWrite = { try $0.notify(.click($0.owner)) }
        case .sameField, .otherField: rig.beforeWrite = { try $0.notify(.deactivate($0.owner)) }
        }
        switch ending {
        case .hostCommit: try rig.notify(.submit(rig.owner), reply: scriptedReply(commit: "かり"))
        case .enter: try rig.press(.enter)
        }
        rig.beforeWrite = nil
    }

    // Protected until the end, or no longer as the next key comes.
    @Test(arguments: [false, true], Ending.allCases)
    func anInterruptedCommitKeepsTheTextShown(live: Bool, ending: Ending) throws {
        for (report, interruption, stays) in Report.allCases.flatMap({ report in
            Interruption.allCases.flatMap { [(report, $0, true), (report, $0, false)] }
        }) {
            let rig = try typed(live, report)
            let document = rig.document
            let row = "\(report) \(interruption) \(stays)"
            try end(rig, ending, interruption)
            let reads = (document.textReads, document.selectedRangeReads)
            if interruption == .otherField { try rig.activate(FakeDocument("左右", selection: 1..<1)) }
            document.secure = stays
            if !rig.core.active || interruption == .otherField { try rig.activate(document) }
            try rig.press(.text("う"), character: "u")
            #expect(document.text == "前かりう後続文" && document.markedText == "う", "\(row)")
            // The word ends once, where it stands, and is not typed again.
            try rig.press(.enter)
            #expect(document.text == "前かりう後続文" && document.mark == nil, "\(row)")
            if stays { #expect(document.textReads == 0 && document.selectedRangeReads == reads.1, "\(row)") }
        }
    }

    @Test(arguments: [false, true], Report.allCases)
    func anInterruptionBetweenKeysKeepsTheTextShown(live: Bool, report: Report) throws {
        for (idle, stays) in Idle.allCases.flatMap({ [($0, true), ($0, false)] }) {
            let rig = try typed(live, report)
            let document = rig.document
            switch idle {
            case .click: try rig.notify(.click(rig.owner))
            case .sameField, .otherField: try rig.notify(.deactivate(rig.owner))
            }
            if idle == .otherField { try rig.activate(FakeDocument("左右", selection: 1..<1)) }
            document.secure = stays
            if idle != .click { try rig.activate(document) }
            try rig.press(.text("う"), character: "u")
            #expect(document.text == "前かりう後続文" && document.markedText == "う", "\(idle) \(stays)")
            try rig.press(.enter)
            #expect(document.text == "前かりう後続文" && document.mark == nil, "\(idle) \(stays)")
        }
    }

    // The converter lost the session: the same key ends the mark. The text
    // after it was written over where the caret was given as its place.
    @Test(arguments: [false, true], Report.allCases)
    func aLostSessionEndsTheMarkWhereItStands(live: Bool, report: Report) throws {
        let rig = try typed(live, report)
        let document = rig.document
        let lost = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
        #expect(try rig.key(.return, lost) == .consumed)
        #expect(document.text == "前かり後続文" && document.mark == nil)
        #expect(document.textReads == 0 && document.selectedRangeReads == 0)
        try rig.press(.text("う"), character: "u")
        #expect(document.text == "前かりう後続文" && document.markedText == "う")
    }

    // No write over an unrecognized mark. Once protection ends and the
    // selection is outside a visible mark, delegation is unsafe too (#284).
    @Test(arguments: [false, true], [ObservedRange.reportedMark(location: 1, length: 1), .unavailable])
    func aMarkNotRecognizedIsNotWritten(live: Bool, report: ObservedRange) throws {
        for (between, stays) in [(false, true), (false, false), (true, true), (true, false)] {
            let rig = try typed(live, .mark)
            let document = rig.document
            if between { try rig.notify(.click(rig.owner)) } else { try end(rig, .hostCommit, .click) }
            document.secure = stays
            document.reportedMark = report
            let (reads, selections) = (document.textReads, document.selectedRangeReads)
            rig.clearLog()
            let outside = !stays && report != .unavailable
            #expect(try rig.press(.text("う"), character: "u") == (outside ? .consumed : .passThrough))
            if outside { #expect(document.text == "前かり後続文" && document.mark == 1..<3) }
            #expect(rig.writes.isEmpty && document.textReads == reads, "\(between) \(stays)")
            if stays { #expect(document.selectedRangeReads == selections) }
        }
    }

    // Every key that replaces the mark or the selection by itself ends the
    // mark, and only Delete then goes on (#435); the others leave it, and
    // reach the application.
    @Test(arguments: [false, true], [KeyKind.space, .return, .delete, .arrow, .tab, .escape])
    func theNextKeyFollowsTheTextShown(live: Bool, key: KeyKind) throws {
        let leaves = ![.space, .return, .delete].contains(key)
        for (report, between, stays) in Report.allCases.flatMap({ report in
            [(report, false, true), (report, false, false), (report, true, true), (report, true, false)] }) {
            let rig = try typed(live, report)
            let document = rig.document
            let row = "\(report) \(between) \(stays)"
            if between { try rig.notify(.click(rig.owner)) } else { try end(rig, .hostCommit, .click) }
            document.secure = stays
            rig.clearLog()
            rig.converter.replyIfKeySent = scriptedReply(consumed: false)
            let answer = try rig.drive(.key(rig.owner, key), reply: nil, then: nil)
            #expect(answer == (leaves || key == .delete ? .passThrough : .consumed), "\(row)")
            #expect(document.text == "前かり後続文", "\(row)")
            #expect(document.mark == (leaves ? 1..<3 : nil), "\(row)")
            #expect(rig.writes.count == (leaves ? 0 : 1), "\(row)")
        }
    }

    // Protection has ended. Where the application gave the old caret, the
    // text next to the mark was read there and written over it.
    @Test(arguments: [false, true], Report.allCases)
    func movingTheCaretCopiesNoOtherText(live: Bool, report: Report) throws {
        let rig = try typed(live, report)
        let document = rig.document
        try end(rig, .hostCommit, .click)
        document.secure = false
        document.selection = 4..<4
        try rig.press(.text("う"), character: "u")
        #expect(document.text.contains("かり") && document.text.filter { $0 == "続" }.count == 1)
        #expect(document.text.filter { $0 != "う" } == "前かり後続文")
    }

    // Protection has ended, but the field gives no text, or no selection.
    @Test(arguments: [false, true], [false, true])
    func aFieldThatCannotBeReadKeepsTheTextShown(live: Bool, selects: Bool) throws {
        let rig = try typed(live, .mark)
        let document = rig.document
        try end(rig, .hostCommit, .click)
        document.secure = false
        document.readable = false
        if !selects { document.capabilities.remove(.selectedRange) }
        try rig.press(.text("う"), character: "u")
        #expect(document.text == "前かりう後続文" && document.markedText == "う")
    }

    // Typing that goes on once protection has ended proves no place.
    @Test(arguments: [false, true], Report.allCases)
    func typingOnAfterProtectionKeepsTheTextShown(live: Bool, report: Report) throws {
        let rig = try typed(live, report)
        let document = rig.document
        document.secure = false
        try rig.press(.text("う"), character: "u")
        try #require(document.text == "前かりう後続文" && document.mark == 1..<4)
        try rig.notify(.click(rig.owner))
        try rig.press(.text("え"), character: "e")
        #expect(document.text == "前かりうえ後続文" && document.markedText == "え")
    }

    // The application takes the write but keeps the mark: no later key is
    // held, and the text is not written again.
    @Test(arguments: [false, true], [false, true])
    func anEndThatFailsIsNotTriedAgain(live: Bool, stays: Bool) throws {
        let rig = try typed(live, .mark)
        let document = rig.document
        try end(rig, .hostCommit, .click)
        document.secure = stays
        rig.clearLog()
        rig.nextWriteApplies = false
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .consumed)
        #expect(rig.writes.count == 1 && document.mark == 1..<3)
        for _ in 0..<2 {
            #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .passThrough)
            #expect(rig.writes.count == 1)
        }
        try rig.activate(FakeDocument("左右", selection: 1..<1))
        try rig.activate(document)
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .passThrough)
        #expect(rig.writes.count == 1)
    }

    // A click as the mark is being ended: that write already used the try.
    @Test(arguments: [false, true])
    func anEndInterruptedInItsCallIsNotTriedAgain(live: Bool) throws {
        let rig = try typed(live, .mark)
        let document = rig.document
        try end(rig, .hostCommit, .click)
        rig.clearLog()
        rig.duringWrite = { try $0.notify(.click($0.owner)) }
        rig.nextWriteApplies = false
        _ = try rig.drive(.key(rig.owner, .character), reply: nil, then: nil)
        try #require(rig.writes.count == 1 && document.mark == 1..<3)
        #expect(try rig.drive(.key(rig.owner, .character), reply: nil, then: nil) == .passThrough)
        #expect(rig.writes.count == 1)
    }

    // Known limitation (decided 2026-12-20): an application that ended the
    // mark but still reports it gets the text twice. Only the selection goes,
    // as the key itself would replace it. One that reports no mark does not.
    @Test(arguments: [false, true], [false, true])
    func aMarkTheApplicationEndedIsWrittenOnlyIfReported(live: Bool, reported: Bool) throws {
        let rig = try typed(live, .mark)
        let document = rig.document
        try rig.deactivate()
        document.mark = nil
        document.selection = 4..<5
        document.reportedMark = reported ? .reportedMark(location: 1, length: 2) : nil
        rig.afterWrite = { _ in document.reportedMark = nil }
        try rig.activate(document)
        try rig.press(.text("う"), character: "u")
        #expect(document.text == (reported ? "前かり後かりう文" : "前かり後う文"))
    }

    // Protection ended, typing went on and then the session was lost: the
    // text at the reported place is not read either.
    @Test(arguments: [false, true], Report.allCases)
    func aSessionLostAfterProtectionCopiesNoOtherText(live: Bool, report: Report) throws {
        let rig = try typed(live, report)
        let document = rig.document
        document.secure = false
        try rig.press(.text("う"), character: "u")
        let reads = document.textReads
        let lost = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
        #expect(try rig.key(.return, lost) == .consumed)
        #expect(document.text == "前かりう後続文" && document.mark == nil)
        #expect(document.textReads == reads)
    }

    // The first report of the recovery is hidden, or none, and the next one
    // names the caret: nothing is read there.
    @Test(arguments: [false, true], [ObservedRange.unavailable, .absent])
    func aReportThatAppearsLateIsNotRead(live: Bool, first: ObservedRange) throws {
        let rig = try typed(live, .oldCaret)
        let document = rig.document
        document.secure = false
        try rig.press(.text("う"), character: "u")
        let reads = document.textReads
        rig.duringSend = { [unowned document] _ in
            var asked = 0
            document.onMarkRead = { [unowned document] in
                asked += 1
                document.reportedMark = document.mark == nil ? nil
                    : asked == 1 ? first : .reportedMark(location: 3, length: 3)
            }
        }
        let lost = scriptedReply(consumed: nil, sent: false, error: .restoreFailed)
        _ = try rig.key(.return, lost)
        #expect(document.text == "前かりう後続文" && document.textReads == reads)
    }

    // The application ended the mark itself as the session was lost.
    @Test(arguments: [false, true], [false, true])
    func aMarkEndedAsTheSessionIsLostIsNotWrittenAgain(live: Bool, stays: Bool) throws {
        let rig = try typed(live, .mark)
        let document = rig.document
        document.secure = stays
        rig.duringSend = { _ in document.mark = nil }
        _ = try rig.key(.return, scriptedReply(consumed: nil, sent: false, error: .restoreFailed))
        #expect(document.text == "前かり後続文" && document.mark == nil)
    }

    // Protection was met only as the first text was being written, or only
    // after a field that gives no selection got its mark.
    @Test(arguments: [false, true], [false, true])
    func protectionMetOnceIsEnough(live: Bool, ends: Bool) throws {
        let document = FakeDocument("前後続文", selection: 1..<1)
        document.secure = ends
        if !ends { document.capabilities.remove(.selectedRange) }
        let rig = try CoreRig(document, live: live)
        if ends { rig.beforeWrite = { $0.document.secure = false } }
        try rig.press(.text("かり"))
        rig.beforeWrite = nil
        try #require(document.text == "前かり後続文" && document.mark == 1..<3)
        if !ends { document.secure = true }
        try end(rig, .enter, .click)
        try rig.press(.text("う"), character: "u")
        #expect(document.text == "前かりう後続文" && document.markedText == "う")
    }
}

extension ProtectedInterruptionTests {
    // After navigation under protection, the first report places the mark
    // away from the new caret. Losing that report cannot authorize typing.
    @Test(arguments: [false, true], [false, true])
    func navigationBeforeProtectionEndsKeepsTheSeparateMark(live: Bool, hides: Bool) throws {
        let rig = try typed(live, .mark)
        let doc = rig.document
        try end(rig, .hostCommit, .click)
        let arrow = try rig.drive(.key(rig.owner, .arrow), reply: nil, then: nil)
        try #require(arrow == .passThrough && doc.mark == 1..<3)
        #expect(doc.selectedRangeReads == 0 && doc.protectedReads == 0)
        doc.secure = false
        doc.selection = 4..<4
        rig.clearLog()
        var queries = 0
        defer { doc.onMarkRead = nil }
        doc.onMarkRead = { [unowned doc] in
            queries += 1
            if hides && queries > 1 { doc.reportedMark = .unavailable }
        }
        let answer = try rig.key(.character, character: "u")
        #expect(queries >= 2)
        #expect(answer == .consumed && !rig.log.contains(.delegate))
        #expect(rig.writes.isEmpty && !rig.log.contains(.key))
        #expect(doc.text == "前かり後続文" && doc.mark == 1..<3 && doc.selection == 4..<4)
        #expect(doc.textReads == 0)
    }
}
