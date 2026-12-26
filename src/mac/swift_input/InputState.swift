// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Each record keeps its own transitions in its own file. What changes several
// in one order stays here, where alone they can be reached (#386). Before adding
// to Core, see whether one of its records can own it.
// swiftlint:disable file_length - Core keeps its private records in step here (#386)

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
// swiftlint:disable:next type_body_length - keeps its records in step (#386)
final class Core {
    private(set) var settings: InputSettings
    // The field held, its capabilities and the marks of fields left (#360).
    private let session = FieldSession()
    var owner: Owner? { session.owner }
    var active: Bool { session.active }
    var capabilities: FieldCapabilities { session.capabilities }
    var settingsUnread: Bool { session.settingsUnread }
    // The session was to drop its reading, and was not told: in a field whose
    // settings are unread nothing is sent. One for the input, as its session
    // is, whichever field it holds; paid only by the answer to a reset (#478).
    private(set) var owesReset = false
    func oweReset() { owesReset = true }
    // The letters that are held, if any (Unsent.swift).
    private(set) var unsent: Held?

    func holdUnsent(_ hold: Held) {
        unsent = hold
        oweReset()
    }

    // The only way out. The reset stays owed until their conversion is written.
    func dropUnsent(keepingReply: Bool = false) {
        guard unsent != nil else { return }
        unsent = nil
        guard !keepingReply else { return }
        stageCandidates(nil)
        clearReservation()
    }
    func interruptedMark(_ field: FieldID) -> Mark? { session.interruptedMark(field) }
    private let state: EditState
    let modes: ModeRecord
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
    var writingHeld: Bool { state.stage.writingHeld }
    var beforeFollowingCharacter: InputContext? { state.stage.beforeFollowingCharacter(facts) }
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
        case .remainder(nil, _): content = "unlocated"
        case .remainder(.some, _): content = "remainder"
        }
        let operation = state.stage.context?.token.operation.rawValue ?? 0
        let field = owner?.field.rawValue ?? 0, activation = owner?.activation.rawValue ?? 0
        return "field=\(field) activation=\(activation) op=\(operation) state=\(stage)/\(content)"
    }
    #endif
    private var ledger = ExecutionLedger()

    // The current operation's evidence: its fields change, the whole is
    // renewed only by EditState (#360).
    var facts: EditEvidence { state.evidence }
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
        state = EditState()
        modes = ModeRecord(settings.mode)
    }

    // Whether this key is worth asking for settings that could not be read,
    // between two operations. A shortcut and a key that only switches are not,
    // nor is a letter in direct input, which has no kind (#478).
    func readsSettings(for key: KeyKind, _ target: Owner) -> Bool {
        settingsUnread && unsent == nil && isReady(target) && ![.unmapped, .kana, .eisu].contains(key)
    }

    // Whether a letter would begin a word here, between two operations.
    func beginsWord(_ target: Owner) -> Bool {
        isReady(target) && unsent == nil && phase.isIdle && mode != .direct
            && capabilities.contains([.selectedRange, .explicitReplacement])
    }

    private func isReady(_ target: Owner) -> Bool {
        guard active, owner == target, !ledger.blocks(target), case .ready = state.stage else { return false }
        return true
    }

    func settingsRead(_ value: InputSettings) {
        session.prepared(capabilities, settingsUnread: false)
        settings = value
    }

    func number() -> UInt64 {
        sequence += 1
        return sequence
    }

    func isCurrent(_ token: Token) -> Bool {
        state.stage.context?.token == token && owner == token.owner
    }
    func cancelTap() { state.pendingTap = nil }

    // Count a press once, even if its mode action must wait for a write.
    func tap(_ key: KeyKind, at now: UInt64) -> Bool {
        let paired: Bool
        if let (last, time) = state.pendingTap {
            paired = key == last && now >= time && now - time < 500_000_000
        } else {
            paired = false
        }
        state.pendingTap = paired ? nil : (key, now)
        return paired
    }

    func tap(_ key: KeyKind, _ context: InputContext) {
        facts.doubleTap = tap(key, at: context.time)
        context.revision = revision
    }

    func advanceContext(delegatingDelete: Bool = false) {
        state.advance(delegatingDelete: delegatingDelete)
    }

    func expireUndo() { state.expireUndo() }

    // Only the matching write callback can produce this receipt. A server
    // reset has no authority to settle a host write.
    struct AppliedCommit {
        fileprivate let owner: Owner
        fileprivate let version: EditVersion?
        fileprivate init?(_ plan: WritePlan, _ outcome: WriteOutcome, prior: EditPhase) {
            guard case .commit = plan.action, !plan.splitPrefix, outcome.canSettle else { return nil }
            owner = plan.token.owner
            version = prior.mark?.version
        }
    }

    func commitApplied(_ receipt: AppliedCommit, leaving resting: Resting = .unknown) {
        guard receipt.owner == owner else { return }
        state.committed(receipt.version, leaving: resting)
    }

    func markFinished(at word: DocumentRange) { state.finished(at: word) }

    func markEmptied(at caret: DocumentRange?) { state.emptied(at: caret) }

    // A report with no mark ends the mark it was read for: the stage
    // forgets that mark if it still stands. Whether the report showed no
    // mark is returned; the check and the change are one step (#370).
    func endMark(_ report: ObservedRange, for mark: Mark) -> Bool {
        guard EditProof.noMark(report) else { return false }
        forget(mark, standing: false)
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
        if let mark = phase.refusedMark {
            takeBack(mark)
            return discardSession(frame)
        }
        guard let proof = UnsentRemainder(frame, in: self) else { return discardSession(frame) }
        return abandon(proof, then: .finish)
    }

    func waitForMarkEnd(_ frame: InputContext, occupied: Observation? = nil) -> Step {
        state.retireDestination(occupied: facts.resumedRemainder ? nil : occupied)
        if frame.key == .arrow { frame.disposition = .passThrough }
        return finish(frame)
    }

    func discardRemainder(_ frame: InputContext) -> Step {
        guard let proof = UnsentRemainder(frame, in: self) else { return finish(frame) }
        // Native navigation can put the caret back. Any other unhandled
        // action can change the text without changing the document length.
        if frame.key == .arrow, case .remainder(.some, _) = phase {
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
            // A newer edit retiring this reset must keep its own text.
            let replaces = frame.markRisk.replaces(protected: facts.protection == .protected)
            frame.disposition = replaces ? .consumed : .passThrough
            return abandon(proof, then: replaces ? .delegateRemainder : .finish)
        }
    }

    func reconciled(_ mark: Mark) { state.reconcile(mark) }

    var currentTrigger: Trigger? { state.stage.context?.trigger }

    func changeMark(_ change: (inout Mark) -> Void) { state.changeMark(change) }

    // The rest of an unnamed split is never kept for a later key.
    func abandonRest(_ frame: InputContext) -> Step {
        guard let proof = UnsentRemainder(frame, in: self) else { return finish(frame) }
        return abandon(proof, then: .finish)
    }

    func keyStopped() { state.stoppedKey() }

    // The application kept the whole mark a split was to replace.
    func takeBack(_ mark: Mark) {
        guard case .ready(.remainder) = state.stage else { return }
        enterRecovery(mark)
    }

    // The mark is given up as it stands in the field (leaveUnsettled).
    func markLeft(_ mark: Mark) { forget(mark, standing: !(facts.report.map(EditProof.noMark) ?? false)) }

    // The only way a mark is forgotten with no write. What is written next
    // takes the place of a mark that still stands, so letters not shown yet
    // go with it: the word in the field comes before them (#478).
    private func forget(_ mark: Mark, standing: Bool) {
        state.markEnded(mark.version)
        if standing { dropUnsent() } else { loseShown() }
    }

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
            guard allowsDeferredEisu(call, request) else { return false }
            if facts.initialCaret != nil, case .key = call.request.kind {
                guard case .normal = request.context.text else { return false }
                return continues(call.context) && facts.privacy == .normal && !facts.invalidated
            }
            if case .reconvert = call.request.kind { return continues(call.context) }
            return true
        }) else { return false }
        guard case .sending = state.stage else { return true }
        if case .correct = call.request.kind { reservations.clear() }
        // The context met protection while it was read: a change, if the
        // operation had seen the field before (#257).
        if request.context.text == .protected, facts.privacy == .normal {
            if facts.observed { invalidateAccess(.protected) } else { adopt(.protected) }
        }
        return true
    }

    func propose(_ plan: WritePlan, _ context: InputContext, then next: FollowUp) -> Step {
        guard state.plan(plan, context, then: next) else { return denied(context) }
        return .perform(.write(plan))
    }

    func issuePermit(_ plan: WritePlan, before: Observation = .changed) -> WriteAuthorization {
        guard isCurrent(plan.token), !ledger.blocks(plan.token.owner),
              let write = state.issue(plan, admit: {
                  (facts.selected == nil && facts.initialCaret == nil) || continues($0.context)
              }, offering: { prior, write in
                  if case .normal(.value(let report), _) = before, report == prior.mark?.range {
                      facts.reportedLength = report.length
                  }
                  return interruptionTarget(write.plan, prior, write.context)
              })
        else { return .rejected }
        facts.followingFrom = nil
        return .issued(Permit(write.plan) { [weak self] in self?.state.callReturned(plan) })
    }

    // Native handling must follow the last selection query without a
    // document-length query that could move the insertion point again.
    var checkingDelegation: Bool {
        guard case .host(_, _, .observation, let next) = state.stage else { return false }
        switch next {
        case .delegateInitial, .delegateRemainder: return true
        default: return false
        }
    }

    func observeLength(_ length: Int?, for token: Token) {
        if isCurrent(token) { facts.documentLength = length }
    }

    func observeSight(_ sight: MarkSight, for token: Token) {
        if isCurrent(token) { facts.sight = sight }
    }

    // A check found our text at its place while the mark was reported here.
    func observeProof(_ report: DocumentRange, for token: Token) {
        if isCurrent(token) { facts.provenStart = report.location }
    }

    // A mark that met protection without a proven place keeps that (#401).
    func adopt(_ protection: Protection) {
        facts.adopt(protection)
        guard protection == .protected else { return }
        dropUnsent()
        state.meetProtection()
    }

    func finish(_ context: InputContext) -> Step {
        if let step = settleUnsent(context) { return step }
        endWordMode()
        if active && modeUnshown { return showMode(context, then: .finish) }
        if active && candidates.awaitsWithdrawal {
            return awaitHost(context) { (.presenting, .present(context.token, withdrawCandidates())) }
        }
        if facts.retryTap && state.pendingTap == nil && continues(context) { state.pendingTap = (.kana, context.time) }
        // Finish displaying the mark first. Recovery for the mode key
        // must never retry or delegate the already displayed character.
        if let pending = facts.nextModeKey, active, continues(context),
           mode == (context.key == .eisu ? .halfASCII : .hiragana),
           case .editing(let mark) = phase, !mark.anchored, !facts.invalidated {
            let protection = facts.protection
            let (key, time) = pending.press
            let frame = start(context.token.owner, .key(key), time, afterTyping: pending)
            frame.disposition = .consumed
            observeAccess(protection)
            return observe(frame)
        }
        if let elapsed = reservations.takeElapsed(edit: phase.mark?.version), active {
            return reserve(elapsed.callback, due: elapsed.due, context)
        }
        if let step = leaveUnsettled(context) { return step }
        context.following?.finish(context, in: self)
        state.renewEvidence()
        return context.key == nil ? .idle : .finish(context.disposition ?? .consumed)
    }

    private func denied(_ context: InputContext) -> Step {
        context.key == nil ? .idle : .finish(context.disposition ?? .passThrough)
    }

    // A real departure and a second activation of the current field have
    // different evidence. Only departure can detach an in-progress write.
    private func leaveOwner(_ departure: EditState.Departure = .left) -> Bool {
        dropUnsent()
        let detach = state.stage.needsResetOnDeparture(facts) || hasRemainder
        // Never hand an old key to the application in a different field.
        ledger.leaveOwner()
        retire(answer: .decided(state.stage.context?.disposition ?? .consumed))
        adopt(departure)
        // A list authorizes actions only within its activation (#238).
        candidates.leave()
        return detach
    }

    // The undo preview being written is withdrawn: its mark, the one the
    // stage offered (EditStage.repeatActivation), goes back to recovery.
    private func revokePreview(_ offered: Mark) {
        var mark = offered
        retire(answer: .decided(.consumed))
        mark.anchored = true
        enterRecovery(mark)
        state.renewEvidence()
        advanceContext()
    }

    // Only a second user edit can replace a live query. The stage decides
    // what the replacement owes the server and whether the operation retires
    // (EditStage.replacement); the ledger and the evidence change here (#360).
    private func beginReplacement(byKey: Bool = false) -> Replacement {
        switch state.stage.replacement(facts) {
        case .decline: return .decline
        case .keep: return .proceed
        case .retire(let obligation):
            let goesOn = byKey && goesOnOvertaken(state.stage.context)
            retire(answer: goesOn ? .unlessMarked : state.stage.retiredAnswer(facts, byKey: byKey))
            adopt(.none)
            return obligation.replacement
        }
    }

    private func start(_ target: Owner, _ trigger: Trigger, _ time: UInt64,
                       afterTyping: DeferredModeKey? = nil, native: KeyKind? = nil,
                       hasLiteral: Bool = false) -> InputContext {
        let token = Token(owner: target, operation: OperationID(number()), edit: phase.mark?.version)
        state.renewEvidence()
        return InputContext(token: token, trigger: trigger, time: time, revision: revision,
                            afterTyping: afterTyping, native: native, hasLiteral: hasLiteral)
    }

    // A list a click's interruption expired is hidden now, not at the next key.
    private func hideExpired(_ target: Owner, _ now: UInt64) -> Step {
        guard candidates.awaitsWithdrawal else { return .idle }
        return hideRecoveredCandidates(start(target, .click, now), then: .finish)
    }

    private func anchorClick() {
        state.requireProof()
        advanceContext()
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

    // A duplicate activation does not prove anything about the mark. In
    // particular never inspect it halfway through setMarkedText. The caret
    // may have left our last commit, though. Return false to prepare again.
    // The stage decides what the repeat means (EditStage.repeatActivation).
    private func repeatActivation() -> Bool {
        if holdsUnsent, state.stage.context == nil { return true }
        if settingsUnread, state.stage.context == nil { return false }
        switch state.stage.repeatActivation {
        case .prepareAgain: return false
        case .revoke(let offered): revokePreview(offered)
        case .advance: advanceContext()
        case .hold: break
        }
        return true
    }

    // `live` is every field of this input that is still there, as the host
    // knows it: a mark is kept only for one of them (#353).
    private func activate(_ target: Owner, live: Set<FieldID>, _ now: UInt64) -> Step {
        let arrival = session.arrive(target, live: live)
        if arrival == .repeated && repeatActivation() { return .idle }
        let changed = arrival == .differentField
        let detach = leaveOwner(arrival == .repeated ? .again : .left)
        if changed {
            let restored = session.change(leaving: phase.mark ?? phase.refusedMark, to: target, live: live)
            state.leaveField()
            releasePresentation()
            // The inactive field's renderer has already been withdrawn.
            _ = candidates.withdraw()
            state.pendingTap = nil
            if let restored { state.restoreInterrupted(restored) }
        } else if detach, let mark = phase.mark {
            recover(mark)
        }
        session.enter(target)
        advanceContext()
        let context = start(target, .activate(changed: changed), now)
        if changed || detach { return send(.resetContext, context, then: .prepare) }
        return prepare(context)
    }

    private func deactivate(_ target: Owner, _ now: UInt64) -> Step {
        guard active, target == owner else { return .idle }
        let unissued = state.stage.holdsUnissuedWrite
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
        session.release()
    }

    // What deactivate and releaseField both do to end the owner's hold.
    private func endHold() -> Bool {
        session.leave()
        state.pendingTap = nil
        return leaveOwner()
    }

    private func interceptTyping(_ hasLiteral: Bool, probe: ((Token, Mark) -> SplitTarget)?) -> Bool {
        // A delegated key could replace the mark that is being preserved.
        if case .preserve = state.stage.destination?.recovery { return true }
        guard case .writing(_, let offered, let write, _) = state.stage,
              let mark = offered.mark, write.plan.splitMark, let probe else { return false }
        return write.intercept(mark, hasLiteral, probe)
    }

    func reduce(_ event: Event, literal: String? = nil, after: FollowingInput? = nil,
                probe: ((Token, Mark) -> SplitTarget)? = nil) -> Step {
        let now = event.uptimeNanoseconds
        switch event.kind {
        case .focus(let target, .activate(let live)): return activate(target, live: live, now)
        case .focus(let target, .deactivate): return deactivate(target, now)
        case .input(let target, .key(let key)):
            let hasLiteral = literal?.isEmpty == false
            if owner == target, active, [.character, .shiftCharacter, .backslash].contains(key),
               interceptTyping(hasLiteral, probe: probe) {
                cancelTap()
                return .finish(.consumed)
            }
            return Reduction(self, hasLiteral: hasLiteral && after == nil).begin(.key(key), target, now, after: after)
        case .input(let target, let input):
            if case .mode(let shown) = input, owner == target { modes.hostShows(shown) }
            return Reduction(self).begin(input, target, now, after: after)
        case .addressed(let token, let addressed): return Reduction(self).receive(addressed, token, now)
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
}

// What a retired operation keeps and leaves (#371).
private extension Core {
    // The retired operation keeps its outstanding completion, key answer
    // and word registration.
    func retire(answer: ExecutionLedger.Answer) {
        guard let context = state.stage.context, let completion = state.stage.completion else { return }
        // Nothing reserved runs inside the older call this leaves (#371).
        if state.stage.blocksServer { reservations.clear() }
        // An operation that has a key answers it; a notification answers none.
        ledger.retire(context.token, .init(completion: completion, answer: context.key == nil ? nil : answer,
                                           started: state.stage.started, blocksServer: state.stage.blocksOnceRetired,
                                           registering: facts.registering))
    }

    // What a retired operation leaves. A mark it leaves to be proven again
    // enters recovery like any other (#237, #371).
    func adopt(_ departure: EditState.Departure) {
        if let mark = state.retire(departure) { enterRecovery(mark) }
    }
}

// How each answer completes the stage that awaits it (#362).
private extension Core {
    // An answer goes to the stage that awaits it. The answer and the stage are
    // matched in full before any state changes (#362).
    func complete(_ token: Token, _ outcome: Outcome) -> Step {
        if let answer = ledger.settle(token, outcome, mark: phase.mark ?? phase.refusedMark) { return answer }
        guard isCurrent(token), let awaited = state.stage.completion,
              outcome.answers(awaited, started: state.stage.started) else { return .idle }
        switch (state.stage, outcome) {
        case (.preparing(_, let context), .prepared(let succeeded, let caps, let configuration)):
            return prepared(succeeded, caps, configuration, context)
        case (.host(_, let context, let expected, let next), .host(let answer)):
            return answered(answer, expected, context, then: next)
        case (.sending(let prior, let call), .server(_, let answer)):
            return replied(answer, call, prior, approving: nil)
        case (.confirmingUndo(let mark, let call), .server(_, let answer)):
            return replied(answer, call, .recovering(mark), approving: mark.original)
        case (.planned(let prior, let write), .wrote(_, let result)):
            guard state.answered(write.context) else { return .idle }
            return written(write, result, original: prior.undoTarget)
        case (.writing(let prior, _, let write, _), .wrote(_, let result)):
            return wrote(result, prior, write)
        default: return .idle
        }
    }

    // A host call returned. Only the answer this call asked for ends the
    // stage, and only then does the edit go on (Completion.swift, #362).
    func answered(_ answer: HostAnswer, _ expected: HostResult, _ context: InputContext,
                  then next: FollowUp) -> Step {
        guard let matched = HostReturn(answer, expected), state.answered(context) else { return .idle }
        return Reduction(self).answered(matched, context, then: next)
    }

    // The server answered the request this stage started: the stage ends
    // before the answer goes on (Completion.swift, #362).
    func replied(_ answer: ServerAnswer, _ call: Exchange, _ prior: EditPhase,
                 approving original: Committed?) -> Step {
        guard state.answered(call.context) else { return .idle }
        // Letters that came after this key are sent with a reset of their own.
        if case .resetContext = call.request.kind, case .replied = answer, unsent?.meetsKey != true {
            owesReset = false
        }
        return Reduction(self).replied(answer, call, prior, approving: original)
    }

    // The field was prepared for this input, or could not be.
    func prepared(_ succeeded: Bool, _ caps: FieldCapabilities, _ configuration: SettingsReading?,
                  _ context: InputContext) -> Step {
        guard state.prepared(succeeded, context) else { return .idle }
        guard succeeded else { return .idle }
        guard configuration?.isUnread != true else {
            session.prepared(caps, settingsUnread: true)
            return finish(context)
        }
        session.prepared(caps, settingsUnread: false)
        if let read = configuration?.value { settings = read }
        return owesReset ? payReset(context) : resume(context)
    }

    // A write that started returned. A commit stands whatever arrived
    // meanwhile, but neither its undo nor the place of its caret.
    func wrote(_ result: WriteOutcome, _ prior: EditPhase, _ write: PlannedWrite) -> Step {
        if let mark = state.wrote(write, result) { enterRecovery(mark) }
        if result.attempted {
            unsent?.written()
        }
        if let interruption = write.interruption {
            return interruptedSplit(interruption, result, write)
        }
        // Only now is what the session has the word that is shown.
        if facts.reply?.unsent == .converted, result == .confirmed, case .editing(let mark) = phase, !mark.anchored {
            owesReset = false
        }
        let receipt = AppliedCommit(write.plan, result, prior: prior)
        return written(write, result, original: prior.undoTarget, receipt: receipt)
    }
}

// The way into the admission flows (Admission.swift) and the answers'
// completions (Completion.swift), made only by Core.reduce, Core.answered
// and Core.replied. What the flows change in Core goes through the transitions
// here, which nothing else in the module can reach: it cannot make one
// (#360).
extension Core {
    @MainActor
    struct Reduction: ~Copyable {
        // Stored privately: no initializer elsewhere can fill it (#360).
        private let owner: Core
        var core: Core { owner }
        private let hasLiteral: Bool
        fileprivate init(_ core: Core, hasLiteral: Bool = false) {
            owner = core
            self.hasLiteral = hasLiteral
        }

        // The stage as the flows read it: values, read anew each time.
        var admission: AdmissionState { AdmissionState(core.state.stage, core.facts) }
        func keepTyping(for key: KeyKind, at now: UInt64) -> Bool {
            if case .sending(_, let call) = core.state.stage, case .mode(.halfASCII) = call.request.kind,
               core.continues(call.context), !core.facts.invalidated {
                return call.context.appendModeKey(key, at: now)
            }
            guard case .planned(_, let write) = core.state.stage,
                  case .key(.character) = write.context.trigger, core.continues(write.context),
                  case .goesOn = core.state.stage.unwritten(core.facts) else { return false }
            switch (key, write.deferredModeKey) {
            case (.kana, nil), (.kana, .kanaPair):
                if core.tap(.kana, at: now) { write.deferredModeKey = .kanaPair(now) }
            case (.eisu, nil): write.deferredModeKey = .eisu(now, second: nil)
            default: return write.deferredModeKey?.append(key, at: now) == true
            }
            return true
        }
        // An older call is still running for the owner (#371).
        func blocked(_ target: Owner) -> Bool { core.ledger.blocks(target) }
        func start(_ target: Owner, _ trigger: Trigger, _ time: UInt64, native: KeyKind? = nil) -> InputContext {
            core.start(target, trigger, time, native: native, hasLiteral: hasLiteral)
        }
        func beginReplacement(byKey: Bool = false) -> Replacement { core.beginReplacement(byKey: byKey) }
        func detachUnfinishedEdit(_ context: InputContext) -> Step { core.detachUnfinishedEdit(context) }
        func detachAfterInterruption(_ context: InputContext) -> Step { core.detachAfterInterruption(context) }
        func anchorClick() { core.anchorClick() }
        func hideExpired(_ target: Owner, _ now: UInt64) -> Step { core.hideExpired(target, now) }
        // A click while our write's mark is set: the next proof changes.
        func anchorWrittenMark() -> Bool { core.state.anchorWrittenMark() }
        func answerCandidates(_ request: CandidateRequestID, _ receipt: CandidateReceipt?) {
            core.candidates.answer(request, receipt)
        }
        func apply(_ configuration: InputSettings) { core.settings = configuration }
        func reservationFailed(_ id: ReservationID) { core.reservations.failed(id) }
        // A server result, made only here from the matched call (#370).
        func respond(_ call: Exchange, _ reply: Reply) -> Step {
            core.received(ServerResponse(call, reply), call.context, then: call.next)
        }

        // The reserved callback a due notice may run now: one addressed to the
        // active owner's operation, outside any older call (#237, #360, #371).
        func takeCallback(_ notice: DueNotice, addressedTo token: Token) -> Reply.Callback? {
            guard core.active, core.owner == token.owner, notice.token == token else { return nil }
            // A blocking retire expired it (retire); checked again here (#371).
            guard !core.ledger.blocks(token.owner) else { return nil }
            return core.reservations.receive(notice, edit: core.phase.mark?.version,
                                             busy: core.state.stage.context != nil)
        }
    }
}
