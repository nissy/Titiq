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
    // The reference is taken while the first operation reads the field, and
    // changed once it has ended: neither the evidence left between
    // operations nor the next operation's sees the change.
    @Test func evidenceKeptFromAnEarlierOperationReachesNothingCurrent() throws {
        let rig = try CoreRig()
        var held: EditEvidence?
        rig.duringObservation = { driver in if held == nil { held = driver.core.facts } }
        try rig.key(.character, scriptedReply("に"))
        let old = try #require(held)
        let between = rig.core.facts
        let values = evidenceValues(between)
        old.doubleTap = true
        old.adopt(.protected)
        #expect(between !== old && evidenceValues(between) == values && between.privacy == .normal)
        try rig.key(.character, scriptedReply("にほ"), character: "h")
        #expect(rig.core.facts !== old && !rig.core.facts.doubleTap && rig.core.facts.privacy == .normal)
    }

    // A click while the operation reads the field retires it. With no list
    // to hide, it starts nothing: what the retired operation learnt still
    // goes, and nothing keeps it once the call returns. The control: the
    // evidence was the operation's until the click.
    @Test func aRetiredOperationTakesItsEvidenceWithIt() throws {
        let rig = try CoreRig()
        weak var retired: EditEvidence?
        var click: (step: Step, renewed: Bool)?
        rig.duringObservation = { driver in
            guard click == nil else { return }
            let before = driver.core.facts
            before.doubleTap = true
            retired = before
            let step = driver.step(.input(driver.owner, .click))
            click = (step, driver.core.facts !== before && !driver.core.facts.doubleTap)
        }
        // The key is retired before it reaches the converter: no reply is used.
        try rig.key(.character)
        let result = try #require(click)
        guard case .idle = result.step else {
            Issue.record("the click started an operation: \(result.step)")
            return
        }
        #expect(result.renewed, "the retired operation's evidence went")
        #expect(retired == nil, "nothing keeps the retired operation's evidence")
    }

    // The same field announced again within an operation does not renew its
    // evidence: a field seen protected stays so (#257). The control: the
    // operation saw it protected before the announcement.
    @Test func aRepeatedActivationKeepsTheFieldProtected() throws {
        let rig = try CoreRig()
        rig.document.secure = true
        struct Seen { let before: Protection, after: Protection, same: Bool }
        var seen: Seen?
        rig.duringSend = { driver in
            guard seen == nil else { return }
            let before = driver.core.facts
            let privacy = before.privacy
            try driver.notify(.activate(driver.owner, live: driver.liveFields))
            seen = Seen(before: privacy, after: driver.core.facts.privacy, same: driver.core.facts === before)
        }
        try rig.key(.character, scriptedReply("に"))
        let result = try #require(seen)
        #expect(result.before == .protected, "the control: the operation saw the field protected")
        #expect(result.after == .protected && result.same)
    }
}
