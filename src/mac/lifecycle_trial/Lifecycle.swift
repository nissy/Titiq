// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import Foundation

// One Swift state owns the active SDK controller and client across conversions.
struct State {
    private var sequence: UInt64 = 0
    var active: ActiveField?
    private var field: AnyObject? { active?.host }
    var edit: EditSession?
    var work: Work = .ready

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
        case let .deferred(event): return deferred(event)
        }
    }

    mutating func nextTicket() -> Ticket {
        sequence += 1
        return Ticket(value: sequence)
    }

    private mutating func retire() {
        edit = nil
        work = .ready
    }

    mutating func dropList() -> Action {
        guard let shown = edit?.shown else { return .consumeKey }
        edit?.shown = nil
        return .dismiss(shown.ticket)
    }

    mutating func stop() -> Action {
        let dismiss = dropList()
        retire()
        return dismiss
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

    // Only a new text key can resume a lost edit, with no old session.
    private mutating func open(_ fresh: Stroke?) -> Action {
        retire()
        if let fresh, !fresh.plainLetter { return .delegateKey }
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
        return observe(ticket, field, .command(.key(fresh, undo: nil)))
    }

    private mutating func begin(_ owner: TQTrialOwner, _ host: AnyObject, _ key: Stroke) -> Action {
        guard owns(owner, host) else { return .delegateKey }
        guard case .ready = work else {
            retire()
            return key.mode == nil && active?.mode != nil ? .delegateKey : .consumeKey
        }
        if let action = routeMode(key, host) { return action }
        guard let edit else { return open(key) }
        return beginEdit(key, host, edit)
    }

    private mutating func beginEdit(_ key: Stroke, _ host: AnyObject, _ edit: EditSession) -> Action {
        let ticket = nextTicket()
        if key.intent == .escape {
            guard case let .mark(mark, .ordinary, _) = edit.composition else { return .delegateKey }
            return observe(ticket, host, .command(.escape(key, mark)))
        }
        if case let .committed(proof) = edit.composition {
            self.edit?.composition = .idle
            if key.undo { return observe(ticket, host, .command(.key(key, undo: proof))) }
        }
        if key.undo { return .delegateKey }
        if case let .deferred(rest) = edit.composition {
            return observe(ticket, host, .prefix(rest, next: key))
        }
        return observe(ticket, host, .command(.key(key, undo: nil)))
    }

    private func canRead(_ ticket: Ticket, _ fact: TQTrialObserved) -> Action {
        guard let field, field === fact.host, !fact.secure else { return .consumeKey }
        return work.allowsRead(ticket) ? .authorizeRead : .consumeKey
    }

    mutating func observe(_ ticket: Ticket, _ host: AnyObject, _ intent: Observation) -> Action {
        work = .observing(ticket, intent)
        return .observe(ticket, host, intent.query)
    }

    mutating func observed(_ ticket: Ticket, _ fact: TQTrialObserved) -> Action {
        guard case let .observing(current, intent) = work, current == ticket else { return .consumeKey }
        guard let field, field === fact.host, let edit else { return stop() }
        switch intent {
        case let .command(command):
            let (selected, request) = command.resolve(Target.editing(edit.composition, fact), fact)
            return dispatch(ticket, edit.engine, selected, request, fact)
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
        case let .presentation(presentation):
            return preparePresentation(presentation, fact)
        }
    }

    private mutating func dispatch(_ ticket: Ticket, _ engine: AnyObject, _ target: Target?,
                                   _ request: Request, _ fact: TQTrialObserved) -> Action {
        guard let target, target.matches(fact) else { return stop() }
        if case .mode = target { active?.mode = nil }
        work = .sending(Plan(ticket: ticket, target: target))
        return .send(ticket, engine, request)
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

    private mutating func received(_ ticket: Ticket, _ reply: TQTrialReply?) -> Action {
        guard let field, edit != nil else { return .consumeKey }
        guard let reply else { return work.awaits(ticket) ? stop() : .consumeKey }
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
            if case let .mode(proof) = plan.target {
                return acceptMode(ticket, proof, reply, field)
            }
            return apply(plan, reply, field)
        default: return .consumeKey
        }
    }

    private mutating func apply(_ plan: Plan, _ reply: TQTrialReply, _ field: AnyObject) -> Action {
        guard reply.received else { return stop() }
        if !reply.consumed {
            work = .ready
            if case .candidate = plan.target {
                return reply.knownCandidateRejection ? .consumeKey : stop()
            }
            return .delegateKey
        }
        // Without a range, a successful PASSWORD dispatch still cannot write.
        if let cancel = reply.cancellation(plan.target) {
            return offer(plan, field, cancel, then: .commit(undoTag: nil))
        }
        guard let range = plan.target.replacement else { return stop() }
        let preedit = reply.preedit.flatMap {
            Preedit($0, live: reply.live, caret: reply.preeditCaretUTF16)
        }
        guard reply.preedit == nil || preedit != nil else { return stop() }
        if let result = reply.result {
            // A correction may replace the preview, never publish a commit.
            guard reply.hasRegularPayload, !result.isEmpty, reply.resultCursorOffset == 0,
                  plan.target.acceptsCommit(result, keepsMark: preedit != nil) else {
                return stop()
            }
            let commit = TQTrialEdit(commit: true, text: result, selection: NSRange(), replacement: range)
            return offer(plan, field, commit, then: reply.committed(edit?.composition, preedit))
        }
        guard let preedit, plan.target.acceptsPreedit(preedit.styled.string, reply),
              let next = reply.preeditAction(edit?.composition) else { return stop() }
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
                return dropList()
            }
            return observe(ticket, field, .schedule(mark, origin, callback))
        case let .listing(origin, list):
            return observe(ticket, field, .presentation(.first(change.expectedMark, origin, list)))
        case let .confirm(content):
            return observe(ticket, field, .confirm(content))
        case let .prefix(rest):
            return observe(ticket, field, .prefix(rest, next: nil))
        case let .resume(key):
            edit?.composition = .mark(change.expectedMark, .continuation)
            return observe(ticket, field, .command(.key(key, undo: nil)))
        case .split, .commit, .retire:
            return stop()
        }
    }
}

