// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

struct Permit: ~Copyable {
    let plan: WritePlan
    fileprivate init(_ plan: WritePlan) { self.plan = plan }
}

struct Mark {
    let version: EditVersion
    let text: String
    var range: DocumentRange?
    let protection: Protection
    let knownLength: Int?
    var previousCaret: DocumentRange?
    let selection: MarkedRange
    let styling: MarkStyle
    var anchored: Bool
    var declinedSpelling: String?

    func proof(_ range: DocumentRange, _ protection: Protection) -> Proof {
        .mark(range: range, text: text, protection: protection,
              knownLength: knownLength, previousCaret: previousCaret)
    }
}

struct Committed: Sendable {
    let id: UInt64
    let text: String
    let span: DocumentRange
    let caret: DocumentRange
    let cursorOffset: Int32

    func matches(_ reply: Reply) -> Bool {
        guard reply.sent, reply.consumed == true, reply.result == nil,
              let preedit = reply.preedit, !preedit.text.isEmpty,
              let deletion = reply.deletion else { return false }
        let count = text.unicodeScalars.count
        return deletion.length == Int32(exactly: count)
            && deletion.offset == Int32(exactly: -count - Int(cursorOffset))
    }
}

struct Remainder {
    let prefix: SelectedText
    let caret: DocumentRange
    let text: String
    let selection: MarkedRange
    let styling: MarkStyle
    var documentLength: Int?
}

// This is the read-only document view. A suspended field is still an
// editing field; it requires an anchor when the client becomes active.
enum EditPhase {
    case idle(Committed?)
    case editing(Mark)
    case away(Mark)
    case recovering(Mark)
    case remainder(Remainder?)

    var undoTarget: Committed? {
        if case .idle(let target) = self { return target }
        return nil
    }

    var mark: Mark? {
        switch self {
        case .editing(let value), .away(let value), .recovering(let value): return value
        case .idle, .remainder: return nil
        }
    }

    var afterLeaving: EditPhase {
        switch self {
        case .editing(var mark), .away(var mark):
            mark.anchored = true
            return .away(mark)
        case .recovering(var mark):
            mark.anchored = true
            return .recovering(mark)
        case .idle: return .idle(nil)
        case .remainder: return self
        }
    }
}

enum Trigger {
    case activate(changed: Bool), deactivate, key(KeyKind), modifier(KeyKind), submit, mode(InputMode), reedit
    case candidate(CandidateAction), callback(Reply.Callback), cursor, click, toolResult(Reply), registerWord
}

enum FollowUp {
    case finish, route, retryCharacter, afterMode
    case present, schedule, resume, reset
    case applyReply, launchTool, callback, prepare, observeFreshKey
}

enum CheckPurpose {
    case redraw, continuing, beforeUndo, afterPreview, afterSelection
}

// Arguments needed by the next transition. No method on this value
// advances the edit or grants permission to perform an external call.
final class InputContext {
    let token: Token
    let trigger: Trigger
    let time: UInt64
    var disposition = Disposition.consumed
    var protection = Protection.normal
    var protectionChanged = false
    var selection: DocumentRange?
    var documentLength: Int?
    var reply: Reply?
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
    var registration: Int32?
    var key: KeyKind? {
        if case .key(let key) = trigger { return key }
        if case .modifier(let key) = trigger { return key }
        return nil
    }

    init(token: Token, trigger: Trigger, time: UInt64, mode: InputMode) {
        previousMode = mode
        self.token = token
        self.trigger = trigger
        self.time = time
    }
}

enum HostResult {
    case prepare, observation, recovery, checking(CheckPurpose), selection
    case external, presenting, scheduling(ReservationID)
}

private enum Completion: Equatable {
    case prepare, observation, recovery, check, selection, external, presentation
    case schedule(ReservationID), request(RequestID), write(WriteOrdinal)
}

