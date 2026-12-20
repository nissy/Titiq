// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// One explicit call of a CoreRig: its script of replies, its count of steps
// and the first error of an event inside it. A nested call has its own.
@MainActor
final class RigRun {
    var pending: [Reply]
    var steps = 0
    var error: Error?
    var write: WritePlan?
    var script = DocumentClient.Script()
    var raises = false
    // How often the current write entered the field's edit call.
    var entries = 0
    // Whether a test's event ran inside this call.
    var interrupted = false
    // The schedule the executor just ran, to compare with the timer.
    var schedule: CorrectionSchedule?

    // An event for the nth answer of one kind of query in this call.
    private struct Armed {
        let query: DocumentClient.Query
        var count: Int
        let hook: CoreRig.Hook
    }
    private var armed: Armed?

    init(_ pending: [Reply]) { self.pending = pending }

    func arm(_ query: DocumentClient.Query, count: Int, _ hook: @escaping CoreRig.Hook) {
        armed = Armed(query: query, count: count, hook: hook)
    }

    // The event, if this answer is the one it waits for.
    func answered(_ query: DocumentClient.Query) -> CoreRig.Hook? {
        guard let current = armed, current.query == query else { return nil }
        guard current.count == 1 else {
            armed?.count -= 1
            return nil
        }
        armed = nil
        return current.hook
    }

    // An event armed for a query that never came is a test error.
    func takeUnanswered() -> CoreRig.Hook? {
        guard let current = armed else { return nil }
        armed = nil
        Issue.record("the \(current.query) query for an event never came")
        return current.hook
    }
}
