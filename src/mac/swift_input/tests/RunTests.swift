// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What ends or prevents a run of the executor.
@MainActor
struct RunTests {
    // #317 e: a driver whose field went away without a deactivation keeps its
    // Core, but its due correction finds no client and runs nothing (#346 covers
    // the handover between drivers).
    @Test(arguments: [false, true])
    func dueCorrectionRunsNothingOnceTheFieldIsGone(released: Bool) throws {
        let rig = try CoreRig(live: true)
        try rig.key(.character, scriptedReply("にほん", callback: .init(
            action: .correction, generation: 10, reading: "にほん", delayMilliseconds: 10)))
        let due = try #require(rig.timer.reservation)
        rig.clock = due.due
        rig.clearLog()
        if released { rig.releaseClient() }
        try rig.fireTimer(released ? nil : scriptedReply("日本"))
        #expect(rig.log.contains(.correct) == !released, "\(rig.log)")
        #expect(rig.writes.isEmpty == released)
        #expect(rig.document.markedText == (released ? "にほん" : "日本"))
    }

    // The rig stops a run at its first error: the executor runs nothing after
    // it, the timer's run included (#316).
    private struct Stop: Error {}

    @Test func anErrorStopsTheRun() throws {
        let rig = try CoreRig(live: true)
        let text = rig.document.text
        rig.beforeSend = { _ in throw Stop() }
        #expect(throws: Stop.self) { try rig.key(.character, scriptedReply("あ")) }
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == text)
    }

    @Test func anErrorStopsTheTimersRun() throws {
        let rig = try CoreRig(live: true)
        try rig.key(.character, scriptedReply("にほん", callback: .init(action: .correction, generation: 10,
                                                                   reading: "にほん", delayMilliseconds: 10)))
        let reservation = try #require(rig.timer.reservation)
        rig.clock = reservation.due
        let writes = rig.writes.count
        let marked = rig.document.markedText
        rig.beforeSend = { _ in throw Stop() }
        #expect(throws: Stop.self) { try rig.fireTimer(scriptedReply("日本")) }
        #expect(rig.writes.count == writes)
        #expect(rig.document.markedText == marked)
    }
}
