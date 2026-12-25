// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// How each answer goes on once it matched the stage that awaited it (#362).
// Core.complete matches the answer and the stage and ends the stage; only
// then does it hand the answer here, which picks what follows. What these
// change in Core goes through Core.Reduction; a server result is made by
// respond (#360).
extension Core.Reduction {
    // A host call returned the answer it asked for, and its stage ended.
    func answered(_ matched: HostReturn, _ context: InputContext, then next: FollowUp) -> Step {
        switch matched {
        case .refreshed(let configuration): return refreshed(configuration, context)
        case .recovered(let result): return core.recovered(result, context, then: next)
        case .observed(let observation): return core.observed(observation, context, then: next)
        case .checked(let status, let purpose): return core.checked(status, purpose, context)
        case .selected(let protection, let selection):
            return core.selected(core.facts.privacy == protection ? selection : .unavailable, context)
        case .done: return core.advance(context, next)
        case .candidates(let request, let receipt):
            answerCandidates(request, receipt)
            return core.advance(context, next)
        case .scheduled(let id, let succeeded): return scheduled(id, succeeded: succeeded, context)
        }
    }
    // The settings a mode switch asked for.
    private func refreshed(_ configuration: InputSettings?, _ context: InputContext) -> Step {
        guard let configuration, case .mode(let requested) = context.trigger else { return core.finish(context) }
        apply(configuration)
        return core.mode == requested ? core.finish(context) : core.observe(context)
    }
    // A timer that could not be set leaves no reservation behind.
    private func scheduled(_ id: ReservationID, succeeded: Bool, _ context: InputContext) -> Step {
        if !succeeded { reservationFailed(id) }
        return core.finish(context)
    }
    func replied(_ answer: ServerAnswer, _ call: Exchange, _ prior: EditPhase,
                 approving original: Committed?) -> Step {
        guard case .replied(let reply, let protection, let targetValid) = answer else {
            return cancelled(call, approving: original)
        }
        let context = call.context
        let kind = call.request.kind
        if kind.changesSession, !core.holdsUnsent { core.facts.fallOutOfStep() }
        if core.facts.followingFrom != nil, !targetValid || reply.error == .restoreFailed {
            return core.stopFollowing(context)
        }
        if !targetValid { return core.discardSession(context) }
        if let original { return approveUndo(reply, of: original, prior, context) }
        if case .testKey = kind, protection == .protected {
            core.invalidateAccess(.protected)
        }
        if kind.continuesTheEdit, let protection {
            core.adopt(protection)
            if core.facts.splitPath == .blocked {
                core.invalidateAccess(protection)
                if reply.error == .restoreFailed, core.phase.mark != nil { return core.interruptRecovery(context) }
            }
        }
        if core.facts.initialCaret != nil, case .key = kind {
            return initialReply(reply, protection, call)
        }
        return respond(call, reply)
    }

    // Only an explicit refusal permits native handling. An interrupted
    // request must not leave an invisible reading for a later key.
    private func initialReply(_ reply: Reply, _ protection: Protection?, _ call: Exchange) -> Step {
        let context = call.context
        guard core.continues(context), protection == .normal, core.facts.privacy == .normal,
              !core.facts.invalidated else { return core.discardSession(context) }
        if reply.sent, reply.consumed == false, reply.error == nil || reply.error == .success {
            return core.discardSession(context, then: .delegateInitial)
        }
        guard reply.url == nil else { return core.discardSession(context) }
        switch ReplyWrites(reply, replacing: false) {
        case .single, .split: return respond(call, reply)
        case .none, .unresolved: return core.discardSession(context)
        }
    }
    // The request never reached the server.
    private func cancelFollowing(_ kind: Request.Kind, _ context: InputContext) -> Step? {
        if case .resetContext = kind { context.following = nil }
        if core.facts.followingFrom != nil {
            switch kind {
            case .testKey, .key: return core.stopFollowing(context)
            default: break
            }
        }
        return nil
    }

    private func cancelled(_ call: Exchange, approving original: Committed?) -> Step {
        let context = call.context
        let kind = call.request.kind
        if let stopped = cancelFollowing(kind, context) { return stopped }
        if context.afterTyping != nil {
            core.cancelTap()
            return core.finish(context)
        }
        if let original { return core.rollback(context, original, disconnected: true) }
        if core.facts.initialCaret != nil, case .key = kind { return core.discardSession(context) }
        if case .delegateRemainder = call.next { return core.finish(context) }
        if case .testKey = kind { return core.send(.key, context) }
        // The key that asked for any of these is already used.
        switch kind {
        case .reconvert, .prepareUndo, .toggleKana: return core.finish(context)
        default: break
        }
        if let ended = core.endCancelled(call) { return ended }
        if context.key != nil && core.facts.typingTarget == nil { return core.delegate(context) }
        return core.finish(context)
    }
    // The reply to UNDO, for the previewed mark that carries its original.
    private func approveUndo(_ reply: Reply, of original: Committed, _ prior: EditPhase,
                             _ context: InputContext) -> Step {
        guard original.matches(reply), var mark = prior.mark else {
            return core.rollback(context, original, disconnected: !reply.sent)
        }
        // The session took the commit back either way: the mark no longer
        // stands for the committed word.
        mark.releaseOriginal()
        // UNDO restored a reading other than the previewed one (compared
        // unit by unit, as every text proof is). Enter would commit a word
        // never shown: write nothing more, recover the preview and reset (#339).
        guard reply.preedit.map({ $0.text.utf16.elementsEqual(mark.text.utf16) }) == true else {
            core.recover(mark)
            return core.discardSession(context)
        }
        core.reconciled(mark)
        core.facts.reply = reply
        return core.present(context)
    }
}

// A host answer that is the one its call asked for, matched before its stage
// ends (Core.complete) and anything acts on it (Core.Reduction.answered).
enum HostReturn {
    case refreshed(InputSettings?)
    case recovered(RecoveryResult)
    case observed(Observation)
    case checked(MarkStatus, CheckPurpose)
    case selected(Protection, Observed<SelectedText>)
    case done
    case candidates(CandidateRequestID, CandidateReceipt?)
    case scheduled(ReservationID, Bool)

    init?(_ answer: HostAnswer, _ expected: HostResult) {
        switch (expected, answer) {
        case (.settings, .settingsRefreshed(let configuration)): self = .refreshed(configuration)
        case (.recovery, .recovered(let result)): self = .recovered(result)
        case (.observation, .observed(let observation)): self = .observed(observation)
        case (.checking(let purpose), .checked(let status)): self = .checked(status, purpose)
        case (.selection, .readSelection(let protection, let selection)): self = .selected(protection, selection)
        case (.presenting, .presented), (.external, .externalDone): self = .done
        case (.presentingCandidates(let request), .candidatesPresented(_, let receipt)):
            self = .candidates(request, receipt)
        case (.scheduling, .scheduled(let id, let succeeded)): self = .scheduled(id, succeeded)
        default: return nil
        }
    }
}
