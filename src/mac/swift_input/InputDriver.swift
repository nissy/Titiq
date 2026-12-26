// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import Carbon
import InputMethodKit
import TitiqBridge

// This object owns SDK references and the synchronous calling stack. Only
// Core can decide what to do after an external call, including a nested one.
@MainActor
@objc(TitiqInputDriver)
public final class InputDriver: NSObject {
    // Which driver holds the field and which one IMK's activation claims,
    // kept in Ownership only.
    private static let ownership = Ownership<InputDriver>()
    private static func next() -> UInt64 { ownership.next() }

    private let controller = ControllerID(InputDriver.next())
    private let fields = FieldBook()
    private let link: MozcLink
    private(set) lazy var executor = Executor(host: self, core: Core())
    private var core: Core { executor.core }
    private var client: AnyObject? { executor.client }
    // The process-wide serial of this driver's latest IMK activation or
    // deactivation. A nested one changes it while IMK is still running.
    @objc public internal(set) var switching: UInt64 = 0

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
        Self.ownership.beginActivation(self, sender)
    }

    // IMK starts deactivating `sender`. A field this driver does not hold,
    // such as the one it is leaving while IMK activates the next, neither
    // ends what is held nor cancels that activation.
    @objc(beginDeactivation:)
    public func beginDeactivation(_ sender: AnyObject) -> UInt64 {
        Self.ownership.beginDeactivation(self, sender)
    }

    // The renderer bridge of this driver, for tests of the handover.
    @objc public var renderer: TitiqRendererBridge { link.renderer }

    @objc(claims:)
    public func claims(_ sender: AnyObject) -> Bool {
        Self.ownership.claims(self, sender)
    }
    private var timer: Timer?

    #if TITIQ_VERIFY_INSTANCE
    @objc public var hasDelayedSessionCommandForTest: Bool { timer?.isValid == true }
    @objc public private(set) var verifiedKeyCount = 0

    @objc public func refreshEditorSettings() {
        guard let client else { return }
        setMode(core.mode.bridged, client: client)
    }
    #endif

    @objc(activate:)
    public func activate(_ sender: AnyObject) {
        guard Self.ownership.take(self, sender) else { return }
        let owner = Owner(controller: controller, field: fields.id(sender, next: Self.next),
                          activation: ActivationID(Self.next()))
        executor.client = sender
        run(.focus(owner, .activate(live: fields.live)), sender)
    }

    private func owns(_ owner: Owner, _ sender: AnyObject) -> Bool {
        Self.ownership.holds(self, sender) && client === sender && core.owner == owner
    }

    @objc(deactivate:)
    public func deactivate(_ sender: AnyObject) {
        Self.ownership.leave(self, sender)
    }

    @objc(handle:client:)
    public func handle(_ event: NSEvent, client sender: AnyObject) -> Bool {
        guard let owner = core.owner, owns(owner, sender) else { return false }
        if event.type == .leftMouseDown || event.type == .cursorUpdate {
            run(.input(owner, event.type == .leftMouseDown ? .click : .cursor), sender)
            return false
        }
        guard event.type == .keyDown || event.type == .flagsChanged else {
            core.cancelTap()
            return false
        }
        let time = event.timestamp > 0 ? UInt64(event.timestamp * 1_000_000_000) : nil
        if event.type == .keyDown {
            #if TITIQ_VERIFY_INSTANCE
            verifiedKeyCount += 1
            #endif
            let plain = event.modifierFlags.isDisjoint(with: [.command, .control, .option])
            return executor.press(owner, sender, time: time, literal: plain ? event.characters : nil,
                                  physical: KeyKind.physical(event)) {
                let mapped = link.map(event, mode: core.mode)
                return (link.classify(mapped) ?? .unmapped, mapped)
            } == .consumed
        }
        let mapped = link.map(event, mode: core.mode)
        guard let kind = link.classify(mapped) else { return false }
        return executor.run(.input(owner, .modifier(kind)), sender, key: mapped, time: time) == .consumed
    }

    @objc(reedit:)
    public func reedit(_ sender: AnyObject) {
        guard let owner = core.owner, owns(owner, sender) else { return }
        run(.input(owner, .reedit), sender)
    }

    // The word register always opens. Without a field that this input
    // owns, it opens empty, as Core answers for a field it cannot read now.
    @objc(registerWord:)
    public func registerWord(_ sender: AnyObject?) {
        guard let sender, let owner = core.owner, owns(owner, sender) else { return openEmptyWordRegister() }
        run(.input(owner, .registerWord), sender)
    }

    func openEmptyWordRegister() {
        if let tool = ExternalAction.emptyWordRegister {
            _ = TitiqToolActions.launch(tool.tool.bridged, selection: tool.selection)
        }
    }

    @objc(outputResult:client:)
    public func outputResult(_ raw: TitiqKeyReply, client sender: AnyObject) {
        guard let owner = core.owner, owns(owner, sender) else { return }
        run(.input(owner, .toolResult(Reply(raw))), sender)
    }

    @objc(commit:)
    public func commit(_ sender: AnyObject) {
        guard client === sender, let owner = core.owner else { return }
        run(.input(owner, .submit), sender)
    }

    @objc(mode:client:)
    public func setMode(_ raw: TitiqInputMode, client sender: AnyObject) {
        // Refused here or not, the host shows this mode now.
        core.modes.hostShows(InputMode(raw))
        guard let owner = core.owner, owns(owner, sender) else { return }
        run(.input(owner, .mode(InputMode(raw))), sender)
    }

    @objc(candidate:client:)
    public func select(_ row: TitiqCandidateAction, client sender: AnyObject) {
        guard let target = core.candidateTarget, target.list.rawValue == row.list,
              owns(target.token.owner, sender) else { return }
        let (token, list) = (target.token, target.list)
        let action = CandidateAction(list: list, kind: CandidateAction.Kind(row.kind),
                                     category: CandidateCategory(row.category), id: row.identifier, value: row.value)
        run(.addressed(token, .candidate(action)), sender)
    }

    private func run(_ event: Event.Kind, _ sender: AnyObject) { executor.run(event, sender) }
}

