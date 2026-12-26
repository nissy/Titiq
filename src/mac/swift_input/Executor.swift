// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge

// What the executor asks of the world outside Core and the document: the
// converter, the renderer, the clock, a timer and the tools. The document
// itself is reached through HostAdapter only. The product's host is
// InputDriver; the tests' are CoreRig and ProofHost. All run this executor
// (#316).
@MainActor
protocol ExecutorHost: AnyObject {
    // What a call carries from the event that started it, such as the key.
    associatedtype Key
    // Whether secure input is on, as HostAdapter reads it.
    var secureInput: () -> Bool { get }
    var reconversionLength: UInt32 { get }
    // What each call to the converter from here on may wait.
    func allow(_ patience: Patience)
    // The clock it counts by, which stands still while the application works.
    func converterTime() -> UInt64
    func suppressSuggestion() -> Bool
    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode,
                   current: () -> Bool) -> SettingsReading
    // Reads the settings again for a field already bound. The application is
    // not called: the keyboard layout they ask for is set by setLayout, once
    // the key they were read for is over.
    func readSettings(capabilities: FieldCapabilities, mode: InputMode) -> InputSettings?
    func setLayout(client: AnyObject)
    // Whether the converter can be called now. One that answered last is not
    // asked.
    func connect() -> Bool
    // Whether one that does not answer may still do so.
    var mayAnswerLater: Bool { get }
    // Letters that were held are shown converted.
    func heldEditShown()
    // What a key shows before it is converted, if anything.
    func letters(_ key: Key?, _ literal: String?) -> String?
    // The key as the settings read since map it.
    func remap(_ key: Key) -> Key
    // Readies the converter for a new owner.
    func prepareConverter() -> Bool
    // The only call to the converter, from Executor.ask.
    func convert(_ request: Request, key: Key?) -> Reply?
    func present(_ presentation: Presentation, client: AnyObject) -> Bool
    func open(_ url: String, from client: AnyObject, current: () -> Bool)
    func launch(_ tool: Reply.Tool, selection: String?)
    func openEmptyWordRegister()
    // Uptime in nanoseconds.
    func now() -> UInt64
    // One timer at most: starting one replaces the one before.
    func startTimer(after seconds: Double, _ fire: @escaping () -> Void)
    func stopTimer()
    // Whether this input still holds `client`, beyond Core and the executor.
    func holds(_ client: AnyObject) -> Bool
    // Sees each step with the event it came from, after Core decides it
    // and before it runs, and answers whether the run goes on. A run that
    // stops runs nothing more and answers nil (#316).
    func observe(_ kind: Event.Kind, _ step: Step) -> Bool
    #if TITIQ_SECURE_PROBE
    func didRun(_ initial: Event.Kind, _ client: AnyObject)
    #endif
}

// Runs what Core decides, one effect at a time, and gives Core each result.
// Only Core decides what follows an external call, a nested one included.
// A nested character can wait for the call it interrupted, only until
// that call returns. Its mapped key never replaces the one being sent.
@MainActor
final class Executor<Host: ExecutorHost> {
    let core: Core
    unowned let host: Host
    // The field the executor writes to, as the host's owner set it.
    weak var client: AnyObject?

    struct WaitingKey {
        let receipt: FollowingInput
        let stroke: Hold<Host.Key>.Stroke
        let event: Event
    }
    private(set) var waiting: [WaitingKey]?
    // The event under way, and what it may still wait.
    var budget: WaitPolicy.Budget?
    // When the last key was answered.
    var answeredAt: UInt64 = 0
    // The letters that wait for the converter, and the key under way, which
    // may become one (Hold.swift).
    var hold: Hold<Host.Key>?
    var typing: Hold<Host.Key>.Stroke? { didSet { hold?.typing = typing } }
    private var arrivals: UInt64 = 0
    // A hundred letters were held for the start under way: no more are.
    var overflowed = false

    init(host: Host, core: Core) {
        self.host = host
        self.core = core
    }

    // The two ways a hold ends, called by Ownership only (#353). Each ends
    // the list and the timer of the field, so neither can outlive it, and
    // then ends the owner it found before them, unless the hold was taken
    // again while the timer stopped (`retaken`): a nested activation, of
    // the same field or another, has its own owner, which neither touches.
    // A field still there is left as IMK's deactivation does: Core ends its
    // owner and keeps what a later commit of that owner needs.
    func deactivate(_ field: AnyObject, retaken: () -> Bool) {
        let owner = core.owner
        leave()
        guard let owner, !retaken() else { return }
        run(.focus(owner, .deactivate), field)
    }