// Once a different edit takes ownership, keep only the outstanding
// completion and key answer. Never retain the client's text for cleanup.
private struct ExecutionLedger {
    private struct Entry {
        let completion: Completion
        let answer: Disposition?
        let started: Bool
        let blocksServer: Bool
    }
    private var pending: [Token: Entry] = [:]

    mutating func retire(_ state: EditState) {
        guard let context = state.context, let completion = state.completion else { return }
        pending[context.token] = Entry(completion: completion,
            answer: context.key == nil ? nil : context.disposition,
            started: state.started, blocksServer: state.blocksServer)
    }

    func blocksReentry(_ owner: Owner) -> Bool {
        pending.contains { $0.key.owner == owner && $0.value.blocksServer }
    }

    // An old reply cannot authorize another operation. Consume its receipt
    // only for the matching stage, even if the caller reuses the same ID.
    mutating func settle(_ token: Token, _ completion: Completion, _ event: Event.Kind) -> Step? {
        guard let entry = pending[token] else { return nil }
        guard entry.completion == completion, completion.accepts(event, started: entry.started)
        else { return Step.idle }
        pending.removeValue(forKey: token)
        return entry.answer.map(Step.finish) ?? Step.idle
    }
}

private extension Completion {
    func accepts(_ event: Event.Kind, started: Bool) -> Bool {
        switch self {
        case .write:
            guard case .wrote(_, _, let outcome) = event else { return false }
            return started == (outcome != .notAttempted)
        case .request:
            if case .cancelledBeforeCall = event { return true }
            return started
        case .prepare, .observation, .recovery, .check, .selection, .external, .presentation, .schedule:
            return true
        }
    }
}

private struct Exchange {
    let request: Request
    let context: InputContext
    let next: FollowUp
    enum Dispatch { case proposed, started }
    var dispatch = Dispatch.proposed
}

private struct Destination {
    let plan: WritePlan
    let context: InputContext
    let next: FollowUp
}

// The only mutable edit is Core.state. No client code can construct its
// alternatives. Host queries carry the unchanged content until they return.
private enum EditState {
    case ready(EditPhase)
    case host(EditPhase, InputContext, HostResult, FollowUp)
    case sending(EditPhase, Exchange)
    case confirmingUndo(Mark, Committed, Exchange)
    case planned(EditPhase, Destination)
    case writing(previous: EditPhase, offered: EditPhase, Destination)
    case uncertain(Mark)
    case awaitingReset(EditPhase)

    var context: InputContext? {
        switch self {
        case .ready, .uncertain, .awaitingReset: return nil
        case .host(_, let context, _, _): return context
        case .sending(_, let exchange), .confirmingUndo(_, _, let exchange): return exchange.context
        case .planned(_, let write), .writing(_, _, let write): return write.context
        }
    }

    var content: EditPhase {
        switch self {
        case .ready(let phase), .awaitingReset(let phase), .host(let phase, _, _, _), .sending(let phase, _),
             .planned(let phase, _), .writing(let phase, _, _):
            return phase
        case .uncertain(let mark), .confirmingUndo(let mark, _, _): return .recovering(mark)
        }
    }

    var completion: Completion? {
        switch self {
        case .ready, .uncertain, .awaitingReset: return nil
        case .sending(_, let call), .confirmingUndo(_, _, let call): return .request(call.request.id)
        case .planned(_, let write), .writing(_, _, let write): return .write(write.plan.ordinal)
        case .host(_, _, let result, _):
            switch result {
            case .prepare: return .prepare
            case .observation: return .observation
            case .recovery: return .recovery
            case .checking: return .check
            case .selection: return .selection
            case .external: return .external
            case .presenting: return .presentation
            case .scheduling(let id): return .schedule(id)
            }
        }
    }

    var started: Bool {
        switch self {
        case .sending(_, let call), .confirmingUndo(_, _, let call): return call.dispatch == .started
        case .writing, .host: return true
        case .planned, .ready, .uncertain, .awaitingReset: return false
        }
    }

