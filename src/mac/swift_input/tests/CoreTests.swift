// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput
import TitiqReplyFixture

// Script only the external Client's replies. Neither these replies nor the
// IME-side insertions below are observations of Session or learning.
func scriptedReply(_ mark: String? = nil, commit: String? = nil,
                   mode: InputMode? = .hiragana, comeback: InputMode? = nil, consumed: Bool? = true,
                   sent: Bool = true, error: Reply.Error? = .success,
                   candidates: CandidatePage? = nil, callback: Reply.Callback? = nil,
                   undoID: UInt64? = nil, deletion: Reply.Deletion? = nil,
                   cursorOffset: Int32? = nil, preeditCursor: UInt32? = nil, live: Bool? = nil,
                   precedingLength: UInt32? = nil, replayKeyAfterCommit: Bool? = nil) -> Reply {
    let result = commit.map {
        Reply.Commit(type: 1, text: $0, key: nil, cursorOffset: cursorOffset, undoID: undoID)
    }
    let preedit = mark.map { text in
        let count = UInt32(text.unicodeScalars.count)
        let segment = Reply.Segment(annotation: 1, value: text, scalarCount: count,
                                    key: nil, pendingRoman: nil, correctedReading: nil,
                                    readingCorrectionType: nil)
        return Reply.Preedit(cursor: preeditCursor ?? count, highlightedPosition: nil, toggleable: nil,
                             segments: [segment])
    }
    return Reply(sent: sent, sessionID: 1, error: error, consumed: consumed, privateInput: nil,
                 mode: mode, status: mode.map {
                     .init(activated: $0 != .direct, mode: $0, comebackMode: comeback, undoAvailable: nil)
                 },
                 result: result, preedit: preedit, deletion: deletion, candidates: candidates,
                 callback: callback, live: .init(conversion: live, pending: nil, reading: nil,
                                                 correctionPending: callback != nil,
                                                 precedingTextRequestLength: precedingLength),
                 replayKeyAfterCommit: replayKeyAfterCommit)
}

// The tests' host of the product's Executor (#316). Core and the executor are
// the product's; only the world outside them is modelled: each FakeDocument
// is reached through its own client and the product's HostAdapter, and the
// converter, the renderer, the clock and the tools are scripted here.
@MainActor
final class CoreRig {
    typealias Key = FakeSession.Input
    enum Failure: Error {
        case unterminated, noKeyAnswer, extraKeyAnswer, missingReply, unusedReply
        case invalidRequest, unauthorizedWrite, unexpectedCommand, noTimer
    }

    enum Action: Equatable {
        case observe, readSelection, check, prepare, refreshSettings, testKey, key, submit, reset
        case callback(Reply.CallbackAction?), external, toggle, mode(InputMode), reconvert, candidate, correct
        case prepareUndo(UInt64), undo(UInt64), commitRaw
        case permit, mark, commit, show, hide, displayMode, reserve, cancel
        case finish(Disposition), delegate
    }

    let core: Core
    private(set) lazy var executor = Executor(host: self, core: core)
    // Protection is the fake field's, read anew on each call as the system's
    // is in the product: the rig drives the same checks (#268).
    var secureInput: () -> Bool { { [unowned self] in document.secure } }
    var host: HostAdapter { HostAdapter(capabilities: core.capabilities, secureInput: secureInput) }
    private(set) var session: FakeSession

    // A step-by-step test may delay delivery of the returned event.
    func accept(_ response: Reply, for request: Request, protection: Protection? = nil) -> Event.Kind {
        session.apply(response, to: request)
        return .replied(request.token, request.id, response, protection: protection)
    }

    private var fields: [FakeDocument]
    private var clients: [ObjectIdentifier: TitiqFaultClient] = [:]
    private var activation: UInt64 = 1
    // The field the executor writes to. A test that switches fields without
    // telling Core sets it directly.
    var document: FakeDocument {
        didSet { executor.client = client(document) }
    }
    var owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
    // Uptime: each step and each reading of the clock takes one tick.
    var clock: UInt64 = 0
    var log: [Action] = []
    struct Launch: Equatable { let tool: Reply.Tool; let selection: String? }
    // Tools the executor launched, with their initial text.
    var launches: [Launch] = []
    // The edit each display or hide named (#259).
    var presentedEdits: [EditID?] = []
    var presentedHeld: [Int] = []
    var requests: [Request] { session.requests }
    // The plans whose write entered the field.
    var writes: [WritePlan] = []
    var page: (Token, ListID, CandidatePage)?
    private(set) var modeSelections: [InputMode] = []
    // The correction the held timer will deliver, if one is held. Set only
    // with the timer (startTimer, stopTimer, fireTimer).
    var reservation: (Token, ReservationID, UInt64)?
    typealias Hook = (CoreRig) throws -> Void
    var preparedSettings: InputSettings?
    // Inside the converter's configuration, while the field is prepared.
    var duringPrepare: Hook?
    // After the last query of the observation.
    var duringObservation: Hook?
    // After the second query of the selection, or when the read ends early.
    var duringSelectionRead: Hook?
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
    // When it answers true, a mark query raises, as a host whose query
    // fails (#312).
    var markQueryRaises: (() -> Bool)?
    // The correction length the converter asks for with a reconversion.
    var reconversionLength: UInt32 = 0
    private(set) var outcomes: [WriteOutcome] = []
    // What the adapter answered for each selection read.
    private(set) var selectionAnswers: [Observed<SelectedText>] = []
    var nextModeReply: Reply?
    // A rejected edit can prevent SEND_KEY entirely. Do not require a reply
    // or skip applying a delegated key just because we prepared one.
    var replyIfKeySent: Reply?
    var resetSucceeds = true
    var probeSucceeds = true

