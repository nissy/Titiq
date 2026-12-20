// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A field protected from the start: the mark has no place but the one the
// application reports, and its text is never read. An operation stopped before
// its write leaves that place with the mark, for the next key to end it there
// (#401).
@MainActor
struct ProtectedInterruptionTests {
    enum Ending: CaseIterable { case hostCommit, enter }
    enum Interruption: CaseIterable { case none, click, sameField, otherField }

    private func typed(_ live: Bool) throws -> CoreRig {
        let document = FakeDocument()
        document.secure = true
        let rig = try CoreRig(document, live: live)
        try rig.press(.text("かり"))
        try #require(document.text == "前かり後" && document.mark == 1..<3)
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

    @Test(arguments: [false, true], Ending.allCases)
    func anInterruptedCommitKeepsTheTextShown(live: Bool, ending: Ending) throws {
        for interruption in Interruption.allCases {
            let rig = try typed(live)
            let document = rig.document
            try end(rig, ending, interruption)
            if interruption == .otherField { try rig.activate(FakeDocument("左右", selection: 1..<1)) }
            if !rig.core.active || interruption == .otherField { try rig.activate(document) }
            try rig.press(.text("う"), character: "u")
            #expect(document.text == "前かりう後" && document.markedText == "う", "\(interruption)")
            #expect(document.textReads == 0, "\(interruption)")
            // The word ends once, where it stands, and is not typed again.
            try rig.press(.enter)
            #expect(document.text == "前かりう後" && document.mark == nil, "\(interruption)")
        }
    }

    // The application reports the mark elsewhere, or hides it: Titiq neither
    // writes at the place seen before nor reads. The key is the
    // application's, as for any protected mark of no proven place (#285).
    @Test(arguments: [false, true], [ObservedRange.reportedMark(location: 2, length: 2), .unavailable])
    func aMarkReportedElsewhereIsNotWritten(live: Bool, report: ObservedRange) throws {
        let rig = try typed(live)
        let document = rig.document
        try end(rig, .hostCommit, .click)
        document.reportedMark = report
        rig.clearLog()
        #expect(try rig.press(.text("う"), character: "u") == .passThrough)
        #expect(rig.writes.isEmpty && document.textReads == 0)
    }
}