    var destination: WritePlan? {
        switch self {
        case .planned(_, let target), .writing(_, _, let target): return target.plan
        case .ready, .uncertain, .awaitingReset, .host, .sending, .confirmingUndo: return nil
        }
    }

    var isSplitting: Bool { destination?.splitPrefix == true || destination?.anchor?.prefix != nil }
    var blocksServer: Bool {
        if case .confirmingUndo = self { return true }
        guard let plan = destination else { return false }
        return !plan.isMark || isSplitting
    }
    var needsResetOnDeparture: Bool {
        switch self {
        case .sending(_, let call) where call.dispatch == .started:
            switch call.request.kind {
            case .testKey, .getStatus, .resetContext, .prepareUndo: return false
            case .key, .submit, .toggleKana, .commitRaw, .turnOn, .turnOff, .mode, .correct, .callback,
                 .candidate, .reconvert, .undo: return true
            }
        case .confirmingUndo, .awaitingReset: return true
        case .planned(_, let target):
            return target.context.reply != nil && target.plan.verification != .undoPreview
        case .writing: return isSplitting
        case .ready, .host, .uncertain, .sending: return false
        }
    }
}

@MainActor
final class Core {
    private(set) var settings: InputSettings
    private(set) var capabilities: FieldCapabilities = []
    var mode: InputMode
    private(set) var owner: Owner?
    private(set) var active = false
    private var state = EditState.ready(.idle(nil))
    var phase: EditPhase { state.content }
    private var ledger = ExecutionLedger()
    private var interrupted: [FieldID: Mark] = [:]
    var returnMode: InputMode?
    private var pendingTap: (KeyKind, UInt64)?
    private var candidates: CandidateDisplay?
    var candidate: (ListID, Reply)? {
        get {
            guard case .shown(let list, let reply) = candidates else { return nil }
            return (list, reply)
        }
        set { candidates = newValue.map { .shown($0.0, $0.1) } }
    }

    func stageCandidates(_ reply: Reply?) {
        candidates = .staged(previous: candidates?.list, next: reply)
    }

    var candidateReply: Reply? { candidates?.reply }

    func withdrawCandidates() -> Presentation {
        let list = candidates?.list ?? ListID(number())
        candidates = nil
        return .hideCandidates(list)
    }

    typealias Reservation = (id: ReservationID, callback: Reply.Callback, due: UInt64, edit: EditVersion?)
    var reservation: Reservation?
    var currentReservation: Reservation? {
        guard let reservation, reservation.edit == phase.mark?.version else { return nil }
        return reservation
    }
    private var elapsedReservation: ReservationID?
    private(set) var revision: UInt32 = 0
    private var sequence: UInt64 = 0

    init(settings: InputSettings = InputSettings(mode: .hiragana, liveConversion: false,
                                                correctionContext: false, yenAsBackslash: false)) {
        self.settings = settings
        mode = settings.mode
    }

    func number() -> UInt64 {
        sequence += 1
        return sequence
    }

    func isCurrent(_ token: Token) -> Bool {
        state.context?.token == token && owner == token.owner
    }

    func forgetReleasedFields(_ live: Set<FieldID>) {
        interrupted = interrupted.filter { live.contains($0.key) }
    }

    func cancelTap() { pendingTap = nil }

    func advanceContext() {
        expireUndo()
        revision &+= 1
    }

    func expireUndo() {
        if case .ready(.idle(.some)) = state { state = .ready(.idle(nil)) }
    }

    func ended(_ target: Committed? = nil) {
        guard state.context == nil else { return }
        state = .ready(.idle(target))
    }

    func reconciled(_ mark: Mark) {
        guard state.context == nil else { return }
        state = .ready(.editing(mark))
    }

    func recover(_ mark: Mark) {
        guard state.context == nil else { return }
        state = .ready(.recovering(mark))
    }

