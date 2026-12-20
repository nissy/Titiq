// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

struct Permit: ~Copyable {
    let plan: WritePlan
    private let returned: () -> Void
    fileprivate init(_ plan: WritePlan, returned: @escaping () -> Void) {
        self.plan = plan
        self.returned = returned
    }

    // Run the one SDK call for this write. Core learns when it has returned:
    // only that separates a request the call itself caused from a later one.
    consuming func call<Result>(_ body: (WritePlan) throws -> Result) rethrows -> Result {
        defer { returned() }
        return try body(plan)
    }
}

@MainActor
final class Core {
    private(set) var settings: InputSettings
    private(set) var capabilities: FieldCapabilities = []
    private(set) var owner: Owner?
    private(set) var active = false
    private let state: EditState
    // The one candidate record, never replaced (CandidateDisplay, #370).
    private let candidates = CandidateDisplay()
    // Other files read and clear it; only reserve makes one, with its timer (#360).
    private let reservations = CallbackReservation()
    var reservation: CallbackReservation.Pending? { reservations.pending }
    func clearReservation() { reservations.clear() }
    func reserve(_ callback: Reply.Callback, due: UInt64, _ frame: InputContext) -> Step {
        awaitHost(frame) {
            let timer = reservations.reserve(frame.token, ReservationID(number()), callback, due: due,
                                             edit: phase.mark?.version)
            return (.scheduling(timer.id), .schedule(frame.token, timer))
        }
    }
    var phase: EditPhase { state.stage.content }
    var holdsCandidates: Bool { !candidates.isEmpty }
    #if TITIQ_SWIFT_TRACE
    var traceState: String {
        let stage = Mirror(reflecting: state.stage).children.first?.label ?? "unknown"
        let content: String
        switch phase {
        case .idle: content = "idle"
        case .editing: content = "editing"
        case .away: content = "away"
        case .recovering: content = "recovering"
        case .remainder(nil): content = "unlocated"
        case .remainder(.some): content = "remainder"
        }
        let operation = state.stage.context?.token.operation.rawValue ?? 0
        let field = owner?.field.rawValue ?? 0, activation = owner?.activation.rawValue ?? 0
        return "field=\(field) activation=\(activation) op=\(operation) state=\(stage)/\(content)"
    }
    #endif
    private var ledger = ExecutionLedger()
    private(set) var interrupted: [FieldID: Mark] = [:]

    var facts: EditEvidence {
        get { state.evidence }
        set { state.evidence = newValue }
    }
    var mode: InputMode {
        get { state.mode }
        set { state.mode = newValue }
    }
    var returnMode: InputMode? {
        get { state.returnMode }
        set { state.returnMode = newValue }
    }
    // The last list offered, to redraw or withdraw it, whether or not it
    // authorizes candidate actions (shownCandidates).
    var candidate: (ListID, Reply)? { candidates.offered }

    // The list that authorizes candidate actions in this activation, and
    // the operation that showed it, where a renderer choice is delivered.
    var candidateTarget: CandidateDisplay.Shown? {
        guard active, let shown = candidates.shown, owner == shown.token.owner else { return nil }
        return shown
    }
    func shownCandidates(for token: Token) -> (ListID, Reply)? {
        candidateTarget.flatMap { $0.token.owner == token.owner ? ($0.list, $0.reply) : nil }
    }

    // The hold of the field ends: no list of it authorizes actions, before
    // anything else runs (Executor.leave).
    func leaveCandidates() { candidates.leave() }

    func requestCandidates(_ list: ListID, _ reply: Reply, _ context: InputContext, then next: FollowUp) -> Step {
        candidates.request(context.token, list, reply) { request in
            let display = Presentation.showCandidates(request, live: settings.liveConversion,
                                                      edit: phase.mark?.version.edit, held: phase.mark?.held ?? 0)
            return awaitHost(context, then: next) {
                (.presentingCandidates(request.id), .present(context.token, display))
            }
        }
    }

    func stageCandidates(_ reply: Reply?) { candidates.stage(reply) }

    var candidateReply: Reply? { candidates.reply }

    func withdrawCandidates() -> Presentation {
        return hide(candidates.withdraw() ?? ListID(number()))
    }