    // One explicit call: its script of replies, its count of steps and the
    // first error of an event inside it. A nested call has its own.
    // An event for the nth answer of one kind of query in this call.
    private struct Armed {
        let query: DocumentClient.Query
        var count: Int
        let hook: Hook
    }

    private final class Run {
        var pending: [Reply]
        var steps = 0
        var error: Error?
        var write: WritePlan?
        var script = DocumentClient.Script()
        var raises = false
        // How often the current write entered the field's edit call.
        var entries = 0
        var armed: Armed?
        // Whether a test's event ran inside this call.
        var interrupted = false
        // The schedule the executor just ran, to compare with the timer.
        var schedule: CorrectionSchedule?
        init(_ pending: [Reply]) { self.pending = pending }
    }

    // What the timer the executor started does when it fires.
    private var timer: (() -> Void)?
    // The schedule the executor is about to start a timer for.
    private var scheduled: (Token, CorrectionSchedule)?
    private var runs: [Run] = []
    // The token of the presentation the executor is about to make.
    private var presenting: Token?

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
        try notify(.activate(owner))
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
        modeSelections.removeAll()
        outcomes.removeAll()
    }

    func deactivate() throws {
        executor.leave()
        page = nil
        try notify(.deactivate(owner))
    }

    // Preserve the identity of each field across A → B → A. A repeated
    // activation can be ignored by Core while the field is being prepared.
    func activate(_ target: FakeDocument, deactivateFirst: Bool = true) throws {
        if deactivateFirst && document !== target && core.active { try deactivate() }
        if !fields.contains(where: { $0 === target }) { fields.append(target) }
        let index = try #require(fields.firstIndex { $0 === target })
        activation += 1
        document = target
        owner = Owner(controller: owner.controller, field: FieldID(UInt64(index + 1)),
                      activation: ActivationID(activation))
        try notify(.activate(owner))
        if let current = core.owner { owner = current }
    }

    func notify(_ event: Event.Kind, reply: Reply? = nil, then second: Reply? = nil) throws {
        guard try drive(event, reply: reply, then: second) == nil else { throw Failure.extraKeyAnswer }
    }

    @discardableResult
    func key(_ key: KeyKind, _ reply: Reply? = nil, then second: Reply? = nil,
             third: Reply? = nil, character: String = "a") throws -> Disposition {
        try dispatch(key, character: character, reply: reply, then: second, third: third)
    }

    @discardableResult
    func press(_ input: FakeSession.Input, character: String = "a") throws -> Disposition {
        let key: KeyKind
        switch input {
        case .text: key = .character
        case .enter: key = .return
        case .escape: key = .escape
        case .delete: key = .delete
        case .modifier: key = .other
        case .kana: key = .kana
        }
        return try dispatch(key, character: character, input: input)
    }

    private func dispatch(_ key: KeyKind, character: String, reply: Reply? = nil,
                          then second: Reply? = nil, third: Reply? = nil,
                          input: FakeSession.Input? = nil) throws -> Disposition {
        let event: Event.Kind
        if case .modifier? = input { event = .modifier(owner, key) } else { event = .key(owner, key) }
        let target = document
        guard let answer = try drive(event, reply: reply, then: second, third: third, input: input)
        else { throw Failure.noKeyAnswer }
        if answer == .passThrough {
            log.append(.delegate)
            if case .modifier? = input { return answer }
            try target.delegated(key, character: character)
        }
        return answer
    }

    func undoLastCommit() throws {
        guard try drive(.reedit(owner), reply: nil, then: nil, input: .kana) == nil else {
            throw Failure.extraKeyAnswer
        }
    }

    // Core alone, for a test that delivers each result itself.
    func step(_ kind: Event.Kind) -> Step {
        clock += 1
        return core.reduce(Event(uptimeNanoseconds: clock, kind: kind))
    }

    // Runs the event in the product's executor on the current field.
    func drive(_ event: Event.Kind, reply: Reply?, then second: Reply?, third: Reply? = nil,
               input: FakeSession.Input? = nil) throws -> Disposition? {
        // Each explicit call has its own script, even during synchronous reentry.
        let run = Run([reply, second, third].compactMap { $0 })
        runs.append(run)
        defer { runs.removeLast() }
        let answer = executor.run(event, client(document), key: input)
        try settle(run)
        guard run.pending.isEmpty else { throw Failure.unusedReply }
        return answer
    }

    // Fires the timer the executor holds, as AppKit would: the product's
    // closure decides whether the correction still runs. A test that hands
    // an old notice to Core uses notify instead.
    func fireTimer(_ reply: Reply? = nil, then second: Reply? = nil) throws {
        guard let fire = timer else { throw Failure.noTimer }
        stopTimer()
        let run = Run([reply, second].compactMap { $0 })
        runs.append(run)
        defer { runs.removeLast() }
        fire()
        try settle(run)
        guard run.pending.isEmpty else { throw Failure.unusedReply }
    }

    // Before each step and when the call ends: the first error of the call
    // stops it; an event armed for a query that never came is a test error,
    // and runs here, after Core took the result.
    private func settle(_ run: Run) throws {
        if let error = run.error { throw error }
        if let armed = run.armed {
            run.armed = nil
            Issue.record("the \(armed.query) query for an event never came")
            try event(armed.hook, in: run)
        }
        if let error = run.error { throw error }
    }

    private func event(_ hook: Hook, in run: Run? = nil) throws {
        (run ?? runs.last)?.interrupted = true
        try hook(self)
    }

    private func observe(_ kind: Event.Kind, _ step: Step, in run: Run) throws {
        run.steps += 1
        guard run.steps <= 64 else { throw Failure.unterminated }
        try settle(run)
        checkTimer(after: run)
        switch kind {
        case .wrote(_, _, let outcome):
            outcomes.append(outcome)
            // The executor writes once exactly when the outcome says so.
            #expect(run.entries == (outcome.attempted ? 1 : 0))
        case .readSelection(_, _, let value): selectionAnswers.append(value)
        case .cancelledBeforeCall:
            // Core rejected its own request: only an event can explain it.
            if !run.interrupted { Issue.record("a request was cancelled unasked") }
        default: break
        }
        switch step {
        case .perform(let effect): try perform(effect, in: run)
        case .finish(let disposition): log.append(.finish(disposition))
        case .idle: break
        case .openEmptyWordRegister: log.append(.external)
        }
    }

    private func perform(_ effect: Effect, in run: Run) throws {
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
            if let hook = beforeSend {
                beforeSend = nil
                try event(hook, in: run)
            }
        case .write(let plan): try script(plan, in: run)
        case .present(let token, _): presenting = token
        case .schedule(let token, let schedule): record(schedule, token, in: run)
        case .external, .check, .recover, .prepare: log.append(Self.action(effect))
        }
    }

    private static func action(_ effect: Effect) -> Action {
        switch effect {
        case .check, .recover: .check
        case .prepare: .prepare
        default: .external
        }
    }

    // A cancelled reservation leaves no timer; a new one holds the timer.
    private func checkTimer(after run: Run) {
        guard let schedule = run.schedule else { return }
        run.schedule = nil
        switch schedule {
        case .cancel: #expect(timer == nil, "a cancelled timer is still held")
        case .reserve(let id, _, _): #expect(timer != nil && reservation?.1 == id, "the timer is not the reserved one")
        }
    }

    // The timer itself is the executor's (startTimer, stopTimer).
    private func record(_ schedule: CorrectionSchedule, _ token: Token, in run: Run) {
        if case .reserve = schedule { log.append(.reserve) } else { log.append(.cancel) }
        scheduled = (token, schedule)
        run.schedule = schedule
    }
}