    func awaitHost(_ result: HostResult, _ context: InputContext, then next: FollowUp = .finish,
                   _ effect: Effect) -> Step {
        state = .host(phase, context, result, next)
        return .perform(effect)
    }

    func request(_ request: Request, _ context: InputContext, then next: FollowUp,
                 approving original: Committed?) -> Step {
        let call = Exchange(request: request, context: context, next: next)
        if case .undo(let id) = request.kind {
            guard let original, original.id == id, case .recovering(let mark) = phase
            else { return finish(context) }
            state = .confirmingUndo(mark, original, call)
        } else {
            state = .sending(phase, call)
        }
        return .perform(.send(request))
    }

    func beginRequest(_ request: Request) -> Bool {
        guard isCurrent(request.token) else { return false }
        switch state {
        case .sending(let prior, var call) where call.request.id == request.id && call.dispatch == .proposed:
            call.dispatch = .started
            state = .sending(prior, call)
            if case .correct = call.request.kind { reservation = nil }
        case .confirmingUndo(let mark, let target, var call)
            where call.request.id == request.id && call.dispatch == .proposed:
            call.dispatch = .started
            state = .confirmingUndo(mark, target, call)
        case .sending, .confirmingUndo, .planned, .writing, .ready, .uncertain, .awaitingReset, .host:
            return false
        }
        return true
    }

    func propose(_ plan: WritePlan, _ context: InputContext, then next: FollowUp) -> Step {
        state = .planned(phase, Destination(plan: plan, context: context, next: next))
        return .perform(.write(plan))
    }

    func issuePermit(_ plan: WritePlan) -> WriteAuthorization {
        guard isCurrent(plan.token), case .planned(let prior, let write) = state,
              write.plan.ordinal == plan.ordinal,
              write.plan.verification != .undoPreview || prior.undoTarget != nil else { return .rejected }
        let offered = interruptionTarget(write.plan, prior, write.context)
        state = .writing(previous: prior, offered: offered, write)
        return .issued(Permit(write.plan))
    }

    func observeLength(_ length: Int?, for token: Token) {
        if isCurrent(token) { state.context?.documentLength = length }
    }

    func finish(_ context: InputContext) -> Step {
        if active && mode != context.previousMode { return showMode(context, then: .finish) }
        if active, case .staged(.some, nil) = candidates {
            return awaitHost(.presenting, context, .present(context.token, withdrawCandidates()))
        }
        if context.retryTap && pendingTap == nil { pendingTap = (.kana, context.time) }
        if let expired = elapsedReservation {
            elapsedReservation = nil
            if active, let pending = currentReservation, pending.id == expired {
                return reserve(pending.callback, due: pending.due, context)
            }
        }
        return context.key == nil ? .idle : .finish(context.disposition)
    }

    // A different owner, a new edit or a changed destination revokes the
    // authority to apply a result. The SDK still owes us one completion.
    private enum Boundary { case leave, replace, click, revokePreview }

    private func cross(_ boundary: Boundary) {
        ledger.retire(state)
        let content: EditPhase
        switch state {
        case .writing(_, let offered, _):
            content = offered
        case .confirmingUndo(var mark, _, _):
            mark.declinedSpelling = nil
            content = .recovering(mark)
        case .planned(let previous, _), .sending(let previous, _),
             .host(let previous, _, _, _), .ready(let previous), .awaitingReset(let previous):
            content = previous
        case .uncertain(let mark): content = .recovering(mark)
        }
        switch boundary {
        case .leave: state = .ready(content.afterLeaving)
        case .replace: state = .ready(content)
        case .click, .revokePreview:
            if var mark = content.mark {
                mark.anchored = true
                state = .ready(boundary == .click && !isOutstandingChange
                    ? .editing(mark) : .recovering(mark))
            } else if case .remainder = content {
                state = .ready(content)
            } else {
                state = .ready(.idle(nil))
            }
        }
    }

