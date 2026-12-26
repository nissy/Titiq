// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// A request on its way to the server. Only EditState.send makes one, and only
// startRequest starts it; a final class, so no initializer elsewhere fills it (#360).
final class Exchange {
    let request: Request
    let context: InputContext
    let next: FollowUp
    enum Dispatch { case proposed, started }
    private(set) var dispatch = Dispatch.proposed

    fileprivate init(_ request: Request, _ context: InputContext, then next: FollowUp) {
        self.request = request
        self.context = context
        self.next = next
    }

    fileprivate func start() { dispatch = .started }
}

// A write planned for the host. Only EditState.plan makes one (#360).
final class PlannedWrite {
    let plan: WritePlan
    let context: InputContext
    let next: FollowUp
    let revision: UInt32
    var deferredModeKey: DeferredModeKey?
    private(set) var interruption: SplitInterruption?

    fileprivate init(_ plan: WritePlan, _ context: InputContext, then next: FollowUp, revision: UInt32) {
        self.plan = plan
        self.context = context
        self.next = next
        self.revision = revision
    }

    func intercept(_ mark: Mark, _ literal: String?,
                   _ probe: (Token, Mark) -> SplitTarget) -> Bool {
        guard interruption == nil else {
            interruption = .stop
            return true
        }
        interruption = .checking
        let token = plan.token
        let target = probe(token, mark)
        guard case .checking = interruption else { return true }
        switch target {
        case .ended:
            interruption = nil
            return false
        case .unknown: interruption = .stop
        case .selected(let selection):
            guard let range = mark.range, let literal, !literal.isEmpty else {
                interruption = .stop
                return true
            }
            let held = HeldText(range: range, text: mark.text, knownLength: mark.knownLength)
            interruption = .type(SplitTyping(held: held, target: selection, input: .literal(literal)))
        }
        return true
    }
}

// Core holds the one EditState as a private `let`: no copy or new value can
// stand in for it, so the revision only goes forward (#328, #360). The stage
// changes only by the transitions below, each named for what allows it.
@MainActor
final class EditState {
    private(set) var stage = EditStage.ready(.idle(.unknown))
    // Each EditState makes its own; renewed only at an operation's ends
    // (renewEvidence, #360).
    private let slot: EvidenceSlot
    var evidence: EditEvidence { slot.current }
    var pendingTap: (KeyKind, UInt64)?
    // Only advance changes it, after expiring Undo: private even to Core (#328, #360).
    private(set) var revision: UInt32 = 0
    nonisolated static func nextRevision(after revision: UInt32) -> UInt32 { revision &+ 1 }

    init() { slot = EvidenceSlot() }

    // A new operation starts, or one ended: what was learnt goes with it.
    // The state lint names the callers (#360).
    func renewEvidence() { slot.renewEvidence() }

    // The caret may no longer follow our last commit. Anything that began
    // before this must not restore text, or count as half of a Kana pair.
    func advance(delegatingDelete: Bool = false) {
        rest { delegatingDelete ? $0.afterDelete(at: evidence.selection) : .unknown }
        if case (.kana, _)? = pendingTap { pendingTap = nil }
        revision = Self.nextRevision(after: revision)
    }

    // Undo alone ends: the caret is still where Titiq left it.
    func expireUndo() { rest { $0.withoutUndo } }

    // A pending query or request carries the same committed word. Change it
    // there too: each remaining step stops on its own without a target.
    private func rest(_ change: (Resting) -> Resting) {
        guard case .idle(let old) = stage.content else { return }
        let content = EditPhase.idle(change(old))
        switch stage {
        case .ready: stage = .ready(content)
        case .host(_, let context, let result, let next): stage = .host(content, context, result, next)
        case .sending(_, let call): stage = .sending(content, call)
        case .planned(_, let write): stage = .planned(content, write)
        // A started write settles with the result the application returns.
        case .unprepared, .preparing, .writing, .confirmingUndo, .awaitingReset: break
        }
    }
}

// An operation begins only from a ready stage: a refused one changes nothing.
extension EditState {
    // `make` runs only after the ready check: a refused call records nothing.
    func beginHost(_ context: InputContext, then next: FollowUp, _ make: () -> (HostResult, Effect)) -> Effect? {
        guard case .ready(let content) = stage else { return nil }
        let (result, effect) = make()
        stage = .host(content, context, result, next)
        return effect
    }

    enum Sending { case sent, notReady, notThePreview }