    // The list expired when the mark entered recovery (enterRecovery); hide
    // its window once.
    func hideRecoveredCandidates(_ frame: InputContext, then next: FollowUp) -> Step {
        guard candidates.list != nil else { return advance(frame, next) }
        return awaitHost(frame, then: next) { (.presenting, .present(frame.token, withdrawCandidates())) }
    }

    // A hidden window keeps the direction of a mark that continues (#259).
    func hide(_ list: ListID) -> Presentation {
        .hideCandidates(list, edit: phase.mark?.version.edit)
    }

    var revision: UInt32 { state.revision }
    private var sequence: UInt64 = 0

    init(settings: InputSettings = InputSettings(mode: .hiragana, liveConversion: false,
                                                correctionContext: false, yenAsBackslash: false)) {
        self.settings = settings
        state = EditState(mode: settings.mode)
    }

    func number() -> UInt64 {
        sequence += 1
        return sequence
    }

    func isCurrent(_ token: Token) -> Bool {
        state.stage.context?.token == token && owner == token.owner
    }

    func cancelTap() { state.pendingTap = nil }

    // Count a press once the previous mark is settled, as that can change
    // the context too.
    func tap(_ key: KeyKind, _ context: InputContext) {
        if let (last, time) = state.pendingTap {
            facts.doubleTap = key == last && context.time >= time && context.time - time < 500_000_000
        }
        state.pendingTap = facts.doubleTap ? nil : (key, context.time)
        context.revision = revision
    }

    func advanceContext() { state.advance() }

    func expireUndo() { state.expireUndo() }

    // Only the matching write callback can produce this receipt. A server
    // reset has no authority to settle a host write.
    struct AppliedCommit {
        fileprivate let owner: Owner
        fileprivate let version: EditVersion?
        fileprivate init?(_ plan: WritePlan, _ outcome: WriteOutcome, prior: EditPhase) {
            guard case .commit = plan.action, !plan.splitPrefix,
                  outcome == .confirmed || outcome == .insertedAtEnd || outcome == .unlocatedPrefix
            else { return nil }
            owner = plan.token.owner
            version = prior.mark?.version
        }
    }

    func commitApplied(_ receipt: AppliedCommit, undo: Committed? = nil) {
        guard receipt.owner == owner else { return }
        state.committed(receipt.version, undo: undo)
    }

    // A report with no mark ends the mark it was read for: the stage
    // forgets that mark if it still stands. Whether the report showed no
    // mark is returned; the check and the change are one step (#370).
    func endMark(_ report: ObservedRange, for mark: Mark) -> Bool {
        guard EditProof.noMark(report) else { return false }
        state.markEnded(mark.version)
        return true
    }

    // Only the current field's unsent suffix can be abandoned. There is
    // no exit for a pending write or an unresolved application mark here.
    private struct UnsentRemainder {
        let context: InputContext
        @MainActor init?(_ context: InputContext, in core: Core) {
            guard context.token.owner == core.owner, case .ready(.remainder) = core.state.stage else {
                return nil
            }
            self.context = context
        }
    }

    private func abandon(_ proof: UnsentRemainder, then next: FollowUp) -> Step {
        state.abandonRemainder()
        return discardSession(proof.context, then: next)
    }

    private func detachAfterInterruption(_ frame: InputContext) -> Step {
        guard let proof = UnsentRemainder(frame, in: self) else { return discardSession(frame) }
        return abandon(proof, then: .finish)
    }

    func discardRemainder(_ frame: InputContext) -> Step {
        guard let proof = UnsentRemainder(frame, in: self) else { return finish(frame) }
        // Native navigation can put the caret back. Any other unhandled
        // action can change the text without changing the document length.
        if frame.key == .arrow, case .remainder(.some) = phase {
            frame.disposition = .passThrough
            return finish(frame)
        }
        if case .mode = frame.trigger { return abandon(proof, then: .route) }
        switch frame.key {
        case .escape: return abandon(proof, then: .finish)
        case .character, .shiftCharacter, .backslash:
            facts.selection = nil
            return abandon(proof, then: .observeFreshKey)
        case .eisu, .kana: return abandon(proof, then: .route)
        case nil, .space, .return, .delete, .other, .directCommand, .tab, .unmapped, .arrow:
            frame.disposition = .passThrough
            return abandon(proof, then: .finish)
        }
    }