    private var isOutstandingChange: Bool {
        switch state {
        case .writing, .planned, .sending, .confirmingUndo, .uncertain: return true
        case .awaitingReset: return true
        case .ready, .host:
            if case .recovering = phase { return true }
            return false
        }
    }

    private func start(_ target: Owner, _ trigger: Trigger, _ time: UInt64) -> InputContext {
        let token = Token(owner: target, operation: OperationID(number()), edit: phase.mark?.version)
        return InputContext(token: token, trigger: trigger, time: time, mode: mode)
    }

    private func detachUnfinishedEdit(_ context: InputContext) -> Step {
        if var mark = phase.mark {
            mark.anchored = true
            recover(mark)
            return discardSession(context)
        }
        return reset(context, then: .finish)
    }

    func prepare(_ context: InputContext) -> Step {
        awaitHost(.prepare, context, .prepare(context.token))
    }

    private var preparingOwner: Bool {
        if case .host(_, _, .prepare, _) = state { return true }
        if case .sending(_, let call) = state, case .activate = call.context.trigger { return true }
        return false
    }

    private func activate(_ target: Owner, _ now: UInt64) -> Step {
        let changed = owner?.field != target.field || owner?.controller != target.controller
        let same = active && !changed
        // A duplicate activation does not prove anything about the mark.
        // In particular never inspect it halfway through setMarkedText.
        if same && state.context != nil {
            switch state {
            case .writing(_, _, let write) where write.plan.verification == .undoPreview:
                cross(.revokePreview)
                advanceContext()
                return .idle
            case .sending(_, let call) where call.request.typingTarget != nil: break
            case .writing, .sending, .host, .confirmingUndo, .planned, .ready, .uncertain, .awaitingReset:
                return .idle
            }
        }
        let previousMode = mode
        let detach = state.needsResetOnDeparture
        cross(.leave)
        if changed {
            if let old = owner, let mark = phase.mark { interrupted[old.field] = mark }
            clearEdit()
            // The inactive field's renderer has already been withdrawn.
            candidate = nil
            pendingTap = nil
            if let old = interrupted.removeValue(forKey: target.field) { recover(old) }
        } else if detach, let mark = phase.mark {
            recover(mark)
            stageCandidates(nil)
            reservation = nil
        }
        owner = target
        active = true
        advanceContext()
        let context = start(target, .activate(changed: changed), now)
        context.previousMode = previousMode
        if changed || detach { return send(.resetContext, context, then: .prepare) }
        return prepare(context)
    }

    private func deactivate(_ target: Owner, _ now: UInt64) -> Step {
        guard active, target == owner else { return .idle }
        let detach = state.needsResetOnDeparture || hasRemainder
        let unissued = state.destination != nil && !state.started && !state.isSplitting
        if reservation?.callback.isCorrection != true { reservation = nil }
        active = false
        pendingTap = nil
        cross(.leave)
        advanceContext()
        let context = start(target, .deactivate, now)
        if detach && unissued {
            // No SDK mutation to finish. Reconcile before reusing this session,
            // or let the next owner's reset retire it in the same call.
            state = .awaitingReset(phase)
            return .idle
        }
        if detach { return detachUnfinishedEdit(context) }
        return finish(context)
    }

    private func key(_ target: Owner, _ key: KeyKind, _ now: UInt64, modifier: Bool) -> Step {
        guard active, owner == target, !preparingOwner else { return .finish(.passThrough) }
        let trigger: Trigger = modifier ? .modifier(key) : .key(key)
        if state.context != nil {
            if modifier { return .finish(.passThrough) }
            let blocked = state.blocksServer
            let split = state.isSplitting
            if !blocked && hasRemainder { return .finish(.consumed) }
            cross(.replace)
            if blocked {
                let context = start(target, trigger, now)
                context.disposition = .passThrough
                if split { return detachUnfinishedEdit(context) }
                return reset(context, then: .finish)
            }
        }
        let context = start(target, trigger, now)
        if key == .kana || key == .eisu {
            if let (last, timestamp) = pendingTap {
                context.doubleTap = key == last && now >= timestamp && now - timestamp < 500_000_000
            }
            pendingTap = context.doubleTap ? nil : (key, now)
        } else if !modifier {
            pendingTap = nil
        }
        if key == .unmapped && !hasRemainder { return delegate(context) }
        return observe(context)
    }

