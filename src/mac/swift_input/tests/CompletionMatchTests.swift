// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// A completion with the right token but another kind, another ID or the
// other start state answers nothing and leaves the operation as it was: the
// right completion that follows still moves it on, once (#362).
@MainActor
struct CompletionMatchTests {
    private enum Failure: Error { case advanced, wrongStep }

    private enum Kind { case host, prepared, request, write }

    // Every completion of the other families, and every other host answer,
    // for this very token.
    private func others(_ token: Token, except expected: Kind, request: RequestID = RequestID(0),
                        write: WriteOrdinal = WriteOrdinal(0),
                        reservation: ReservationID = ReservationID(0),
                        answer: String? = nil) -> [Event.Kind] {
        let host: [(String, HostAnswer)] = [
            ("external", .externalDone), ("settings", .settingsRefreshed(nil)),
            ("observed", .observed(.protected(mark: .unavailable))), ("selection", .readSelection(.normal, .absent)),
            ("checked", .checked(.unavailable)), ("recovered", .recovered(.ended(.absent))),
            ("presented", .presented(succeeded: true)),
            ("candidates", .candidatesPresented(strayCandidateRequest().id, nil)),
            ("scheduled", .scheduled(reservation, succeeded: true))
        ]
        let families: [(Kind, Outcome)] = [
            (.prepared, .prepared(succeeded: true)),
            (.request, .server(request, .cancelledBeforeCall)),
            (.request, .server(request, .replied(scriptedReply(commit: "別")))),
            (.write, .wrote(write, .confirmed))
        ] + host.filter { $0.0 != answer }.map { (.host, .host($0.1)) }
        return families.filter { $0.0 != expected || $0.0 == .host }.map { .completed(token, $0.1) }
    }

    private func rejected(_ rig: CoreRig, _ events: [Event.Kind]) throws {
        for event in events {
            guard case .idle = rig.step(event) else {
                Issue.record("A mismatched completion advanced the operation: \(event)")
                throw Failure.advanced
            }
        }
    }

    @Test(arguments: [false, true])
    func theCurrentOperationTakesOnlyItsOwnCompletion(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let document = rig.document
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character))
        else { throw Failure.wrongStep }
        try rejected(rig, others(token, except: .host, answer: "observed"))
        guard case .perform(.send(let request)) = rig.step(.host(token, .observed(document.observation)))
        else { throw Failure.wrongStep }
        // Proposed, not yet started: a reply cannot answer a call never made.
        try rejected(rig, [.completed(request.token, .server(request.id, .replied(scriptedReply(commit: "別"))))])
        guard rig.core.beginRequest(request) else { throw Failure.wrongStep }

        let otherRequest = RequestID(request.id.rawValue &+ 1)
        try rejected(rig, others(request.token, except: .request, request: request.id))
        try rejected(rig, [.completed(request.token, .server(otherRequest, .cancelledBeforeCall)),
                           .completed(request.token, .server(otherRequest, .replied(scriptedReply(commit: "別"))))])
        guard case .perform(.write(let plan)) = rig.step(rig.accept(scriptedReply("あ"), for: request))
        else { throw Failure.wrongStep }

        // Planned, not yet started: only a write that was not attempted answers.
        let otherWrite = WriteOrdinal(plan.ordinal.rawValue &+ 1)
        try rejected(rig, others(plan.token, except: .write, request: request.id, write: plan.ordinal))
        try rejected(rig, [.completed(plan.token, .wrote(otherWrite, .notAttempted)),
                           .wrote(plan, .confirmed),
                           .wrote(plan, .unconfirmed)])
        guard case .issued(let permit) = rig.core.issuePermit(plan) else { throw Failure.wrongStep }
        try document.write(permit)

        // Started: only an attempted write answers.
        try rejected(rig, [.wrote(plan, .notAttempted),
                           .completed(plan.token, .wrote(otherWrite, .confirmed))])
        let written = Event.Kind.wrote(plan, .confirmed)
        var step = rig.step(written)
        try rejected(rig, [written])
        if case .perform(.present(let present, let presentation)) = step {
            step = rig.step(rig.presentationAnswer(present, presentation))
        }
        guard case .finish(.consumed) = step else { throw Failure.wrongStep }
        #expect(document.text == "前あ後")
        #expect(document.markedText == "あ")
    }

    // A retired operation keeps its outstanding completion until the one
    // that answers it arrives, whatever else arrives first.
    @Test(arguments: [false, true])
    func aRetiredOperationKeepsItsRecordUntilItsOwnCompletion(live: Bool) throws {
        let rig = try CoreRig(live: live)
        guard case .perform(.observe(let token)) = rig.step(.key(rig.owner, .character)),
              case .perform(.send(let request)) = rig.step(.host(token, .observed(rig.document.observation))),
              rig.core.beginRequest(request) else { throw Failure.wrongStep }
        let old = rig.accept(scriptedReply(commit: "古"), for: request)
        let next = Owner(controller: rig.owner.controller, field: FieldID(2), activation: ActivationID(2))
        rig.owner = next
        try rig.notify(.activate(next, live: rig.liveFields))

        let otherRequest = RequestID(request.id.rawValue &+ 1)
        try rejected(rig, others(request.token, except: .request, request: request.id))
        try rejected(rig, [.completed(request.token, .server(otherRequest, .cancelledBeforeCall)),
                           .completed(request.token, .server(otherRequest, .replied(scriptedReply(commit: "別"))))])
        guard case .finish(.consumed) = rig.step(old) else { throw Failure.wrongStep }
        try rejected(rig, [old])
        #expect(rig.core.owner == next)
        #expect(rig.document.text == "前後")
    }
}