// The events a test places inside the calls of one run.
extension CoreRig {
    private func armObservation(in run: Run) {
        guard let hook = duringObservation else { return }
        duringObservation = nil
        // The adapter's last query: the mark under protection or without a
        // selection, else the length after the caret.
        let last: DocumentClient.Query =
            document.secure || !core.capabilities.contains(.selectedRange) ? .mark : .length
        run.armed = Armed(query: last, count: 1, hook: hook)
    }

    private func armSelectionRead(in run: Run) throws {
        guard let hook = duringSelectionRead else { return }
        duringSelectionRead = nil
        guard let last = lastSelectionQuery() else { return try event(hook, in: run) }
        run.armed = Armed(query: last.0, count: last.1, hook: hook)
    }

    // Takes this write's script before any event: a nested write gets its
    // own and must never consume this one.
    private func script(_ plan: WritePlan, in run: Run) throws {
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
        if let hook = beforeWrite {
            beforeWrite = nil
            try event(hook, in: run)
        }
    }

    // The adapter's last query of a selection read in this field: none when
    // it may not ask, the selection when there is nothing to read, the text
    // when it cannot be read, and else the selection once more.
    private func lastSelectionQuery() -> (DocumentClient.Query, Int)? {
        guard core.capabilities.contains(.selectedRange) else { return nil }
        let reported = document.reportedSelection
            ?? DocumentRange(location: document.selection.lowerBound, length: document.selection.count)
                .map(ObservedRange.value) ?? .unavailable
        guard case .value(let span) = reported, span.length > 0 else { return (.selection, 1) }
        return document.answers(span) ? (.selection, 2) : (.read, 1)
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
        guard let run = runs.last, let armed = run.armed, armed.query == query else { return }
        guard armed.count == 1 else {
            run.armed?.count -= 1
            return
        }
        run.armed = nil
        do { try event(armed.hook, in: run) } catch { report(error) }
    }

}

extension CoreRig: ExecutorHost {

    func suppressSuggestion() -> Bool { false }

    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? {
        if let hook = duringPrepare {
            duringPrepare = nil
            do {
                if let run = runs.last { try event(hook, in: run) } else { try hook(self) }
            } catch { report(error) }
        }
        guard let preparedSettings else { return nil }
        session.live = preparedSettings.liveConversion
        return preparedSettings
    }