    func reduce(_ event: Event) -> Step {
        let now = event.uptimeNanoseconds
        switch event.kind {
        case .activate(let target): return activate(target, now)
        case .deactivate(let target): return deactivate(target, now)
        case .key(let target, let kind): return key(target, kind, now, modifier: false)
        case .modifier(let target, let kind): return key(target, kind, now, modifier: true)
        case .submit(let target):
            guard owner == target, !hasRemainder, !state.blocksServer else { return .idle }
            guard !ledger.blocksReentry(target) else { return .idle }
            if case .awaitingReset = state { return .idle }
            if case .sending = state { return .idle }
            cross(.replace)
            advanceContext()
            guard phase.mark != nil else { return .idle }
            return observe(start(target, .submit, now))
        case .mode(let target, let value):
            guard active, target == owner, state.context == nil else { return .idle }
            let requested: InputMode = value == .halfASCII && phase.mark == nil ? .direct : value
            return prepare(start(target, .mode(requested), now))
        case .click(let target):
            guard active, target == owner else { return .idle }
            let busy = state.context != nil
            let resetNeeded = state.needsResetOnDeparture
            pendingTap = nil
            cross(.click)
            advanceContext()
            if resetNeeded && !hasRemainder { return discardSession(start(target, .click, now)) }
            guard !busy, candidate != nil else { return .idle }
            return redisplay(start(target, .click, now))
        case .cursor(let target):
            guard active, target == owner, state.context == nil, case .editing = phase else { return .idle }
            return observe(start(target, .cursor, now))
        case .toolResult(let target, let reply):
            guard active, target == owner, state.context == nil, reply.result != nil,
                  !hasRemainder, !ledger.blocksReentry(target) else { return .idle }
            if case .recovering = phase { return .idle }
            return observe(start(target, .toolResult(reply), now))
        case .registerWord(let target):
            guard active, target == owner, state.context == nil else { return .idle }
            return registerWord(start(target, .registerWord, now))
        case .reedit(let target):
            guard active, target == owner, state.context == nil, case .idle = phase else { return .idle }
            return observe(start(target, .reedit, now))
        case .candidate(let token, let action):
            guard active, state.context == nil, owner == token.owner,
                  let (list, shown) = candidate, list == action.list,
                  let page = shown.candidates, page.category == action.category,
                  page.rows.contains(where: { $0.id == action.id && $0.value.utf16.elementsEqual(action.value.utf16) })
            else { return .idle }
            pendingTap = nil
            return observe(start(token.owner, .candidate(action), now))
        case .correctionDue(let token, let id):
            guard active, owner == token.owner,
                  let pending = currentReservation, pending.id == id else { return .idle }
            guard state.context == nil else { elapsedReservation = id; return .idle }
            if !pending.callback.isCorrection { reservation = nil }
            return observe(start(token.owner, .callback(pending.callback), now))
        case .externalDone(let token): return complete(token, .external, event.kind)
        case .prepared(let token, _, _, _): return complete(token, .prepare, event.kind)
        case .recovered(let token, _): return complete(token, .recovery, event.kind)
        case .observed(let token, _): return complete(token, .observation, event.kind)
        case .checked(let token, _): return complete(token, .check, event.kind)
        case .readSelection(let token, _, _): return complete(token, .selection, event.kind)
        case .cancelledBeforeCall(let token, let id), .replied(let token, let id, _, _, _):
            return complete(token, .request(id), event.kind)
        case .wrote(let token, let ordinal, _): return complete(token, .write(ordinal), event.kind)
        case .presented(let token, _): return complete(token, .presentation, event.kind)
        case .scheduled(let token, let id, _): return complete(token, .schedule(id), event.kind)
        }
    }

