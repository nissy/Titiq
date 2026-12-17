// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import TitiqBridge

// This object owns SDK references and the synchronous calling stack. Only
// Core can decide what to do after an external call, including a nested one.
@MainActor
@objc(TitiqInputDriver)
public final class InputDriver: NSObject {
    private static weak var active: InputDriver?
    private static var serial: UInt64 = 0
    private static func next() -> UInt64 {
        serial += 1
        return serial
    }

    private let controller = ControllerID(InputDriver.next())
    private let fields = NSMapTable<AnyObject, NSNumber>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private let link = MozcLink()
    private let core = Core()
    private weak var client: AnyObject?
    private var timer: Timer?
    private var displayed: (Token, ListID)?

    @objc(activate:)
    public func activate(_ sender: AnyObject) {
        if let previous = Self.active, previous !== self, let old = previous.client {
            previous.deactivate(old)
            guard Self.active == nil else {
                #if TITIQ_SWIFT_TRACE
                Trace.activation(.coreNotAccepted)
                #endif
                return
            }
        }
        if let old = client, old !== sender {
            deactivate(old)
            guard Self.active == nil else {
                #if TITIQ_SWIFT_TRACE
                Trace.activation(.coreNotAccepted)
                #endif
                return
            }
        }
        let field = fields.object(forKey: sender)?.uint64Value ?? Self.next()
        fields.setObject(NSNumber(value: field), forKey: sender)
        let owner = Owner(controller: controller, field: FieldID(field),
                          activation: ActivationID(Self.next()))
        client = sender
        Self.active = self
        let live = Set(fields.objectEnumerator()?.allObjects.compactMap {
            ($0 as? NSNumber).map { FieldID($0.uint64Value) }
        } ?? [])
        core.forgetReleasedFields(live)
        run(.activate(owner), sender)
    }

    private func owns(_ owner: Owner, _ sender: AnyObject) -> Bool {
        Self.active === self && client === sender && core.owner == owner
    }

    @objc(deactivate:)
    public func deactivate(_ sender: AnyObject) {
        guard Self.active === self, sender === client, let owner = core.owner else { return }
        Self.active = nil
        timer?.invalidate()
        timer = nil
        displayed = nil
        run(.deactivate(owner), sender)
        if Self.active !== self { link.deactivate(client: sender) }
    }

    @objc(handle:client:)
    public func handle(_ event: NSEvent, client sender: AnyObject) -> Bool {
        guard let owner = core.owner, owns(owner, sender) else {
            #if TITIQ_SWIFT_TRACE
            if event.type == .keyDown { Trace.input(.driverRejected) }
            #endif
            return false
        }
        if event.type == .leftMouseDown || event.type == .cursorUpdate {
            run(event.type == .leftMouseDown ? .click(owner) : .cursor(owner), sender)
            return false
        }
        guard event.type == .keyDown || event.type == .flagsChanged else {
            core.cancelTap()
            return false
        }
        let kind = link.classify(event, mode: core.mode)
        defer { link.finish(event) }
        #if TITIQ_SWIFT_TRACE
        if kind == .kana { Trace.kana(before: true, mode: core.mode) }
        defer {
            if kind == .kana { Trace.kana(before: false, mode: core.mode) }
        }
        #endif
        let input: Event.Kind
        if event.type == .flagsChanged {
            guard let kind else { return false }
            input = .modifier(owner, kind)
        } else {
            input = .key(owner, kind ?? .unmapped)
        }
        let time = event.timestamp > 0 ? UInt64(event.timestamp * 1_000_000_000) : nil
        #if TITIQ_SWIFT_TRACE
        Trace.routing(input, block: core.diagnosticBlock)
        #endif
        let handled = run(input, sender, key: event, time: time) == .consumed
        #if TITIQ_SWIFT_TRACE
        if case .key = input { Trace.input(handled ? .handled : .returned) }
        #endif
        return handled
    }

    @objc(reedit:)
    public func reedit(_ sender: AnyObject) {
        guard let owner = core.owner, owns(owner, sender) else { return }
        run(.reedit(owner), sender)
    }