    func prepareConverter() -> Bool { true }

    func convert(_ request: Request, key: FakeSession.Input?) -> Reply? {
        guard let run = runs.last else {
            Issue.record("a request outside a call")
            return nil
        }
        let response: Reply
        do {
            response = try send(request.kind, pending: &run.pending, input: key)
        } catch {
            report(error)
            return nil
        }
        session.apply(response, to: request)
        if let hook = duringSend {
            duringSend = nil
            do { try event(hook, in: run) } catch { report(error) }
        }
        return response
    }

    func present(_ presentation: Presentation, client: AnyObject) -> Bool {
        switch presentation {
        case .showCandidates(let id, let output, _, let edit, let held):
            presentedEdits.append(edit)
            presentedHeld.append(held)
            page = presenting.flatMap { token in output.candidates.map { (token, id, $0) } }
            log.append(.show)
        case .hideCandidates(let id, let edit):
            presentedEdits.append(edit)
            log.append(.hide)
            // RendererBridge.hide rejects a different live list.
            if let visible = page, visible.1 != id { return false }
            page = nil
        case .mode(let mode):
            log.append(.displayMode)
            if let mode { modeSelections.append(mode) }
        }
        return true
    }

    func open(_ url: String, from client: AnyObject, current: () -> Bool) {}

    func launch(_ tool: Reply.Tool, selection: String?) {
        launches.append(Launch(tool: tool, selection: selection))
    }

    func openEmptyWordRegister() {
        if let tool = ExternalAction.emptyWordRegister {
            launches.append(Launch(tool: tool.tool, selection: tool.selection))
        }
    }

    func now() -> UInt64 {
        clock += 1
        return clock
    }

    // Held until the test fires it (fireTimer).
    func startTimer(after seconds: Double, _ fire: @escaping () -> Void) {
        timer = fire
        if case let (token, .reserve(id, _, due))? = scheduled { reservation = (token, id, due) }
        scheduled = nil
    }

    func stopTimer() {
        timer = nil
        reservation = nil
    }

    // Each step of a call, the timer's included. The first error stops the
    // run; drive and fireTimer throw it when the run returns.
    func observe(_ kind: Event.Kind, _ step: Step) -> Bool {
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

    #if TITIQ_SWIFT_TRACE
    func didRun(_ initial: Event.Kind, _ client: AnyObject) {}
    #endif

    func holds(_ client: AnyObject) -> Bool { client === self.client(document) }

}

extension CoreRig {
    private func send(_ kind: Request.Kind, pending: inout [Reply], input: FakeSession.Input?) throws -> Reply {
        switch kind {
        case .testKey:
            log.append(.testKey)
            return scriptedReply(consumed: false, sent: probeSucceeds)
        case .resetContext:
            log.append(.reset)
            return session.resetReply(succeeds: resetSucceeds)
        case .turnOff:
            log.append(.mode(.direct))
            defer { nextModeReply = nil }
            return nextModeReply ?? scriptedReply(mode: .direct)
        case .mode(let mode), .turnOn(let mode):
            log.append(.mode(mode))
            defer { nextModeReply = nil }
            return nextModeReply ?? scriptedReply(session.reading.isEmpty ? nil : session.reading, mode: mode)
        case .key:
            log.append(.key)
            if let replyIfKeySent {
                self.replyIfKeySent = nil
                return replyIfKeySent
            }
        case .submit: log.append(.submit)
        case .reconvert(let original):
            #expect(original.range.location == document.selection.lowerBound)
            #expect(original.range.length == document.selection.count)
            let selected = Array(document.text.utf16)[document.selection]
            #expect(selected.elementsEqual(original.text.utf16))
            log.append(.reconvert)
        case .correct: log.append(.correct)
        case .callback(let command): log.append(.callback(command.action))
        case .candidate: log.append(.candidate)
        case .prepareUndo(let id): log.append(.prepareUndo(id))
        case .undo(let id): log.append(.undo(id))
        case .toggleKana: log.append(.toggle)
        case .commitRaw: log.append(.commitRaw)
        }
        if let input, let output = session.response(to: kind, input: input) { return output }
        guard !pending.isEmpty else { throw Failure.missingReply }
        return pending.removeFirst()
    }
}

@MainActor
struct CoreTests {
    @Test(arguments: [false, true])
    func applicationShortcutLeavesTheCurrentMarkAlone(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("あ"))
        rig.clearLog()
        try rig.key(.unmapped)
        #expect(rig.log == [.finish(.passThrough), .delegate])
        #expect(rig.document.markedText == "あ")
        try rig.key(.character, scriptedReply("あい"))
        #expect(rig.document.text == "前あい後")
    }

    @Test(arguments: [false, true])
    func failedProbeDoesNotDelegateTheKey(live: Bool) throws {
        let rig = try CoreRig(live: live, probe: true)
        rig.probeSucceeds = false
        try rig.key(.character, scriptedReply("あ"))
        try rig.key(.return, scriptedReply(commit: "あ"))
        #expect(rig.log.filter { $0 == .testKey || $0 == .key } == [.testKey, .key, .key])
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(!rig.log.contains(.delegate))
        #expect(rig.document.text == "前あ後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 2..<2)
    }

