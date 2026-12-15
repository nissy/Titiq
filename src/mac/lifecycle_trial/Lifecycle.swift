// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Foundation

@objc public enum TQTrialWrite: Int { case notOffered, returned, unknown }

@objcMembers public final class TQTrialObserved: NSObject {
    public let host: AnyObject?
    public let secure: Bool
    public let marked: NSValue?
    public let text: String?
    public let length: NSNumber?
    public let caret: NSValue?
    @objc(initWithHost:secure:marked:text:caret:length:)
    public init(host: AnyObject?, secure: Bool, marked: NSValue?, text: String?,
                caret: NSValue?, length: NSNumber?) {
        self.host = host
        self.secure = secure
        self.marked = marked
        self.text = text
        self.length = length
        self.caret = caret
    }
}

@objcMembers public final class TQTrialSegment: NSObject {
    public let text: String
    public let highlighted: Bool
    @objc(initWithText:highlighted:)
    public init(text: String, highlighted: Bool) {
        self.text = text
        self.highlighted = highlighted
    }
}

@objcMembers public final class TQTrialReply: NSObject {
    public let received: Bool
    public let consumed: Bool
    public let hasOtherEffects: Bool
    public let result: String?
    public let resultCursorOffset: Int
    public let preedit: [TQTrialSegment]?
    public let live: Bool
    public let preeditCaretUTF16: Int
    @objc(initReceived:consumed:hasOtherEffects:result:resultCursorOffset:preedit:preeditCaretUTF16:live:)
    public init(received: Bool, consumed: Bool, hasOtherEffects: Bool, result: String?,
                resultCursorOffset: Int, preedit: [TQTrialSegment]?, preeditCaretUTF16: Int,
                live: Bool) {
        self.received = received
        self.consumed = consumed
        self.hasOtherEffects = hasOtherEffects
        self.result = result
        self.resultCursorOffset = resultCursorOffset
        self.preedit = preedit
        self.live = live
        self.preeditCaretUTF16 = preeditCaretUTF16
    }
}

@objcMembers public final class TQTrialEdit: NSObject {
    public let isCommit: Bool
    public let text: String
    public let selection: NSRange
    public let replacement: NSRange
    public let styled: NSAttributedString?
    init(commit: Bool, text: String, selection: NSRange, replacement: NSRange,
         styled: NSAttributedString? = nil) {
        isCommit = commit
        self.text = text
        self.selection = selection
        self.replacement = replacement
        self.styled = styled
    }

    fileprivate var expectedMark: Mark {
        Mark(range: NSRange(location: replacement.location, length: text.utf16.count), text: text)
    }
}

@objc public protocol TQTrialPort: AnyObject {
    @objc(trialObserveHost:probe:needsLength:authorizeRead:)
    func observe(host: AnyObject, probe: NSValue?, needsLength: Bool,
                 authorizeRead: (TQTrialObserved) -> Bool) -> TQTrialObserved
    @objc(trialSend:session:secure:)
    func send(_ key: AnyObject, session: AnyObject, secure: Bool) -> TQTrialReply
    // Do not call the writer without consuming the Swift permission *after*
    // the last AppKit getter has returned. Password never reads body/selection.
    @objc(trialOffer:host:probe:needsLength:authorizeRead:authorize:)
    func offer(_ edit: TQTrialEdit, host: AnyObject, probe: NSValue?, needsLength: Bool,
               authorizeRead: (TQTrialObserved) -> Bool,
               authorize: (TQTrialObserved) -> Bool) -> TQTrialWrite
}

private struct Ticket: Equatable { let value: UInt64 }
private struct Mark {
    let range: NSRange
    let text: String
}
private struct Preedit {
    let styled: NSAttributedString
    let selection: NSRange

    init?(_ segments: [TQTrialSegment], live: Bool, caret: Int) {
        let rendered = NSMutableAttributedString(string: "")
        for segment in segments {
            let focused = !live && segment.highlighted
            rendered.append(NSAttributedString(string: segment.text, attributes: [
                .underlineStyle: (focused ? NSUnderlineStyle.thick : .single).rawValue,
                .underlineColor: focused ? NSColor.textColor : NSColor.tertiaryLabelColor
            ]))
        }
        guard rendered.length > 0, caret >= 0, caret <= rendered.length else { return nil }
        styled = rendered
        selection = NSRange(location: live ? NSNotFound : caret, length: 0)
    }
    func at(_ range: NSRange) -> TQTrialEdit {
        TQTrialEdit(commit: false, text: styled.string, selection: selection, replacement: range,
                    styled: styled)
    }
}

