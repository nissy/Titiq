// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

@objc public enum TQTrialWrite: Int { case notOffered, returned, unknown }

@objcMembers public final class TQTrialObserved: NSObject {
    public let host: AnyObject?
    public let secure: Bool
    public let marked: NSValue?
    public let markedText: String?
    public let caret: NSValue?
    @objc(initWithHost:secure:marked:markedText:caret:)
    public init(host: AnyObject?, secure: Bool, marked: NSValue?, markedText: String?,
                caret: NSValue?) {
        self.host = host
        self.secure = secure
        self.marked = marked
        self.markedText = markedText
        self.caret = caret
    }
}

@objcMembers public final class TQTrialReply: NSObject {
    public let received: Bool
    public let consumed: Bool
    public let hasOtherEffects: Bool
    public let result: String?
    public let resultCursorOffset: Int
    public let preedit: String?
    public let preeditCaretUTF16: Int
    @objc(initReceived:consumed:hasOtherEffects:result:resultCursorOffset:preedit:preeditCaretUTF16:)
    public init(received: Bool, consumed: Bool, hasOtherEffects: Bool, result: String?,
                resultCursorOffset: Int, preedit: String?, preeditCaretUTF16: Int) {
        self.received = received
        self.consumed = consumed
        self.hasOtherEffects = hasOtherEffects
        self.result = result
        self.resultCursorOffset = resultCursorOffset
        self.preedit = preedit
        self.preeditCaretUTF16 = preeditCaretUTF16
    }
}

@objcMembers public final class TQTrialEdit: NSObject {
    public let isCommit: Bool
    public let text: String
    public let caretUTF16: Int
    public let replacement: NSRange
    init(commit: Bool, text: String, caretUTF16: Int, replacement: NSRange) {
        self.isCommit = commit
        self.text = text
        self.caretUTF16 = caretUTF16
        self.replacement = replacement
    }
}

@objc public protocol TQTrialPort: AnyObject {
    @objc(trialObserveHost:authorizeRead:)
    func observe(host: AnyObject, authorizeRead: (TQTrialObserved) -> Bool) -> TQTrialObserved
    @objc(trialSend:session:secure:)
    func send(_ key: AnyObject, session: AnyObject, secure: Bool) -> TQTrialReply
    // Do not call the writer without consuming the Swift permission *after*
    // the last AppKit getter has returned. Password never reads body/selection.
    @objc(trialOffer:host:authorizeRead:authorize:)
    func offer(_ edit: TQTrialEdit, host: AnyObject,
               authorizeRead: (TQTrialObserved) -> Bool,
               authorize: (TQTrialObserved) -> Bool) -> TQTrialWrite
}

private struct Ticket: Equatable { let value: UInt64 }
private struct Mark {
    let range: NSRange
    let text: String
}
private struct Lease {
    let host: AnyObject
    let opening: Ticket
    var session: AnyObject?
    var mark: Mark?  // Expected if offered; not taken as evidence of reflection.
}
private enum Target {
    case caret(NSRange), mark(Mark), protectedFresh

    // Only facts about the original target that are available *now* may be
    // used. A same-length underline imposed by the app is not this mark.
    func matches(_ fact: TQTrialObserved) -> Bool {
        guard let actual = fact.marked?.rangeValue else { return false }
        switch self {
        case let .caret(range):
            return !fact.secure && actual.length == 0 && fact.caret?.rangeValue == range
        case let .mark(mark):
            return !fact.secure && actual == mark.range && fact.markedText == mark.text
        case .protectedFresh:
            return fact.secure && actual.length == 0
        }
    }
    var replacement: NSRange? {
        switch self {
        case let .caret(range): return range
        case let .mark(mark): return mark.range
        case .protectedFresh: return nil
        }
    }
}
private struct Plan {
    let ticket: Ticket
    let target: Target
    let secure: Bool
}
private enum Work {
    case ready
    case observing(Ticket, AnyObject)
    case sending(Plan)
    case offering(Plan, TQTrialEdit)
    case writing(Ticket, TQTrialEdit)
}
private struct State {
    var sequence: UInt64 = 0
    var lease: Lease?
    var work: Work = .ready
    mutating func nextTicket() -> Ticket {
        sequence += 1
        return Ticket(value: sequence)
    }
    mutating func retire() {
        lease = nil
        work = .ready
    }
}
private enum Event {
    case open(AnyObject), opened(Ticket, AnyObject?), deactivate(AnyObject)
    case key(AnyObject, AnyObject), canRead(Ticket, TQTrialObserved), observed(Ticket, TQTrialObserved)
    case reply(Ticket, TQTrialReply), willWrite(Ticket, TQTrialObserved)
    case didWrite(Ticket, TQTrialWrite)
}
private enum Action {
    case none, delegateKey, consumeKey, authorize, authorizeRead, prepare(Ticket)
    case observe(Ticket, AnyObject), send(Ticket, AnyObject, AnyObject, Bool)
    case offer(Ticket, AnyObject, TQTrialEdit)
}
private func owns(_ lease: Lease?, _ host: AnyObject?) -> Bool {
    guard let host, let active = lease?.host else { return false }
    return active === host
}

