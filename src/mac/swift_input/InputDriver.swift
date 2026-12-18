// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import InputMethodKit
import TitiqBridge

// This object owns SDK references and the synchronous calling stack. Only
// Core can decide what to do after an external call, including a nested one.
@MainActor
@objc(TitiqInputDriver)
public final class InputDriver: NSObject {
    // Two facts, kept here only. `claimed` holds the field from the start of
    // IMK's activation, before IMK has finished it; the renderer bridge and
    // the controller ask for it. `active` is the driver whose Core took the
    // field after IMK's activation.
    private static weak var active: InputDriver?
    private static weak var claimed: InputDriver?
    private static weak var claimedClient: AnyObject?
    private static var serial: UInt64 = 0
    private static func next() -> UInt64 {
        serial += 1
        return serial
    }

    private let controller = ControllerID(InputDriver.next())
    private let fields = NSMapTable<AnyObject, NSNumber>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    private let link: MozcLink
    private let core = Core()
    // The process-wide serial of this driver's latest IMK activation or
    // deactivation. A nested one changes it while IMK is still running.
    @objc public private(set) var switching: UInt64 = 0

    // Each controller sets the look of marks from IMK when it is created.
    @objc(configureMarkStyles:)
    public static func configureMarkStyles(_ controller: IMKInputController) {
        MarkLook.current = MarkLook(controller)
    }

    @objc(initWithSink:)
    public init(sink: TitiqRendererSink) {
        link = MozcLink(sink: sink)
        super.init()
        link.renderer.owner = { [weak self] client in
            MainActor.assumeIsolated { self?.claims(client as AnyObject) ?? false }
        }
    }

    // IMK starts activating `sender` for this driver. The field is held from
    // now on, so a nested activation of another one is seen afterwards.
    @objc(beginActivation:)
    public func beginActivation(_ sender: AnyObject) -> UInt64 {
        let serial = Self.next()
        switching = serial
        if !claims(sender) {
            let old = Self.claimed
            Self.claimed = self
            Self.claimedClient = sender
            old?.link.renderer.releaseClaim()
        }
        return serial
    }

    // IMK starts deactivating `sender`. A field this driver does not hold,
    // such as the one it is leaving while IMK activates the next, neither
    // ends what is held nor cancels that activation.
    @objc(beginDeactivation:)
    public func beginDeactivation(_ sender: AnyObject) -> UInt64 {
        guard claims(sender) else { return switching }
        let serial = Self.next()
        switching = serial
        Self.claimed = nil
        Self.claimedClient = nil
        link.renderer.releaseClaim()
        return serial
    }

    // The renderer bridge of this driver, for tests of the handover.
    @objc public var renderer: TitiqRendererBridge { link.renderer }

    @objc(claims:)
    public func claims(_ sender: AnyObject) -> Bool {
        Self.claimed === self && Self.claimedClient === sender
    }
    private weak var client: AnyObject?
    private var timer: Timer?

    #if TITIQ_VERIFY_INSTANCE
    @objc public var hasDelayedSessionCommandForTest: Bool { timer?.isValid == true }
    @objc public private(set) var verifiedKeyCount = 0

    @objc public func refreshEditorSettings() {
        guard let client else { return }
        setMode(core.mode.wireValue, client: client)
    }
    #endif
    private var displayed: (Token, ListID)?

