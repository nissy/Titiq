// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// Shorthands for the answers tests deliver (#362).
extension Event.Kind {
    static func host(_ token: Token, _ answer: HostAnswer) -> Event.Kind { .completed(token, .host(answer)) }

    static func wrote(_ plan: WritePlan, _ outcome: WriteOutcome) -> Event.Kind {
        .completed(plan.token, .wrote(plan.ordinal, outcome))
    }
}