    // The field went away without a deactivation (#346): nothing to read,
    // write or run.
    func release(retaken: () -> Bool) {
        let owner = core.owner
        leave()
        guard let owner, !retaken() else { return }
        core.releaseField(owner)
        settleHold()
    }

    // The list first: a list a nested activation shows while the timer
    // stops is the new owner's.
    private func leave() {
        core.leaveCandidates()
        host.stopTimer()
    }

    @discardableResult
    func run(_ initial: Event.Kind, _ sender: AnyObject,
             key: Host.Key? = nil, time: UInt64? = nil, literal: String? = nil) -> Disposition? {
        within(initial) { perform(initial, sender, key: key, time: time, literal: literal) }
    }

    func perform(_ initial: Event.Kind, _ sender: AnyObject,
                 key: Host.Key?, time: UInt64?, literal: String?,
                 delegated: KeyKind? = nil) -> Disposition? {
        let event = Event(uptimeNanoseconds: time ?? host.now(), kind: initial,
                          hasLiteral: literal?.isEmpty == false, delegated: delegated)
        arrivals += 1
        let stroke = Hold<Host.Key>.Stroke(initial, key, literal.flatMap { host.letters(key, $0) }, order: arrivals)
        if let answered = beforeHeld(event, stroke, sender) { return answered.disposition }
        if waiting != nil, sender === client, !host.secureInput(),
           key != nil, let stroke, let receipt = core.waitForWrite(initial) {
            waiting?.append(WaitingKey(receipt: receipt, stroke: stroke, event: event))
            return .consumed
        }
        let keepsKana = initial.keepsKana(in: core)
        let previous = waiting
        waiting = []
        defer {
            waiting = previous
            if previous == nil { settleHold() }
        }
        let answer = drive(event, sender, key, stroke)
        var index = 0
        while answer != .passThrough, index < (waiting?.count ?? 0) {
            guard let next = waiting?[index], next.receipt.completed else { break }
            index += 1
            _ = drive(next.event, sender, next.stroke.key, next.stroke, after: next.receipt)
        }
        return keepsKana ? .consumed : answer
    }

    private func matches(_ adapter: HostAdapter, _ sender: AnyObject, _ token: Token) -> Bool {
        guard let receipt = core.facts.followingFrom else { return true }
        guard let destination = receipt.previous else { return false }
        return adapter.atDestination(destination, in: sender) { [self] in
            current(token, sender) && core.active && core.facts.privacy == .normal && !core.facts.invalidated &&
                core.revision == receipt.revision && core.phase.mark?.version == destination.version
        }
    }

    private func drive(_ first: Event, _ sender: AnyObject, _ key: Host.Key?, _ stroke: Hold<Host.Key>.Stroke?,
                       after: FollowingInput? = nil) -> Disposition? {
        var event = first
        let before = typing
        typing = stroke
        defer { typing = before }
        #if TITIQ_SECURE_PROBE
        defer { host.didRun(first.kind, sender) }
        #endif
        while true {
            #if TITIQ_SWIFT_TRACE
            TitiqTrace("event \(Trace.event(event.kind)) \(core.traceState)")
            #endif
            let step = core.reduce(event, after: after) { [self] token, mark in
                let adapter = HostAdapter(capabilities: core.capabilities, secureInput: host.secureInput)
                return adapter.interruptedTarget(mark, client: sender) { self.current(token, sender) }
            }
            #if TITIQ_SWIFT_TRACE
            TitiqTrace("step \(Trace.step(step)) \(core.traceState)")
            #endif
            guard host.observe(event.kind, step) else { return nil }
            switch step {
            case .perform(let effect):
                let result = execute(effect, sender, key)
                event = Event(uptimeNanoseconds: host.now(), kind: result)
            case .finish(let disposition): return disposition
            case .idle: return nil
            case .openEmptyWordRegister:
                host.openEmptyWordRegister()
                return nil
            }
        }
    }

