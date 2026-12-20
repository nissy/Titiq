// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// Whether the SDK call of a started write is still on the stack.
enum SDKCall { case running, returned }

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

// What a commit IMK asks for does in the current stage (EditStage.submission).
enum Submission { case expireUndo, ignore, proceed }
// The stage of the one edit. Only EditState changes it, by its named
// transitions. Host queries carry the unchanged content until they return.
enum EditStage {
    case unprepared(EditPhase)
    case preparing(EditPhase, InputContext)
    case ready(EditPhase)
    case host(EditPhase, InputContext, HostResult, FollowUp)
    case sending(EditPhase, Exchange)
    case confirmingUndo(Mark, Exchange)
    case planned(EditPhase, PlannedWrite)
    case writing(previous: EditPhase, offered: EditPhase, PlannedWrite, SDKCall)
    case awaitingReset(EditPhase)

    var context: InputContext? {
        switch self {
        case .ready, .unprepared, .awaitingReset: return nil
        case .preparing(_, let context), .host(_, let context, _, _): return context
        case .sending(_, let exchange), .confirmingUndo(_, let exchange): return exchange.context
        case .planned(_, let write), .writing(_, _, let write, _): return write.context
        }
    }

    var content: EditPhase {
        switch self {
        case .ready(let phase), .awaitingReset(let phase), .host(let phase, _, _, _), .sending(let phase, _),
             .planned(let phase, _), .writing(let phase, _, _, _):
            return phase
        case .confirmingUndo(let mark, _): return .recovering(mark)
        case .preparing(let phase, _), .unprepared(let phase): return phase
        }
    }

    var completion: Completion? {
        switch self {
        case .ready, .unprepared, .awaitingReset: return nil
        case .sending(_, let call), .confirmingUndo(_, let call): return .request(call.request.id)
        case .planned(_, let write), .writing(_, _, let write, _): return .write(write.plan.ordinal)
        case .preparing: return .prepare
        case .host(_, _, let result, _):
            switch result {
            case .settings: return .settings
            case .observation: return .observation
            case .recovery: return .recovery
            case .checking: return .check
            case .selection: return .selection
            case .external: return .external
            case .presenting: return .presentation
            case .presentingCandidates(let request): return .candidates(request)
            case .scheduling(let id): return .schedule(id)
            }
        }
    }

    var started: Bool {
        switch self {
        case .sending(_, let call), .confirmingUndo(_, let call): return call.dispatch == .started
        case .writing, .host, .preparing: return true
        case .planned, .ready, .unprepared, .awaitingReset: return false
        }
    }

    var destination: WritePlan? {
        switch self {
        case .planned(_, let target), .writing(_, _, let target, _): return target.plan
        case .ready, .unprepared, .preparing, .awaitingReset, .host, .sending, .confirmingUndo: return nil
        }
    }

    // Reading back our own mark can activate the same field again.
    var isCheckingMark: Bool {
        switch self {
        case .host(let phase, _, .observation, _), .host(let phase, _, .checking, _), .planned(let phase, _):
            switch phase {
            case .editing, .away, .remainder(.some): return true
            case .idle, .recovering, .remainder(nil): return false
            }
        case .host, .ready, .unprepared, .preparing, .sending, .confirmingUndo, .writing, .awaitingReset:
            return false
        }
    }

    var isSplitting: Bool { destination?.splitPrefix == true || destination?.splitMark == true }
    // A commit write that is not inside its SDK call. A request then can come
    // from the user leaving the commit; one inside the call can be its echo.
    var commitOutsideItsCall: Bool {
        switch self {
        case .planned(_, let write), .writing(_, _, let write, .returned):
            return !write.plan.isMark && !isSplitting
        default: return false
        }
    }
    var blocksServer: Bool {
        if case .confirmingUndo = self { return true }
        guard let plan = destination else { return false }
        return !plan.isMark || isSplitting
    }
    // What a commit IMK asks for does in this stage (Core.submit).
    var submission: Submission {
        // The commit goes on. Its undo does not, as with the old controller.
        if commitOutsideItsCall { return .expireUndo }
        if blocksServer { return .ignore }
        if case .writing(_, let offered, _, _) = self {
            if offered.mark == nil { return .ignore }
        } else if content.mark == nil {
            return .expireUndo
        }
        switch self {
        case .awaitingReset, .sending: return .ignore
        default: return .proceed
        }
    }
    func needsResetOnDeparture(_ evidence: EditEvidence) -> Bool {
        switch self {
        case .sending(_, let call) where call.dispatch == .started:
            switch call.request.kind {
            case .testKey, .resetContext, .prepareUndo: return false
            case .key, .submit, .toggleKana, .commitRaw, .turnOn, .turnOff, .mode, .correct, .callback,
                 .candidate, .reconvert, .undo: return true
            }
        case .confirmingUndo, .awaitingReset: return true
        case .planned(_, let target):
            return evidence.reply != nil && target.plan.verification != .undoPreview
        case .writing: return isSplitting
        case .ready, .host, .preparing, .unprepared, .sending: return false
        }
    }
}

// Core holds the one EditState as a private `let`: no copy or new value can
// stand in for it, so the revision only goes forward (#328, #360). The stage
// changes only by the transitions below, each named for what allows it.
@MainActor
final class EditState {
    private(set) var stage = EditStage.ready(.idle(nil))
    var evidence: EditEvidence
    var mode: InputMode
    var returnMode: InputMode?
    var pendingTap: (KeyKind, UInt64)?
    // Only advance changes it, after expiring Undo: private even to Core (#328, #360).
    private(set) var revision: UInt32 = 0

    init(mode: InputMode) {
        self.mode = mode
        evidence = EditEvidence(previousMode: mode)
    }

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

// How an awaited answer ends its stage. Core calls these only after matching
// the answer to the stage (Core.complete, #362).
extension EditState {
    func prepared(_ succeeded: Bool) {
        guard case .preparing(let content, _) = stage else { return }
        stage = succeeded ? .ready(content) : .unprepared(content)
    }

    // A host call, a request or an unissued write returned: the edit is as before.
    func answered() {
        switch stage {
        case .host, .sending, .confirmingUndo, .planned: stage = .ready(stage.content)
        case .ready, .unprepared, .preparing, .writing, .awaitingReset: break
        }
    }

    // A write that started returned. A mark it left unproven is returned, for
    // Core to put into recovery with what expires with it.
    func wrote(_ result: WriteOutcome) -> Mark? {
        guard case .writing(let prior, let offered, let write, _) = stage else { return nil }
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
    func committed(_ version: EditVersion?, undo: Committed?) {
        guard case .ready(let prior) = stage else { return }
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
    // be proven again is returned, for Core to put into recovery (#237, #371).
    func retire(leaving: Bool) -> Mark? {
        let content = leaving ? remaining.afterLeaving : remaining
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
