// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A click while Titiq writes, after the converter's reply and before the
// write is answered (EditStage.replacement, #360).
@MainActor
struct ClickDuringWriteTests {
    private func typed(_ live: Bool) throws -> CoreRig {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かり", live: live))
        rig.clearLog()
        return rig
    }

    // The converter already holds the reply that the field will not show: its
    // session goes once, and the mark still shown waits to be proven again.
    @Test(arguments: [false, true])
    func aClickBeforeTheMarkIsWrittenKeepsTheShownMark(live: Bool) throws {
        let rig = try typed(live)
        rig.beforeWrite = { try $0.notify(.click($0.owner)) }
        try rig.key(.character, scriptedReply("かりん", live: live))
        #expect(rig.document.text == "前かり後" && rig.document.mark == 1..<3)
        #expect(rig.writes.isEmpty && rig.log.filter { $0 == .reset }.count == 1)
        guard case .recovering(let mark) = rig.core.phase else {
            Issue.record("the shown mark was not kept: \(rig.core.phase)")
            return
        }
        #expect(mark.text == "かり" && mark.anchored)
    }

    // The rest of a split, clicked while it is written: it is in the field,
    // and stays a mark to be proven again.
    @Test(arguments: [false, true])
    func aClickWhileTheRestIsWrittenKeepsItsMark(live: Bool) throws {
        let rig = try typed(live)
        rig.afterWrite = { driver in
            driver.afterWrite = { try $0.notify(.click($0.owner)) }
        }
        try rig.key(.character, scriptedReply("天気", commit: "今日は", live: live))
        #expect(rig.document.text == "前今日は天気後" && rig.document.mark == 4..<6)
        #expect(rig.log.filter { $0 == .commit }.count == 1 && rig.log.filter { $0 == .mark }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        guard case .recovering(let mark) = rig.core.phase else {
            Issue.record("the rest was not kept: \(rig.core.phase)")
            return
        }
        #expect(mark.text == "天気" && mark.anchored)
    }
}