    func reconciled(_ mark: Mark) { state.reconcile(mark) }

    func recover(_ mark: Mark) {
        guard case .ready(let prior) = state.stage, prior.mark?.version == mark.version else { return }
        enterRecovery(mark)
    }

    // Every move of a mark into recovery comes here (#237). A mark that must
    // be proven again cannot be committed by an older candidate action or a
    // reserved callback, so both expire with it. The window itself is hidden
    // before the operation ends: by Recovery.hideRecoveredCandidates, or else
    // by finish, which hides a staged list that has no new reply.
    private func enterRecovery(_ mark: Mark) {
        state.enterRecovery(mark)
        stageCandidates(nil)
        reservations.clear()
    }

    // `make` runs only after the ready check: a refused call records nothing.
    func awaitHost(_ context: InputContext, then next: FollowUp = .finish, _ make: () -> (HostResult, Effect)) -> Step {
        guard let effect = state.beginHost(context, then: next, make) else { return denied(context) }
        return .perform(effect)
    }

    func request(_ request: Request, _ context: InputContext, then next: FollowUp) -> Step {
        switch state.send(request, context, then: next) {
        case .sent: return .perform(.send(request))
        case .notReady: return denied(context)
        case .notThePreview: return finish(context)
        }
    }

    func beginRequest(_ request: Request) -> Bool {
        guard isCurrent(request.token), let call = state.startRequest(request.id, admit: { call in
            if case .reconvert = call.request.kind { return continues(call.context) }
            return true
        }) else { return false }
        guard case .sending = state.stage else { return true }
        if case .correct = call.request.kind { reservations.clear() }
        // The context met protection while it was read: the field was
        // seen protected, so this is the operation's change (#257).
        if request.context.text == .protected, facts.privacy == .normal {
            invalidateAccess(.protected)
        }
        return true
    }

    func propose(_ plan: WritePlan, _ context: InputContext, then next: FollowUp) -> Step {
        guard state.plan(plan, context, then: next) else { return denied(context) }
        return .perform(.write(plan))
    }

    func issuePermit(_ plan: WritePlan) -> WriteAuthorization {
        guard isCurrent(plan.token), !ledger.blocks(plan.token.owner),
              let write = state.issue(plan, admit: { facts.selected == nil || continues($0.context) },
                                      offering: { interruptionTarget($1.plan, $0, $1.context) })
        else { return .rejected }
        return .issued(Permit(write.plan) { [weak self] in self?.state.callReturned(plan) })
    }

    func observeLength(_ length: Int?, for token: Token) {
        if isCurrent(token) { facts.documentLength = length }
    }

    func invalidateAccess(_ protection: Protection) {
        facts.access = .invalidated
        facts.adopt(protection)
        facts.selection = nil
        facts.documentLength = nil
        expireUndo()
    }

    func finish(_ context: InputContext) -> Step {
        if active && mode != facts.previousMode { return showMode(context, then: .finish) }
        if active && candidates.awaitsWithdrawal {
            return awaitHost(context) { (.presenting, .present(context.token, withdrawCandidates())) }
        }
        if facts.retryTap && state.pendingTap == nil && continues(context) { state.pendingTap = (.kana, context.time) }
        if let elapsed = reservations.takeElapsed(edit: phase.mark?.version), active {
            return reserve(elapsed.callback, due: elapsed.due, context)
        }
        facts = EditEvidence(previousMode: mode)
        return context.key == nil ? .idle : .finish(context.disposition ?? .consumed)
    }

    private func denied(_ context: InputContext) -> Step {
        context.key == nil ? .idle : .finish(context.disposition ?? .passThrough)
    }

    // A real departure and a second activation of the current field have
    // different evidence. Only departure can detach an in-progress write.
    private func leaveOwner() -> Bool {
        let detach = state.stage.needsResetOnDeparture(facts) || hasRemainder
        // Never hand an old key to the application in a different field.
        retire(answer: state.stage.context?.disposition ?? .consumed)
        adopt(leaving: true)
        // A list authorizes actions only within its activation (#238).
        candidates.leave()
        facts = EditEvidence(previousMode: mode)
        return detach
    }