    @Test func failedSendAndNewKeyHaveSeparateDestinations() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply(consumed: nil, sent: false, error: nil))
        #expect(rig.document.text == "前a後")
        #expect(rig.log.suffix(2).elementsEqual([.finish(.passThrough), .delegate]))
        #expect(rig.writes.isEmpty)
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.requests.count == 2)
        #expect(rig.document.text == "前aあ後")
        #expect(rig.document.mark == 2..<3)
    }

    @Test(arguments: [false, true])
    func failedRestoreEndsOnlyTheOriginalReturn(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        let first = try rig.key(.return, scriptedReply(consumed: nil, sent: false, error: .restoreFailed))
        #expect(first == .consumed)
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        let second = try rig.key(.return, scriptedReply(consumed: false))
        #expect(second == .passThrough)
        #expect(rig.document.text == "前日本\n後")
        #expect(rig.log.filter { $0 == .delegate }.count == 1)
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.document.text == "前日本\nい後")
        #expect(rig.document.mark == 4..<5)
    }

    @Test func rejectedProofOfChangedMarkStopsTheOldRequest() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        try rig.notify(.click(rig.owner))
        try rig.document.replace("東京", cursor: 2..<2)
        rig.document.readable = false
        rig.clearLog()
        try rig.key(.return)
        #expect(rig.log.contains(.check))
        #expect(!rig.log.contains(.key))
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前東京後")
        // The application finishes the changed mark before returning control.
        rig.document.mark = nil
        rig.document.readable = true
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.document.text == "前東京あ後")
        #expect(rig.document.mark == 3..<4)
    }

    @Test func uncertainCommitIsNotReplayedByTheNextKey() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.nextWriteUnconfirmed = true
        try rig.key(.return, scriptedReply(commit: "日本"))
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
    }

    // Model calibration only. These conditions can make an application
    // duplicate text despite a plausible report to the input method.
    @Test func documentDoesNotConflateTheReportWithTheActualTarget() throws {
        let doc = FakeDocument("前日本後", selection: 3..<3)
        doc.ignoresReplacement = true
        try doc.replace("日本", at: 1..<3, cursor: 2..<2)
        #expect(doc.text == "前日本日本後")
        #expect(doc.mark == 3..<5)
        let report = doc.observation
        doc.reportedMark = .value(try #require(DocumentRange(location: 3, length: 2)))
        doc.mark = nil
        #expect(doc.observation == report)
        try doc.replace("い")
        #expect(doc.text == "前日本日本い後")
    }

    // SecureEventInputSuppressesAllSurroundingContext, with Tab as well.
    @Test(arguments: [false, true])
    func protectedKeysOmitTheProbeAndSelection(live: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live, probe: true)
        try rig.key(.character, scriptedReply("あ", live: live))
        try rig.key(.tab, scriptedReply("あ", live: live))
        try rig.key(.return, scriptedReply(commit: "あ", live: live))
        #expect(rig.requests.map(\.context.text) == [.protected, .protected, .protected])
        #expect(doc.selectionReads == 0)
        #expect(doc.textReads == 0)
        #expect(doc.text == "前あ後")
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.testKey))
    }

    // ReconvertDoesNotReadTextUnderSecureInput
    @Test(arguments: [false, true])
    func protectedExplicitSelectionOnlyReadsItsOwnRange(live: Bool) throws {
        let doc = FakeDocument("前nihon後", selection: 1..<6)
        doc.secure = true
        let rig = try CoreRig(doc, live: live, probe: true)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("nihon", live: live))
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(doc.selectionReads == 1)
        // The core reads the selection; the call compares it once more
        // (reconversionContext), the check before the write and the write of
        // the mark (EditProof.canReplace) again: each read is of the selected
        // range only (#268).
        let own = try #require(DocumentRange(location: 1, length: 5))
        #expect(doc.protectedReadSpans == Array(repeating: own, count: 4))
        #expect(doc.mark == 1..<6)
        #expect(doc.text == "前nihon後")
    }

    // splitCommitBlocksReentrantServerRequestsDuringFirstWrite
    @Test func nestedKeyDuringSplitHasItsOwnSingleAnswer() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.afterWrite = { driver in
            let inner = try driver.key(.character, character: "i")
            #expect(inner == .passThrough)
        }
        let outer = try rig.key(.character, scriptedReply("あ", commit: "日本"))
        #expect(outer == .consumed)
        let actions = rig.log.filter { ![.observe, .check, .show, .hide].contains($0) }
        #expect(actions == [.key, .permit, .commit, .reset,
                            .finish(.passThrough), .delegate, .finish(.consumed)])
        #expect(rig.document.text == "前日本i後")
        #expect(rig.document.mark == nil)
    }

    @Test func replacedPageRejectsTheOldClickEvenIfTheRowsMatch() throws {
        let rig = try CoreRig()
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        let shown = scriptedReply("日本", candidates: page)
        try rig.key(.character, shown)
        let first = try #require(rig.page)
        try rig.key(.space, shown)
        let current = try #require(rig.page)
        #expect(first.1 != current.1)
        func choice(_ id: ListID) -> CandidateAction {
            CandidateAction(list: id, kind: .select, category: .conversion, id: 1, value: "二本")
        }
        rig.clearLog()
        try rig.notify(.candidate(first.0, choice(first.1)))
        #expect(rig.log.isEmpty)
        try rig.notify(.candidate(current.0, choice(current.1)), reply: scriptedReply("二本"))
        #expect(rig.log.filter { $0 == .candidate }.count == 1)
        #expect(rig.document.text == "前二本後")
    }

    @Test func replacedCorrectionCannotFireTwiceOnTheSameReading() throws {
        let rig = try CoreRig(live: true)
        func waiting(_ generation: UInt32) -> Reply {
            scriptedReply("にほん", callback: .init(action: .correction, generation: generation,
                                               reading: "にほん", delayMilliseconds: 10))
        }
        try rig.key(.character, waiting(10))
        let first = try #require(rig.reservation)
        try rig.key(.character, waiting(11))
        let current = try #require(rig.reservation)
        #expect(first.1 != current.1)
        rig.clock = current.2
        rig.clearLog()
        try rig.notify(.correctionDue(first.0, first.1))
        #expect(rig.log.isEmpty)
        try rig.fireTimer(scriptedReply("日本"))
        try rig.notify(.correctionDue(current.0, current.1))
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(!rig.log.contains(.commit))
        #expect(rig.document.markedText == "日本")
    }
}