    @objc(activate:)
    public func activate(_ sender: AnyObject) {
        if let previous = Self.active, previous !== self, let old = previous.client {
            previous.deactivate(old)
            guard Self.active == nil else { return }
        }
        if let old = client, old !== sender {
            deactivate(old)
            guard Self.active == nil else { return }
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
        Self.active === self && client === sender && claims(sender) && core.owner == owner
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
        guard let owner = core.owner, owns(owner, sender) else { return false }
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
        #if TITIQ_VERIFY_INSTANCE
        if event.type == .keyDown { verifiedKeyCount += 1 }
        #endif
        let input: Event.Kind
        if event.type == .flagsChanged {
            guard let kind else { return false }
            input = .modifier(owner, kind)
        } else {
            input = .key(owner, kind ?? .unmapped)
        }
        let time = event.timestamp > 0 ? UInt64(event.timestamp * 1_000_000_000) : nil
        return run(input, sender, key: event, time: time) == .consumed
    }

    @objc(reedit:)
    public func reedit(_ sender: AnyObject) {
        guard let owner = core.owner, owns(owner, sender) else { return }
        run(.reedit(owner), sender)
    }

    // The word register always opens. Without a field that this input
    // owns, it opens empty, as Core answers for a field it cannot read now.
    @objc(registerWord:)
    public func registerWord(_ sender: AnyObject?) {
        guard let sender, let owner = core.owner, owns(owner, sender) else { return openEmptyWordRegister() }
        run(.registerWord(owner), sender)
    }

    private func openEmptyWordRegister() {
        if let tool = ExternalAction.emptyWordRegister {
            _ = TitiqToolActions.launch(tool.mode, selection: tool.selection)
        }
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
        #if TITIQ_SWIFT_TRACE
        defer {
            // The field that ran still holds the driver, and no activation
            // comes in while the probe asks it.
            let serial = switching
            SecureProbe.observe(initial, sender) { [unowned self] in switching == serial && claims(sender) }
        }
        #endif
        while true {
            #if TITIQ_SWIFT_TRACE
            TitiqTrace("event \(Trace.event(event.kind)) \(core.traceState)")
            #endif
            let step = core.reduce(event)
            #if TITIQ_SWIFT_TRACE
            TitiqTrace("step \(Trace.step(step)) \(core.traceState)")
            #endif
            switch step {
            case .perform(let effect):
                let result = execute(effect, sender, key)
                event = Event(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds, kind: result)
            case .finish(let disposition): return disposition
            case .idle: return nil
            case .openEmptyWordRegister:
                openEmptyWordRegister()
                return nil
            }
        }
    }

    private func execute(_ effect: Effect, _ sender: AnyObject, _ key: NSEvent?) -> Event.Kind {
        func valid(_ token: Token) -> Bool { client === sender && core.isCurrent(token) }
        let host = HostAdapter(capabilities: core.capabilities)
        switch effect {
        case .prepare(let token):
            return HostAdapter.prepare(sender, token: token, current: { valid(token) },
                                       suppressSuggestion: TitiqSuppressSuggestion, configure: { caps in
                link.configure(client: sender, capabilities: caps, mode: core.mode)
            })
        case .refreshSettings(let token, let caps):
            guard valid(token) else { return .settingsRefreshed(token, nil) }
            let settings = link.configure(client: sender, capabilities: caps, mode: core.mode)
            return .settingsRefreshed(token, valid(token) ? settings : nil)
        case .external(let token, .open(let url)):
            guard valid(token) else { return .externalDone(token) }
            let bundle = TitiqFieldBundle(sender)
            if valid(token) { _ = TitiqToolActions.open(url, from: bundle) }
            return .externalDone(token)
        case .external(let token, let action):
            if let tool = action.launch(current: valid(token), normal: host.protection == .normal) {
                _ = TitiqToolActions.launch(tool.mode, selection: tool.selection)
            }
            return .externalDone(token)
        case .recover(let token, let query):
            return .recovered(token, host.recover(query, client: sender) { valid(token) })
        case .observe(let token):
            let observation = host.observe(sender) { valid(token) }
            // The caret can still become readable in the check before a write.
            if case .normal(_, let caret) = observation, caret != .forbidden, valid(token) {
                let length = host.documentLength(sender) { valid(token) }
                core.observeLength(length, for: token)
            }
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
            case .showCandidates(let list, _, _, _, _): displayed = (token, list)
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
        let token = request.token
        let cancelled = Event.Kind.cancelledBeforeCall(token, request.id)
        func current() -> Bool { core.isCurrent(token) && client === sender }
        guard current() else { return cancelled }
        if request.changingOwner {
            guard link.prepare(), current() else { return cancelled }
        }
        let host = HostAdapter(capabilities: request.context.capabilities)
        func sameTypingTarget() -> Bool {
            guard let target = request.typingTarget else { return true }
            return current() && host.matchesTypingTarget(target, client: sender, current: current)
        }
        guard let context = host.requestContext(sender, request: request,
            reconversionLength: link.reconversionLength, current: current) else { return cancelled }
        var actual = request
        actual.context = context
        guard sameTypingTarget(), current(), core.beginRequest(actual),
              let reply = link.send(actual, event: key) else { return cancelled }
        let verified = sameTypingTarget()
        return .replied(token, request.id, reply, protection: host.protection, targetValid: verified)
    }
}
