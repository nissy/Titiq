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

// Whether the SDK call of a started write is still on the stack.
enum SDKCall { case running, returned }

struct Mark {
    let version: EditVersion
    let text: String
    var range: DocumentRange?
    let protection: Protection
    let selection: MarkedRange
    let styling: MarkStyle
    var anchored: Bool
    var undo: UndoEvidence?
    // held: UTF-16 units at the start of the text that the session already
    // committed in this same edit, still shown marked because the field has
    // no usable length to place a prefix (#211). Only Core.held(_:) adds
    // them to a reply; a new edit or another destination never carries them.
    var held = 0
    var heldText: String { String(decoding: text.utf16.prefix(held), as: UTF16.self) }

    enum UndoEvidence {
        case preview(Committed, inferred: DocumentRange?)
        case restored(length: Int, inferred: DocumentRange?)
    }

    var original: Committed? {
        guard case .preview(let value, _) = undo else { return nil }
        return value
    }
    var knownLength: Int? {
        if case .restored(let length, _) = undo { return length }
        return original?.span.length
    }
    var previousCaret: DocumentRange? {
        switch undo {
        case .preview(_, let caret), .restored(_, let caret): return caret
        case nil: return nil
        }
    }

    mutating func releaseOriginal() {
        if case .preview(let value, let caret) = undo {
            undo = .restored(length: value.span.length, inferred: caret)
        }
    }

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
    let edit: EditID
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
        case .editing(let value), .recovering(let value): return value
        case .away(var value):
            value.anchored = true
            return value
        case .idle, .remainder: return nil
        }
    }

    var requiringProof: EditPhase {
        switch self {
        case .editing(var mark):
            mark.anchored = true
            return .editing(mark)
        case .recovering(var mark):
            mark.anchored = true
            return .recovering(mark)
        case .away, .idle, .remainder: return self
        }
    }

    var afterLeaving: EditPhase {
        switch self {
        case .editing(let mark), .away(let mark):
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

// An IMK call may outlive its edit. The receipt cannot restore any field data.
final class InputContext {
    let token: Token
    let trigger: Trigger
    let time: UInt64
    // The context revision this operation belongs to. See Core.continues.
    var revision: UInt32
    var disposition: Disposition?
    var key: KeyKind? {
        if case .key(let key) = trigger { return key }
        if case .modifier(let key) = trigger { return key }
        return nil
    }

    init(token: Token, trigger: Trigger, time: UInt64, revision: UInt32) {
        self.token = token
        self.trigger = trigger
        self.time = time
        self.revision = revision
    }
}

struct EditEvidence {
    // Two facts with different lifetimes (#257). `privacy` decides what may
    // be read, sent or learnt: once the operation met protection it stays
    // private. `protection` is the field as last seen, which a write must
    // match. Both change only through `adopt`.
    private(set) var privacy = Protection.normal
    private(set) var protection = Protection.normal
    mutating func adopt(_ seen: Protection) {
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
}

enum HostResult {
    case settings, observation, recovery, checking(CheckPurpose), selection
    case external, presenting, presentingCandidates(ListID), scheduling(ReservationID)
}

private enum Completion: Equatable {
    case prepare, settings, observation, recovery, check, selection, external, presentation
    case schedule(ReservationID), request(RequestID), write(WriteOrdinal)
}

// Once a different edit takes ownership, keep only the outstanding
// completion, key answer and word registration. Never retain the client's
// text for cleanup.
private struct ExecutionLedger {
    private struct Entry {
        let completion: Completion
        let answer: Disposition?
        let started: Bool
        let blocksServer: Bool
        // Opening the word register does not depend on the field; the field
        // only supplies its initial text (#261).
        let registering: Bool
    }
    private var pending: [Token: Entry] = [:]

    mutating func retire(_ state: EditStage, answer: Disposition, registering: Bool) {
        guard let context = state.context, let completion = state.completion else { return }
        pending[context.token] = Entry(completion: completion,
            answer: context.key == nil ? nil : answer,
            started: state.started, blocksServer: state.blocksServer,
            registering: registering)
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
        if entry.registering {
            pending[token] = Entry(completion: .external, answer: entry.answer, started: true,
                                   blocksServer: entry.blocksServer, registering: false)
            return .perform(.external(token, .registerWord(selection: nil)))
        }
        pending.removeValue(forKey: token)
        return entry.answer.map(Step.finish) ?? Step.idle
    }
}

private extension Completion {
    func accepts(_ event: Event.Kind, started: Bool) -> Bool {
        switch self {
        case .write:
            guard case .wrote(_, _, let outcome) = event else { return false }
            return started == outcome.attempted
        case .request:
            if case .cancelledBeforeCall = event { return true }
            return started
        case .prepare, .settings, .observation, .recovery, .check, .selection, .external, .presentation, .schedule:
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
    let revision: UInt32
}

// The only mutable edit is Core.state. No client code can construct its
// alternatives. Host queries carry the unchanged content until they return.
private enum EditStage {
    case unprepared(EditPhase)
    case preparing(EditPhase, InputContext)
    case ready(EditPhase)
    case host(EditPhase, InputContext, HostResult, FollowUp)
    case sending(EditPhase, Exchange)
    case confirmingUndo(Mark, Exchange)
    case planned(EditPhase, Destination)
    case writing(previous: EditPhase, offered: EditPhase, Destination, SDKCall)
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
            case .presenting, .presentingCandidates: return .presentation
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

struct EditState {
    fileprivate var stage = EditStage.ready(.idle(nil))
    var evidence: EditEvidence
    var mode: InputMode
    var returnMode: InputMode?
    var reservation: Core.Reservation?
    var candidates: CandidateDisplay?
    var elapsedReservation: ReservationID?
    var pendingTap: (KeyKind, UInt64)?

    init(mode: InputMode) {
        self.mode = mode
        evidence = EditEvidence(previousMode: mode)
    }
}

@MainActor
final class Core {
    private(set) var settings: InputSettings
    private(set) var capabilities: FieldCapabilities = []
    private(set) var owner: Owner?
    private(set) var active = false
    private var state: EditState
    var phase: EditPhase { state.stage.content }
    var candidates: CandidateDisplay? { state.candidates }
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
    var candidate: (ListID, Reply)? {
        switch state.candidates {
        case .requested(let list, let reply), .shown(let list, let reply): return (list, reply)
        case .staged, nil: return nil
        }
    }

    // The list that authorizes candidate actions for this activation.
    func shownCandidates(for token: Token) -> (ListID, Reply)? {
        guard active, owner == token.owner, case .shown(let list, let reply) = state.candidates else { return nil }
        return (list, reply)
    }

    func requestCandidates(_ list: ListID, _ reply: Reply, _ display: Presentation, _ context: InputContext,
                           then next: FollowUp) -> Step {
        let step = awaitHost(.presentingCandidates(list), context, then: next, .present(context.token, display))
        if case .perform = step { state.candidates = .requested(list, reply) }
        return step
    }

    func stageCandidates(_ reply: Reply?) {
        state.candidates = .staged(previous: state.candidates?.list, next: reply)
    }

    var candidateReply: Reply? { state.candidates?.reply }

    func withdrawCandidates() -> Presentation {
        let list = state.candidates?.list ?? ListID(number())
        state.candidates = nil
        return hide(list)
    }

    // The list expired when the mark entered recovery (enterRecovery); hide
    // its window once.
    func hideRecoveredCandidates(_ frame: InputContext, then next: FollowUp) -> Step {
        guard state.candidates?.list != nil else { return advance(frame, next) }
        return awaitHost(.presenting, frame, then: next, .present(frame.token, withdrawCandidates()))
    }

    // A hidden window keeps the direction of a mark that continues (#259).
    func hide(_ list: ListID) -> Presentation {
        .hideCandidates(list, edit: phase.mark?.version.edit)
    }

    typealias Reservation = (id: ReservationID, callback: Reply.Callback, due: UInt64, edit: EditVersion?)
    var reservation: Reservation? {
        get { state.reservation }
        set { state.reservation = newValue }
    }
    var currentReservation: Reservation? {
        guard let reservation, reservation.edit == phase.mark?.version else { return nil }
        return reservation
    }
    private(set) var revision: UInt32 = 0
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

    // The caret may no longer follow our last commit. Anything that began
    // before this must not restore text, or count as half of a Kana pair.
    func advanceContext() {
        expireUndo()
        if case (.kana, _)? = state.pendingTap { state.pendingTap = nil }
        revision &+= 1
    }

    // An operation that resets or finishes an old mark on its way goes on.
    func advanceContext(within context: InputContext) {
        let continuing = continues(context)
        advanceContext()
        if continuing { context.revision = revision }
    }

    func continues(_ context: InputContext) -> Bool { context.revision == revision }

    // A pending query or request carries the same committed word. Expire it
    // there too: each remaining step stops on its own without a target.
    func expireUndo() {
        guard phase.undoTarget != nil else { return }
        switch state.stage {
        case .ready: state.stage = .ready(.idle(nil))
        case .host(_, let context, let result, let next): state.stage = .host(.idle(nil), context, result, next)
        case .sending(_, let call): state.stage = .sending(.idle(nil), call)
        case .planned(_, let write): state.stage = .planned(.idle(nil), write)
        // A started write settles with the result the application returns.
        case .unprepared, .preparing, .writing, .confirmingUndo, .awaitingReset: break
        }
    }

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
        guard receipt.owner == owner, case .ready(let prior) = state.stage else { return }
        if let mark = prior.mark, mark.version != receipt.version { return }
        guard !hasRemainder else { return }
        state.stage = .ready(.idle(undo))
    }

    struct MarkEnd {
        let version: EditVersion
        init?(_ report: ObservedRange, for mark: Mark) {
            guard EditProof.noMark(report) else { return nil }
            version = mark.version
        }
    }

    func markEnded(_ proof: MarkEnd) {
        guard case .ready(let prior) = state.stage, prior.mark?.version == proof.version else { return }
        state.stage = .ready(.idle(nil))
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
        state.stage = .ready(.idle(nil))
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

    func reconciled(_ mark: Mark) {
        guard case .ready(let prior) = state.stage, prior.mark?.version == mark.version else { return }
        state.stage = .ready(.editing(mark))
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
        state.stage = .ready(.recovering(mark))
        stageCandidates(nil)
        reservation = nil
    }

    func awaitHost(_ result: HostResult, _ context: InputContext, then next: FollowUp = .finish,
                   _ effect: Effect) -> Step {
        guard case .ready(let content) = state.stage else { return denied(context) }
        state.stage = .host(content, context, result, next)
        return .perform(effect)
    }

    func request(_ request: Request, _ context: InputContext, then next: FollowUp) -> Step {
        guard case .ready(let content) = state.stage else { return denied(context) }
        let call = Exchange(request: request, context: context, next: next)
        if case .undo(let id) = request.kind {
            // The previewed mark alone carries what UNDO may take back (#339).
            guard case .recovering(let mark) = content, mark.original?.id == id
            else { return finish(context) }
            state.stage = .confirmingUndo(mark, call)
        } else {
            state.stage = .sending(content, call)
        }
        return .perform(.send(request))
    }

    func beginRequest(_ request: Request) -> Bool {
        guard isCurrent(request.token) else { return false }
        switch state.stage {
        case .sending(let prior, var call) where call.request.id == request.id && call.dispatch == .proposed:
            if case .reconvert = call.request.kind, !continues(call.context) { return false }
            call.dispatch = .started
            state.stage = .sending(prior, call)
            if case .correct = call.request.kind { reservation = nil }
            // The context met protection while it was read: the field was
            // seen protected, so this is the operation's change (#257).
            if request.context.text == .protected, facts.privacy == .normal {
                invalidateAccess(.protected)
            }
        case .confirmingUndo(let mark, var call)
            where call.request.id == request.id && call.dispatch == .proposed:
            call.dispatch = .started
            state.stage = .confirmingUndo(mark, call)
        case .sending, .confirmingUndo, .planned, .writing, .ready, .preparing, .unprepared, .awaitingReset, .host:
            return false
        }
        return true
    }

    func propose(_ plan: WritePlan, _ context: InputContext, then next: FollowUp) -> Step {
        guard case .ready(let prior) = state.stage else { return denied(context) }
        state.stage = .planned(prior, Destination(plan: plan, context: context, next: next, revision: revision))
        return .perform(.write(plan))
    }

    func issuePermit(_ plan: WritePlan) -> WriteAuthorization {
        guard isCurrent(plan.token), case .planned(let prior, let write) = state.stage,
              write.plan.ordinal == plan.ordinal,
              write.plan.verification != .undoPreview || prior.undoTarget != nil,
              facts.selected == nil || continues(write.context) else { return .rejected }
        let offered = interruptionTarget(write.plan, prior, write.context)
        state.stage = .writing(previous: prior, offered: offered, write, .running)
        return .issued(Permit(write.plan) { [weak self] in self?.callReturned(plan) })
    }

    private func callReturned(_ plan: WritePlan) {
        guard case .writing(let prior, let offered, let write, .running) = state.stage,
              write.plan.token == plan.token, write.plan.ordinal == plan.ordinal else { return }
        state.stage = .writing(previous: prior, offered: offered, write, .returned)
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
        if active, case .staged(.some, nil) = state.candidates {
            return awaitHost(.presenting, context, .present(context.token, withdrawCandidates()))
        }
        if facts.retryTap && state.pendingTap == nil && continues(context) { state.pendingTap = (.kana, context.time) }
        if let expired = state.elapsedReservation {
            state.elapsedReservation = nil
            if active, let pending = currentReservation, pending.id == expired {
                return reserve(pending.callback, due: pending.due, context)
            }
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
        let content: EditPhase
        switch state.stage {
        case .ready(let prior), .awaitingReset(let prior), .unprepared(let prior),
             .preparing(let prior, _), .host(let prior, _, _, _), .sending(let prior, _),
             .planned(let prior, _):
            content = prior
        case .writing(_, let offered, _, _):
            content = offered
        case .confirmingUndo(var mark, _):
            mark.releaseOriginal()
            content = .recovering(mark)
        }
        // Never hand an old key to the application in a different field.
        retire(answer: state.stage.context?.disposition ?? .consumed)
        state.stage = .ready(content.afterLeaving)
        // A list authorizes actions only within the activation that
        // presented it (#238). Its reply stays for a later redisplay, which
        // is then a new list.
        if case .shown(let list, let reply) = state.candidates { state.candidates = .requested(list, reply) }
        facts = EditEvidence(previousMode: mode)
        return detach
    }

    // The retired operation keeps its outstanding completion, key answer
    // and word registration.
    private func retire(answer: Disposition) {
        ledger.retire(state.stage, answer: answer, registering: facts.registering)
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
        let content: EditPhase
        let next: Replacement
        switch state.stage {
        case .unprepared, .preparing, .awaitingReset: return .decline
        case .ready: return .proceed
        case .host(let prior, _, _, _): content = prior; next = .proceed
        case .sending(let prior, let call):
            content = prior
            // Only a request bound to a different insertion point must stop
            // typing here. An ordinary new key belongs to this same session.
            next = call.request.typingTarget != nil && call.dispatch == .started ? .detach : .proceed
        case .confirmingUndo(var mark, _):
            mark.releaseOriginal()
            content = .recovering(mark)
            next = .detach
        case .planned(let prior, _):
            content = prior
            if state.stage.isSplitting || state.stage.needsResetOnDeparture(facts) {
                next = .detach
            } else {
                next = state.stage.blocksServer ? .reset : .proceed
            }
        case .writing(_, let offered, _, _):
            content = offered
            if state.stage.isSplitting {
                next = .detach
            } else {
                next = state.stage.blocksServer ? .reset : .proceed
            }
        }
        retire(answer: retiredAnswer())
        state.stage = .ready(content)
        return next
    }

    private func click(_ target: Owner, _ now: UInt64) -> Step {
        guard active, owner == target else { return .idle }
        state.pendingTap = nil
        // A click in setMarkedText changes the next proof, not the result
        // of this write. Preserve the outstanding permit and its completion.
        switch state.stage {
        case .writing(let prior, .editing(var mark), let write, let call) where !state.stage.isSplitting:
            mark.anchored = true
            state.stage = .writing(previous: prior, offered: .editing(mark), write, call)
            advanceContext()
            return .idle
        case .preparing(let prior, let context):
            state.stage = .preparing(prior.requiringProof, context)
            advanceContext()
            return .idle
        case .unprepared, .awaitingReset: return .idle
        case .sending where preparingOwner: return .idle
        case .ready, .host, .sending, .confirmingUndo, .planned, .writing: break
        }
        let busy = state.stage.context != nil
        let needsReset = state.stage.needsResetOnDeparture(facts)
        let interrupted = beginReplacement()
        guard case .ready(let prior) = state.stage else { return .idle }
        state.stage = .ready(prior.requiringProof)
        advanceContext()
        if needsReset && !hasRemainder {
            if case .detach = interrupted, let mark = phase.mark { recover(mark) }
            return discardSession(start(target, .click, now))
        }
        guard !busy, candidate != nil else { return .idle }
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
        guard case .ready(let prior) = state.stage else { return denied(context) }
        state.stage = .preparing(prior, context)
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
            state.stage = .ready(.idle(nil))
            releasePresentation()
            // The inactive field's renderer has already been withdrawn.
            state.candidates = nil
            state.pendingTap = nil
            if let old = interrupted.removeValue(forKey: target.field) {
                state.stage = .ready(.recovering(old))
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
        if reservation?.callback.isCorrection != true { reservation = nil }
        let detach = endHold()
        advanceContext()
        let context = start(target, .deactivate, now)
        if detach && unissued {
            // No SDK mutation to finish. Reconcile before reusing this session,
            // or let the next owner's reset retire it in the same call.
            state.stage = .awaitingReset(phase)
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
        state.stage = .ready(.idle(nil))
        _ = withdrawCandidates()  // nothing to hide in a field that is gone
        reservation = nil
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
        guard active, owner == target, !preparingOwner else { return .finish(.passThrough) }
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
        case .activate(let target, let live): return activate(target, live: live, now)
        case .deactivate(let target): return deactivate(target, now)
        case .key(let target, let kind): return key(target, kind, now, modifier: false)
        case .modifier(let target, let kind): return key(target, kind, now, modifier: true)
        case .submit(let target):
            guard owner == target, !preparingOwner, !hasRemainder else { return .idle }
            // The commit goes on. Its undo does not, as with the old controller.
            if state.stage.commitOutsideItsCall {
                advanceContext()
                return .idle
            }
            guard !state.stage.blocksServer else { return .idle }
            if case .writing(_, let offered, _, _) = state.stage {
                guard offered.mark != nil else { return .idle }
            } else if phase.mark == nil {
                advanceContext()
                return .idle
            }
            guard !ledger.blocksReentry(target) else { return .idle }
            if case .awaitingReset = state.stage { return .idle }
            if case .sending = state.stage { return .idle }
            switch beginReplacement() {
            case .decline: return .idle
            case .reset, .detach: return detachUnfinishedEdit(start(target, .submit, now))
            case .proceed: break
            }
            advanceContext()
            guard phase.mark != nil else { return .idle }
            return observe(start(target, .submit, now))
        case .mode(let target, let value):
            guard active, target == owner, case .ready = state.stage else { return .idle }
            let requested: InputMode = value == .halfASCII && phase.mark == nil ? .direct : value
            let context = start(target, .mode(requested), now)
            return awaitHost(.settings, context, .refreshSettings(context.token, capabilities))
        case .click(let target): return click(target, now)
        case .cursor(let target):
            guard active, target == owner, state.stage.context == nil, case .editing = phase else { return .idle }
            return observe(start(target, .cursor, now))
        case .toolResult(let target, let reply):
            guard active, target == owner, state.stage.context == nil, reply.result != nil,
                  !hasRemainder, !ledger.blocksReentry(target) else { return .idle }
            if case .recovering = phase { return .idle }
            return observe(start(target, .toolResult(reply), now))
        case .registerWord(let target):
            guard active, target == owner, state.stage.context == nil else {
                // The operation under way already opens it: one request, one launch.
                if state.stage.context != nil && facts.registering { return .idle }
                return .openEmptyWordRegister
            }
            return registerWord(start(target, .registerWord, now))
        case .reedit(let target):
            guard active, target == owner, state.stage.context == nil, case .idle = phase else { return .idle }
            return observe(start(target, .reedit, now))
        case .candidate(let token, let action):
            guard active, state.stage.context == nil, let (list, shown) = shownCandidates(for: token),
                  list == action.list,
                  let page = shown.candidates, page.category == action.category,
                  page.rows.contains(where: { $0.id == action.id && $0.value.utf16.elementsEqual(action.value.utf16) })
            else { return .idle }
            state.pendingTap = nil
            return observe(start(token.owner, .candidate(action), now))
        case .correctionDue(let token, let id):
            guard active, owner == token.owner,
                  let pending = currentReservation, pending.id == id else { return .idle }
            guard state.stage.context == nil else { state.elapsedReservation = id; return .idle }
            if !pending.callback.isCorrection { reservation = nil }
            return observe(start(token.owner, .callback(pending.callback), now))
        case .externalDone(let token): return complete(token, .external, event.kind)
        case .prepared(let token, _, _, _): return complete(token, .prepare, event.kind)
        case .settingsRefreshed(let token, _): return complete(token, .settings, event.kind)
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
        guard isCurrent(token), state.stage.completion == completion,
              completion.accepts(event, started: state.stage.started) else { return .idle }
        switch state.stage {
        case .ready, .unprepared, .awaitingReset: return .idle
        case .preparing(let content, let context):
            guard case .prepared(_, let succeeded, let caps, let configuration) = event else { return .idle }
            guard succeeded else {
                state.stage = .unprepared(content)
                facts = EditEvidence(previousMode: mode)
                return .idle
            }
            state.stage = .ready(content)
            capabilities = caps
            if let configuration { settings = configuration }
            return resume(context)
        case .host(let content, let context, let expected, let next):
            state.stage = .ready(content)
            switch expected {
            case .settings:
                guard case .settingsRefreshed(_, let configuration?) = event,
                      case .mode(let requested) = context.trigger else { return finish(context) }
                settings = configuration
                return mode == requested ? finish(context) : observe(context)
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
                return selected(facts.privacy == protection ? selection : .unavailable, context)
            case .presenting, .external:
                return advance(context, next)
            case .presentingCandidates(let id):
                // Only the bridge's acceptance of this very request lets the
                // list authorize candidate actions.
                if case .presented(_, true) = event, case .requested(let list, let reply) = state.candidates,
                   list == id {
                    state.candidates = .shown(list, reply)
                }
                return advance(context, next)
            case .scheduling(let id):
                guard case .scheduled(_, _, let succeeded) = event else { return .idle }
                if !succeeded, reservation?.id == id { reservation = nil }
                return finish(context)
            }
        case .sending(let prior, let call):
            return receive(event, call, prior, approving: nil)
        case .confirmingUndo(let mark, let call):
            return receive(event, call, .recovering(mark), approving: mark.original)
        case .planned(let prior, let write):
            guard case .wrote(_, _, let outcome) = event, !outcome.attempted else { return .idle }
            state.stage = .ready(prior)
            return written(write.plan, outcome, write.context, then: write.next, original: prior.undoTarget)
        case .writing(let prior, let offered, let write, _):
            guard case .wrote(_, _, let result) = event else { return .idle }
            var plan = write.plan
            // A commit stands whatever arrived meanwhile, but not its undo.
            if write.revision != revision { plan.undoID = nil }
            if plan.splitPrefix && result == .unlocatedPrefix {
                state.stage = .ready(.remainder(nil))
            } else if plan.splitPrefix {
                state.stage = .ready(result == .unconfirmed ? prior : offered)
            } else if result == .unconfirmed || result == .targetChanged, var mark = offered.mark ?? prior.mark {
                mark.anchored = true
                enterRecovery(mark)
            } else {
                state.stage = .ready(offered)
            }
            let receipt = AppliedCommit(plan, result, prior: prior)
            return written(plan, result, write.context, then: write.next, original: prior.undoTarget,
                           receipt: receipt)
        }
    }

    // Created only after matching the owner's started request and its ID.
    // This is a server result, never an AppliedCommit or MarkEnd.
    struct ServerResponse {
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

    private func receive(_ event: Event.Kind, _ call: Exchange, _ prior: EditPhase,
                         approving original: Committed?) -> Step {
        let context = call.context
        let kind = call.request.kind
        if case .cancelledBeforeCall = event {
            state.stage = .ready(prior)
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
        guard case .replied(_, _, let reply, let protection, let targetValid) = event else { return .idle }
        state.stage = .ready(prior)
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
}
