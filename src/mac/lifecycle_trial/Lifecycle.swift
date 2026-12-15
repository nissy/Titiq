// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Foundation

private struct Ticket: Equatable { let value: UInt64 }
private struct EditSession {
    let engine: AnyObject
    var composition: Composition = .idle
}
private struct Plan {
    let ticket: Ticket
    let target: Target
}
private enum Work {
    case ready
    case opening(Ticket, Stroke?)
    case observing(Ticket, Observation)
    case sending(Plan)
    case previewing(Ticket, VerifiedUndo)
    case acknowledging(Ticket, VerifiedUndo)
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
    case undo(Ticket, AnyObject, UInt64, prepare: Bool)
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
        if case let .committed(proof) = edit.composition {
            self.edit?.composition = .idle
            if key.undo { return observe(ticket, host, .key(key, undo: proof)) }
        }
        if key.undo { return .delegateKey }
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
        return .observe(ticket, host, intent.query)
    }

    private mutating func observed(_ ticket: Ticket, _ fact: TQTrialObserved) -> Action {
        guard case let .observing(current, intent) = work, current == ticket else { return .consumeKey }
        guard let field, field === fact.host, let edit else { return stop() }
        switch intent {
        case let .key(key, undo):
            let selected = undo.map(Target.undo) ?? target(edit.composition, fact)
            guard let target = selected, target.matches(fact) else { return stop() }
            work = .sending(Plan(ticket: ticket, target: target))
            return .send(ticket, key.packet, edit.engine, fact.secure)
        case let .prefix(rest, next):
            guard Target.prefix(rest).matches(fact) else { return interrupted(rest, next, fact) }
            let plan = Plan(ticket: ticket, target: .prefix(rest))
            return offer(plan, field, rest.preedit.at(rest.insertion.caret),
                         then: next.map(Followup.resume) ?? .mark(.continuation))
        case let .prepare(proof):
            guard proof.matches(fact) else { return stop() }
            work = .previewing(ticket, proof)
            return .undo(ticket, edit.engine, proof.content.tag, prepare: true)
        case let .confirm(content):
            return confirm(ticket, content, fact, edit.engine)
        }
    }

    private func target(_ composition: Composition, _ fact: TQTrialObserved) -> Target? {
        if case let .mark(mark, _) = composition { return .mark(mark) }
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
        guard rest.insertion.reflected(fact) || fact.secure else { return stop() }
        edit?.composition = .deferred(rest)
        work = .ready
        return .consumeKey
    }

    private mutating func received(_ ticket: Ticket, _ reply: TQTrialReply) -> Action {
        guard let field, edit != nil else { return .consumeKey }
        switch work {
        case let .previewing(current, proof) where current == ticket:
            return restore(ticket, proof, reply, field)
        case let .acknowledging(current, proof) where current == ticket:
            return reconcile(ticket, proof, reply, field)
        case let .sending(plan) where plan.ticket == ticket:
            if case let .undo(proof) = plan.target {
                guard reply.isUndoRequest else { return stop() }
                return observe(ticket, field, .prepare(proof))
            }
            return apply(plan, reply, field)
        default: return .consumeKey
        }
    }

    private mutating func apply(_ plan: Plan, _ reply: TQTrialReply, _ field: AnyObject) -> Action {
        guard reply.received else { return stop() }
        if !reply.consumed {
            work = .ready
            return .delegateKey
        }
        // In protected mode this trial proves PASSWORD dispatch only.
        // Without a range we must not infer where to write.
        guard reply.hasRegularPayload, let range = plan.target.replacement else { return stop() }
        let preedit = reply.preedit.flatMap {
            Preedit($0, live: reply.live, caret: reply.preeditCaretUTF16)
        }
        guard reply.preedit == nil || preedit != nil else { return stop() }
        if let result = reply.result {
            guard !result.isEmpty, reply.resultCursorOffset == 0, case .mark = plan.target else {
                return stop()
            }
            let commit = TQTrialEdit(commit: true, text: result, selection: NSRange(), replacement: range)
            return offer(plan, field, commit, then: reply.committed(edit?.composition, preedit))
        }
        guard let preedit else { return stop() }
        return offer(plan, field, preedit.at(range), then: .mark(reply.markOrigin(edit?.composition)))
    }

    private mutating func offer(_ plan: Plan, _ host: AnyObject, _ change: TQTrialEdit,
                                then followup: Followup) -> Action {
        work = .offering(plan, change, followup)
        return .offer(plan.ticket, host, change, followup.query(for: plan.target))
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
        return finish(after, ticket, change, field)
    }

    private mutating func finish(_ after: Followup, _ ticket: Ticket,
                                 _ change: TQTrialEdit, _ field: AnyObject) -> Action {
        work = .ready
        switch after {
        case .ordinary: return .consumeKey
        case let .mark(origin):
            edit?.composition = .mark(change.expectedMark, origin)
            return .consumeKey
        case let .confirm(content):
            return observe(ticket, field, .confirm(content))
        case let .prefix(rest):
            return observe(ticket, field, .prefix(rest, next: nil))
        case let .resume(key):
            edit?.composition = .mark(change.expectedMark, .continuation)
            return observe(ticket, field, .key(key))
        case .split, .candidate, .retire:
            return stop()
        }
    }
}

private extension State {
    mutating func confirm(_ ticket: Ticket, _ content: UndoSpan,
                          _ fact: TQTrialObserved, _ engine: AnyObject) -> Action {
        guard let proof = content.verified(fact) else { return stop() }
        if content.preview == nil {
            edit?.composition = .committed(proof)
            work = .ready
            return .consumeKey
        }
        work = .acknowledging(ticket, proof)
        return .undo(ticket, engine, content.tag, prepare: false)
    }

    mutating func restore(_ ticket: Ticket, _ proof: VerifiedUndo,
                          _ reply: TQTrialReply, _ field: AnyObject) -> Action {
        let record = proof.content
        guard let preedit = record.restoration(reply) else { return stop() }
        let plan = Plan(ticket: ticket, target: .undo(proof))
        let pending = UndoSpan(tag: record.tag, insertion: record.insertion, preview: preedit)
        return offer(plan, field, preedit.at(record.span.range), then: .confirm(pending))
    }

    mutating func reconcile(_ ticket: Ticket, _ proof: VerifiedUndo,
                            _ reply: TQTrialReply, _ field: AnyObject) -> Action {
        let record = proof.content
        guard let preview = record.preview else { return stop() }
        if let actual = record.restoration(reply),
           actual.styled.string.utf16.elementsEqual(preview.styled.string.utf16),
           actual.selection == preview.selection {
            edit?.composition = .mark(record.span, .continuation)
            work = .ready
            return .consumeKey
        }
        // A missing acknowledgment says nothing about learning. Never
        // resend it. Reconcile just our own preview, through willWrite,
        // and discard the session even if the local repair succeeds.
        guard !reply.received, !reply.consumed, reply.hasRegularPayload,
              reply.result == nil, reply.preedit == nil else { return stop() }
        let original = TQTrialEdit(commit: true, text: record.insertion.span.text,
                                    selection: NSRange(), replacement: record.span.range)
        return offer(Plan(ticket: ticket, target: .undo(proof)), field, original, then: .retire)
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

    @objc(handleKey:code:undo:host:port:)
    public func handle(key: AnyObject, code: UInt32, undo: Bool, host: AnyObject, port: TQTrialPort) -> Bool {
        drive(.key(host, Stroke(packet: key, code: code, undo: undo)), port)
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
            case let .undo(ticket, session, tag, prepare):
                action = advance(.reply(ticket, port.undo(tag, session: session, prepare: prepare)))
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
