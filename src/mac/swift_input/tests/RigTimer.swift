// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The correction timer a CoreRig holds for the executor, until a test fires
// it (CoreRig.fireTimer) or the executor stops it.
struct RigTimer {
    // The correction the held timer will deliver, if one is held.
    private(set) var reservation: (notice: DueNotice, due: UInt64)?
    private(set) var fire: (() -> Void)?
    // What the executor is about to start a timer for.
    private var announced: CorrectionSchedule?

    mutating func schedule(_ schedule: CorrectionSchedule) { announced = schedule }

    mutating func start(_ fire: @escaping () -> Void) {
        self.fire = fire
        if case .reserve(let notice, let due)? = announced { reservation = (notice, due) }
        announced = nil
    }

    mutating func stop() {
        fire = nil
        reservation = nil
    }

    // A cancelled reservation leaves no timer; a new one holds the timer.
    func check(_ schedule: CorrectionSchedule) {
        switch schedule {
        case .cancel: #expect(fire == nil, "a cancelled timer is still held")
        case .reserve(let notice, _): #expect(fire != nil && reservation?.notice == notice, "not the reserved timer")
        }
    }
}
