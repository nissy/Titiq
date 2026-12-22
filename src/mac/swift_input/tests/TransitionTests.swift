// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Exercise the user-visible phase while waiting for each host response.
// Reach states through the same external events as the controller.
@MainActor
struct TransitionTests {
    private enum Phase {
        case idle, editing, away, recovering, remainder

        init(_ phase: EditPhase) {
            switch phase {
            case .idle: self = .idle
            case .editing: self = .editing
            case .away: self = .away
            case .recovering: self = .recovering
            case .remainder: self = .remainder
            }
        }
    }

    private enum Wait {
        case prepare, observe, selection, check, send, write, present, schedule
    }

    private enum Failure: Error { case advanced, wrongStep, wrongAnswer, invalidPermit }

    private func rejected(_ rig: CoreRig, _ event: Event.Kind) throws {
        guard case .idle = rig.step(event) else {
            Issue.record("Unrelated event advanced the operation: \(event)")
            throw Failure.advanced
        }
    }

    // What an unrelated event must leave as it is.
    private struct Snapshot: Equatable {
        let owner: Owner?
        let active: Bool
        let revision: UInt32
        let mode: InputMode
        let phase: Phase
        let edit: EditVersion?
        let list: ListID?
        let timer: DueNotice?

        @MainActor init(_ core: Core) {
            (owner, active, revision, mode) = (core.owner, core.active, core.revision, core.mode)
            (phase, edit) = (Phase(core.phase), core.phase.mark?.version)
            (list, timer) = (core.candidate?.0, core.reservation?.notice)
        }
    }

    // The external operation under way, and the ID its answer carries.
    private struct Underway {
        var token: Token?
        var request = RequestID(0)
        var write = WriteOrdinal(0)
        var reservation = ReservationID(0)
    }

