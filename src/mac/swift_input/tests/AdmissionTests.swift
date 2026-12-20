// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput
import TitiqReplyFixture

// Each input starts only as its Admission allows (#362). One turned away is
// answered by its refusal, changes nothing and asks nothing of the host; the
// control that follows still starts.
@MainActor
struct AdmissionTests {
    private enum Refusal { case idle, passThrough, openEmptyWordRegister }

    private struct Snapshot: Equatable {
        let state: String, text: String, marked: String?, requests: Int, writes: Int, log: Int
    }

    private func snapshot(_ rig: CoreRig) -> Snapshot {
        let state = "\(rig.core.phase) \(String(describing: rig.core.owner)) \(rig.core.active) \(rig.core.mode) "
            + "\(String(describing: rig.core.candidate?.0)) "
            + "\(String(describing: rig.core.currentReservation?.notice.id)) "
            + "\(evidenceValues(rig.core.facts)) \(rig.core.revision)"
        return Snapshot(state: state, text: rig.document.text, marked: rig.document.markedText,
                 requests: rig.requests.count, writes: rig.writes.count, log: rig.log.count)
    }

    private let inputs: [Input] = [
        .key(.character), .modifier(.kana), .mode(.fullKatakana), .submit, .reedit, .click, .cursor,
        .registerWord, .toolResult(scriptedReply(commit: "道具"))
    ]

    private func refused(_ rig: CoreRig, _ input: Input, from target: Owner, as expected: Refusal,
                         sourceLocation: SourceLocation = #_sourceLocation) {
        let before = snapshot(rig)
        // Held for the comparison: a renewed evidence could not take its place.
        let evidence = rig.core.facts
        let step = rig.step(.input(target, input))
        let answer: Refusal? = switch step {
        case .idle: .idle
        case .finish(.passThrough): .passThrough
        case .openEmptyWordRegister: .openEmptyWordRegister
        default: nil
        }
        #expect(answer == expected, "\(input) was not refused as \(expected): \(step)", sourceLocation: sourceLocation)
        #expect(snapshot(rig) == before, "\(input) changed the state", sourceLocation: sourceLocation)
        #expect(rig.core.facts === evidence, "\(input) renewed the evidence", sourceLocation: sourceLocation)
    }

    private func refusal(_ input: Input) -> Refusal {
        switch input {
        case .key, .modifier: .passThrough
        case .registerWord: .openEmptyWordRegister
        default: .idle
        }
    }

    // Another field's owner, active or not: every input is turned away.
    @Test(arguments: [false, true])
    func anotherOwnersInputIsRefused(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("あ"), character: "a")
        let other = Owner(controller: rig.owner.controller, field: FieldID(9), activation: ActivationID(9))
        for input in inputs { refused(rig, input, from: other, as: refusal(input)) }
        // The control: the owner's own key still goes on.
        try rig.press(.text("い"), character: "i")
        #expect(rig.document.markedText == "あい")
    }

    // The owner after deactivation: every input but a commit IMK asks for is
    // turned away. That submit does not need an active field is kept as it
    // is until #371 settles why.
    @Test(arguments: [false, true])
    func anInactiveOwnersInputIsRefused(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("あ"), character: "a")
        try rig.notify(.deactivate(rig.owner))
        for input in inputs {
            if case .submit = input { continue }
            refused(rig, input, from: rig.owner, as: refusal(input))
        }
    }

    // While an operation is under way, the inputs that need none refuse,
    // and the operation goes on with its own answer.
    @Test(arguments: [false, true])
    func inputsThatNeedNoOperationRefuseWhileOneIsUnderWay(live: Bool) throws {
        let rig = try CoreRig(live: live)
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)) else {
            Issue.record("a key did not start an operation")
            return
        }
        let free: [Input] = [.mode(.fullKatakana), .reedit, .cursor, .registerWord,
                             .toolResult(scriptedReply(commit: "道具"))]
        for input in free {
            refused(rig, input, from: rig.owner, as: refusal(input))
        }
        guard case .perform(.send) = rig.step(.host(token, .observed(rig.document.observation))) else {
            Issue.record("the operation did not go on with its own answer")
            return
        }
    }

    // What an input needs of the composition: a cursor move needs one, a
    // reedit none, and a tool result something to apply.
    @Test(arguments: [false, true])
    func inputsRefuseWithoutTheCompositionTheyNeed(live: Bool) throws {
        let rig = try CoreRig(live: live)
        refused(rig, .cursor, from: rig.owner, as: .idle)
        refused(rig, .toolResult(scriptedReply()), from: rig.owner, as: .idle)
        guard case .perform(.observe) = rig.step(.input(rig.owner, .reedit)) else {
            Issue.record("a reedit with no composition did not start")
            return
        }
        let typed = try CoreRig(live: live)
        try typed.press(.text("あ"), character: "a")
        refused(typed, .reedit, from: typed.owner, as: .idle)
        guard case .perform(.observe) = typed.step(.input(typed.owner, .cursor)) else {
            Issue.record("a cursor move in a composition did not start")
            return
        }
    }

    // A word registration under way keeps its own evidence: a mode switch
    // that arrives meanwhile is turned away before it starts anything, so a
    // second registration still finds the first one opening.
    @Test(arguments: [false, true])
    func aRefusedInputLeavesTheOperationUnderWayItsEvidence(live: Bool) throws {
        let rig = try CoreRig(live: live)
        guard case .perform = rig.step(.registerWord(rig.owner)), rig.core.facts.registering else {
            Issue.record("a word registration did not start")
            return
        }
        refused(rig, .mode(.fullKatakana), from: rig.owner, as: .idle)
        refused(rig, .registerWord, from: rig.owner, as: .idle)
    }

    // A field still being prepared, or one that could not be prepared, takes
    // neither a key nor a commit: the key goes to the app as without Titiq.
    @Test(arguments: [false, true], [false, true])
    func anUnpreparedFieldRefusesKeysAndCommits(live: Bool, failed: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.deactivate()
        rig.owner = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        guard case .perform(.prepare(let token)) = rig.step(.activate(rig.owner, live: rig.liveFields)) else {
            Issue.record("the activation did not prepare the field")
            return
        }
        if failed {
            guard case .idle = rig.step(.completed(token, .prepared(succeeded: false))) else {
                Issue.record("a failed preparation did something")
                return
            }
        }
        for input: Input in [.key(.character), .key(.unmapped), .modifier(.kana), .submit] {
            refused(rig, input, from: rig.owner, as: refusal(input))
        }
    }
}
