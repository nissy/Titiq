// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// The values an operation's evidence holds, for comparing it before and
// after: the evidence is a class, so its own description shows none.
@MainActor
func evidenceValues(_ evidence: EditEvidence) -> String {
    Mirror(reflecting: evidence).children.map { "\($0.label ?? "?")=\($0.value)" }.joined(separator: " ")
}

// What an operation learns about the field lives as long as the operation
// (EditState.renewEvidence, #257, #360): a new one starts with none of it,
// one retired takes it away even when no other starts, and a reference kept
// from an earlier one reaches nothing current.
@MainActor
struct EvidenceTests {
    @Test func evidenceKeptFromAnEarlierOperationReachesNothingCurrent() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("に"))
        let held = rig.core.facts
        try rig.key(.character, scriptedReply("にほ"), character: "h")
        let current = rig.core.facts
        let values = evidenceValues(current)
        held.doubleTap = true
        held.adopt(.protected)
        #expect(current !== held)
        #expect(evidenceValues(current) == values && current.privacy == .normal)
    }

    // A click while the operation reads the field retires it. With no list
    // to hide, it starts nothing: what the retired operation learnt still
    // goes. The control: the evidence was the operation's until then.
    @Test func aRetiredOperationTakesItsEvidenceWithIt() throws {
        let rig = try CoreRig()
        struct Click { let before: EditEvidence, after: EditEvidence, step: Step }
        var retired: Click?
        rig.duringObservation = { driver in
            guard retired == nil else { return }
            let before = driver.core.facts
            before.doubleTap = true
            let step = driver.step(.input(driver.owner, .click))
            retired = Click(before: before, after: driver.core.facts, step: step)
        }
        // The key is retired before it reaches the converter: no reply is used.
        try rig.key(.character)
        let click = try #require(retired)
        guard case .idle = click.step else {
            Issue.record("the click started an operation: \(click.step)")
            return
        }
        #expect(click.after !== click.before && !click.after.doubleTap, "the retired operation's evidence went")
        #expect(click.before.doubleTap, "the control: it was the operation's until the click")
    }
}