// #317 e: a driver whose field went away without a deactivation keeps its
// Core, but its due correction finds no client and runs nothing (#346 covers
// the handover between drivers).
extension CoreTests {
    @Test(arguments: [false, true])
    func dueCorrectionRunsNothingOnceTheFieldIsGone(released: Bool) throws {
        let rig = try CoreRig(live: true)
        try rig.key(.character, scriptedReply("にほん", callback: .init(
            action: .correction, generation: 10, reading: "にほん", delayMilliseconds: 10)))
        let due = try #require(rig.reservation)
        rig.clock = due.2
        rig.clearLog()
        if released { rig.releaseClient() }
        try rig.fireTimer(released ? nil : scriptedReply("日本"))
        #expect(rig.log.contains(.correct) == !released, "\(rig.log)")
        #expect(rig.writes.isEmpty == released)
        #expect(rig.document.markedText == (released ? "にほん" : "日本"))
    }
}

// The rig stops a run at its first error: the executor runs nothing after
// it, the timer's run included (#316).
extension CoreTests {
    private struct Stop: Error {}

    @Test func anErrorStopsTheRun() throws {
        let rig = try CoreRig(live: true)
        let text = rig.document.text
        rig.beforeSend = { _ in throw Stop() }
        #expect(throws: Stop.self) { try rig.key(.character, scriptedReply("あ")) }
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == text)
    }

    @Test func anErrorStopsTheTimersRun() throws {
        let rig = try CoreRig(live: true)
        try rig.key(.character, scriptedReply("にほん", callback: .init(action: .correction, generation: 10,
                                                                   reading: "にほん", delayMilliseconds: 10)))
        let reservation = try #require(rig.reservation)
        rig.clock = reservation.2
        let writes = rig.writes.count
        let marked = rig.document.markedText
        rig.beforeSend = { _ in throw Stop() }
        #expect(throws: Stop.self) { try rig.fireTimer(scriptedReply("日本")) }
        #expect(rig.writes.count == writes)
        #expect(rig.document.markedText == marked)
    }
}

extension CoreTests {
    @Test(arguments: [false, true], [false, true])
    func sameFieldActivationDuringFirstMark(live: Bool, beforeMutation: Bool) throws {
        let rig = try CoreRig(live: live)
        let activate: CoreRig.Hook = { driver in
            #expect(driver.document.markedText == (beforeMutation ? nil : "あ"))
            try driver.activate(driver.document)
        }
        if beforeMutation { rig.duringWrite = activate } else { rig.afterWrite = activate }
        try rig.press(.text("あ"))
        try #require(rig.document.markedText == "あ")
        #expect(rig.session.reading == "あ")
        try rig.press(.text("い"))
        #expect(rig.document.text == "前あい後", "events=\(rig.log)")
        try rig.press(.enter)
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == nil)
    }
}

extension CoreTests {
    @Test(arguments: [false, true])
    func modifierBetweenKanaTapsKeepsThePairAndUndoTarget(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("日本"))
        try rig.press(.enter)
        try rig.key(.kana)
        try rig.press(.modifier)
        try rig.press(.kana)
        #expect(rig.log.filter { $0 == .readSelection }.count == 1)
        #expect(rig.session.undos == 1)
        #expect(rig.document.mark == 1..<3)
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func clickRevokesAnOtherwiseAvailableUndo(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("日本"))
        try rig.press(.enter)
        try #require(rig.session.lastCommit?.undoID != nil)
        rig.clearLog()
        try rig.notify(.click(rig.owner))
        try rig.undoLastCommit()
        #expect(rig.requests.isEmpty)
        #expect(rig.session.undos == 0)
        #expect(rig.document.mark == nil)
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func hostEndingAMarkInvalidatesBothPageAndClick(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        try rig.key(.character, scriptedReply("日本", candidates: page, live: live))
        let old = try #require(rig.page)
        rig.document.mark = nil
        rig.document.selection = 3..<3
        rig.clearLog()
        let answer = try rig.press(.enter)
        #expect(answer == .passThrough)
        #expect(rig.session.reading.isEmpty)
        #expect(rig.page == nil)
        #expect(rig.log.filter { $0 == .hide }.count == 1)
        let choice = CandidateAction(list: old.1, kind: .select, category: .conversion, id: 1, value: "二本")
        try rig.notify(.candidate(old.0, choice))
        #expect(!rig.log.contains(.candidate))
        #expect(rig.document.text == "前日本\n後")
        #expect(rig.document.mark == nil)
    }
}