    @objc(registerWord:)
    public func registerWord(_ sender: AnyObject) {
        guard let owner = core.owner, owns(owner, sender) else { return }
        run(.registerWord(owner), sender)
    }

    @objc(outputResult:client:)
    public func outputResult(_ raw: TitiqKeyReply, client sender: AnyObject) {
        guard let owner = core.owner, owns(owner, sender) else { return }
        run(.toolResult(owner, Reply(raw)), sender)
    }

    @objc(commit:)
    public func commit(_ sender: AnyObject) {
        guard client === sender, let owner = core.owner else { return }
        run(.submit(owner), sender)
    }

    @objc(mode:client:)
    public func setMode(_ raw: Int32, client sender: AnyObject) {
        guard let owner = core.owner, owns(owner, sender),
              let mode = InputMode(wireValue: raw) else { return }
        run(.mode(owner, mode), sender)
    }

    @objc(candidate:kind:category:identifier:value:client:)
    public func select(_ id: UInt64, kind: Int32, category: Int32, identifier: Int32,
                       value: String, client sender: AnyObject) {
        guard let (token, list) = displayed, list.rawValue == id, owns(token.owner, sender),
              let category = CandidateCategory(rawValue: category),
              let kind = CandidateAction.Kind(rawValue: kind) else { return }
        let action = CandidateAction(list: list, kind: kind, category: category,
                                     id: identifier, value: value)
        run(.candidate(token, action), sender)
    }

    @discardableResult
    private func run(_ initial: Event.Kind, _ sender: AnyObject,
                     key: NSEvent? = nil, time: UInt64? = nil) -> Disposition? {
        var event = Event(uptimeNanoseconds: time ?? DispatchTime.now().uptimeNanoseconds, kind: initial)
        while true {
            let step = core.reduce(event)
            #if TITIQ_SWIFT_TRACE
            if case .activate(let owner) = event.kind {
                Trace.activation(core.active && core.owner == owner ? .coreAccepted : .coreNotAccepted)
            } else if case .prepared(_, let succeeded, _, _) = event.kind {
                Trace.activation(succeeded ? .prepared : .prepareFailed)
            }
            #endif
            switch step {
            case .perform(let effect):
                let result = execute(effect, sender, key)
                event = Event(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds, kind: result)
            case .finish(let disposition): return disposition
            case .idle: return nil
            }
        }
    }