    private func revokePreview(_ offered: EditPhase) {
        guard case .writing(_, _, let write, _) = state.stage,
              write.plan.verification == .undoPreview, var mark = offered.mark else { return }
        retire(answer: .consumed)
        mark.anchored = true
        enterRecovery(mark)
        facts = EditEvidence(previousMode: mode)
        advanceContext()
    }

    // An outstanding SDK query has not handled a new character. A dispatched
    // key, a write, or an unresolved replacement cannot be replayed natively.
    private func retiredAnswer() -> Disposition {
        if let answer = state.stage.context?.disposition { return answer }
        guard phase.mark == nil, !hasRemainder, facts.reply == nil,
              facts.typingTarget == nil else { return .consumed }
        switch state.stage {
        case .host(_, _, .observation, _): return .passThrough
        case .sending(_, let call) where call.dispatch == .proposed:
            if case .key = call.request.kind { return .passThrough }
            if case .testKey = call.request.kind { return .passThrough }
        case .ready, .host, .sending, .writing, .planned, .preparing,
             .unprepared, .confirmingUndo, .awaitingReset: break
        }
        return .consumed
    }

    // Only a second user edit can replace a live query. The return value
    // specifies the server obligation before that edit may proceed.
    private enum Replacement { case proceed, reset, detach, decline }

    private func beginReplacement() -> Replacement {
        let next: Replacement
        switch state.stage {
        case .unprepared, .preparing, .awaitingReset: return .decline
        case .ready: return .proceed
        case .host: next = .proceed
        case .sending(_, let call):
            // Only a request bound to a different insertion point must stop
            // typing here. An ordinary new key belongs to this same session.
            next = call.request.typingTarget != nil && call.dispatch == .started ? .detach : .proceed
        case .confirmingUndo: next = .detach
        case .planned:
            if state.stage.isSplitting || state.stage.needsResetOnDeparture(facts) {
                next = .detach
            } else {
                next = state.stage.blocksServer ? .reset : .proceed
            }
        case .writing:
            if state.stage.isSplitting {
                next = .detach
            } else {
                next = state.stage.blocksServer ? .reset : .proceed
            }
        }
        retire(answer: retiredAnswer())
        adopt(leaving: false)
        return next
    }

    private func click(_ target: Owner, _ now: UInt64) -> Step {
        state.pendingTap = nil
        // A click in setMarkedText changes the next proof, not the result
        // of this write. Preserve the outstanding permit and its completion.
        if state.anchorWrittenMark() {
            advanceContext()
            return .idle
        }
        switch state.stage {
        case .preparing:
            anchorClick()
            return .idle
        case .unprepared, .awaitingReset: return .idle
        case .sending where preparingOwner: return .idle
        case .ready, .host, .sending, .confirmingUndo, .planned, .writing: break
        }
        let busy = state.stage.context != nil
        let needsReset = state.stage.needsResetOnDeparture(facts)
        let interrupted = beginReplacement()
        guard case .ready = state.stage else { return .idle }
        anchorClick()
        if needsReset && !hasRemainder {
            if case .detach = interrupted, let mark = phase.mark { recover(mark) }
            return discardSession(start(target, .click, now))
        }
        guard !busy, candidate != nil else { return busy ? hideExpired(target, now) : .idle }
        return redisplay(start(target, .click, now))
    }

    private func start(_ target: Owner, _ trigger: Trigger, _ time: UInt64) -> InputContext {
        let token = Token(owner: target, operation: OperationID(number()), edit: phase.mark?.version)
        facts = EditEvidence(previousMode: mode)
        return InputContext(token: token, trigger: trigger, time: time, revision: revision)
    }

    private func detachUnfinishedEdit(_ context: InputContext) -> Step {
        if var mark = phase.mark {
            mark.anchored = true
            recover(mark)
            return discardSession(context)
        }
        return detachAfterInterruption(context)
    }

    func prepare(_ context: InputContext) -> Step {
        guard state.prepare(context) else { return denied(context) }
        return .perform(.prepare(context.token))
    }

    private var preparingOwner: Bool {
        if case .preparing = state.stage { return true }
        if case .unprepared = state.stage { return true }
        if case .sending(_, let call) = state.stage, case .activate = call.context.trigger { return true }
        return false
    }