extension CoreTests {
    @Test(arguments: [false, true], [false, true])
    func resetReportsTheSessionModeAfterAModeRequest(live: Bool, succeeds: Bool) throws {
        let rig = try CoreRig(mode: .fullKatakana, live: live)
        if !succeeds { rig.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: false, error: .failure) }
        try rig.notify(.mode(rig.owner, .hiragana))
        let expected: InputMode = succeeds ? .hiragana : .fullKatakana
        #expect(rig.session.mode == expected)
        #expect(rig.session.resetReply(succeeds: true).mode == expected)
        try rig.activate(FakeDocument("別欄"))
        #expect(rig.session.mode == expected)
        #expect(rig.session.reading.isEmpty)
    }
}

@MainActor
struct ResilienceTests {
    @Test func oldResponseCannotWriteAfterChangingFields() throws {
        let first = FakeDocument()
        let second = FakeDocument("別欄")
        let rig = try CoreRig(first)
        let old = rig.owner
        rig.duringSend = { driver in
            driver.document = second
            driver.owner = Owner(controller: old.controller, field: FieldID(2), activation: ActivationID(2))
            try driver.notify(.activate(driver.owner))
        }
        let answer = try rig.key(.character, scriptedReply("あ"))
        #expect(answer == .consumed)
        #expect(rig.writes.isEmpty)
        #expect(first.text == "前後")
        #expect(second.text == "別欄")
        try rig.key(.character, scriptedReply("い"))
        #expect(second.text == "別い欄")
        #expect(first.text == "前後")
    }

    @Test func unrelatedOrRepeatedCompletionsCannotAdvanceAnOperation() throws {
        let rig = try CoreRig()
        rig.duringSend = { driver in
            let request = try #require(driver.requests.last)
            #expect(!driver.core.beginRequest(request))
            let token = request.token
            guard case .idle = driver.step(.replied(token, RequestID(0), scriptedReply("別"))),
                  case .idle = driver.step(.presented(token, succeeded: true)),
                  case .idle = driver.step(.observed(token, driver.document.observation))
            else { Issue.record("Foreign completion advanced the call"); return }
        }
        rig.afterWrite = { driver in
            let plan = try #require(driver.writes.last)
            if case .issued = driver.core.issuePermit(plan) {
                Issue.record("Issued a second permit for the same write")
            }
        }
        try rig.key(.character, scriptedReply("あ"))
        let request = try #require(rig.requests.first)
        let plan = try #require(rig.writes.first)
        guard case .idle = rig.step(.replied(request.token, request.id, scriptedReply("別"))),
              case .idle = rig.step(.wrote(plan.token, plan.ordinal, .confirmed))
        else { Issue.record("Repeated completion advanced the call"); return }
        #expect(rig.document.text == "前あ後")
        #expect(rig.writes.count == 1)
    }

    // The session has accepted Return. A synchronous activation runs before
    // Core sees the response, while the application still has the old mark.
    @Test(arguments: [false, true])
    func reactivatingBeforeDeliveryPreservesTheAcceptedCommit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("日本"))
        rig.clearLog()
        var observed = false
        rig.duringSend = { driver in
            try #require(driver.session.commits == 1)
            try #require(driver.session.reading.isEmpty)
            try #require(driver.document.markedText == "日本")
            observed = true
            try driver.activate(driver.document)
        }
        let answer = try rig.press(.enter)
        #expect(observed)
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .key || $0 == .commit } == [.key, .commit])
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
        try rig.press(.text("い"))
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
        try rig.press(.enter)
        #expect(rig.session.commits == 2)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }
}

extension CoreTests {
    enum OffReply: CaseIterable { case result, cancel, missing }

    @Test(arguments: [false, true], OffReply.allCases)
    func switchingToDirectResolvesTheMarkOnce(live: Bool, reply: OffReply) throws {
        let rig = try CoreRig(live: live)
        let mark = reply == .result ? "abcdef" : "日本"
        let page = samplePage(.conversion, [mark], focus: 0)
        try rig.key(.character, scriptedReply(mark, candidates: page, live: live))
        try #require(rig.document.markedText == mark)
        try #require(rig.page != nil)
        rig.clearLog()
        let expected: String
        switch reply {
        case .result: expected = "foo"
        case .cancel: expected = ""
        case .missing: expected = mark
        }
        rig.nextModeReply = scriptedReply(commit: reply == .result ? expected : nil, mode: nil,
                                          consumed: nil, sent: reply != .missing, error: nil)
        try rig.notify(.mode(rig.owner, .direct))
        try requireTurnOff(rig, followedByReset: reply == .missing)
        #expect(rig.writes.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == (reply == .cancel ? 0 : 1))
        #expect(rig.core.phase.mark == nil)
        #expect(rig.page == nil)
        #expect(rig.document.mark == nil)
        #expect(rig.document.text == "前" + expected + "後")
        let end = 1 + expected.utf16.count
        #expect(rig.document.selection == end..<end)
    }