// The product's world for the executor: IMK's field, MozcLink, the renderer,
// AppKit's timer and the tools.
extension InputDriver: ExecutorHost {
    var secureInput: () -> Bool { HostAdapter.secureInput }
    var reconversionLength: UInt32 { link.reconversionLength }
    func suppressSuggestion() -> Bool { TitiqSuppressSuggestion() }
    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode,
                   current: () -> Bool) -> SettingsReading {
        link.configure(client: client, capabilities: capabilities, mode: mode, current: current)
    }
    func allow(_ patience: Patience) { link.allow(patience) }
    func converterTime() -> UInt64 { MozcLink.converterTime() }
    func readSettings(capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? {
        link.readSettings(capabilities: capabilities, mode: mode)
    }
    func connect() -> Bool { link.connect() }
    var mayAnswerLater: Bool { link.mayAnswerLater }
    func heldEditShown() { link.heldEditShown() }
    func letters(_ key: TitiqMappedKey?, _ literal: String?) -> String? { link.letters(key, literal) }
    func remap(_ key: TitiqMappedKey) -> TitiqMappedKey { link.remap(key) }
    func setLayout(client: AnyObject) { link.setLayout(client: client) }
    func prepareConverter() -> Bool { link.prepare() }
    func convert(_ request: Request, key: TitiqMappedKey?) -> Reply? { link.send(request, event: key) }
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
    func holds(_ client: AnyObject) -> Bool { Self.ownership.holds(self, client) }
    // Every run goes on to its end: only the tests' host stops one (#316).
    func observe(_ kind: Event.Kind, _ step: Step) -> Bool { true }
    #if TITIQ_SECURE_PROBE
    // The field that ran still holds the driver, and no activation comes in
    // while the probe asks it.
    func didRun(_ initial: Event.Kind, _ client: AnyObject) {
        let serial = switching
        SecureProbe.observe(initial, client) { [unowned self] in switching == serial && claims(client) }
    }
    #endif
}

extension InputDriver: OwnershipHolder {
    func didLoseClaim() { link.renderer.releaseClaim() }

    func didLeave(_ field: AnyObject) { link.deactivate(client: field) }
}

extension KeyKind {
    // Native actions when the converter has no mapping. Only the empty
    // special keys also protect a held prefix outside split refusal (#226).
    struct Physical {
        let kind: KeyKind
        let emptyRisk: MarkRisk
    }

    @MainActor
    static func physical(_ event: NSEvent) -> Physical? {
        guard event.type == .keyDown, event.modifierFlags.isDisjoint(with: [.command, .control]) else { return nil }
        let kind: KeyKind
        switch Int(event.keyCode) {
        case kVK_Space: kind = .space
        case kVK_Return, kVK_ANSI_KeypadEnter: kind = .return
        case kVK_Delete, kVK_ForwardDelete: kind = .delete
        case kVK_Tab: kind = .tab
        case kVK_Escape: kind = .escape
        default:
            guard isPrintable(event) else { return nil }
            return Physical(kind: .character, emptyRisk: .none)
        }
        return Physical(kind: kind, emptyRisk: event.characters?.isEmpty == false ? .none : kind.markRisk)
    }

    @MainActor
    private static func isPrintable(_ event: NSEvent) -> Bool {
        if let text = event.characters, !text.isEmpty {
            return text.unicodeScalars.contains { !CharacterSet.controlCharacters.contains($0)
                && !(0xF700...0xF8FF).contains($0.value) }
        }
        // Carbon's contiguous ANSI/ISO typing block, except Return and Tab.
        return switch Int(event.keyCode) {
        case kVK_ANSI_A...kVK_ANSI_Grave, kVK_JIS_Yen, kVK_JIS_Underscore, kVK_JIS_KeypadComma,
             kVK_ANSI_Keypad0...kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
             kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus,
             kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadEquals: true
        default: false
        }
    }
}