    // A duplicate activation does not prove anything about the mark. In
    // particular never inspect it halfway through setMarkedText. The caret
    // may have left our last commit, though. Return false to prepare again.
    private func repeatActivation() -> Bool {
        switch state.stage {
        case .unprepared, .awaitingReset: return false
        case .sending(_, let call) where call.request.typingTarget != nil: return false
        case .writing(_, let offered, let write, _) where write.plan.verification == .undoPreview:
            revokePreview(offered)
        case .ready, .preparing, .host, .sending, .confirmingUndo, .planned, .writing:
            if !state.stage.isCheckingMark { advanceContext() }
        }
        return true
    }

    // `live` is every field of this input that is still there, as the host
    // knows it: a mark is kept only for one of them (#353).
    private func activate(_ target: Owner, live: Set<FieldID>, _ now: UInt64) -> Step {
        interrupted = interrupted.filter { live.contains($0.key) }
        let changed = owner?.field != target.field || owner?.controller != target.controller
        let same = active && !changed
        if same && repeatActivation() { return .idle }
        let previousMode = mode
        let detach = leaveOwner()
        if changed {
            if let old = owner, live.contains(old.field), let mark = phase.mark {
                interrupted[old.field] = mark
            }
            state.leaveField()
            releasePresentation()
            // The inactive field's renderer has already been withdrawn.
            _ = candidates.withdraw()
            state.pendingTap = nil
            if let old = interrupted.removeValue(forKey: target.field) {
                state.restoreInterrupted(old)
            }
        } else if detach, let mark = phase.mark {
            recover(mark)
        }
        owner = target
        capabilities = []
        active = true
        advanceContext()
        let context = start(target, .activate(changed: changed), now)
        facts.previousMode = previousMode
        if changed || detach { return send(.resetContext, context, then: .prepare) }
        return prepare(context)
    }

    private func deactivate(_ target: Owner, _ now: UInt64) -> Step {
        guard active, target == owner else { return .idle }
        let unissued = state.stage.destination != nil && !state.stage.started && !state.stage.isSplitting
        reservations.leave()
        let detach = endHold()
        advanceContext()
        let context = start(target, .deactivate, now)
        if detach && unissued {
            // No SDK mutation to finish. Reconcile before reusing this session,
            // or let the next owner's reset retire it in the same call.
            state.awaitReset()
            return .idle
        }
        if detach { return detachUnfinishedEdit(context) }
        return finish(context)
    }

    // The field went away without a deactivation (#346). End the owner the
    // way deactivate does, but with no effect: there is no field to read or
    // write, and no client to run anything with. Its mark, reservation and
    // list go with it; other fields keep their marks. With no owner left,
    // the next activation is a change of field (Core.activate): it resets
    // the converter's session and restores and shows the mode, as when the
    // same input moves on from a live field.
    func releaseField(_ target: Owner) {
        guard active, owner == target else { return }
        _ = endHold()
        state.leaveField()
        _ = withdrawCandidates()  // nothing to hide in a field that is gone
        reservations.clear()
        advanceContext()
        owner = nil
    }

    // What deactivate and releaseField both do to end the owner's hold.
    private func endHold() -> Bool {
        active = false
        state.pendingTap = nil
        return leaveOwner()
    }

    private func key(_ target: Owner, _ key: KeyKind, _ now: UInt64, modifier: Bool) -> Step {
        let trigger: Trigger = modifier ? .modifier(key) : .key(key)
        if state.stage.context != nil {
            if modifier || (key == .unmapped && !hasRemainder && !state.stage.isSplitting) {
                if !modifier { advanceContext() }
                return .finish(.passThrough)
            }
            if !state.stage.blocksServer && hasRemainder { return .finish(.consumed) }
            let next = beginReplacement()
            switch next {
            case .decline: return .finish(.passThrough)
            case .proceed: break
            case .reset, .detach:
                let context = start(target, trigger, now)
                context.disposition = .passThrough
                if case .detach = next { return detachUnfinishedEdit(context) }
                return detachAfterInterruption(context)
            }
        }
        let context = start(target, trigger, now)
        if key != .kana && key != .eisu && !modifier { state.pendingTap = nil }
        if key == .unmapped && !hasRemainder { return delegate(context) }
        return observe(context)
    }