    @Test(arguments: [false, true], [false, true])
    func onlyLeavingDirectTurnsOnBeforeChangingMode(live: Bool, emptyReply: Bool) throws {
        let rig = try CoreRig(mode: .direct, live: live)
        let empty = Reply(sent: true, sessionID: nil, error: nil, consumed: nil, privateInput: nil,
                          mode: nil, status: nil, result: nil, preedit: nil, deletion: nil,
                          candidates: nil, callback: nil,
                          live: .init(conversion: nil, pending: nil, reading: nil,
                                      correctionPending: nil, precedingTextRequestLength: nil),
                          replayKeyAfterCommit: nil)
        if emptyReply {
            rig.nextModeReply = empty
            rig.duringSend = { $0.nextModeReply = empty }
        }
        try rig.notify(.mode(rig.owner, .hiragana))
        try requireHiraganaFromDirect(rig)
        rig.clearLog()
        if emptyReply { rig.nextModeReply = empty }
        try rig.notify(.mode(rig.owner, .halfKatakana))
        #expect(rig.core.mode == .halfKatakana)
        try #require(rig.requests.count == 1)
        guard case .mode(.halfKatakana) = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        rig.clearLog()
        try rig.notify(.mode(rig.owner, .halfKatakana))
        #expect(rig.core.mode == .halfKatakana)
        #expect(rig.requests.isEmpty)
    }

    @Test(arguments: [false, true], ["test.field", "com.microsoft.Word"])
    func modeSelectionRespectsTheApplication(live: Bool, bundle: String) throws {
        let doc = FakeDocument()
        doc.capabilities = EditProof.capabilities(bundle: bundle, prefix: "test")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.eisu)
        try requireTurnOff(rig)
        #expect(rig.modeSelections == (bundle == "com.microsoft.Word" ? [] : [.direct]))
        rig.clearLog()
        try rig.key(.kana)
        try requireHiraganaFromDirect(rig)
        #expect(rig.modeSelections == (bundle == "com.microsoft.Word" ? [] : [.hiragana]))
    }

    @Test(arguments: [false, true], [false, true])
    func directEditingThenKanaKeepsEachKeyOnce(live: Bool, offSent: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: offSent, error: nil)
        try rig.key(.eisu)
        try requireTurnOff(rig)
        rig.clearLog()
        try rig.key(.character)
        #expect(rig.document.text == "前a後")
        try rig.key(.space)
        #expect(rig.document.text == "前a 後")
        try rig.key(.delete)
        #expect(rig.document.text == "前a後")
        #expect(rig.log.filter { $0 == .delegate }.count == 3)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        try rig.key(.kana)
        try requireHiraganaFromDirect(rig)
        try rig.press(.text("あ"))
        #expect(rig.requests.last?.context.settings.mode == .hiragana)
        #expect(rig.document.mark == 2..<3)
        #expect(rig.document.markedText == "あ")
        try rig.press(.enter)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.document.text == "前aあ後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
    }

    @Test(arguments: [false, true], [false, true])
    func halfASCIIWithoutComebackDelegatesAfterReturn(live: Bool, offSent: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("あ"))
        try rig.key(.eisu)
        #expect(rig.core.mode == .halfASCII)
        try rig.press(.text("a"))
        #expect(rig.requests.last?.context.settings.mode == .halfASCII)
        #expect(rig.document.markedText == "あa")
        #expect(!rig.log.contains(.commit))
        rig.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: offSent, error: nil)
        try rig.press(.enter)
        try #require(rig.requests.count == 5)
        guard case .key = rig.requests[0].kind,
              case .mode(.halfASCII) = rig.requests[1].kind,
              case .key = rig.requests[2].kind,
              case .key = rig.requests[3].kind,
              case .turnOff = rig.requests[4].kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(rig.log.filter { $0 == .commit || $0 == .mode(.direct) } == [.commit, .mode(.direct)])
        #expect(rig.core.mode == .direct)
        #expect(rig.document.text == "前あa後")
        #expect(rig.document.mark == nil)
        rig.clearLog()
        let answer = try rig.key(.character)
        #expect(answer == .passThrough)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前あaa後")
        #expect(rig.document.selection == 4..<4)
    }

    private func requireTurnOff(_ rig: CoreRig, followedByReset: Bool = false) throws {
        #expect(rig.core.mode == .direct)
        try #require(rig.requests.count == (followedByReset ? 2 : 1))
        guard case .turnOff = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        if followedByReset {
            guard case .resetContext = rig.requests[1].kind else { throw CoreRig.Failure.unexpectedCommand }
        }
    }

    private func requireHiraganaFromDirect(_ rig: CoreRig) throws {
        #expect(rig.core.mode == .hiragana)
        try #require(rig.requests.count == 2)
        guard case .turnOn(.hiragana) = rig.requests[0].kind,
              case .mode(.hiragana) = rig.requests[1].kind else { throw CoreRig.Failure.unexpectedCommand }
    }
}
