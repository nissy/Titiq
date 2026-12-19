// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// Shorthands for the answers tests deliver (#362).
extension Event.Kind {
    static func host(_ token: Token, _ answer: HostAnswer) -> Event.Kind { .completed(token, .host(answer)) }

    static func wrote(_ plan: WritePlan, _ outcome: WriteOutcome) -> Event.Kind {
        .completed(plan.token, .wrote(plan.ordinal, outcome))
    }

    // The events tests deliver, by who sends them (#362).
    static func activate(_ owner: Owner, live: Set<FieldID>) -> Event.Kind { .focus(owner, .activate(live: live)) }
    static func deactivate(_ owner: Owner) -> Event.Kind { .focus(owner, .deactivate) }
    static func key(_ owner: Owner, _ kind: KeyKind) -> Event.Kind { .input(owner, .key(kind)) }
    static func modifier(_ owner: Owner, _ kind: KeyKind) -> Event.Kind { .input(owner, .modifier(kind)) }
    static func mode(_ owner: Owner, _ mode: InputMode) -> Event.Kind { .input(owner, .mode(mode)) }
    static func submit(_ owner: Owner) -> Event.Kind { .input(owner, .submit) }
    static func reedit(_ owner: Owner) -> Event.Kind { .input(owner, .reedit) }
    static func click(_ owner: Owner) -> Event.Kind { .input(owner, .click) }
    static func cursor(_ owner: Owner) -> Event.Kind { .input(owner, .cursor) }
    static func registerWord(_ owner: Owner) -> Event.Kind { .input(owner, .registerWord) }
    static func toolResult(_ owner: Owner, _ reply: Reply) -> Event.Kind { .input(owner, .toolResult(reply)) }
    static func candidate(_ token: Token, _ action: CandidateAction) -> Event.Kind {
        .addressed(token, .candidate(action))
    }
    static func correctionDue(_ token: Token, _ id: ReservationID) -> Event.Kind {
        .addressed(token, .correctionDue(id))
    }
}