    func send(_ request: Request, _ context: InputContext, then next: FollowUp) -> Sending {
        guard case .ready(let content) = stage else { return .notReady }
        let call = Exchange(request, context, then: next)
        if case .undo(let id) = request.kind {
            // The previewed mark alone carries what UNDO may take back (#339).
            guard case .recovering(let mark) = content, mark.original?.id == id else { return .notThePreview }
            stage = .confirmingUndo(mark, call)
        } else {
            stage = .sending(content, call)
        }
        return .sent
    }

    // The proposed request of this ID starts, if `admit` lets it.
    func startRequest(_ id: RequestID, admit: (Exchange) -> Bool) -> Exchange? {
        switch stage {
        case .sending(_, let call) where call.request.id == id && call.dispatch == .proposed,
             .confirmingUndo(_, let call) where call.request.id == id && call.dispatch == .proposed:
            guard admit(call) else { return nil }
            call.start()
            return call
        case .sending, .confirmingUndo, .planned, .writing, .ready, .preparing, .unprepared, .awaitingReset, .host:
            return nil
        }
    }

    func plan(_ plan: WritePlan, _ context: InputContext, then next: FollowUp) -> Bool {
        guard case .ready(let prior) = stage else { return false }
        stage = .planned(prior, PlannedWrite(plan, context, then: next, revision: revision))
        return true
    }

    // The planned write of this ordinal is issued, if `admit` lets it. What
    // it offers is worked out only then: that can retire candidates (#360).
    func issue(_ plan: WritePlan, admit: (PlannedWrite) -> Bool,
               offering: (EditPhase, PlannedWrite) -> EditPhase) -> PlannedWrite? {
        guard case .planned(let prior, let write) = stage, write.plan.ordinal == plan.ordinal,
              write.plan.verification != .undoPreview || prior.undoTarget != nil, admit(write) else { return nil }
        // `offering` retires candidates and the reservation; it never changes
        // the stage. Checking again after it could only refuse a write whose
        // presentation already went, as beginHost's `make` (#360).
        stage = .writing(previous: prior, offered: offering(prior, write), write, .running)
        return write
    }

    func callReturned(_ plan: WritePlan) {
        guard case .writing(let prior, let offered, let write, .running) = stage,
              write.plan.token == plan.token, write.plan.ordinal == plan.ordinal else { return }
        stage = .writing(previous: prior, offered: offered, write, .returned)
    }

    func prepare(_ context: InputContext) -> Bool {
        guard case .ready(let prior) = stage else { return false }
        stage = .preparing(prior, context)
        return true
    }
}

// How an awaited answer ends its stage. Core matches the answer to the stage
// first (Core.complete, #362); each transition ends only the stage of the
// operation or write it names, and changes nothing otherwise.
extension EditState {
    func prepared(_ succeeded: Bool, _ context: InputContext) -> Bool {
        guard case .preparing(let content, let awaiting) = stage, awaiting === context else { return false }
        stage = succeeded ? .ready(content) : .unprepared(content)
        if !succeeded { renewEvidence() }
        return true
    }

    // A host call, a request or an unissued write of this operation returned:
    // the edit is as before.
    func answered(_ context: InputContext) -> Bool {
        guard stage.context === context else { return false }
        switch stage {
        case .host, .sending, .confirmingUndo, .planned:
            stage = .ready(stage.content)
            return true
        case .ready, .unprepared, .preparing, .writing, .awaitingReset: return false
        }
    }

    // This write, once started, returned. A mark it left unproven is
    // returned, for Core to put into recovery with what expires with it;
    // the state lint checks that Core does (#360).
    func wrote(_ issued: PlannedWrite, _ result: WriteOutcome) -> Mark? {
        guard case .writing(let prior, let offered, let write, _) = stage, write === issued else { return nil }
        if write.plan.splitPrefix {
            switch result.prefixContinuation {
            case nil: stage = .ready(prior)
            case .unlocated: stage = .ready(.remainder(nil, RestWait(mark: prior.mark)))
            case .deferred, .immediate, .verify: stage = .ready(offered)
            }
        } else if result == .unconfirmed || result == .targetChanged, var mark = offered.mark ?? prior.mark {
            mark.anchored = true
            mark.questioned = true
            return mark
        } else {
            stage = .ready(offered)
        }
        return nil
    }
}

// What a ready mark becomes, each for its own evidence.
extension EditState {
    // The commit of the mark of this version was applied (AppliedCommit).
    // An unsent remainder still stands: the commit ends nothing of it.
    func committed(_ version: EditVersion?, leaving resting: Resting) {
        guard case .ready(let prior) = stage else { return }
        if case .remainder = prior { return }
        if let mark = prior.mark, mark.version != version { return }
        stage = .ready(.idle(resting))
    }

