// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput
import TitiqReplyFixture

// The tests' host of the product's Executor (#316), on a FakeDocument;
// ProofHost runs it on the SDK's selectors. Only the world outside Core and
// the executor is modelled: each FakeDocument is reached through its own
// client and the product's HostAdapter, the rest is scripted here.
@MainActor
final class CoreRig {
    enum Failure: Error {
        case unterminated, noKeyAnswer, extraKeyAnswer, missingReply, unusedReply
        case invalidRequest, unauthorizedWrite, unexpectedCommand, noTimer
    }

    let core: Core
    private(set) lazy var executor = Executor(host: self, core: core)
    // Protection is the fake field's, read anew on each call as the system's
    // is in the product: the rig drives the same checks (#268).
    var protectionProbe: (() -> Bool)?
    var secureInput: () -> Bool { { [unowned self] in protectionProbe?() ?? document.secure } }
    var host: HostAdapter { HostAdapter(capabilities: core.capabilities, secureInput: secureInput) }
    private(set) var session: FakeSession

    // A step-by-step test may delay delivery of the returned event.
    func accept(_ response: Reply, for request: Request, protection: Protection? = nil) -> Event.Kind {
        session.apply(response, to: request)
        return .completed(request.token, .server(request.id, .replied(response, protection: protection)))
    }

    var fields: [FakeDocument]
    private var clients: [ObjectIdentifier: TitiqFaultClient] = [:]
    var activation: UInt64 = 1
    // The field the executor writes to. A test that switches fields without
    // telling Core sets it directly.
    var document: FakeDocument {
        didSet { executor.client = client(document) }
    }
    var owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
    // Uptime: each step and each reading of the clock takes one tick.
    var clock: UInt64 = 0
    // What the application takes for each question.
    var slowness: UInt64 = 0
    // After time passed inside a call.
    var onTime: (() -> Void)?
    var log: [Action] = []
    struct Launch: Equatable { let tool: Reply.Tool; let selection: String? }
    // Tools the executor launched, with their initial text.
    var launches: [Launch] = []
    // How often a key was over in a field whose keyboard layout may be set.
    var layouts = 0
    var display = ShownDisplay()
    var requests: [Request] { session.requests }
    // The plans whose write entered the field.
    var writes: [WritePlan] = []
    // The rig as a holder of Ownership (OwnershipTests.swift, #353).
    let holding = Holding()
    private(set) var timer = RigTimer()
    typealias Hook = (CoreRig) throws -> Void
    var preparedSettings: InputSettings?
    // Inside the converter's configuration, while the field is prepared.
    var duringPrepare: Hook?
    // After the last query of the observation.
    var duringObservation: Hook?
    // After the second query of the selection, or when the read ends early.
    var duringSelectionRead: Hook?
    var beforeHostCall: Hook?  // As Core compares, recovers or opens something.
    // As Core sends a request: before its context is read.
    var beforeSend: Hook?
    // In the converter, after the reply reached the session.
    var duringSend: Hook?
    // As Core writes: before HostAdapter.apply looks at the field.
    var beforeWrite: Hook?
    // In the field's edit call, before and after the text changes.
    var duringWrite: Hook?
    var afterWrite: Hook?
    // The next write leaves the text as it was.
    var nextWriteApplies = true
    // The next write raises in the edit call after the field took it.
    var nextWriteUnconfirmed = false
    // When it answers true, a mark query raises, as a host's can (#312).
    var markQueryRaises: (() -> Bool)?
    // What a key shows while it is held, as in Kana input.
    var shows: ((String) -> String)?
    // The correction length the converter asks for with a reconversion.
    var reconversionLength: UInt32 = 0
    private(set) var outcomes: [WriteOutcome] = []
    // What the adapter answered for each selection read.
    private(set) var selectionAnswers: [Observed<SelectedText>] = []
    var converter = ConverterScript()
    // Set for a test in which the converter ends.
    var ended: EndedConverter?

    private var runs: [RigRun] = []

    init(_ document: FakeDocument = FakeDocument(), mode: InputMode = .hiragana,
         live: Bool = false, probe: Bool = false) throws {
        self.document = document
        fields = [document]
        session = FakeSession(live: live, mode: mode)
        let settings = InputSettings(mode: mode, liveConversion: live,
                                     correctionContext: probe, yenAsBackslash: false)
        preparedSettings = settings
        core = Core(settings: settings)
        executor.client = client(document)
        try notify(.activate(owner, live: liveFields))
        clearLog()
    }

    // The application lets go of the current field's client, as when its
    // window closes without a deactivation. The executor holds it weakly.
    func releaseClient() {
        clients[ObjectIdentifier(document)] = nil
    }

