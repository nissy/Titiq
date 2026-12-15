// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Foundation

private struct Ticket: Equatable { let value: UInt64 }
private struct Mark {
    let range: NSRange
    let text: String
}
private extension TQTrialEdit {
    var expectedMark: Mark {
        Mark(range: NSRange(location: replacement.location, length: text.utf16.count), text: text)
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

private struct Stroke {
    let packet: AnyObject
    let code: UInt32
}

private struct EditSession {
    let engine: AnyObject
    var composition: Composition = .idle
}
private struct Plan {
    let ticket: Ticket
    let target: Target
}
private enum Observation {
    case key(Stroke)
    case prefix(Remainder, next: Stroke?)
}
private enum Followup {
    case ordinary, split(Preedit), prefix(Remainder), resume(Stroke)

    func resolved(for edit: TQTrialEdit, in fact: TQTrialObserved) -> Followup? {
        guard case let .split(rest) = self else { return self }
        let range = edit.replacement
        let inserted = edit.expectedMark
        guard let total = fact.length?.intValue, range.location <= total,
              range.length <= total - range.location, inserted.range.length < Int.max - total else {
            return nil
        }
        return .prefix(Remainder(prefix: inserted, length: total - range.length + inserted.range.length,
                                 preedit: rest))
    }
}
private enum Work {
    case ready
    case opening(Ticket, Stroke?)
    case observing(Ticket, Observation)
    case sending(Plan)
    case offering(Plan, TQTrialEdit, Followup)
    case writing(Ticket, TQTrialEdit, Followup)
}
private enum Event {
    case activate(AnyObject), opened(Ticket, AnyObject?), deactivate(AnyObject)
    case key(AnyObject, Stroke), canRead(Ticket, TQTrialObserved), observed(Ticket, TQTrialObserved)
    case reply(Ticket, TQTrialReply), willWrite(Ticket, TQTrialObserved)
    case didWrite(Ticket, TQTrialWrite)
}
private enum Action {
    case delegateKey, consumeKey, authorize, authorizeRead, prepare(Ticket)
    case observe(Ticket, AnyObject, TQTrialQuery), send(Ticket, AnyObject, AnyObject, Bool)
    case offer(Ticket, AnyObject, TQTrialEdit, TQTrialQuery)
}

// The physical field outlives one conversion. Only activation can change the
// field. Retiring an uncertain edit drops all of its data, not the field.
private struct State {
    private var sequence: UInt64 = 0
    private var field: AnyObject?
    private var edit: EditSession?
    private var work: Work = .ready

    mutating func step(_ event: Event) -> Action {
        switch event {
        case let .activate(host): return activate(host)
        case let .opened(ticket, engine): return opened(ticket, engine)
        case let .deactivate(host): return deactivate(host)
        case let .key(host, key): return begin(host, key)
        case let .canRead(ticket, fact): return canRead(ticket, fact)
        case let .observed(ticket, fact): return observed(ticket, fact)
        case let .reply(ticket, reply): return received(ticket, reply)
        case let .willWrite(ticket, fact): return willWrite(ticket, fact)
        case let .didWrite(ticket, outcome): return didWrite(ticket, outcome)
        }
    }

    private mutating func nextTicket() -> Ticket {
        sequence += 1
        return Ticket(value: sequence)
    }

    private mutating func retire() {
        edit = nil
        work = .ready
    }

    private mutating func stop() -> Action {
        retire()
        return .consumeKey
    }

    private mutating func activate(_ host: AnyObject) -> Action {
        guard field !== host else { return .consumeKey }
        field = host
        return open(nil)
    }

    private mutating func deactivate(_ host: AnyObject) -> Action {
        guard field === host else { return .consumeKey }
        field = nil
        return stop()
    }

    // The only restart policy. Keep neither the prior request nor the
    // prior session while opening. A non-text key cannot resume a lost edit.
    private mutating func open(_ fresh: Stroke?) -> Action {
        retire()
        if let fresh, !(97...122).contains(fresh.code) { return .delegateKey }
        let ticket = nextTicket()
        work = .opening(ticket, fresh)
        return .prepare(ticket)
    }

    private mutating func opened(_ ticket: Ticket, _ engine: AnyObject?) -> Action {
        guard case let .opening(current, fresh) = work, current == ticket else { return .consumeKey }
        guard let engine, let field else { return stop() }
        edit = EditSession(engine: engine)
        work = .ready
        guard let fresh else { return .consumeKey }
        return observe(ticket, field, .key(fresh))
    }

    private mutating func begin(_ host: AnyObject, _ key: Stroke) -> Action {
        guard field === host else { return .delegateKey }
        guard case .ready = work else {
            // A reentrant native key may change this very field.
            retire()
            return .delegateKey
        }
        guard let edit else { return open(key) }
        let ticket = nextTicket()
        if case let .deferred(rest) = edit.composition {
            return observe(ticket, host, .prefix(rest, next: key))
        }
        return observe(ticket, host, .key(key))
    }

    private func canRead(_ ticket: Ticket, _ fact: TQTrialObserved) -> Action {
        guard let field, field === fact.host, !fact.secure else { return .consumeKey }
        switch work {
        case let .observing(current, _) where current == ticket: return .authorizeRead
        case let .offering(plan, _, _) where plan.ticket == ticket: return .authorizeRead
        default: return .consumeKey
        }
    }

    private mutating func observe(_ ticket: Ticket, _ host: AnyObject, _ intent: Observation) -> Action {
        work = .observing(ticket, intent)
        if case let .prefix(rest, _) = intent {
            return .observe(ticket, host, TQTrialQuery(probe: rest.prefix.range))
        }
        return .observe(ticket, host, TQTrialQuery())
    }

    private mutating func observed(_ ticket: Ticket, _ fact: TQTrialObserved) -> Action {
        guard case let .observing(current, intent) = work, current == ticket else { return .consumeKey }
        guard let field, field === fact.host, let edit else { return stop() }
        switch intent {
        case let .key(key):
            guard let target = target(edit.composition, fact), target.matches(fact) else { return stop() }
            work = .sending(Plan(ticket: ticket, target: target))
            return .send(ticket, key.packet, edit.engine, fact.secure)
        case let .prefix(rest, next):
            guard Target.prefix(rest).matches(fact) else { return interrupted(rest, next, fact) }
            let plan = Plan(ticket: ticket, target: .prefix(rest))
            return offer(plan, field, rest.preedit.at(rest.caret), then: next.map(Followup.resume) ?? .ordinary)
        }
    }

    private func target(_ composition: Composition, _ fact: TQTrialObserved) -> Target? {
        if case let .mark(mark) = composition { return .mark(mark) }
        if fact.secure { return .protectedFresh }
        guard let caret = fact.caret?.rangeValue, caret.location != NSNotFound, caret.length == 0 else {
            return nil
        }
        return .caret(caret)
    }

    private mutating func interrupted(_ rest: Remainder, _ next: Stroke?, _ fact: TQTrialObserved) -> Action {
        // Never send the split request again. Only an as-yet unsent key may
        // start a new session, followed by a new observation of the field.
        if let next { return open(next) }
        guard rest.reflected(fact) || fact.secure else { return stop() }
        edit?.composition = .deferred(rest)
        work = .ready
        return .consumeKey
    }

    private mutating func received(_ ticket: Ticket, _ reply: TQTrialReply) -> Action {
        guard case let .sending(plan) = work, plan.ticket == ticket, let field else { return .consumeKey }
        guard reply.received else { return stop() }
        if !reply.consumed {
            work = .ready
            return .delegateKey
        }
        // In protected mode this trial proves PASSWORD dispatch only.
        // Without a range we must not infer where to write.
        guard !reply.hasOtherEffects, let range = plan.target.replacement else { return stop() }
        let preedit = reply.preedit.flatMap {
            Preedit($0, live: reply.live, caret: reply.preeditCaretUTF16)
        }
        guard reply.preedit == nil || preedit != nil else { return stop() }
        if let result = reply.result {
            guard !result.isEmpty, reply.resultCursorOffset == 0, case .mark = plan.target else {
                return stop()
            }
            let commit = TQTrialEdit(commit: true, text: result, selection: NSRange(), replacement: range)
            return offer(plan, field, commit, then: preedit.map(Followup.split) ?? .ordinary)
        }
        guard let preedit else { return stop() }
        return offer(plan, field, preedit.at(range), then: .ordinary)
    }

    private mutating func offer(_ plan: Plan, _ host: AnyObject, _ change: TQTrialEdit,
                                then followup: Followup) -> Action {
        work = .offering(plan, change, followup)
        let query: TQTrialQuery
        if case let .prefix(rest) = plan.target {
            query = TQTrialQuery(probe: rest.prefix.range)
        } else if case .split = followup {
            query = TQTrialQuery(needsLength: true)
        } else {
            query = TQTrialQuery()
        }
        return .offer(plan.ticket, host, change, query)
    }

    private mutating func willWrite(_ ticket: Ticket, _ fact: TQTrialObserved) -> Action {
        guard case let .offering(plan, change, then) = work, plan.ticket == ticket else { return .consumeKey }
        guard let field, field === fact.host, plan.target.matches(fact),
              let after = then.resolved(for: change, in: fact) else { return stop() }
        edit?.composition = .idle
        work = .writing(ticket, change, after)
        return .authorize
    }

    private mutating func didWrite(_ ticket: Ticket, _ outcome: TQTrialWrite) -> Action {
        if case let .offering(plan, _, _) = work, plan.ticket == ticket { return stop() }
        guard case let .writing(current, change, after) = work, current == ticket else { return .consumeKey }
        guard outcome == .returned, let field else { return stop() }
        switch after {
        case .ordinary:
            edit?.composition = change.isCommit ? .idle : .mark(change.expectedMark)
            work = .ready
            return .consumeKey
        case let .prefix(rest):
            return observe(ticket, field, .prefix(rest, next: nil))
        case let .resume(key):
            edit?.composition = .mark(change.expectedMark)
            return observe(ticket, field, .key(key))
        case .split:
            return stop()
        }
    }
}

@objcMembers public final class TQTrialLifecycle: NSObject {
    private var state = State()

    private func advance(_ event: Event) -> Action {
        var next = state
        let action = next.step(event)
        state = next
        return action
    }

    @objc(activateHost:port:)
    public func activate(host: AnyObject, port: TQTrialPort) {
        _ = drive(.activate(host), port)
    }

    @objc(deactivateHost:)
    public func deactivate(host: AnyObject) { _ = advance(.deactivate(host)) }

    @objc(handleKey:code:host:port:)
    public func handle(key: AnyObject, code: UInt32, host: AnyObject, port: TQTrialPort) -> Bool {
        drive(.key(host, Stroke(packet: key, code: code)), port)
    }

    private func canRead(_ ticket: Ticket, _ fact: TQTrialObserved) -> Bool {
        if case .authorizeRead = advance(.canRead(ticket, fact)) { return true }
        return false
    }

    private func drive(_ event: Event, _ port: TQTrialPort) -> Bool {
        var action = advance(event)
        while true {
            switch action {
            case .delegateKey: return false
            case .consumeKey: return true
            case let .prepare(ticket):
                action = advance(.opened(ticket, port.openSession()))
            case let .observe(ticket, host, query):
                let fact = port.observe(host: host, query: query) { self.canRead(ticket, $0) }
                action = advance(.observed(ticket, fact))
            case let .send(ticket, packet, session, secure):
                action = advance(.reply(ticket, port.send(packet, session: session, secure: secure)))
            case let .offer(ticket, host, change, query):
                let outcome = port.offer(change, host: host, query: query,
                                         authorizeRead: { self.canRead(ticket, $0) },
                                         authorize: { fact in
                    if case .authorize = self.advance(.willWrite(ticket, fact)) { return true }
                    return false
                })
                action = advance(.didWrite(ticket, outcome))
            case .authorize, .authorizeRead:
                preconditionFailure("Unexpected nested authorization")
            }
        }
    }
}