    private func execute(_ effect: Effect, _ sender: AnyObject, _ key: NSEvent?) -> Event.Kind {
        func valid(_ token: Token) -> Bool { client === sender && core.isCurrent(token) }
        let host = HostAdapter(capabilities: core.capabilities)
        switch effect {
        case .prepare(let token):
            return HostAdapter.prepare(sender, token: token, current: { valid(token) },
                                       suppressSuggestion: TitiqSuppressSuggestion) { caps in
                link.configure(client: sender, capabilities: caps, mode: core.mode)
            }
        case .refreshSettings(let token, let caps):
            guard valid(token) else { return .settingsRefreshed(token, nil) }
            let settings = link.configure(client: sender, capabilities: caps, mode: core.mode)
            return .settingsRefreshed(token, valid(token) ? settings : nil)
        case .external(let token, let action):
            guard valid(token) else { return .externalDone(token) }
            switch action {
            case .open(let url):
                let bundle = TitiqFieldBundle(sender)
                if valid(token) { _ = TitiqToolActions.open(url, from: bundle) }
            case .launch(let mode, let selection):
                let text = HostAdapter.protection == .normal ? selection : nil
                _ = TitiqToolActions.launch(mode, selection: text)
            }
            return .externalDone(token)
        case .recover(let token, let query):
            return .recovered(token, host.recover(query, client: sender) { valid(token) })
        case .observe(let token):
            let observation = host.observe(sender) { valid(token) }
            if case .normal(_, .value) = observation, valid(token) {
                let length = HostAdapter.documentLength(sender) { valid(token) }
                core.observeLength(length, for: token)
            }
            #if TITIQ_SWIFT_TRACE
            Trace.mark(observation)
            #endif
            return .observed(token, observation)
        case .readSelection(let token, let protection):
            let value = host.selection(sender, protection: protection) { valid(token) }
            return .readSelection(token, protection, value)
        case .check(let token, let proof):
            return .checked(token, host.check(proof, in: sender) { valid(token) })
        case .send(let request):
            return call(request, sender, key)
        case .write(let plan):
            let outcome = host.apply(plan, to: sender, current: { valid(plan.token) },
                                     issue: { self.core.issuePermit(plan) })
            return .wrote(plan.token, plan.ordinal, outcome)
        case .present(let token, let presentation):
            guard valid(token) else { return .presented(token, succeeded: false) }
            switch presentation {
            case .showCandidates(let list, _, _): displayed = (token, list)
            case .hideCandidates: displayed = nil
            case .mode: break
            }
            return .presented(token, succeeded: link.present(presentation, client: sender))
        case .schedule(let token, let schedule):
            timer?.invalidate()
            timer = nil
            switch schedule {
            case .cancel(let id): return .scheduled(token, id, succeeded: true)
            case .reserve(let id, _, let due):
                let now = DispatchTime.now().uptimeNanoseconds
                let delay = Double(due > now ? due - now : 0) / 1_000_000_000
                let task = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let current = self.client, self.owns(token.owner, current) else { return }
                        self.run(.correctionDue(token, id), current)
                    }
                }
                timer = task
                RunLoop.main.add(task, forMode: .common)
                return .scheduled(token, id, succeeded: true)
            }
        }
    }

    private func call(_ request: Request, _ sender: AnyObject, _ key: NSEvent?) -> Event.Kind {
        #if TITIQ_SWIFT_TRACE
        var diagnostic = Trace.ConverterResult.notDispatched
        defer { Trace.converter(request.kind, result: diagnostic) }
        #endif
        let token = request.token
        let cancelled = Event.Kind.cancelledBeforeCall(token, request.id)
        func current() -> Bool { core.isCurrent(token) && client === sender }
        guard current() else { return cancelled }
        if request.changingOwner {
            guard link.prepare(), current() else { return cancelled }
        }
        func sameTypingTarget() -> Bool {
            guard let target = request.typingTarget else { return true }
            return current() && HostAdapter.matchesTypingTarget(target, client: sender, current: current)
        }
        var context = request.context
        let host = HostAdapter(capabilities: context.capabilities)
        if case .reconvert(let original) = request.kind {
            let protection: Protection = context.text == .protected ? .protected : .normal
            func stable() -> Bool { current() && HostAdapter.protection == protection }
            guard stable() else { return cancelled }
            if protection == .normal {
                guard let checked = host.context(sender, settings: context.settings,
                    correctionLength: link.reconversionLength, current: stable) else { return cancelled }
                context = checked
            }
            guard stable(), host.selection(sender, protection: protection, current: stable)
                == .value(original), stable() else { return cancelled }
        } else {
            if let length = request.precedingLength {
                guard let value = host.context(sender, settings: context.settings,
                    correctionLength: length, current: current) else { return cancelled }
                context = value
            }
            if HostAdapter.protection == .protected {
                context = RequestContext(settings: context.settings, capabilities: context.capabilities,
                                         text: .protected, privateInput: context.privateInput)
            }
        }
        var actual = request
        actual.context = context
        guard sameTypingTarget(), current(), core.beginRequest(actual) else { return cancelled }
        #if TITIQ_SWIFT_TRACE
        diagnostic = .noReply
        #endif
        guard let reply = link.send(actual, event: key) else { return cancelled }
        #if TITIQ_SWIFT_TRACE
        diagnostic = reply.sent ? .sent : .failed
        if case .key = actual.kind { Trace.consumption(reply) }
        #endif
        let verified = sameTypingTarget()
        return .replied(token, request.id, reply, protection: HostAdapter.protection, targetValid: verified)
    }
}