    // The one client of a field, kept across A → B → A.
    func client(_ target: FakeDocument) -> AnyObject {
        let id = ObjectIdentifier(target)
        if let known = clients[id] { return known }
        let inner = DocumentClient(target)
        inner.script = { [unowned self] in entered() }
        inner.report = { [unowned self] in report($0) }
        inner.queried = { [unowned self] in queried($0) }
        let outer = TitiqFaultClient(target: inner)
        outer.marksRaise = { [unowned self] in markQueryRaises?() ?? false }
        outer.writesRaise = { [unowned self] in
            guard let run = runs.last, run.raises else { return false }
            run.raises = false
            return true
        }
        clients[id] = outer
        return outer
    }

    func clearLog() {
        log.removeAll()
        session.clearLog()
        writes.removeAll()
        display.clearModes()
        outcomes.removeAll()
    }

    // Runs the event in the product's executor on the current field.
    func drive(_ event: Event.Kind, reply: Reply?, then second: Reply?, third: Reply? = nil,
               input: FakeSession.Input? = nil, literal: String? = nil, time: UInt64? = nil) throws -> Disposition? {
        try scripted([reply, second, third]) {
            executor.deliver(event, client(document), key: input, literal: literal, time: time)
        }
    }

    // Each explicit call has its own script, even during synchronous reentry.
    func scripted<T>(_ replies: [Reply?], _ body: () throws -> T) throws -> T {
        let run = RigRun(replies.compactMap { $0 })
        runs.append(run)
        defer { runs.removeLast() }
        let answer = try body()
        try settle(run)
        guard run.pending.isEmpty else { throw Failure.unusedReply }
        return answer
    }

    // Fires the timer the executor holds, as AppKit would: the product's
    // closure decides whether the correction still runs. A test that hands
    // an old notice to Core uses notify instead.
    func fireTimer(_ reply: Reply? = nil, then second: Reply? = nil) throws {
        guard let fire = timer.fire else { throw Failure.noTimer }
        stopTimer()
        try scripted([reply, second], fire)
    }

    // Before each step and when the call ends: the first error of the call
    // stops it; an event armed for a query that never came is a test error,
    // and runs here, after Core took the result.
    private func settle(_ run: RigRun) throws {
        if let error = run.error { throw error }
        if let hook = run.takeUnanswered() { try event(hook, in: run) }
        if let error = run.error { throw error }
    }

    private func once(_ place: ReferenceWritableKeyPath<CoreRig, Hook?>, in run: RigRun) throws {
        guard let hook = self[keyPath: place] else { return }
        self[keyPath: place] = nil
        try event(hook, in: run)
    }

    private func event(_ hook: Hook, in run: RigRun? = nil) throws {
        (run ?? runs.last)?.interrupted = true
        try hook(self)
    }

    private func observe(_ kind: Event.Kind, _ step: Step, in run: RigRun) throws {
        run.steps += 1
        guard run.steps <= 64 else { throw Failure.unterminated }
        try settle(run)
        if let schedule = run.schedule { timer.check(schedule) }
        run.schedule = nil
        check(kind, in: run)
        switch step {
        case .perform(let effect): try perform(effect, in: run)
        case .finish(let disposition): log.append(.finish(disposition))
        case .idle: break
        case .openEmptyWordRegister: log.append(.external)
        }
    }

    private func check(_ kind: Event.Kind, in run: RigRun) {
        switch kind {
        case .completed(_, .wrote(_, let outcome)):
            outcomes.append(outcome)
            // The executor writes once exactly when the outcome says so.
            #expect(run.entries == (outcome.attempted ? 1 : 0))
        case .completed(_, .host(.readSelection(_, let value))): selectionAnswers.append(value)
        case .completed(_, .server(_, .cancelledBeforeCall)):
            // Core rejected its own request: only an event can explain it.
            if !run.interrupted { Issue.record("a request was cancelled unasked") }
        default: break
        }
    }

    private func perform(_ effect: Effect, in run: RigRun) throws {
        switch effect {
        case .observe:
            log.append(.observe)
            armObservation(in: run)
        case .readSelection:
            log.append(.readSelection)
            document.countSelectionRead()
            try armSelectionRead(in: run)
        case .refreshSettings(_, let caps):
            log.append(.refreshSettings)
            #expect(caps == core.capabilities)
        case .send:
            try once(\.beforeSend, in: run)
        case .write(let plan): try script(plan, in: run)
        case .present: break
        case .schedule(_, let schedule):
            log.append(Action(schedule))
            timer.schedule(schedule)
            run.schedule = schedule
        case .external, .check, .recover, .prepare:
            log.append(Action(unscripted: effect))
            try once(\.beforeHostCall, in: run)
        }
    }
}

// The events a test places inside the calls of one run.
extension CoreRig {
    private func armObservation(in run: RigRun) {
        guard let hook = duringObservation else { return }
        duringObservation = nil
        let last = core.checkingDelegation ? .selection : document.lastObservationQuery(core.capabilities)
        run.arm(last, count: 1, hook)
    }