private func step(_ previous: State, _ event: Event) -> (State, Action) {
    var s = previous
    switch event {
    case let .open(host):
        if owns(s.lease, host) { return (s, .none) }
        let t = s.nextTicket()
        s.lease = Lease(host: host, opening: t)
        s.work = .ready
        return (s, .prepare(t))
    case let .opened(t, session):
        guard s.lease?.opening == t, s.lease?.session == nil else { return (s, .none) }
        if let session { s.lease?.session = session } else { s.retire() }
    case let .deactivate(host):
        if owns(s.lease, host) { s.retire() }
    case let .key(host, key):
        guard owns(s.lease, host), s.lease?.session != nil else {
            return (s, .delegateKey)
        }
        guard case .ready = s.work else {
            // A native key may edit this very field before the old call
            // returns, even if its resulting text has the same length.
            s.retire()
            return (s, .delegateKey)
        }
        let t = s.nextTicket()
        s.work = .observing(t, key)
        return (s, .observe(t, host))
    case let .canRead(t, fact):
        guard owns(s.lease, fact.host), !fact.secure else { return (s, .none) }
        switch s.work {
        case let .observing(current, _) where current == t: return (s, .authorizeRead)
        case let .offering(plan, _) where plan.ticket == t: return (s, .authorizeRead)
        default: return (s, .none)
        }
    case let .observed(t, fact):
        guard case let .observing(current, key) = s.work, t == current else {
            return (s, .consumeKey)
        }
        guard let lease = s.lease, let session = lease.session, owns(lease, fact.host) else {
            s.retire()
            return (s, .consumeKey)
        }
        let target: Target
        if let mark = lease.mark {
            target = .mark(mark)
        } else if fact.secure {
            target = .protectedFresh
        } else if let caret = fact.caret?.rangeValue, caret.location != NSNotFound,
                  caret.length == 0 {
            target = .caret(caret)
        } else {
            s.retire()
            return (s, .consumeKey)
        }
        guard target.matches(fact) else {
            s.retire()
            return (s, .consumeKey)
        }
        s.work = .sending(Plan(ticket: t, target: target, secure: fact.secure))
        return (s, .send(t, key, session, fact.secure))
    case let .reply(t, reply):
        guard case let .sending(plan) = s.work, t == plan.ticket,
              let lease = s.lease else { return (s, .consumeKey) }
        guard reply.received else { s.retire(); return (s, .consumeKey) }
        if !reply.consumed { s.work = .ready; return (s, .delegateKey) }

        // No mark/commit/pass/unsupported decision lives in the C++ adapter.
        // In protected mode the trial only proves PASSWORD dispatch; it has
        // no permission to infer a replacement range in the private field.
        guard !reply.hasOtherEffects, let range = plan.target.replacement else {
            s.retire()
            return (s, .consumeKey)
        }
        let edit: TQTrialEdit
        if let result = reply.result, !result.isEmpty, reply.preedit == nil,
           reply.resultCursorOffset == 0, lease.mark != nil {
            edit = TQTrialEdit(commit: true, text: result, caretUTF16: 0, replacement: range)
        } else if let preedit = reply.preedit, !preedit.isEmpty, reply.result == nil {
            edit = TQTrialEdit(commit: false, text: preedit, caretUTF16: reply.preeditCaretUTF16,
                               replacement: range)
        } else {
            s.retire()
            return (s, .consumeKey)
        }
        s.work = .offering(plan, edit)
        return (s, .offer(t, lease.host, edit))
    case let .willWrite(t, fact):
        guard case let .offering(plan, edit) = s.work, t == plan.ticket else {
            return (s, .none)
        }
        guard owns(s.lease, fact.host), plan.secure == fact.secure, plan.target.matches(fact) else {
            s.retire()
            return (s, .none)
        }
        // Consume authorization and record the phase before external AppKit.
        s.work = .writing(t, edit)
        return (s, .authorize)
    case let .didWrite(t, outcome):
        switch s.work {
        case let .writing(current, edit) where t == current:
            if outcome == .returned {
                s.lease?.mark = edit.isCommit ? nil :
                    Mark(range: NSRange(location: edit.replacement.location,
                                        length: edit.text.utf16.count), text: edit.text)
                s.work = .ready
            } else {
                s.retire()
            }
        case let .offering(plan, _) where t == plan.ticket:
            s.retire()
        default: break
        }
        return (s, .consumeKey)
    }
    return (s, .none)
}

@objcMembers public final class TQTrialLifecycle: NSObject {
    private var state = State()
    private func advance(_ event: Event) -> Action {
        let (next, action) = step(state, event)
        state = next
        return action
    }
    @objc(beginActivation:)
    public func beginActivation(host: AnyObject) -> NSNumber? {
        if case let .prepare(t) = advance(.open(host)) { return NSNumber(value: t.value) }
        return nil
    }
    @objc(finishActivation:session:)
    public func finishActivation(ticket: NSNumber, session: AnyObject?) {
        _ = advance(.opened(Ticket(value: ticket.uint64Value), session))
    }
    @objc(deactivateHost:)
    public func deactivate(host: AnyObject) { _ = advance(.deactivate(host)) }

    private func canRead(_ t: Ticket, _ fact: TQTrialObserved) -> Bool {
        if case .authorizeRead = advance(.canRead(t, fact)) { return true }
        return false
    }

    @objc(handleKey:host:port:)
    public func handle(key: AnyObject, host: AnyObject, port: TQTrialPort) -> Bool {
        var action = advance(.key(host, key))
        while true {
            switch action {
            case .delegateKey: return false
            case .consumeKey: return true
            case let .observe(t, originalHost):
                let fact = port.observe(host: originalHost) { self.canRead(t, $0) }
                action = advance(.observed(t, fact))
            case let .send(t, key, session, secure):
                action = advance(.reply(t, port.send(key, session: session, secure: secure)))
            case let .offer(t, host, edit):
                let outcome = port.offer(edit, host: host, authorizeRead: { self.canRead(t, $0) }) { fact in
                    if case .authorize = self.advance(.willWrite(t, fact)) { return true }
                    return false
                }
                action = advance(.didWrite(t, outcome))
            case .none, .authorize, .authorizeRead, .prepare: preconditionFailure("Non-key decision in the key path")
            }
        }
    }
}