    func reduce(_ event: Event) -> Step {
        let now = event.uptimeNanoseconds
        switch event.kind {
        case .focus(let target, .activate(let live)): return activate(target, live: live, now)
        case .focus(let target, .deactivate): return deactivate(target, now)
        case .input(let target, let input): return begin(input, target, now)
        case .addressed(let token, let addressed): return receive(addressed, token, now)
        case .completed(let token, let outcome): return complete(token, outcome)
        }
    }

    // Created only after matching the owner's started request and its ID.
    // This is a server result, never an AppliedCommit. A class, so no
    // initializer elsewhere in the module can fill its fields (#370).
    final class ServerResponse: Sendable {
        let kind: Request.Kind
        let reply: Reply
        fileprivate init(_ call: Exchange, _ value: Reply) {
            kind = call.request.kind
            reply = value
        }
    }

    // The reply to UNDO, for the previewed mark that carries its original.
    private func approveUndo(_ reply: Reply, of original: Committed, _ prior: EditPhase,
                             _ context: InputContext) -> Step {
        guard original.matches(reply), var mark = prior.mark else {
            return rollback(context, original, disconnected: !reply.sent)
        }
        // The session took the commit back either way: the mark no longer
        // stands for the committed word.
        mark.releaseOriginal()
        // UNDO restored a reading other than the previewed one (compared
        // unit by unit, as every text proof is). Enter would commit a word
        // never shown: write nothing more, recover the preview and reset (#339).
        guard reply.preedit.map({ $0.text.utf16.elementsEqual(mark.text.utf16) }) == true else {
            recover(mark)
            return discardSession(context)
        }
        reconciled(mark)
        facts.reply = reply
        return present(context)
    }
}

// What a retired operation keeps and leaves (#371).
private extension Core {
    // The retired operation keeps its outstanding completion, key answer
    // and word registration.
    func retire(answer: Disposition) {
        guard let context = state.stage.context, let completion = state.stage.completion else { return }
        // Nothing reserved runs inside the older call this leaves (#371).
        if state.stage.blocksServer { reservations.clear() }
        // An operation that has a key answers it; a notification answers none.
        ledger.retire(context.token, .init(completion: completion, answer: context.key == nil ? nil : answer,
                                           started: state.stage.started, blocksServer: state.stage.blocksServer,
                                           registering: facts.registering))
    }

    // What a retired operation leaves. A mark it leaves to be proven again
    // enters recovery like any other (#237, #371).
    func adopt(leaving: Bool) {
        if let mark = state.retire(leaving: leaving) { enterRecovery(mark) }
    }
}

// How each answer completes the stage that awaits it (#362).
private extension Core {
    // An answer goes to the stage that awaits it. The answer and the stage are
    // matched in full before any state changes (#362).
    func complete(_ token: Token, _ outcome: Outcome) -> Step {
        if let answer = ledger.settle(token, outcome) { return answer }
        guard isCurrent(token), let awaited = state.stage.completion,
              outcome.answers(awaited, started: state.stage.started) else { return .idle }
        switch (state.stage, outcome) {
        case (.preparing(_, let context), .prepared(let succeeded, let caps, let configuration)):
            return prepared(succeeded, caps, configuration, context)
        case (.host(_, let context, let expected, let next), .host(let answer)):
            return answered(answer, expected, context, then: next)
        case (.sending(let prior, let call), .server(_, let answer)):
            return receive(answer, call, prior, approving: nil)
        case (.confirmingUndo(let mark, let call), .server(_, let answer)):
            return receive(answer, call, .recovering(mark), approving: mark.original)
        case (.planned(let prior, let write), .wrote(_, let result)):
            guard state.answered(write.context) else { return .idle }
            return written(write.plan, result, write.context, then: write.next, original: prior.undoTarget)
        case (.writing(let prior, _, let write, _), .wrote(_, let result)):
            return wrote(result, prior, write)
        default: return .idle
        }
    }

    // The field was prepared for this input, or could not be.
    func prepared(_ succeeded: Bool, _ caps: FieldCapabilities, _ configuration: InputSettings?,
                  _ context: InputContext) -> Step {
        guard state.prepared(succeeded, context) else { return .idle }
        guard succeeded else {
            facts = EditEvidence(previousMode: mode)
            return .idle
        }
        capabilities = caps
        if let configuration { settings = configuration }
        return resume(context)
    }

