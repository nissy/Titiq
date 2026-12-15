// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Foundation

struct Ticket: Equatable { let value: UInt64 }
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
enum Event {
    case activate(TQTrialOwner, AnyObject), opened(Ticket, AnyObject?)
    case deactivate(TQTrialOwner, AnyObject)
    case key(TQTrialOwner, AnyObject, Stroke), canRead(Ticket, TQTrialObserved), observed(Ticket, TQTrialObserved)
    case reply(Ticket, TQTrialReply), willWrite(Ticket, TQTrialObserved)
    case didWrite(Ticket, TQTrialWrite)
    case wake(Ticket, TQTrialOwner, AnyObject)
}
enum Action {
    case delegateKey, consumeKey, authorize, authorizeRead, prepare(Ticket)
    case observe(Ticket, AnyObject, TQTrialQuery), send(Ticket, AnyObject, Request)
    case offer(Ticket, AnyObject, TQTrialEdit, TQTrialQuery)
    case schedule(Ticket, AnyObject, UInt32)
}

private struct ActiveField {
    let owner: TQTrialOwner
    let host: AnyObject
}

// IMK may create distinct controllers in the same process. Their shared
// owner survives one conversion. Only activation can establish ownership.
struct State {
    private var sequence: UInt64 = 0
    private var active: ActiveField?
    private var field: AnyObject? { active?.host }
    private var edit: EditSession?
    private var work: Work = .ready

    mutating func step(_ event: Event) -> Action {
        switch event {
        case let .activate(owner, host): return activate(owner, host)
        case let .opened(ticket, engine): return opened(ticket, engine)
        case let .deactivate(owner, host): return deactivate(owner, host)
        case let .key(owner, host, key): return begin(owner, host, key)
        case let .canRead(ticket, fact): return canRead(ticket, fact)
        case let .observed(ticket, fact): return observed(ticket, fact)
        case let .reply(ticket, reply): return received(ticket, reply)
        case let .willWrite(ticket, fact): return willWrite(ticket, fact)
        case let .didWrite(ticket, outcome): return didWrite(ticket, outcome)
        case let .wake(ticket, owner, host): return wake(ticket, owner, host)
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

    private func owns(_ owner: TQTrialOwner, _ host: AnyObject) -> Bool {
        active?.owner === owner && field === host
    }

    private mutating func activate(_ owner: TQTrialOwner, _ host: AnyObject) -> Action {
        guard !owns(owner, host) else { return .consumeKey }
        active = ActiveField(owner: owner, host: host)
        return open(nil)
    }

    private mutating func deactivate(_ owner: TQTrialOwner, _ host: AnyObject) -> Action {
        guard owns(owner, host) else { return .consumeKey }
        active = nil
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

    private mutating func begin(_ owner: TQTrialOwner, _ host: AnyObject, _ key: Stroke) -> Action {
        guard owns(owner, host) else { return .delegateKey }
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
            return dispatch(ticket, edit.engine, selected, .key(key.packet, secure: fact.secure), fact)
        case let .prefix(rest, next):
            guard Target.prefix(rest).matches(fact) else { return interrupted(rest, next, fact) }
            let plan = Plan(ticket: ticket, target: .prefix(rest))
            return offer(plan, field, rest.preedit.at(rest.insertion.caret),
                         then: next.map(Followup.resume) ?? .mark(.continuation))
        case let .prepare(proof):
            guard proof.matches(fact) else { return stop() }
            work = .previewing(ticket, proof)
            return .send(ticket, edit.engine, .undo(proof.content.tag, prepare: true))
        case let .confirm(content):
            return confirm(ticket, content, fact, edit.engine)
        case let .schedule(mark, origin, command):
            return schedule(mark, origin, command, field, fact)
        case let .poll(mark, pending):
            let target = Target.correction(mark, revision: pending.revision)
            return dispatch(ticket, edit.engine, target, .poll(pending.packet), fact)
        }
    }

    private mutating func dispatch(_ ticket: Ticket, _ engine: AnyObject, _ target: Target?,
                                   _ request: Request, _ fact: TQTrialObserved) -> Action {
        guard let target, target.matches(fact) else { return stop() }
        work = .sending(Plan(ticket: ticket, target: target))
        return .send(ticket, engine, request)
    }

    private func target(_ composition: Composition, _ fact: TQTrialObserved) -> Target? {
        if case let .mark(mark, _, _) = composition { return .mark(mark) }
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
        guard let range = plan.target.replacement else { return stop() }
        let preedit = reply.preedit.flatMap {
            Preedit($0, live: reply.live, caret: reply.preeditCaretUTF16)
        }
        guard reply.preedit == nil || preedit != nil else { return stop() }
        if let result = reply.result {
            // A correction may replace the preview, never publish a commit.
            guard reply.hasRegularPayload, !result.isEmpty, reply.resultCursorOffset == 0,
                  case .mark = plan.target else {
                return stop()
            }
            let commit = TQTrialEdit(commit: true, text: result, selection: NSRange(), replacement: range)
            return offer(plan, field, commit, then: reply.committed(edit?.composition, preedit))
        }
        guard let preedit, let next = reply.preeditAction(edit?.composition) else { return stop() }
        return offer(plan, field, preedit.at(range), then: next)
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
        case let .mark(origin, callback):
            let mark = change.expectedMark
            guard let callback else {
                edit?.composition = .mark(mark, origin)
                return .consumeKey
            }
            return observe(ticket, field, .schedule(mark, origin, callback))
        case let .confirm(content):
            return observe(ticket, field, .confirm(content))
        case let .prefix(rest):
            return observe(ticket, field, .prefix(rest, next: nil))
        case let .resume(key):
            edit?.composition = .mark(change.expectedMark, .continuation)
            return observe(ticket, field, .key(key))
        case .split, .commit, .retire:
            return stop()
        }
    }
}

private extension State {
    mutating func schedule(_ mark: Mark, _ origin: Origin, _ callback: TQTrialCorrection,
                           _ host: AnyObject, _ fact: TQTrialObserved) -> Action {
        guard mark.reflected(fact) else { return stop() }
        // A missing timer proof is not a reason to abandon a verified
        // preview. Keep normal editing but do not schedule background work.
        guard let revision = fact.revision, let delay = callback.delay else {
            edit?.composition = .mark(mark, origin)
            work = .ready
            return .consumeKey
        }
        let ticket = nextTicket()
        let pending = ScheduledCorrection(ticket: ticket, packet: callback.packet,
                                          revision: revision.uint64Value)
        edit?.composition = .mark(mark, origin, pending)
        work = .ready
        return .schedule(ticket, host, delay.uint32Value)
    }

