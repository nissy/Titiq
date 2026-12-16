// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

struct Permit: ~Copyable {
    let plan: WritePlan
    fileprivate init(_ plan: WritePlan) { self.plan = plan }
}

struct Mark {
    let version: EditVersion
    let text: String
    let range: DocumentRange?
    let protection: Protection
    let knownLength: Int?
    let previousCaret: DocumentRange?
    let selection: MarkedRange
    let styling: MarkStyle
    var anchored: Bool

    func proof(_ range: DocumentRange, _ protection: Protection) -> Proof {
        .mark(range: range, text: text, protection: protection,
              knownLength: knownLength, previousCaret: previousCaret)
    }
}

struct Committed {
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
    let reply: Reply
}

enum EditPhase {
    case idle
    case editing(Mark)
    case away(Mark)
    case recovering(Mark)
    case remainder(Remainder)

    var mark: Mark? {
        switch self {
        case .editing(let value), .away(let value), .recovering(let value): return value
        case .idle, .remainder: return nil
        }
    }
}

// These values are retained only for the synchronous lifetime of one call.
// Numbering an action is distinct from starting it.
struct ExecutionLedger {
    enum Call { case running, cancelled, returned(Bool) }
    enum Write { case running, returned(WriteOutcome) }
    var requests: [RequestID: Call] = [:]
    var writes: [WriteOrdinal: Write] = [:]
}

enum Trigger {
    case activate(changed: Bool), deactivate, key(KeyKind), submit, mode(InputMode), reedit
    case candidate(CandidateAction), callback(Reply.Callback), cursor, click, toolResult(Reply), registerWord
}

enum FollowUp {
    case finish, route, retryCharacter, changeMode(InputMode), afterMode
    case present, schedule, resume, reset, resetAndRoute, undo, rollback
    case applyReply, launchTool, callback
}

enum CheckPurpose {
    case redraw, continuing, interrupted, beforeUndo, afterPreview, afterSelection, beforeRemainder
}

// A frame never outlives the enclosing synchronous call. A returning SDK call
// may finish an invalidated frame, but cannot install its output in a newer one.
final class Operation {
    enum Waiting {
        case ready, prepare, observation, checking(CheckPurpose), selection, external
        case sending(Request), writing(WritePlan), presenting, scheduling(ReservationID)
    }
    let token: Token
    let trigger: Trigger
    let time: UInt64
    var waiting: Waiting = .ready
    var ledger = ExecutionLedger()
    var valid = true
    var disposition = Disposition.consumed
    var next = FollowUp.finish
    var protection = Protection.normal
    var selection: DocumentRange?
    var documentLength: Int?
    var reply: Reply?
    var selected: SelectedText?
    var preview: Committed?
    var doubleTap = false
    var restoring = false
    var split: Remainder?
    var modeTarget: InputMode?
    var correctionLength: UInt32 = 0
    var refreshedSettings: InputSettings?
    var reconversionCallback: Reply.Callback?
    var retryTap = false
    var previousMode: InputMode
    var registration: Int32?
    var key: KeyKind? {
        if case .key(let key) = trigger { return key }
        return nil
    }
    var writingMark: Bool {
        if case .writing(let plan) = waiting, case .mark = plan.action { return true }
        return false
    }
    var blocksServer: Bool {
        if split != nil { return true }
        if case .writing(let plan) = waiting, case .commit = plan.action { return true }
        return false
    }
    init(token: Token, trigger: Trigger, time: UInt64, mode: InputMode) {
        self.previousMode = mode
        self.token = token
        self.trigger = trigger
        self.time = time
    }
}