private struct Remainder {
    let prefix: Mark
    let length: Int
    let preedit: Preedit
    var caret: NSRange { NSRange(location: NSMaxRange(prefix.range), length: 0) }

    // A moved selection can return. A missing prefix is never enough to
    // authorize another application write or a replay of the first one.
    func reflected(_ fact: TQTrialObserved) -> Bool {
        !fact.secure && fact.marked?.rangeValue.length == 0 &&
            fact.length?.intValue == length &&
            fact.text?.utf16.elementsEqual(prefix.text.utf16) == true
    }
}

private enum Composition {
    case idle, mark(Mark), deferred(Remainder)
}
private struct Lease {
    let host: AnyObject
    let opening: Ticket
    var session: AnyObject?
    var composition: Composition = .idle
}
private enum Target {
    case caret(NSRange), mark(Mark), protectedFresh, prefix(Remainder)

    // Only facts about the original target that are available *now* may be
    // used. A same-length underline imposed by the app is not this mark.
    func matches(_ fact: TQTrialObserved) -> Bool {
        guard let actual = fact.marked?.rangeValue else { return false }
        switch self {
        case let .caret(range):
            return !fact.secure && actual.length == 0 && fact.caret?.rangeValue == range
        case let .mark(mark):
            return !fact.secure && actual == mark.range &&
                fact.text?.utf16.elementsEqual(mark.text.utf16) == true
        case let .prefix(rest):
            return rest.reflected(fact) && fact.caret?.rangeValue == rest.caret
        case .protectedFresh:
            return fact.secure && actual.length == 0
        }
    }
    var replacement: NSRange? {
        switch self {
        case let .caret(range): return range
        case let .mark(mark): return mark.range
        case let .prefix(rest): return rest.caret
        case .protectedFresh: return nil
        }
    }
}
private struct Plan {
    let ticket: Ticket
    let target: Target
    let secure: Bool
}
private enum Observation {
    case key(AnyObject)
    case prefix(Remainder, nextKey: AnyObject?)
}
private enum Followup {
    case ordinary
    case split(Preedit)
    case prefix(Remainder)
    case resume(AnyObject)
}
private enum Work {
    case ready
    case observing(Ticket, Observation)
    case sending(Plan)
    case offering(Plan, TQTrialEdit, Followup)
    case writing(Ticket, TQTrialEdit, Followup)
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
    mutating func observe(_ t: Ticket, _ host: AnyObject, _ intent: Observation) -> Action {
        work = .observing(t, intent)
        let probe: NSValue?
        switch intent {
        case .key: probe = nil
        case let .prefix(rest, _): probe = NSValue(range: rest.prefix.range)
        }
        return .observe(t, host, probe)
    }
    mutating func offer(_ plan: Plan, _ host: AnyObject, _ edit: TQTrialEdit,
                        then followup: Followup) -> Action {
        work = .offering(plan, edit, followup)
        switch plan.target {
        case let .prefix(rest):
            return .offer(plan.ticket, host, edit, NSValue(range: rest.prefix.range), true)
        default:
            if case .split = followup { return .offer(plan.ticket, host, edit, nil, true) }
            return .offer(plan.ticket, host, edit, nil, false)
        }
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
    case observe(Ticket, AnyObject, NSValue?), send(Ticket, AnyObject, AnyObject, Bool)
    case offer(Ticket, AnyObject, TQTrialEdit, NSValue?, Bool)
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
        if case let .deferred(rest) = s.lease?.composition {
            let action = s.observe(t, host, .prefix(rest, nextKey: key))
            return (s, action)
        }
        let action = s.observe(t, host, .key(key))
        return (s, action)
    case let .canRead(t, fact):
        guard owns(s.lease, fact.host), !fact.secure else { return (s, .none) }
        switch s.work {
        case let .observing(current, _) where current == t: return (s, .authorizeRead)
        case let .offering(plan, _, _) where plan.ticket == t: return (s, .authorizeRead)
        default: return (s, .none)
        }
    case let .observed(t, fact):
        guard case let .observing(current, intent) = s.work, t == current else {
            return (s, .consumeKey)
        }
        guard let lease = s.lease, let session = lease.session, owns(lease, fact.host) else {
            s.retire()
            return (s, .consumeKey)
        }
        let action: Action
        switch intent {
        case let .key(key):
            let target: Target
            if case let .mark(mark) = lease.composition {
                target = .mark(mark)
            } else if fact.secure {
                target = .protectedFresh
            } else if let caret = fact.caret?.rangeValue, caret.location != NSNotFound, caret.length == 0 {
                target = .caret(caret)
            } else {
                s.retire(); return (s, .consumeKey)
            }
            guard target.matches(fact) else { s.retire(); return (s, .consumeKey) }
            s.work = .sending(Plan(ticket: t, target: target, secure: fact.secure))
            action = .send(t, key, session, fact.secure)
        case let .prefix(rest, nextKey):
            let target = Target.prefix(rest)
            guard target.matches(fact) else {
                if nextKey == nil && (rest.reflected(fact) || fact.secure) {
                    s.lease?.composition = .deferred(rest)
                    s.work = .ready
                } else {
                    s.retire()
                }
                return (s, nextKey == nil ? .consumeKey : .delegateKey)
            }
            let plan = Plan(ticket: t, target: target, secure: false)
            action = s.offer(plan, lease.host, rest.preedit.at(rest.caret),
                             then: nextKey.map(Followup.resume) ?? .ordinary)
        }
        return (s, action)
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
        let preedit = reply.preedit.flatMap {
            Preedit($0, live: reply.live, caret: reply.preeditCaretUTF16)
        }
        guard reply.preedit == nil || preedit != nil else { s.retire(); return (s, .consumeKey) }
        let action: Action
        if let result = reply.result, !result.isEmpty, reply.resultCursorOffset == 0,
           case .mark = lease.composition {
            let edit = TQTrialEdit(commit: true, text: result, selection: NSRange(), replacement: range)
            action = s.offer(plan, lease.host, edit, then: preedit.map(Followup.split) ?? .ordinary)
        } else if let preedit, reply.result == nil {
            action = s.offer(plan, lease.host, preedit.at(range), then: .ordinary)
        } else {
            s.retire(); return (s, .consumeKey)
        }
        return (s, action)
    case let .willWrite(t, fact):
        guard case let .offering(plan, edit, followup) = s.work, t == plan.ticket else {
            return (s, .none)
        }
        guard owns(s.lease, fact.host), plan.secure == fact.secure, plan.target.matches(fact) else {
            s.retire()
            return (s, .none)
        }
        let after: Followup
        if case let .split(rest) = followup {
            let range = edit.replacement
            let inserted = edit.expectedMark
            guard let total = fact.length?.intValue, range.location <= total,
                  range.length <= total - range.location, inserted.range.length < Int.max - total else {
                s.retire(); return (s, .none)
            }
            after = .prefix(Remainder(prefix: inserted,
                                      length: total - range.length + inserted.range.length, preedit: rest))
        } else { after = followup }
        s.lease?.composition = .idle
        s.work = .writing(t, edit, after)
        return (s, .authorize)
    case let .didWrite(t, outcome):
        switch s.work {
        case let .writing(current, edit, followup) where t == current:
            guard outcome == .returned, let host = s.lease?.host else {
                s.retire(); return (s, .consumeKey)
            }
            switch followup {
            case .ordinary:
                s.lease?.composition = edit.isCommit ? .idle : .mark(edit.expectedMark)
                s.work = .ready
            case let .prefix(rest):
                let action = s.observe(t, host, .prefix(rest, nextKey: nil))
                return (s, action)
            case let .resume(key):
                s.lease?.composition = .mark(edit.expectedMark)
                let action = s.observe(t, host, .key(key))
                return (s, action)
            case .split: s.retire()
            }
        case let .offering(plan, _, _) where t == plan.ticket:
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
            case let .observe(t, originalHost, probe):
                let fact = port.observe(host: originalHost, probe: probe, needsLength: probe != nil) { self.canRead(t, $0) }
                action = advance(.observed(t, fact))
            case let .send(t, key, session, secure):
                action = advance(.reply(t, port.send(key, session: session, secure: secure)))
            case let .offer(t, host, edit, probe, needsLength):
                let outcome = port.offer(edit, host: host, probe: probe, needsLength: needsLength,
                                         authorizeRead: { self.canRead(t, $0) }) { fact in
                    if case .authorize = self.advance(.willWrite(t, fact)) { return true }
                    return false
                }
                action = advance(.didWrite(t, outcome))
            case .none, .authorize, .authorizeRead, .prepare: preconditionFailure("Non-key decision in the key path")
            }
        }
    }
}