    mutating func wake(_ ticket: Ticket, _ owner: TQTrialOwner, _ host: AnyObject) -> Action {
        guard case .ready = work, owns(owner, host),
              case let .mark(mark, origin, pending?) = edit?.composition,
              pending.ticket == ticket else { return .consumeKey }
        // Consume this permission before the first potentially reentrant
        // getter. A repeated or stale wake cannot consume a later schedule.
        edit?.composition = .mark(mark, origin)
        return observe(ticket, host, .poll(mark, pending))
    }
}

private extension State {
    mutating func verifyCommit(_ insertion: Insertion, _ tag: UInt64?, _ fact: TQTrialObserved) -> Action {
        // IMK's writer returns void. Even ordinary commits are not known
        // to have happened until the same field reflects this insertion.
        guard insertion.matches(fact) else { return stop() }
        if let tag, let revision = fact.revision {
            let content = UndoSpan(tag: tag, insertion: insertion, preview: nil)
            edit?.composition = .committed(VerifiedUndo(content: content, revision: revision.uint64Value))
        }
        work = .ready
        return .consumeKey
    }

    mutating func confirm(_ ticket: Ticket, _ followup: Confirmation,
                          _ fact: TQTrialObserved, _ engine: AnyObject) -> Action {
        switch followup {
        case let .commit(insertion, tag): return verifyCommit(insertion, tag, fact)
        case let .undoPreview(content):
            guard let proof = content.verified(fact) else { return stop() }
            work = .acknowledging(ticket, proof)
            return .send(ticket, engine, .undo(content.tag, prepare: false))
        }
    }

    mutating func restore(_ ticket: Ticket, _ proof: VerifiedUndo,
                          _ reply: TQTrialReply, _ field: AnyObject) -> Action {
        let record = proof.content
        guard let preedit = record.restoration(reply) else { return stop() }
        let plan = Plan(ticket: ticket, target: .undo(proof))
        let pending = UndoSpan(tag: record.tag, insertion: record.insertion, preview: preedit)
        return offer(plan, field, preedit.at(record.span.range), then: .confirm(.undoPreview(pending)))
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