    // A host call returned. Its answer must be the one this call asked for;
    // only then does the stage end and the edit go on.
    func answered(_ answer: HostAnswer, _ expected: HostResult, _ context: InputContext,
                  then next: FollowUp) -> Step {
        let resume: () -> Step
        switch (expected, answer) {
        case (.settings, .settingsRefreshed(let configuration)): resume = { self.refreshed(configuration, context) }
        case (.recovery, .recovered(let result)): resume = { self.recovered(result, context, then: next) }
        case (.observation, .observed(let observation)): resume = { self.observed(observation, context, then: next) }
        case (.checking(let purpose), .checked(let status)): resume = { self.checked(status, purpose, context) }
        case (.selection, .readSelection(let protection, let selection)):
            resume = { self.selected(self.facts.privacy == protection ? selection : .unavailable, context) }
        case (.presenting, .presented), (.external, .externalDone): resume = { self.advance(context, next) }
        case (.presentingCandidates(let request), .candidatesPresented(_, let receipt)):
            resume = {
                self.candidates.answer(request, receipt)
                return self.advance(context, next)
            }
        case (.scheduling, .scheduled(let id, let succeeded)):
            resume = { self.scheduled(id, succeeded: succeeded, context) }
        default: return .idle
        }
        guard state.answered(context) else { return .idle }
        return resume()
    }

    // The settings a mode switch asked for.
    func refreshed(_ configuration: InputSettings?, _ context: InputContext) -> Step {
        guard let configuration, case .mode(let requested) = context.trigger else { return finish(context) }
        settings = configuration
        return mode == requested ? finish(context) : observe(context)
    }

    // A timer that could not be set leaves no reservation behind.
    func scheduled(_ id: ReservationID, succeeded: Bool, _ context: InputContext) -> Step {
        if !succeeded { reservations.failed(id) }
        return finish(context)
    }

    // A write that started returned. A commit stands whatever arrived
    // meanwhile, but not its undo.
    func wrote(_ result: WriteOutcome, _ prior: EditPhase, _ write: PlannedWrite) -> Step {
        var plan = write.plan
        if write.revision != revision { plan.undoID = nil }
        if let mark = state.wrote(write, result) { enterRecovery(mark) }
        let receipt = AppliedCommit(plan, result, prior: prior)
        return written(plan, result, write.context, then: write.next, original: prior.undoTarget,
                       receipt: receipt)
    }

    func receive(_ answer: ServerAnswer, _ call: Exchange, _ prior: EditPhase,
                 approving original: Committed?) -> Step {
        guard state.answered(call.context) else { return .idle }
        guard case .replied(let reply, let protection, let targetValid) = answer else {
            return cancelled(call, approving: original)
        }
        let context = call.context
        let kind = call.request.kind
        if !targetValid { return discardSession(context) }
        if let original { return approveUndo(reply, of: original, prior, context) }
        if case .testKey = kind, protection == .protected {
            invalidateAccess(.protected)
        }
        if kind.continuesTheEdit, let protection {
            facts.adopt(protection)
            if facts.splitPath == .blocked {
                invalidateAccess(protection)
                if reply.error == .restoreFailed, phase.mark != nil { return interruptRecovery(context) }
            }
        }
        return received(ServerResponse(call, reply), context, then: call.next)
    }

    // The request never reached the server.
    func cancelled(_ call: Exchange, approving original: Committed?) -> Step {
        let context = call.context
        let kind = call.request.kind
        if let original { return rollback(context, original, disconnected: true) }
        if case .testKey = kind { return send(.key, context) }
        // The key that asked for any of these is already used.
        switch kind {
        case .reconvert, .prepareUndo, .toggleKana: return finish(context)
        default: break
        }
        if context.key != nil && facts.typingTarget == nil { return delegate(context) }
        return finish(context)
    }
}

// How an input is admitted and begins (#362). Only admits judges whether an
// input may start, by its Admission; refusal says how one turned away is
// answered. What else an input needs is its own (accept).
private extension Core {
    // Inside an older call nothing new starts: decided here, before any
    // state changes (#371). The application takes a key.
    func begin(_ input: Input, _ target: Owner, _ now: UInt64) -> Step {
        guard owner == target, ledger.blocks(target) else {
            return admits(input, target) ? accept(input, target, now) : refusal(input)
        }
        switch input {
        case .key where active: advanceContext(); return .finish(.passThrough)
        case .click where active:
            state.pendingTap = nil
            anchorClick()
            return .idle
        case .submit: return submit(target, now, held: true)
        default: return refusal(input)
        }
    }