    private func complete(_ token: Token, _ completion: Completion, _ event: Event.Kind) -> Step {
        if let answer = ledger.settle(token, completion, event) { return answer }
        guard isCurrent(token), state.completion == completion,
              completion.accepts(event, started: state.started) else { return .idle }
        switch state {
        case .ready, .uncertain, .awaitingReset: return .idle
        case .host(let content, let context, let expected, let next):
            state = .ready(content)
            switch expected {
            case .prepare:
                guard case .prepared(_, let succeeded, let caps, let configuration) = event else { return .idle }
                guard succeeded else { return finish(context) }
                capabilities = caps
                if let configuration { settings = configuration }
                if case .mode(let requested) = context.trigger {
                    return mode == requested ? finish(context) : observe(context)
                }
                return resume(context)
            case .recovery:
                guard case .recovered(_, let result) = event else { return .idle }
                return recovered(result, context, then: next)
            case .observation:
                guard case .observed(_, let observation) = event else { return .idle }
                return observed(observation, context, then: next)
            case .checking(let purpose):
                guard case .checked(_, let status) = event else { return .idle }
                return checked(status, purpose, context)
            case .selection:
                guard case .readSelection(_, let protection, let selection) = event else { return .idle }
                guard context.protection == protection else { return finish(context) }
                return selected(selection, context)
            case .presenting, .external:
                return advance(context, next)
            case .scheduling(let id):
                guard case .scheduled(_, _, let succeeded) = event else { return .idle }
                if !succeeded, reservation?.id == id { reservation = nil }
                return finish(context)
            }
        case .sending(let prior, let call):
            return receive(event, call, prior, approving: nil)
        case .confirmingUndo(let mark, let target, let call):
            return receive(event, call, .recovering(mark), approving: target)
        case .planned(let prior, let write):
            guard case .wrote(_, _, .notAttempted) = event else { return .idle }
            state = .ready(prior)
            return written(write.plan, .notAttempted, write.context, then: write.next, original: prior.undoTarget)
        case .writing(let prior, let offered, let write):
            guard case .wrote(_, _, let result) = event else { return .idle }
            let plan = write.plan
            if plan.splitPrefix && result == .unlocatedPrefix {
                state = .ready(.remainder(nil))
            } else if plan.splitPrefix {
                state = .ready(result == .unconfirmed ? prior : offered)
            } else if (result == .unconfirmed || result == .targetChanged), let mark = offered.mark ?? prior.mark {
                state = .uncertain(mark)
            } else {
                state = .ready(offered)
            }
            return written(plan, result, write.context, then: write.next, original: prior.undoTarget)
        }
    }

    private func receive(_ event: Event.Kind, _ call: Exchange, _ prior: EditPhase,
                         approving original: Committed?) -> Step {
        let context = call.context
        let kind = call.request.kind
        if case .cancelledBeforeCall = event {
            state = .ready(prior)
            if let original { return rollback(context, original, disconnected: true) }
            if case .testKey = kind { return send(.key, context) }
            if context.key != nil && context.typingTarget == nil { return delegate(context) }
            return finish(context)
        }
        guard case .replied(_, _, let reply, let protection, let targetValid) = event else { return .idle }
        state = .ready(prior)
        if !targetValid { return discardSession(context) }
        if let original {
            guard original.matches(reply), var mark = prior.mark else {
                return rollback(context, original, disconnected: !reply.sent)
            }
            mark.declinedSpelling = nil
            reconciled(mark)
            context.reply = reply
            return present(context)
        }
        if case .key = kind, let protection, context.protection != protection {
            context.protectionChanged = true
            context.protection = protection
            context.selection = nil
            context.documentLength = nil
            expireUndo()
            if reply.error == .restoreFailed, phase.mark != nil { return interruptRecovery(context) }
        }
        return received(reply, kind, context, then: call.next)
    }
}