    // Present to the host. A list it accepts gets the receipt of its request,
    // the only one there is (CandidateReceipt).
    func present(_ presentation: Presentation, _ token: Token, _ sender: AnyObject) -> Event.Kind {
        guard case .showCandidates(let request, _, _, _) = presentation else {
            return .completed(token, .host(.presented(succeeded: current(token, sender)
                && host.present(presentation, client: sender))))
        }
        // The operation is the request's own: a list shown for another is refused.
        let succeeded = request.token == token && current(token, sender) && host.present(presentation, client: sender)
        let receipt = succeeded ? CandidateReceipt(request.id) : nil
        return .completed(token, .host(.candidatesPresented(request.id, receipt)))
    }

    private func current(_ token: Token, _ sender: AnyObject) -> Bool { client === sender && core.isCurrent(token) }

    // Each effect goes to what carries it out; splitting the list would remove no decision.
    // swiftlint:disable:next cyclomatic_complexity - a closed list, each kind handed on (#360)
    private func execute(_ effect: Effect, _ sender: AnyObject, _ key: Host.Key?) -> Event.Kind {
        func valid(_ token: Token) -> Bool { current(token, sender) }
        let adapter = HostAdapter(capabilities: core.capabilities, secureInput: host.secureInput)
        switch effect {
        case .prepare(let token):
            return HostAdapter.prepare(sender, token: token, current: { valid(token) },
                                       suppressSuggestion: host.suppressSuggestion, configure: { caps in
                converter().configure(client: sender, capabilities: caps, mode: core.mode) { valid(token) }
            })
        case .refreshSettings(let token, let caps): return refreshSettings(token, caps, sender)
        case .external(let token, let action): return runExternal(token, action, adapter, sender)
        case .recover(let token, let query):
            return .completed(token, .host(.recovered(adapter.recover(query, client: sender) { valid(token) })))
        case .observe(let token): return observeField(token, adapter, sender)
        case .readSelection(let token, let protection):
            let value = adapter.selection(sender, protection: protection) { valid(token) }
            return .completed(token, .host(.readSelection(protection, value)))
        case .check(let token, let proof):
            let status = adapter.check(proof, in: sender, proven: { self.core.observeProof($0, for: token) },
                                       current: { valid(token) })
            return .completed(token, .host(.checked(status)))
        case .send(let request):
            return call(request, sender, key)
        case .write(let plan):
            guard !isLate(plan) else { return .completed(plan.token, .wrote(plan.ordinal, .notAttempted)) }
            let outcome = adapter.apply(plan, to: sender, current: { valid(plan.token) },
                                        issue: { before in
                guard valid(plan.token), self.matches(adapter, sender, plan.token), !self.isLate(plan)
                else { return .rejected }
                return self.core.issuePermit(plan, before: before)
            })
            return .completed(plan.token, .wrote(plan.ordinal, outcome))
        case .present(let token, let presentation):
            return present(presentation, token, sender)
        case .schedule(let token, let schedule): return setSchedule(schedule, token)
        }
    }

    private func refreshSettings(_ token: Token, _ caps: FieldCapabilities, _ sender: AnyObject) -> Event.Kind {
        guard current(token, sender) else { return .completed(token, .host(.settingsRefreshed(nil))) }
        let reading = converter().configure(client: sender, capabilities: caps, mode: core.mode) {
            current(token, sender)
        }
        // A converter that does not answer keeps no one from switching: the
        // settings stay as they are (#478).
        let settings = reading.isUnread ? core.settings : reading.value
        return .completed(token, .host(.settingsRefreshed(current(token, sender) ? settings : nil)))
    }

    private func runExternal(_ token: Token, _ action: ExternalAction, _ adapter: HostAdapter,
                             _ sender: AnyObject) -> Event.Kind {
        if case .open(let url) = action {
            if current(token, sender) { host.open(url, from: sender) { self.current(token, sender) } }
        } else if let tool = action.launch(current: current(token, sender), normal: adapter.protection == .normal) {
            host.launch(tool.tool, selection: tool.selection)
        }
        return .completed(token, .host(.externalDone))
    }

    private func observeField(_ token: Token, _ adapter: HostAdapter, _ sender: AnyObject) -> Event.Kind {
        func valid() -> Bool { current(token, sender) }
        let observation = adapter.observe(sender, current: valid)
        core.observeSight(.nothing, for: token)
        // The caret can still become readable in the check before a write.
        if case .normal(_, let caret) = observation, caret != .forbidden, valid(), !core.checkingDelegation {
            switch adapter.documentLength(sender, current: valid) {
            case .forbidden: return .completed(token, .host(.observed(.changed)))
            case .value(let length):
                core.observeLength(length, for: token)
                if length == 0, valid(), let sighting = core.sighting {
                    let sight = adapter.look(sighting, observation, client: sender, current: valid)
                    core.observeSight(sight, for: token)
                }
            case .absent, .unavailable: core.observeLength(nil, for: token)
            }
        }
        return .completed(token, .host(.observed(observation)))
    }