@MainActor
final class Core {
    private(set) var settings: InputSettings
    private(set) var capabilities: FieldCapabilities = []
    private(set) var configurationRetry = false
    var mode: InputMode
    var owner: Owner?
    var active = false
    var phase = EditPhase.idle
    var interrupted: [FieldID: Mark] = [:]
    var committed: Committed?
    var returnMode: InputMode?
    var pendingTap: (KeyKind, UInt64)?
    var candidate: (ListID, Reply)?
    var reservation: (ReservationID, Reply.Callback)?
    var revision: UInt32 = 0
    private var sequence: UInt64 = 0
    private var frames: [Operation] = []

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
        guard let top = frames.last else { return false }
        return top.valid && top.token == token && owner == token.owner
    }

    func changesClient(_ token: Token) -> Bool {
        guard isCurrent(token), case .activate(let changed) = frames.last?.trigger else { return false }
        return changed
    }

    func forgetReleasedFields(_ live: Set<FieldID>) {
        interrupted = interrupted.filter { live.contains($0.key) }
    }

    func cancelTap() { pendingTap = nil }

    func beginRequest(_ request: Request) -> Bool {
        guard isCurrent(request.token), let op = frames.last,
              case .sending(let expected) = op.waiting, expected.id == request.id,
              op.ledger.requests[request.id] == nil else { return false }
        op.ledger.requests[request.id] = .running
        return true
    }

    func issuePermit(_ plan: WritePlan) -> WriteAuthorization {
        guard isCurrent(plan.token), let op = frames.last,
              case .writing(let original) = op.waiting, original.ordinal == plan.ordinal,
              op.ledger.writes[plan.ordinal] == nil else { return .rejected }
        op.ledger.writes[plan.ordinal] = .running
        return .issued(Permit(original))
    }

    func observeLength(_ length: Int?, for token: Token) {
        if isCurrent(token) { frames.last?.documentLength = length }
    }

    func finish(_ op: Operation) -> Step {
        guard frames.last === op else { return .idle }
        if isCurrent(op.token) {
            // A reset can restore a temporary mode without producing a
            // candidate presentation. Publish this change exactly once.
            if active && mode != op.previousMode { return showMode(op, then: .finish) }
            if let updated = op.refreshedSettings {
                settings = updated
                configurationRetry = false
            }
            if op.retryTap && pendingTap == nil { pendingTap = (.kana, op.time) }
        }
        frames.removeLast()
        return op.key == nil ? .idle : .finish(op.disposition)
    }

    private func start(_ target: Owner, _ trigger: Trigger, _ time: UInt64) -> Operation {
        frames.last?.valid = false
        let token = Token(owner: target, operation: OperationID(number()), edit: phase.mark?.version)
        let op = Operation(token: token, trigger: trigger, time: time, mode: mode)
        frames.append(op)
        return op
    }

    // IMK can synchronously deliver the next key from inside setMarkedText.
    // Let the inner operation check the new mark against the document. The
    // outer write still has no result and cannot be counted as confirmed.
    private func adoptInFlightMark(_ parent: Operation) {
        guard case .writing(let plan) = parent.waiting,
              case .running = parent.ledger.writes[plan.ordinal],
              case .mark(let text, let selection) = plan.action, parent.preview == nil,
              !parent.blocksServer else { return }
        phase = text.isEmpty ? .idle : .editing(makeMark(text, selection, plan.styling, plan.expectedChange, parent))
    }

    private func liveFrame(_ token: Token) -> Operation? {
        guard let op = frames.last, op.token == token else { return nil }
        return op
    }

    private var preparingOwner: Bool {
        guard let op = frames.last, op.valid, case .activate = op.trigger else { return false }
        switch op.waiting {
        case .prepare, .sending: return true
        case .observation, .checking, .selection, .writing, .presenting, .scheduling, .external, .ready: return false
        }
    }

    private func repeatingActivation(_ target: Owner) -> Bool {
        guard active, owner?.field == target.field, owner?.controller == target.controller,
              let op = frames.last, op.valid else { return false }
        if preparingOwner { return true }
        switch op.waiting {
        case .checking, .observation: return true
        case .writing(let plan):
            return op.ledger.writes[plan.ordinal] == nil
        case .prepare, .sending, .selection, .presenting, .scheduling, .external, .ready: return false
        }
    }

    func reduce(_ event: Event) -> Step {
        let now = event.uptimeNanoseconds
        switch event.kind {
        case .activate(let target):
            if repeatingActivation(target) { return .idle }
            let previousMode = mode
            let changed = owner?.field != target.field
            if changed {
                if let old = owner, let mark = phase.mark { interrupted[old.field] = mark }
                clearEdit()
                committed = nil
                pendingTap = nil
                if let old = interrupted.removeValue(forKey: target.field) { phase = .recovering(old) }
            } else if let mark = phase.mark, case .editing = phase {
                phase = .away(mark)
            }
            owner = target
            active = true
            revision &+= 1
            let op = start(target, .activate(changed: changed), now)
            op.previousMode = previousMode
            op.waiting = .prepare
            return .perform(.prepare(op.token))
        case .deactivate(let target):
            guard active, target == owner else { return .idle }
            let discard = frames.last?.split != nil || hasRemainder
            active = false
            pendingTap = nil
            revision &+= 1
            if case .editing(let mark) = phase { phase = .away(mark) }
            let op = start(target, .deactivate, now)
            if discard { return reset(op, then: .finish) }
            return finish(op)
        case .key(let target, let key):
            guard active, owner == target, !preparingOwner else { return .finish(.passThrough) }
            if let parent = frames.last, parent.valid {
                if parent.blocksServer || (hasRemainder && parent.writingMark) {
                    let op = start(target, .key(key), now)
                    op.disposition = .passThrough
                    return reset(op, then: .finish)
                }
                if hasRemainder { return .finish(.consumed) }
                adoptInFlightMark(parent)
            }
            let op = start(target, .key(key), now)
            if key == .kana || key == .eisu {
                if let (last, at) = pendingTap {
                    op.doubleTap = key == last && now >= at && now - at < 500_000_000
                }
                pendingTap = op.doubleTap ? nil : (key, now)
            } else {
                pendingTap = nil
            }
            if key == .unmapped && !hasRemainder { return delegate(op) }
            return observe(op)
        case .submit(let target):
            guard owner == target, phase.mark != nil, !hasRemainder,
                  !frames.contains(where: { $0.valid && $0.blocksServer }) else { return .idle }
            return observe(start(target, .submit, now))
        case .mode(let target, let value):
            let requested: InputMode = value == .halfASCII && phase.mark == nil ? .direct : value
            guard active, target == owner, mode != requested,
                  frames.last?.blocksServer != true else { return .idle }
            return observe(start(target, .mode(requested), now))
        case .click(let target):
            guard active, target == owner else { return .idle }
            pendingTap = nil
            committed = nil
            revision &+= 1
            if var mark = phase.mark, case .editing = phase {
                mark.anchored = true
                phase = .editing(mark)
            }
            guard frames.isEmpty, candidate != nil else { return .idle }
            return redisplay(start(target, .click, now))
        case .cursor(let target):
            guard active, target == owner, frames.isEmpty, case .editing = phase else { return .idle }
            return observe(start(target, .cursor, now))
        case .toolResult(let target, let reply):
            guard active, target == owner, frames.isEmpty, reply.result != nil,
                  !hasRemainder else { return .idle }
            if case .recovering = phase { return .idle }
            return observe(start(target, .toolResult(reply), now))
        case .registerWord(let target):
            guard active, target == owner, frames.isEmpty else { return .idle }
            return registerWord(start(target, .registerWord, now))
        case .reedit(let target):
            guard active, target == owner, frames.isEmpty, case .idle = phase else { return .idle }
            return observe(start(target, .reedit, now))
        case .candidate(let token, let action):
            guard active, frames.isEmpty, owner == token.owner,
                  let (list, shown) = candidate, list == action.list,
                  let page = shown.candidates, page.category == action.category,
                  page.rows.contains(where: { $0.id == action.id && $0.value.utf16.elementsEqual(action.value.utf16) })
            else { return .idle }
            pendingTap = nil
            return observe(start(token.owner, .candidate(action), now))
        case .correctionDue(let token, let id):
            guard active, owner == token.owner, frames.isEmpty,
                  let (expected, correction) = reservation, id == expected else { return .idle }
            reservation = nil
            return observe(start(token.owner, .callback(correction), now))

        case .externalDone(let token):
            guard let op = liveFrame(token), case .external = op.waiting else { return .idle }
            return isCurrent(token) ? advance(op) : finish(op)
        case .prepared(let token, let ok, let caps, let configuration, let retry):
            guard let op = liveFrame(token), case .prepare = op.waiting else { return .idle }
            guard isCurrent(token), ok else { return finish(op) }
            capabilities = caps
            if let configuration { settings = configuration }
            configurationRetry = retry
            return changesClient(token) ? send(.resetContext, op, then: .resume) : resume(op)
        case .observed(let token, let observation):
            guard let op = liveFrame(token), case .observation = op.waiting else { return .idle }
            guard isCurrent(token) else { return finish(op) }
            return observed(observation, op)
        case .checked(let token, let ok):
            guard let op = liveFrame(token), case .checking(let purpose) = op.waiting else { return .idle }
            guard isCurrent(token) else { return finish(op) }
            return checked(ok, purpose, op)
        case .readSelection(let token, let protection, let selection):
            guard let op = liveFrame(token), case .selection = op.waiting else { return .idle }
            guard isCurrent(token), op.protection == protection else { return finish(op) }
            return selected(selection, op)
        case .cancelledBeforeCall(let token, let id):
            guard let op = liveFrame(token), case .sending(let req) = op.waiting,
                  req.id == id else { return .idle }
            op.ledger.requests[id] = .cancelled
            guard isCurrent(token) else { return finish(op) }
            if case .testKey = req.kind { return send(.key, op) }
            if op.key != nil { op.disposition = .passThrough }
            return finish(op)
        case .replied(let token, let id, let reply, let configuration, let protection):
            guard let op = liveFrame(token), case .sending(let req) = op.waiting,
                  req.id == id, case .running = op.ledger.requests[id] else { return .idle }
            op.ledger.requests[id] = .returned(reply.sent)
            guard isCurrent(token) else { return finish(op) }
            if let configuration { op.refreshedSettings = configuration }
            // Like KeyContextKeepsTheReplyWhenProtectionChangesDuringSend:
            // the first ordinary key already belongs to this client. Do not
            // reuse the old selection or record an undo target across the switch.
            if case .key = req.kind, case .idle = phase,
               let protection, op.protection != protection {
                op.protection = protection
                op.selection = nil
                op.documentLength = nil
                committed = nil
            }
            return received(reply, req.kind, op)
        case .wrote(let token, let ordinal, let outcome):
            guard let op = liveFrame(token), case .writing(let plan) = op.waiting,
                  plan.ordinal == ordinal else { return .idle }
            if case .running = op.ledger.writes[ordinal] {} else if outcome != .notAttempted { return .idle }
            op.ledger.writes[ordinal] = .returned(outcome)
            guard isCurrent(token) else { return finish(op) }
            return written(plan, outcome, op)
        case .presented(let token, _):
            guard let op = liveFrame(token), case .presenting = op.waiting else { return .idle }
            guard isCurrent(token) else { return finish(op) }
            return advance(op)
        case .scheduled(let token, let id, let ok):
            guard let op = liveFrame(token), case .scheduling(let expected) = op.waiting,
                  expected == id else { return .idle }
            if isCurrent(token), !ok, reservation?.0 == id { reservation = nil }
            return finish(op)
        }
    }
}
