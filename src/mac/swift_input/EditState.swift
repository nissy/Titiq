// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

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

    fileprivate init(_ plan: WritePlan, _ context: InputContext, then next: FollowUp, revision: UInt32) {
        self.plan = plan
        self.context = context
        self.next = next
        self.revision = revision
    }
}

// What the current operation has learnt about the field. A class only
// EditState makes, and only at the operation's ends (renewEvidence): no
// saved copy can stand in for it, so a field once seen protected stays so
// for the operation (#257, #360).
@MainActor
final class EditEvidence {
    // Two facts with different lifetimes (#257). `privacy` decides what may
    // be read, sent or learnt: once the operation met protection it stays
    // private. `protection` is the field as last seen, which a write must
    // match. Both change only through `adopt`.
    private(set) var privacy = Protection.normal
    private(set) var protection = Protection.normal
    func adopt(_ seen: Protection) {
        protection = seen
        if seen == .protected { privacy = .protected }
    }

    // The evidence a split write rests on. Once invalidated by a change of
    // protection it never returns within the operation.
    enum Access { case unobserved, valid(TitiqSplitAccess), invalidated }
    var access = Access.unobserved
    var invalidated: Bool {
        if case .invalidated = access { return true }
        return false
    }
    var splitPath: TitiqSplitPath {
        guard case .valid(let initial) = access else { return .blocked }
        return TitiqSplitPathForWrite(initial, protection == .protected)
    }
    var selection: DocumentRange?
    var documentLength: Int?
    // A new reply drops the proof that belonged to the previous one.
    var reply: Reply? { didSet { continuedList = nil } }
    // The shown list a correction poll proved this reply continues
    // (continuingSuggestion). Set after the reply it belongs to.
    var continuedList: ListID?
    var selected: SelectedText?
    var doubleTap = false
    var restoring = false
    var typingTarget: TypingTarget?
    var protectedMark: DocumentRange?
    var modeTarget: InputMode?
    var correctionLength: UInt32 = 0
    var reconversionCallback: Reply.Callback?
    var retryTap = false
    var previousMode: InputMode
    var registering = false

    fileprivate init(previousMode: InputMode) { self.previousMode = previousMode }
}

// Core holds the one EditState as a private `let`: no copy or new value can
// stand in for it, so the revision only goes forward (#328, #360). The stage
// changes only by the transitions below, each named for what allows it.
@MainActor
final class EditState {
    private(set) var stage = EditStage.ready(.idle(nil))
    // Renewed only at an operation's ends (renewEvidence, #360).
    private(set) var evidence: EditEvidence
    var mode: InputMode
    var returnMode: InputMode?
    var pendingTap: (KeyKind, UInt64)?
    // Only advance changes it, after expiring Undo: private even to Core (#328, #360).
    private(set) var revision: UInt32 = 0

    init(mode: InputMode) {
        self.mode = mode
        evidence = EditEvidence(previousMode: mode)
    }

    // A new operation starts, or one ended: what was learnt goes with it.
    // The state lint names the callers (#360).
    func renewEvidence() { evidence = EditEvidence(previousMode: mode) }

    // The caret may no longer follow our last commit. Anything that began
    // before this must not restore text, or count as half of a Kana pair.
    func advance() {
        expireUndo()
        if case (.kana, _)? = pendingTap { pendingTap = nil }
        revision &+= 1
    }

    // A pending query or request carries the same committed word. Expire it
    // there too: each remaining step stops on its own without a target.
    func expireUndo() {
        guard stage.content.undoTarget != nil else { return }
        switch stage {
        case .ready: stage = .ready(.idle(nil))
        case .host(_, let context, let result, let next): stage = .host(.idle(nil), context, result, next)
        case .sending(_, let call): stage = .sending(.idle(nil), call)
        case .planned(_, let write): stage = .planned(.idle(nil), write)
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
        if write.plan.splitPrefix && result == .unlocatedPrefix {
            stage = .ready(.remainder(nil))
        } else if write.plan.splitPrefix {
            stage = .ready(result == .unconfirmed ? prior : offered)
        } else if result == .unconfirmed || result == .targetChanged, var mark = offered.mark ?? prior.mark {
            mark.anchored = true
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
    func committed(_ version: EditVersion?, undo: Committed?) {
        guard case .ready(let prior) = stage else { return }
        if case .remainder = prior { return }
        if let mark = prior.mark, mark.version != version { return }
        stage = .ready(.idle(undo))
    }

    // The mark of this version is no longer there (Core.endMark).
    func markEnded(_ version: EditVersion) {
        guard case .ready(let prior) = stage, prior.mark?.version == version else { return }
        stage = .ready(.idle(nil))
    }

    func abandonRemainder() {
        guard case .ready(.remainder) = stage else { return }
        stage = .ready(.idle(nil))
    }

    func reconcile(_ mark: Mark) {
        guard case .ready(let prior) = stage, prior.mark?.version == mark.version else { return }
        stage = .ready(.editing(mark))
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

    // A click in setMarkedText changes the next proof, not the result of
    // this write. Whether it was such a click is returned.
    func anchorWrittenMark() -> Bool {
        guard case .writing(let prior, .editing(var mark), let write, let call) = stage, !stage.isSplitting
        else { return false }
        mark.anchored = true
        stage = .writing(previous: prior, offered: .editing(mark), write, call)
        return true
    }
}

// What an operation leaves when it retires, and the field's own changes.
extension EditState {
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
    func retire(leaving: Bool) -> Mark? {
        let content = leaving ? remaining.afterLeaving : remaining
        renewEvidence()
        if case .recovering(let mark) = content { return mark }
        stage = .ready(content)
        return nil
    }

    // No SDK mutation to finish: reconcile before reusing this session.
    func awaitReset() { stage = .awaitingReset(stage.content) }

    // The field changed or went away: nothing of the old edit stays.
    func leaveField() { stage = .ready(.idle(nil)) }

    // A field comes back to the mark it left (Core.activate, #353).
    func restoreInterrupted(_ mark: Mark) { stage = .ready(.recovering(mark)) }
}