    private func setSchedule(_ schedule: CorrectionSchedule, _ token: Token) -> Event.Kind {
        // A schedule replaces the reservation before, whatever its number.
        host.stopTimer()
        switch schedule {
        case .cancel(let id): return .completed(token, .host(.scheduled(id, succeeded: true)))
        case .reserve(let notice, let due):
            let now = host.now()
            let delay = Double(due > now ? due - now : 0) / 1_000_000_000
            // Both stay held while the due correction runs, whatever it
            // releases; neither is held while it waits.
            host.startTimer(after: delay) { [weak self, weak host] in
                guard let self, let host, let current = client, core.owner == token.owner,
                      host.holds(current) else { return }
                withExtendedLifetime(host) { _ = self.run(.addressed(token, .correctionDue(notice)), current) }
            }
            return .completed(token, .host(.scheduled(notice.id, succeeded: true)))
        }
    }

    private func call(_ request: Request, _ sender: AnyObject, _ key: Host.Key?) -> Event.Kind {
        let token = request.token
        let cancelled = Event.Kind.completed(token, .server(request.id, .cancelledBeforeCall))
        func current() -> Bool { core.isCurrent(token) && client === sender }
        guard current() else { return cancelled }
        if request.changingOwner {
            guard converter().prepareConverter(), current() else { return cancelled }
        }
        let adapter = HostAdapter(capabilities: request.context.capabilities, secureInput: host.secureInput)
        func sameTypingTarget(_ context: RequestContext) -> Bool {
            if current(), core.facts.followingFrom != nil {
                switch request.kind {
                case .key, .testKey:
                    guard case .normal = context.text, matches(adapter, sender, token) else { return false }
                default: break
                }
            }
            guard let target = request.typingTarget else { return true }
            return current() && adapter.matchesTypingTarget(target, client: sender, current: current)
        }
        guard let actual = adapter.preparedRequest(sender, request: request,
            observedPositive: core.facts.observedPositiveLength, reconversionLength: host.reconversionLength,
            current: current) else { return cancelled }
        let held = core.holdsUnsent
        guard sameTypingTarget(actual.context), current(), core.beginRequest(actual) else { return cancelled }
        // Protection ended the hold: its letters are not the session's.
        if held, !core.holdsUnsent { return cancelled }
        if let reply = answerHeld(actual, sender, adapter) {
            let verified = sameTypingTarget(actual.context)
            let answer = ServerAnswer.replied(reply, protection: adapter.protection, targetValid: verified)
            return .completed(token, .server(request.id, answer))
        }
        guard var reply = ask(actual, key) else { return cancelled }
        if !reply.succeeded {
            reply = holdUnanswered(actual, sender, adapter) ?? reply
        } else if case .key = actual.kind { overflowed = false }
        let verified = sameTypingTarget(actual.context)
        let answer = ServerAnswer.replied(reply, protection: adapter.protection, targetValid: verified)
        return .completed(token, .server(request.id, answer))
    }
}

extension Executor {
    // A mode the converter was not told goes ahead of what it would answer
    // with its own. If that cannot be told, neither can the request.
    func ask(_ request: Request, _ key: Host.Key?) -> Reply? {
        let converter = converter(protected: request.context.text == .protected)
        var answered: Reply?
        for next in core.afterOwedMode(request) {
            let last = next.id == request.id
            answered = converter.convert(next, key: last ? key : nil)
            guard !last, answered?.succeeded == true else { break }
            core.modePaid()
        }
        if request.immediateLiveConversion { answered?.discardAutomaticCorrection() }
        return answered
    }
}

// The bridge's acceptance of one request to show a candidate list (#238,
// #370). Only the executor makes one, from the answer of the call it made:
// CandidateDisplay shows a list on nothing else.
// A class, so no initializer elsewhere in the module can fill its field (a
// struct's extension could).
final class CandidateReceipt: Sendable {
    let request: CandidateRequestID
    fileprivate init(_ request: CandidateRequestID) { self.request = request }
}