    private func armSelectionRead(in run: RigRun) throws {
        guard let hook = duringSelectionRead else { return }
        duringSelectionRead = nil
        guard let last = document.lastSelectionQuery(core.capabilities) else { return try event(hook, in: run) }
        run.arm(last.0, count: last.1, hook)
    }

    // Takes this write's script before any event: a nested write gets its
    // own and must never consume this one.
    private func script(_ plan: WritePlan, in run: RigRun) throws {
        guard core.isCurrent(plan.token), plan.token.owner == owner else { throw Failure.unauthorizedWrite }
        let (during, after) = (duringWrite, afterWrite)
        run.write = plan
        run.entries = 0
        // The script never holds the run: the write that enters takes the
        // current one (event), and a write refused before that leaves none.
        run.script = DocumentClient.Script(during: during.map { hook in { [unowned self] in try event(hook) } },
                                           applies: nextWriteApplies,
                                           after: after.map { hook in { [unowned self] in try event(hook) } })
        run.raises = nextWriteUnconfirmed
        duringWrite = nil
        afterWrite = nil
        nextWriteApplies = true
        nextWriteUnconfirmed = false
        try once(\.beforeWrite, in: run)
    }

    // A write entered the field's edit call: the executor issued its permit.
    private func entered() -> DocumentClient.Script {
        guard let run = runs.last, let plan = run.write else { return DocumentClient.Script() }
        let script = run.script
        run.script = DocumentClient.Script()
        run.entries += 1
        log.append(.permit)
        writes.append(plan)
        let entry: () throws -> Void = { [unowned self] in
            switch plan.action {
            case .mark: log.append(.mark)
            case .commit: log.append(.commit)
            }
            try script.during?()
        }
        return DocumentClient.Script(during: entry, applies: script.applies, after: script.after)
    }

    private func report(_ error: Error) {
        guard let run = runs.last else {
            Issue.record(error)
            return
        }
        if run.error == nil { run.error = error }
    }

    private func queried(_ query: DocumentClient.Query) {
        clock += slowness
        onTime?()
        if query == .length, core.checkingDelegation {
            Issue.record("Unexpected document length query before delegating the initial key")
        }
        guard let run = runs.last, let hook = run.answered(query) else { return }
        do { try event(hook, in: run) } catch { report(error) }
    }
}

extension CoreRig: ExecutorHost {
    func suppressSuggestion() -> Bool { false }
    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode,
                   current: () -> Bool) -> SettingsReading {
        if let run = runs.last {
            do { try once(\.duringPrepare, in: run) } catch { report(error) }
        }
        guard current() else { return .refused }
        guard let preparedSettings, ended?.readsSettings() ?? true else { return .unread }
        session.live = preparedSettings.liveConversion
        return .read(preparedSettings)
    }

    func convert(_ request: Request, key: FakeSession.Input?) -> Reply? {
        guard let run = runs.last else {
            Issue.record("a request outside a call")
            return nil
        }
        let response: Reply
        do {
            log.append(Action(request.kind))
            if case .reconvert(let original) = request.kind { checkReconverted(original) }
            response = try ended?.failure(of: request, core.currentTrigger?.key, &session, key)
                ?? converter.reply(to: request.kind, input: key, session: session, pending: &run.pending)
        } catch {
            report(error)
            return nil
        }
        session.apply(response, to: request)
        do { try once(\.duringSend, in: run) } catch { report(error) }
        return response
    }

    // The converter is sent what is selected in the field.
    private func checkReconverted(_ original: SelectedText) {
        #expect(original.range.location == document.selection.lowerBound)
        #expect(original.range.length == document.selection.count)
        let selected = Array(document.text.utf16)[document.selection]
        #expect(selected.elementsEqual(original.text.utf16))
    }

    // Held until the test fires it (fireTimer).
    func startTimer(after seconds: Double, _ fire: @escaping () -> Void) {
        timer.start(fire)
    }

    func stopTimer() {
        timer.stop()
        holding.nest(\.duringStop, self)
    }

    // Each step of a call, the timer's included. The first error stops the
    // run; drive and fireTimer throw it when the run returns.
    func observe(_ kind: Event.Kind, _ step: Step) -> Bool {
        if case .focus(_, .deactivate) = kind { holding.nest(\.duringDeactivate, self) }
        guard let run = runs.last else {
            Issue.record("a run outside a call")
            return false
        }
        do {
            try observe(kind, step, in: run)
            return true
        } catch {
            report(error)
            return false
        }
    }

    #if TITIQ_SECURE_PROBE
    func didRun(_ initial: Event.Kind, _ client: AnyObject) {}
    #endif

    func holds(_ client: AnyObject) -> Bool { client === self.client(document) }
}