    // A click moves the caret: what is shown or being prepared must be
    // proven again. Inside an older call it is all a click does (#371).
    // A list a click's interruption expired is hidden now, not at the next key.
    func hideExpired(_ target: Owner, _ now: UInt64) -> Step {
        guard candidates.awaitsWithdrawal else { return .idle }
        return hideRecoveredCandidates(start(target, .click, now), then: .finish)
    }

    func anchorClick() {
        state.requireProof()
        advanceContext()
    }

    func admits(_ input: Input, _ target: Owner) -> Bool {
        let owned = active && owner == target, free = owned && state.stage.context == nil
        let prepared = free && !preparingOwner
        switch input.admission {
        case .activeOwner: return owned
        case .preparedOwner: return owned && !preparingOwner
        case .freeOwner: return free
        case .preparedFree: return prepared
        case .editingOwner: return prepared && phase.isEditing
        case .idleOwner: return prepared && phase.isIdle
        case .toolResult(let applies): return applies && prepared && !hasRemainder && !phase.isRecovering
        case .submission: return owner == target && !preparingOwner && !hasRemainder
        }
    }

    func refusal(_ input: Input) -> Step {
        switch input {
        case .key, .modifier: return .finish(.passThrough)
        // The operation under way already opens it: one request, one launch.
        case .registerWord: return state.stage.context != nil && facts.registering ? .idle : .openEmptyWordRegister
        case .mode, .submit, .reedit, .click, .cursor, .toolResult: return .idle
        }
    }

    func accept(_ input: Input, _ target: Owner, _ now: UInt64) -> Step {
        switch input {
        case .key(let kind): return key(target, kind, now, modifier: false)
        case .modifier(let kind): return key(target, kind, now, modifier: true)
        case .mode(let value):
            let requested: InputMode = value == .halfASCII && phase.mark == nil ? .direct : value
            let context = start(target, .mode(requested), now)
            return awaitHost(context) { (.settings, .refreshSettings(context.token, capabilities)) }
        case .submit: return submit(target, now)
        case .click: return click(target, now)
        case .cursor: return observe(start(target, .cursor, now))
        case .toolResult(let reply): return observe(start(target, .toolResult(reply), now))
        case .registerWord: return registerWord(start(target, .registerWord, now))
        case .reedit: return observe(start(target, .reedit, now))
        }
    }

    // Held inside an older call, a commit still expires the undo (#371).
    func submit(_ target: Owner, _ now: UInt64, held: Bool = false) -> Step {
        switch state.stage.submission {
        case .expireUndo:
            advanceContext()
            return .idle
        case .ignore: return .idle
        case .proceed: if held { return .idle }
        }
        switch beginReplacement() {
        case .decline: return .idle
        case .reset, .detach: return detachUnfinishedEdit(start(target, .submit, now))
        case .proceed: break
        }
        advanceContext()
        guard phase.mark != nil else { return .idle }
        return observe(start(target, .submit, now))
    }

    func receive(_ addressed: Addressed, _ token: Token, _ now: UInt64) -> Step {
        switch addressed {
        case .candidate(let action):
            guard active, !ledger.blocks(token.owner), state.stage.context == nil,
                  let (list, shown) = shownCandidates(for: token),
                  list == action.list,
                  let page = shown.candidates, page.category == action.category,
                  page.rows.contains(where: { $0.id == action.id && $0.value.utf16.elementsEqual(action.value.utf16) })
            else { return .idle }
            state.pendingTap = nil
            return observe(start(token.owner, .candidate(action), now))
        case .correctionDue(let notice):
            guard active, owner == token.owner, notice.token == token else { return .idle }
            // A blocking retire expired it (retire); checked again here (#371).
            guard !ledger.blocks(token.owner) else { return .idle }
            guard let callback = reservations.receive(notice, edit: phase.mark?.version,
                                                     busy: state.stage.context != nil) else { return .idle }
            return observe(start(token.owner, .callback(callback), now))
        }
    }
}