    // Retain every valid subordinate ID while changing only the operation or
    // field identity. Also try a prior activation of the same field.
    private func interrupt(_ rig: CoreRig, _ operation: Underway = Underway()) throws {
        let core = rig.core
        let owner = rig.owner
        let before = Snapshot(core)
        let current = operation.token?.operation ?? OperationID(0)
        let other = Owner(controller: owner.controller, field: FieldID(99), activation: owner.activation)
        let earlier = Owner(controller: owner.controller, field: owner.field, activation: ActivationID(0))
        for source in [owner, other, earlier] {
            let foreign = Token(owner: source, operation: source == owner ? OperationID(0) : current,
                                edit: operation.token?.edit)
            try rejectResults(rig, from: foreign, operation)
            try rejectInput(rig, from: foreign, list: before.list, timer: before.timer)
        }
        #expect(core.owner == owner)
        #expect(Snapshot(core) == before)
        if let token = operation.token { try #require(core.isCurrent(token)) }
    }

    private func rejectResults(_ rig: CoreRig, from foreign: Token, _ operation: Underway) throws {
        let results: [Event.Kind] = [
            .host(foreign, .externalDone), .host(foreign, .candidatesPresented(strayCandidateRequest().id, nil)),
            .completed(foreign, .prepared(succeeded: false)),
            .host(foreign, .settingsRefreshed(nil)),
            .host(foreign, .observed(.protected(mark: .unavailable))),
            .host(foreign, .readSelection(.normal, .absent)),
            .host(foreign, .checked(.unavailable)),
            .host(foreign, .recovered(.ended(.absent))),
            .completed(foreign, .server(operation.request, .cancelledBeforeCall)),
            .completed(foreign, .server(operation.request, .replied(scriptedReply(commit: "別")))),
            .completed(foreign, .wrote(operation.write, .notAttempted)),
            .host(foreign, .presented(succeeded: false)),
            .host(foreign, .scheduled(operation.reservation, succeeded: false))
        ]
        for event in results { try rejected(rig, event) }
    }

    // Clicks and timers identify an issued list/reservation, not the sender's
    // call number. Reuse real IDs only for other owners.
    private func rejectInput(_ rig: CoreRig, from foreign: Token, list: ListID?, timer: DueNotice?) throws {
        let source = foreign.owner
        let own = source == rig.owner
        let action = CandidateAction(list: own ? ListID(0) : (list ?? ListID(0)),
                                     kind: .select, category: .conversion, id: 0, value: "あ")
        try rejected(rig, .candidate(foreign, action))
        try rejected(rig, .correctionDue(foreign, own ? strayDueNotice() : (timer ?? strayDueNotice())))
        guard !own else { return }
        try rejected(rig, .deactivate(source))
        try rejected(rig, .submit(source))
        try rejected(rig, .reedit(source))
        try rejected(rig, .mode(source, .direct))
        guard case .finish(.passThrough) = rig.step(.key(source, .return)),
              case .finish(.passThrough) = rig.step(.modifier(source, .other))
        else { throw Failure.wrongAnswer }
    }

    // Only the result of the current external operation is allowed to move
    // the trace forward. The last result is delivered twice to catch a second
    // key disposition or any new work after completion.
    private func trace(_ rig: CoreRig, _ input: Event.Kind, _ path: [(Phase, Wait)],
                       reply: Reply? = nil, answer: Disposition? = nil,
                       skipSuffix: Bool = false) throws {
        try interrupt(rig)
        if case .focus(let next, .activate) = input { rig.owner = next }
        var result = input
        var step = rig.step(input)
        for (phase, wait) in path {
            try #require(Phase(rig.core.phase) == phase)
            guard case .perform(let effect) = step else { throw Failure.wrongStep }
            guard let (awaited, token) = awaited(effect), awaited == wait else {
                Issue.record("Expected \(wait) in \(phase); received \(effect)")
                throw Failure.wrongStep
            }
            result = switch effect {
            case .send(let request): try send(request, in: rig, reply: reply)
            case .write(let plan): try write(plan, in: rig, skip: skipSuffix && phase == .remainder)
            default: try hostAnswer(to: effect, token, in: rig)
            }
            step = rig.step(result)
        }
        switch (answer, step) {
        case (nil, .idle): break
        case (.some(let expected), .finish(let actual)): #expect(actual == expected)
        default: throw Failure.wrongAnswer
        }
        try rejected(rig, result)
        try interrupt(rig)
    }

    private func awaited(_ effect: Effect) -> (Wait, Token)? {
        switch effect {
        case .prepare(let token): (.prepare, token)
        case .observe(let token): (.observe, token)
        case .readSelection(let token, _): (.selection, token)
        case .check(let token, _), .recover(let token, _): (.check, token)
        case .send(let request): (.send, request.token)
        case .write(let plan): (.write, plan.token)
        case .present(let token, _): (.present, token)
        case .schedule(let token, .reserve): (.schedule, token)
        case .schedule(_, .cancel), .external, .refreshSettings: nil
        }
    }

    private func send(_ request: Request, in rig: CoreRig, reply: Reply?) throws -> Event.Kind {
        try #require(rig.core.beginRequest(request))
        try interrupt(rig, Underway(token: request.token, request: request.id))
        switch request.kind {
        case .resetContext: return rig.accept(scriptedReply(consumed: false), for: request)
        case .key: return rig.accept(try #require(reply), for: request)
        default: throw Failure.wrongStep
        }
    }

    private func write(_ plan: WritePlan, in rig: CoreRig, skip: Bool) throws -> Event.Kind {
        let operation = Underway(token: plan.token, write: plan.ordinal)
        if skip {
            try interrupt(rig, operation)
            return .wrote(plan, .notAttempted)
        }
        guard case .issued(let permit) = rig.core.issuePermit(plan) else { throw Failure.invalidPermit }
        try interrupt(rig, operation)
        try rig.document.write(permit)
        return .wrote(plan, plan.splitPrefix ? .prefix(.unknown) : .confirmed)
    }

    private func hostAnswer(to effect: Effect, _ token: Token, in rig: CoreRig) throws -> Event.Kind {
        var operation = Underway(token: token)
        if case .schedule(_, .reserve(let notice, _)) = effect { operation.reservation = notice.id }
        try interrupt(rig, operation)
        let client = DocumentClient(rig.document)
        func current() -> Bool { rig.core.isCurrent(token) }
        switch effect {
        case .prepare: return .completed(token, .prepared(succeeded: true))
        case .observe:
            let observation = rig.document.observation
            if case .normal(_, let caret) = observation, caret != .forbidden, !rig.core.checkingDelegation {
                rig.core.observeLength(rig.document.length, for: token)
            }
            return .host(token, .observed(observation))
        case .readSelection(_, let protection):
            let selected = rig.host.selection(client, protection: protection, current: current)
            return .host(token, .readSelection(protection, selected))
        case .recover(_, let query):
            return .host(token, .recovered(rig.host.recover(query, client: client, current: current)))
        case .check(_, let proof): return .host(token, .checked(rig.document.check(proof)))
        case .present(_, let presentation): return rig.presentationAnswer(token, presentation)
        case .schedule(_, .reserve(let notice, _)): return .host(token, .scheduled(notice.id, succeeded: true))
        default: throw Failure.wrongStep
        }
    }
}

extension TransitionTests {
    @Test(arguments: [false, true])
    func prepareReadEditAndResume(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try trace(rig, .reedit(rig.owner), [(.idle, .observe), (.idle, .selection)])
        let page = samplePage(.conversion, ["あ", "亜"], focus: 0)
        let callback = Reply.Callback(action: .correction, generation: 1, reading: "あ", delayMilliseconds: 5)
        let output = scriptedReply("あ", candidates: page, callback: callback)
        try trace(rig, .key(rig.owner, .character),
                  [(.idle, .observe), (.idle, .send), (.idle, .write),
                   (.editing, .present), (.editing, .schedule)], reply: output, answer: .consumed)
        try rig.notify(.deactivate(rig.owner))
        let next = Owner(controller: rig.owner.controller, field: rig.owner.field, activation: ActivationID(2))
        try trace(rig, .activate(next, live: rig.liveFields),
                  [(.away, .prepare), (.away, .observe), (.away, .check),
                   (.editing, .present), (.editing, .schedule)])
        #expect(rig.document.markedText == "あ")
    }

    @Test(arguments: [false, true])
    func splitRemainderAndInterruptedMark(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        try trace(rig, .key(rig.owner, .character),
                  [(.editing, .observe), (.editing, .send),
                   (.editing, .write), (.remainder, .write), (.remainder, .present)],
                  reply: scriptedReply("い", commit: "日本"), answer: .consumed, skipSuffix: true)
        #expect(rig.document.text == "前日本後")
        try trace(rig, .key(rig.owner, .return),
                  [(.remainder, .observe), (.remainder, .write),
                   (.editing, .send), (.editing, .write), (.idle, .present)],
                  reply: scriptedReply(commit: "い"), answer: .consumed)
        #expect(rig.document.text == "前日本い後")
        rig.nextWriteUnconfirmed = true
        try rig.key(.character, scriptedReply("か"))
        try trace(rig, .key(rig.owner, .character),
                  [(.recovering, .observe), (.recovering, .check), (.recovering, .write),
                   (.idle, .observe), (.idle, .send), (.idle, .write), (.editing, .present)],
                  reply: scriptedReply("あ"), answer: .consumed)
        #expect(rig.document.text == "前日本いかあ後")
    }

    // Keep the exact token and ordinal. Only the outcome distinguishes a
    // cancelled plan from a host call that started before the field changed.
    @Test(arguments: [false, true],
          [WriteOutcome.notAttempted, .confirmed, .unconfirmed, .targetChanged])
    func retiredWriteAnswersOnlyForTheIssuedStage(live: Bool, outcome: WriteOutcome) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.send(let request)) = rig.step(.host(token, .observed(first.observation))),
              rig.core.beginRequest(request),
              case .perform(.write(let plan)) = rig.step(rig.accept(scriptedReply("旧"), for: request))
        else { throw Failure.wrongStep }
        if outcome != .notAttempted {
            guard case .issued(let permit) = rig.core.issuePermit(plan)
            else { throw Failure.invalidPermit }
            try first.write(permit)
        }

        let second = FakeDocument("別欄")
        try rig.activate(second)
        let owner = rig.owner
        try rig.press(.text("新"))
        try #require(second.markedText == "新")
        let incompatible: [WriteOutcome] = outcome == .notAttempted
            ? [.confirmed, .unconfirmed, .targetChanged] : [.notAttempted]
        for wrong in incompatible {
            try rejected(rig, .wrote(plan, wrong))
        }

        let actual = Event.Kind.wrote(plan, outcome)
        guard case .finish(.consumed) = rig.step(actual) else { throw Failure.wrongAnswer }
        try rejected(rig, actual)
        #expect(rig.core.owner == owner)
        #expect(first.text == (outcome == .notAttempted ? "前後" : "前旧後"))
        #expect(second.text == "別新欄")
        #expect(second.markedText == "新")
        try rig.press(.enter)
        #expect(second.text == "別新欄")
        #expect(second.mark == nil)
    }
}

extension ResilienceTests {
    // A real activation is not discarded like a foreign result. It retires
    // an already sent key, which still owns exactly one final disposition.
    @Test func newFieldRetiresAnInFlightRequest() throws {
        let rig = try CoreRig()
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.send(let request)) = rig.step(.host(token, .observed(rig.document.observation))),
              rig.core.beginRequest(request) else { throw CoreRig.Failure.unexpectedCommand }
        let old = rig.accept(scriptedReply(commit: "古"), for: request)
        let next = Owner(controller: rig.owner.controller, field: FieldID(2), activation: ActivationID(2))
        rig.owner = next
        try rig.notify(.activate(next, live: rig.liveFields))
        #expect(rig.session.commits == 1)
        #expect(rig.session.lastCommit == nil)
        guard case .finish(.consumed) = rig.step(old) else { throw CoreRig.Failure.noKeyAnswer }
        guard case .idle = rig.step(old) else { throw CoreRig.Failure.extraKeyAnswer }
        #expect(rig.core.owner == next)
        #expect(rig.document.text == "前後")
        try rig.key(.character, scriptedReply("新"))
        #expect(rig.document.markedText == "新")
    }
}
