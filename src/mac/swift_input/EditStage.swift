// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Whether the SDK call of a started write is still on the stack.
enum SDKCall { case running, returned }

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

    // An undo being confirmed has a proven place.
    var meetingProtection: EditStage {
        switch self {
        case .unprepared(let phase): return .unprepared(phase.meetingProtection)
        case .preparing(let phase, let context): return .preparing(phase.meetingProtection, context)
        case .ready(let phase): return .ready(phase.meetingProtection)
        case .host(let phase, let context, let result, let next):
            return .host(phase.meetingProtection, context, result, next)
        case .sending(let phase, let call): return .sending(phase.meetingProtection, call)
        case .planned(let phase, let write): return .planned(phase.meetingProtection, write)
        case .writing(let prior, let offered, let write, let call):
            return .writing(previous: prior.meetingProtection, offered: offered.meetingProtection, write, call)
        case .awaitingReset(let phase): return .awaitingReset(phase.meetingProtection)
        case .confirmingUndo: return self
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
            case .editing, .away, .remainder(.some, _): return true
            case .idle, .recovering, .remainder(nil, _): return false
            }
        case .host, .ready, .unprepared, .preparing, .sending, .confirmingUndo, .writing, .awaitingReset:
            return false
        }
    }

    // The field is being prepared, or could not be: nothing that needs a
    // prepared field may start.
    var preparingField: Bool {
        if case .preparing = self { return true }
        if case .unprepared = self { return true }
        if case .sending(_, let call) = self, case .activate = call.context.trigger { return true }
        return false
    }

    // During the SDK call the field can still contain the former mark or
    // already show the offered one. Either can include a committed prefix.
    var writingHeld: Bool {
        guard case .writing(let prior, let offered, _, _) = self else { return false }
        return (prior.mark?.held ?? 0) > 0 || (offered.mark?.held ?? 0) > 0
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
    // Once retired, only a call that may be inside the application, or an undo
    // being confirmed, holds the field (#371). A write without its permit only
    // reads, and can get no permit any more (#258).
    var blocksOnceRetired: Bool {
        if case .planned = self { return false }
        return blocksServer
    }
    // What a key finds that comes before an answer is written (#258).
    @MainActor
    func unwritten(_ evidence: EditEvidence) -> Unwritten {
        if owesReadingReset(evidence) { return .endsFirst }
        if let selected = evidence.selected {
            guard holdsReading(evidence) else { return .none }
            return mayCommitSelection(evidence) ? .commits : .converts(selected)
        }
        switch self {
        case .confirmingUndo: return .commits
        case .planned(.remainder, _): return .none
        case .planned(let prior, let write):
            return unwrittenMark(write, prior, evidence)
        case .host(_, _, .external, .applyReply): return evidence.outOfStep ? .endsFirst : .none
        case .unprepared, .preparing, .ready, .host, .sending, .writing, .awaitingReset:
            return .none
        }
    }

    // A key may inherit the converter's reading, never the old write permit.
    // An initial mark lacks a visible range. Carry only its original caret.
    @MainActor
    private func unwrittenMark(_ write: PlannedWrite, _ prior: EditPhase, _ evidence: EditEvidence) -> Unwritten {
        let plan = write.plan
        if plan.verification == .undoPreview { return .none }
        guard plan.isMark else { return .endsFirst }
        guard evidence.outOfStep else { return .none }
        if case .idle = prior, case .key(.character) = write.context.trigger,
           case .noMark = plan.target, plan.verification == .initial,
           case .mark(let text, _) = plan.action, !text.isEmpty, plan.held == 0,
           plan.recovery == nil, !plan.plannedAgain, !plan.splitMark,
           evidence.privacy == .normal, !evidence.invalidated,
           let caret = plan.anchor?.original, caret.length == 0 {
            return .initial(caret, revision: write.context.revision)
        }
        return plan.goesOn(from: prior) && !evidence.invalidated ? .goesOn : .endsFirst
    }

    // The session may hold the reading of the selection to be converted,
    // and the field does not show it yet (#400).
    @MainActor
    private func holdsReading(_ evidence: EditEvidence) -> Bool {
        switch self {
        case .sending(_, let call): return evidence.outOfStep || call.dispatch == .started
        case .planned(.remainder, _): return false
        case .host(_, _, .observation, _), .host(_, _, .checking, _), .host(_, _, .external, .applyReply), .planned:
            return evidence.outOfStep
        case .unprepared, .preparing, .ready, .host, .confirmingUndo, .writing, .awaitingReset: return false
        }
    }
    // A key sent on from the reading may commit it, as Return does. The
    // session then holds nothing more, and only this answer has the text.
    @MainActor
    private func mayCommitSelection(_ evidence: EditEvidence) -> Bool {
        if case .sending(_, let call) = self, call.dispatch == .started {
            if case .reconvert = call.request.kind { return false }
            return true
        }
        return evidence.reply?.result?.text.isEmpty == false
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

    // While the first reading is invisible, another interruption also
    // retires the key bound to it. A started write owns its usual result.
    @MainActor
    private func owesReadingReset(_ evidence: EditEvidence) -> Bool {
        if case .writing = self { return false }
        if evidence.initialCaret != nil { return true }
        // When a click or another key retires the operation, the next
        // reset owns the obligation even though the caret is gone.
        guard case .sending(.idle, let call) = self, call.dispatch == .proposed,
              case .resetContext = call.request.kind else { return false }
        if case .activate = call.context.trigger { return false }
        return true
    }

    @MainActor
    func needsResetOnDeparture(_ evidence: EditEvidence) -> Bool {
        if owesReadingReset(evidence) { return true }
        if evidence.selected != nil, holdsReading(evidence) { return true }
        switch self {
        case .sending(_, let call) where call.dispatch == .started:
            return call.request.kind.changesSession
        case .confirmingUndo, .awaitingReset: return true
        // A preview starts from a field in step, whatever this operation sent
        // before it: an undo the converter asks for follows its own answer.
        case .planned(_, let write):
            return evidence.outOfStep && write.plan.verification != .undoPreview
        // A conversion's answer waits for its selection to be compared, or
        // for its page to be opened, before it is written. Any other host
        // call comes before a request or after the write (#399).
        case .host(_, _, .checking(.afterSelection), _), .host(_, _, .external, .applyReply):
            return evidence.outOfStep
        // A write that ends with a reset owes it even if the operation retires
        // inside the call: its answer no longer comes back here (#399).
        case .writing(_, _, let write, _):
            if case .reset = write.next { return true }
            return isSplitting
        case .ready, .host, .preparing, .unprepared, .sending: return false
        }
    }

    // A write planned or permitted but not yet started, outside a split: a
    // departure can leave it for the next owner's reset (Core.deactivate).
    var holdsUnissuedWrite: Bool { destination != nil && !started && !isSplitting }

    // What a second activation of the same field means here
    // (Core.repeatActivation). A field not prepared, or a typed request bound
    // to its own insertion point, is prepared again. An undo preview being
    // written is revoked. Otherwise the activation only moves the context on,
    // except while a mark is being checked (#360).
    var repeatActivation: RepeatActivation {
        switch self {
        case .unprepared, .awaitingReset: return .prepareAgain
        case .sending(_, let call) where call.request.typingTarget != nil: return .prepareAgain
        case .writing(_, let offered, let write, _) where write.plan.verification == .undoPreview:
            // A preview with no mark has nothing to withdraw.
            guard let mark = offered.mark else { return .hold }
            return .revoke(mark)
        case .ready, .preparing, .host, .sending, .confirmingUndo, .planned, .writing:
            return isCheckingMark ? .hold : .advance
        }
    }
}

extension EditStage {
    // What a second user edit owes this stage before it may go on
    // (Core.beginReplacement). A stage not prepared, still preparing or
    // awaiting its reset declines without any change; a ready one goes on
    // without retiring anything; any other retires its operation first
    // (#360).
    @MainActor
    func replacement(_ evidence: EditEvidence) -> ReplacementPlan {
        switch self {
        case .unprepared, .preparing, .awaitingReset: return .decline
        case .ready: return .keep
        case .host: return .retire(then: .proceed)
        case .sending(_, let call):
            // Only a request bound to a different insertion point must stop
            // typing here. An ordinary new key belongs to this same session.
            return .retire(then: call.request.typingTarget != nil && call.dispatch == .started ? .detach : .proceed)
        case .confirmingUndo: return .retire(then: .detach)
        case .planned:
            if isSplitting || needsResetOnDeparture(evidence) { return .retire(then: .detach) }
            return .retire(then: blocksServer ? .reset : .proceed)
        case .writing:
            if isSplitting { return .retire(then: .detach) }
            return .retire(then: blocksServer ? .reset : .proceed)
        }
    }

    // What the key of an operation retired in this stage gets. An outstanding
    // SDK query has not handled a new character. A dispatched key, a write,
    // or an unresolved replacement cannot be replayed natively.
    @MainActor
    func retiredAnswer(_ evidence: EditEvidence, byKey: Bool) -> ExecutionLedger.Answer {
        let answer = dispositionOnRetirement(evidence)
        guard byKey, answer == .passThrough, let frame = context, frame.disposition == nil,
              case .key = frame.trigger, frame.delegationRisk != .none
        else { return .decided(answer) }
        return .overtaken(frame.delegationRisk)
    }

    @MainActor
    private func dispositionOnRetirement(_ evidence: EditEvidence) -> Disposition {
        // A third key can already have placed its own mark when this
        // observation returns. Native replay would replace that mark.
        if owesReadingReset(evidence) { return .consumed }
        if let answer = context?.disposition { return answer }
        if case .remainder = content { return .consumed }
        guard content.mark == nil, evidence.reply == nil, evidence.typingTarget == nil,
              evidence.selected == nil else { return .consumed }
        switch self {
        case .host(_, _, .observation, _): return .passThrough
        case .sending(_, let call) where call.dispatch == .proposed:
            if case .key = call.request.kind { return .passThrough }
            if case .testKey = call.request.kind { return .passThrough }
        case .ready, .host, .sending, .writing, .planned, .preparing,
             .unprepared, .confirmingUndo, .awaitingReset: break
        }
        return .consumed
    }
}

// What a new user edit owes the server before it may go on (Admission.swift).
enum Replacement { case proceed, reset, detach, decline }

// How a stage meets a new user edit (EditStage.replacement).
enum ReplacementPlan {
    case decline
    case keep
    case retire(then: Obligation)

    // What a replacement that retired the operation owes the server.
    enum Obligation {
        case proceed, reset, detach
        var replacement: Replacement {
            switch self {
            case .proceed: return .proceed
            case .reset: return .reset
            case .detach: return .detach
            }
        }
    }
}

// An answer not yet written, for a key that overtakes it (EditStage.unwritten).
// goesOn: the reading the session holds is the one of the mark shown, and the
// key continues it. endsFirst: the text shown ends, the session is reset and
// the key starts anew.
// initial: only another character at this same caret can take over.
// converts: it holds the reading of a selection, to be compared first.
// commits: a selection (#400) or Undo preview (#258) awaits confirmation.
// Delegating the key would replace the entire selection or preview.
enum Unwritten {
    case none, goesOn, endsFirst, commits, converts(Conversion)
    case initial(DocumentRange, revision: UInt32)
}

// What a second activation of the same field does (EditStage.repeatActivation).
enum RepeatActivation {
    case prepareAgain
    case revoke(Mark)
    case advance
    case hold
}