private extension State {
    mutating func schedule(_ mark: Mark, _ origin: Origin, _ callback: TQTrialCorrection,
                           _ host: AnyObject, _ fact: TQTrialObserved) -> Action {
        guard mark.reflected(fact) else { return stop() }
        // An absent timer proof does not invalidate ordinary typing.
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
        // Consume before the first getter; stale deliveries cannot take a later ticket.
        edit?.composition = .mark(mark, origin)
        let target = Target.verified(MarkProof(mark: mark, revision: pending.revision))
        return observe(ticket, host, .command(.targeted(target, .poll(pending.packet))))
    }
}

private extension State {
    mutating func deferred(_ event: DeferredEvent) -> Action {
        switch event {
        case let .wake(ticket, owner, host): return wake(ticket, owner, host)
        case let .candidate(ticket, owner, host, id): return click(ticket, owner, host, id)
        case let .redraw(owner, host): return redraw(owner, host)
        case let .presented(ticket, drew): return presented(ticket, drew)
        }
    }

    mutating func preparePresentation(_ intent: Presentation, _ fact: TQTrialObserved) -> Action {
        let shown: PresentedList
        switch intent {
        case let .first(mark, origin, listing):
            guard mark.reflected(fact) else { return stop() }
            edit?.composition = .mark(mark, origin)
            guard let revision = fact.revision else {
                work = .ready
                return dropList()
            }
            shown = PresentedList(ticket: nextTicket(), listing: listing,
                                  proof: MarkProof(mark: mark, revision: revision.uint64Value))
        case let .redraw(previous):
            guard previous.proof.matches(fact) else { return stop() }
            shown = previous
        }
        edit?.shown = nil
        work = .presenting(shown)
        return .present(shown)
    }

    mutating func presented(_ ticket: Ticket, _ drew: Bool) -> Action {
        guard case let .presenting(shown) = work, shown.ticket == ticket else { return .consumeKey }
        if drew { edit?.shown = shown }
        work = .ready
        return .consumeKey
    }

    mutating func redraw(_ owner: TQTrialOwner, _ host: AnyObject) -> Action {
        guard case .ready = work, owns(owner, host), let shown = edit?.shown else { return .consumeKey }
        return observe(nextTicket(), host, .presentation(.redraw(shown)))
    }

    mutating func click(_ ticket: Ticket, _ owner: TQTrialOwner, _ host: AnyObject, _ id: Int32) -> Action {
        guard case .ready = work, owns(owner, host), let shown = edit?.shown,
              shown.ticket == ticket, let row = shown.row(id) else { return .consumeKey }
        let action = shown.listing.action
        let target = Target.candidate(shown.proof, action, row.text)
        return observe(nextTicket(), host, .command(.targeted(target, .candidate(action, row))))
    }

    mutating func verifyCommit(_ insertion: Insertion, _ tag: UInt64?, _ fact: TQTrialObserved) -> Action {
        // IMK's writer returns void. Even ordinary commits are not known
        // to have happened until the same field reflects this insertion.
        guard insertion.matches(fact) else { return stop() }
        if let tag, let revision = fact.revision {
            let content = UndoSpan(tag: tag, insertion: insertion, preview: nil)
            edit?.composition = .committed(VerifiedUndo(content: content, revision: revision.uint64Value))
        }
        work = .ready
        return dropList()
    }

    mutating func confirm(_ ticket: Ticket, _ followup: Confirmation,
                          _ fact: TQTrialObserved, _ engine: AnyObject) -> Action {
        switch followup {
        case let .commit(insertion, tag): return verifyCommit(insertion, tag, fact)
        case let .mode(proof): return completeMode(proof, fact)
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
