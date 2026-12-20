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
    // caret as the start of the mark, every time.
    enum Report: CaseIterable { case mark, caret }

    private func typed(_ live: Bool, _ report: Report) throws -> CoreRig {
        let document = FakeDocument("前後続文", selection: 1..<1)
        document.secure = true
        if report == .caret {
            document.onMarkRead = { [unowned document] in
                document.reportedMark = document.mark.map {
                    .reportedMark(location: document.selection.lowerBound, length: $0.count)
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

    // A mark that is hidden, or of another length, is not the one Titiq
    // made: it writes nothing, and the key is the application's (#285).
    @Test(arguments: [false, true], [ObservedRange.reportedMark(location: 1, length: 1), .unavailable])
    func aMarkNotRecognizedIsNotWritten(live: Bool, report: ObservedRange) throws {
        let rig = try typed(live, .mark)
        let document = rig.document
        try end(rig, .hostCommit, .click)
        document.reportedMark = report
        rig.clearLog()
        #expect(try rig.press(.text("う"), character: "u") == .passThrough)
        #expect(rig.writes.isEmpty && document.textReads == 0 && document.selectedRangeReads == 0)
    }
}