    // An empty mark was written: the edit ended with no commit, so nothing
    // to undo can come with its place.
    func emptied(at caret: DocumentRange?) {
        guard case .ready(.idle) = stage else { return }
        stage = .ready(.idle(caret.map { .caret($0) } ?? .unknown))
    }

    // An interrupted mark was ended at this range (Core.finishedLocalMark).
    func finished(at word: DocumentRange) {
        guard case .ready(.idle) = stage else { return }
        stage = .ready(.idle(.finished(word)))
    }

    // The mark of this version is no longer there (Core.endMark).
    func markEnded(_ version: EditVersion) {
        guard case .ready(let prior) = stage, prior.mark?.version == version else { return }
        stage = .ready(.idle(.unknown))
    }

    func retireDestination(occupied: Observation?) {
        guard case .ready(.remainder(_, var wait)) = stage else { return }
        if let occupied, let mark = wait.mark { wait.mark?.refusal = mark.refusal(after: occupied) }
        stage = .ready(.remainder(nil, wait))
    }

    func abandonRemainder() {
        guard case .ready(.remainder) = stage else { return }
        stage = .ready(.idle(.unknown))
    }

    func stoppedKey() {
        guard case .ready(let prior) = stage else { return }
        stage = .ready(prior.stoppingKey)
    }

    func reconcile(_ mark: Mark) {
        guard case .ready(let prior) = stage, prior.mark?.version == mark.version else { return }
        stage = .ready(.editing(mark))
    }

    // What a look showed of the mark (Core.routeSight).
    func changeMark(_ change: (inout Mark) -> Void) {
        guard case .ready(let prior) = stage else { return }
        stage = .ready(prior.changingMark(change))
    }

    // Only Core.enterRecovery calls this, as candidates and the reservation
    // expire with it (#237); the state lint checks the caller.
    func enterRecovery(_ mark: Mark) { stage = .ready(.recovering(mark)) }

    // A click moves the caret: what is shown or being prepared must be proven again.
    func requireProof() {
        switch stage {
        case .ready(let prior): stage = .ready(prior.requiringProof)
        case .preparing(let prior, let context): stage = .preparing(prior.requiringProof, context)
        default: break
        }
    }

    // Only Core.adopt calls this, with the evidence that met protection.
    func meetProtection() { stage = stage.meetingProtection }

    // A click in setMarkedText changes the next proof, not the result of
    // this write. Whether it was such a click is returned.
    func anchorWrittenMark() -> Bool {
        guard case .writing(let prior, .editing(var mark), let write, let call) = stage, !stage.isSplitting
        else { return false }
        mark.anchored = true
        mark.questioned = true
        mark.provenStart = nil
        stage = .writing(previous: prior, offered: .editing(mark), write, call)
        return true
    }
}

// What an operation leaves when it retires, and the field's own changes.
extension EditState {
    // Whether the hold of the field ends with the operation, and whether the
    // user went elsewhere: not in a second activation of the same field.
    enum Departure { case none, again, left }

    // What a retired operation leaves: what it began from, what a started
    // write offered, or a previewed Undo mark that no longer holds its original.
    var remaining: EditPhase {
        switch stage {
        case .ready(let prior), .awaitingReset(let prior), .unprepared(let prior),
             .preparing(let prior, _), .host(let prior, _, _, _), .sending(let prior, _),
             .planned(let prior, _):
            return prior
        case .writing(_, let offered, _, _):
            return offered
        case .confirmingUndo(var mark, _):
            mark.releaseOriginal()
            return .recovering(mark)
        }
    }

    // The retired operation's stage ends with what it leaves. A mark left to
    // be proven again is returned, for Core to put into recovery; the state
    // lint checks that Core does (#237, #360, #371).
    // The operation's evidence goes with it, whether or not another starts.
    func retire(_ departure: Departure) -> Mark? {
        let content = departure == .none ? remaining : remaining.afterLeaving(departing: departure == .left)
        renewEvidence()
        if case .recovering(let mark) = content { return mark }
        stage = .ready(content)
        return nil
    }

    // No SDK mutation to finish: reconcile before reusing this session.
    func awaitReset() { stage = .awaitingReset(stage.content) }

    // The field changed or went away: nothing of the old edit stays.
    func leaveField() { stage = .ready(.idle(.unknown)) }

    // A field comes back to the mark it left (Core.activate, #353).
    func restoreInterrupted(_ mark: Mark) { stage = .ready(.recovering(mark)) }
}
