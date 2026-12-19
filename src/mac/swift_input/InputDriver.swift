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
    // the controller ask for it. `ownership.active` is the driver whose Core
    // took the field after IMK's activation.
    private static let ownership = Ownership<InputDriver>()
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
    private lazy var executor = Executor(host: self, core: Core())
    private var core: Core { executor.core }
    private var client: AnyObject? { executor.client }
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
    private var timer: Timer?

    #if TITIQ_VERIFY_INSTANCE
    @objc public var hasDelayedSessionCommandForTest: Bool { timer?.isValid == true }
    @objc public private(set) var verifiedKeyCount = 0

    @objc public func refreshEditorSettings() {
        guard let client else { return }
        setMode(core.mode.wireValue, client: client)
    }
    #endif

    @objc(activate:)
    public func activate(_ sender: AnyObject) {
        let serial = switching
        let current = { [unowned self] in switching == serial && claims(sender) }
        guard Self.ownership.take(self, sender, current: current) else { return }
        let field = fields.object(forKey: sender)?.uint64Value ?? Self.next()
        fields.setObject(NSNumber(value: field), forKey: sender)
        let owner = Owner(controller: controller, field: FieldID(field),
                          activation: ActivationID(Self.next()))
        executor.client = sender
        let live = Set(fields.objectEnumerator()?.allObjects.compactMap {
            ($0 as? NSNumber).map { FieldID($0.uint64Value) }
        } ?? [])
        core.forgetReleasedFields(live)
        run(.activate(owner), sender)
    }

    private func owns(_ owner: Owner, _ sender: AnyObject) -> Bool {
        Self.ownership.active === self && client === sender && claims(sender) && core.owner == owner
    }

    @objc(deactivate:)
    public func deactivate(_ sender: AnyObject) {
        guard Self.ownership.active === self, sender === client, let owner = core.owner else { return }
        Self.ownership.end(self)
        executor.leave()
        run(.deactivate(owner), sender)
        if Self.ownership.active !== self { link.deactivate(client: sender) }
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

    func openEmptyWordRegister() {
        if let tool = ExternalAction.emptyWordRegister {
            _ = TitiqToolActions.launch(tool.tool.bridged, selection: tool.selection)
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
        guard let (token, list) = executor.candidateTarget, list.rawValue == id, owns(token.owner, sender),
              let category = CandidateCategory(rawValue: category),
              let kind = CandidateAction.Kind(rawValue: kind) else { return }
        let action = CandidateAction(list: list, kind: kind, category: category,
                                     id: identifier, value: value)
        run(.candidate(token, action), sender)
    }

    @discardableResult
    private func run(_ initial: Event.Kind, _ sender: AnyObject,
                     key: NSEvent? = nil, time: UInt64? = nil) -> Disposition? {
        executor.run(initial, sender, key: key, time: time)
    }
}

// The product's world for the executor: IMK's field, MozcLink, the renderer,
// AppKit's timer and the tools.
extension InputDriver: ExecutorHost {
    var secureInput: () -> Bool { HostAdapter.secureInput }
    var reconversionLength: UInt32 { link.reconversionLength }
    func suppressSuggestion() -> Bool { TitiqSuppressSuggestion() }
    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? {
        link.configure(client: client, capabilities: capabilities, mode: mode)
    }
    func prepareConverter() -> Bool { link.prepare() }
    func convert(_ request: Request, key: NSEvent?) -> Reply? { link.send(request, event: key) }
    func present(_ presentation: Presentation, client: AnyObject) -> Bool {
        link.present(presentation, client: client)
    }
    func open(_ url: String, from client: AnyObject, current: () -> Bool) {
        let bundle = TitiqFieldBundle(client)
        if current() { _ = TitiqToolActions.open(url, from: bundle) }
    }
    func launch(_ tool: Reply.Tool, selection: String?) {
        _ = TitiqToolActions.launch(tool.bridged, selection: selection)
    }
    func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    func startTimer(after seconds: Double, _ fire: @escaping () -> Void) {
        timer?.invalidate()
        let task = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { fire() }
        }
        timer = task
        RunLoop.main.add(task, forMode: .common)
    }
    func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
    func holds(_ client: AnyObject) -> Bool { Self.ownership.active === self && claims(client) }
    // Every run goes on to its end: only the tests' host stops one (#316).
    func observe(_ kind: Event.Kind, _ step: Step) -> Bool { true }
    #if TITIQ_SWIFT_TRACE
    // The field that ran still holds the driver, and no activation comes in
    // while the probe asks it.
    func didRun(_ initial: Event.Kind, _ client: AnyObject) {
        let serial = switching
        SecureProbe.observe(initial, client) { [unowned self] in switching == serial && claims(client) }
    }
    #endif
}

extension InputDriver: OwnershipHolder {
    var field: AnyObject? { client }
    func leave(_ field: AnyObject) { deactivate(field) }

    // The field went away without a deactivation (#346): nothing to read,
    // write or run, only the hold, the timer and the old list to end.
    func abandon() {
        guard Self.ownership.active === self else { return }
        Self.ownership.end(self)
        executor.leave()
        core.releaseField()
    }
}
