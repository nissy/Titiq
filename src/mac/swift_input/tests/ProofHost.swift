// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The product's Executor on a ProofClient, for tests of what crosses the SDK
// boundary. Core, the clock, the settings and the log are the rig's, and of
// its hooks only duringSend runs here. The converter answers a key and its
// probe, with the replies of the run, and a reset. Any other effect stops the
// run before it happens, and the run throws.
@MainActor
final class ProofHost: ExecutorHost {
    struct Write: Equatable {
        let target: WriteTarget
        let outcome: WriteOutcome
    }

    // One call of `run`; a call made inside it has its own.
    private final class Run {
        var replies: [Reply]
        var steps = 0
        var error: Error?
        var target: WriteTarget?
        var cancelled = false
        init(_ replies: [Reply]) { self.replies = replies }
    }

    let rig: CoreRig
    let client: ProofClient
    // In the order their calls returned: a nested write before its outer one.
    private(set) var writes: [Write] = []
    private lazy var executor = Executor(host: self, core: rig.core)
    private var runs: [Run] = []
    // The converter cannot be told of a change of mode.
    var failsModes = false

    init(_ rig: CoreRig, _ client: ProofClient) {
        self.rig = rig
        self.client = client
    }

    // How a run went: whether a request was cancelled before it was sent, and
    // how many replies were left. A test that interrupts a run states both.
    struct Course: Equatable {
        var cancelled = false
        var unused = 0
    }

    func run(_ event: Event.Kind, _ replies: [Reply] = [], expecting course: Course = Course())
    throws -> Disposition? {
        let run = Run(replies)
        runs.append(run)
        defer { runs.removeLast() }
        executor.client = client
        // The executor does not own its host.
        let answer = withExtendedLifetime(self) { executor.deliver(event, client) }
        if let error = run.error { throw error }
        #expect(Course(cancelled: run.cancelled, unused: run.replies.count) == course)
        return answer
    }

    func key(_ text: String) throws -> Disposition? {
        try run(.key(rig.owner, .character), [scriptedReply(text)])
    }

    var secureInput: () -> Bool { rig.secureInput }
    var reconversionLength: UInt32 { rig.reconversionLength }

    func suppressSuggestion() -> Bool {
        client.windowReads += 1
        return true
    }

    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode,
                   current: () -> Bool) -> SettingsReading {
        current() ? rig.preparedSettings.map(SettingsReading.read) ?? .unread : .refused
    }

    func allow(_ patience: Patience) {}
    func converterTime() -> UInt64 { 0 }
    func readSettings(capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? { rig.preparedSettings }
    func setLayout(client: AnyObject) {}
    func connect() -> Bool { true }
    var mayAnswerLater: Bool { false }
    func heldEditShown() {}
    func letters(_ key: FakeSession.Input?, _ literal: String?) -> String? { literal }
    func remap(_ key: FakeSession.Input) -> FakeSession.Input { key }
    func prepareConverter() -> Bool { true }

    func convert(_ request: Request, key: FakeSession.Input?) -> Reply? {
        guard let run = runs.last else {
            Issue.record("a request outside a call")
            return nil
        }
        let reply: Reply
        if case .resetContext = request.kind {
            rig.log.append(.reset)
            reply = scriptedReply()
        } else if case .mode = request.kind {
            rig.log.append(CoreRig.Action(request.kind))
            reply = failsModes ? scriptedReply(mode: nil, consumed: nil, sent: false, error: .failure)
                : scriptedReply()
        } else {
            if case .testKey = request.kind { rig.log.append(.testKey) } else { rig.log.append(.key) }
            reply = run.replies.removeFirst()
        }
        _ = rig.accept(reply, for: request)
        if let hook = rig.duringSend {
            rig.duringSend = nil
            do { try hook(rig) } catch { run.error = error }
        }
        return reply
    }

    // The rig keeps what it was shown; the log keeps only the requests.
    func present(_ presentation: Presentation, client: AnyObject) -> Bool {
        let logged = rig.log.count
        defer { rig.log.removeSubrange(logged...) }
        return rig.present(presentation, client: client)
    }

    func now() -> UInt64 { rig.now() }
    func holds(_ client: AnyObject) -> Bool { client === self.client }

    func observe(_ kind: Event.Kind, _ step: Step) -> Bool {
        guard let run = runs.last else {
            Issue.record("a run outside a call")
            return false
        }
        guard run.error == nil else { return false }
        if case .completed(_, .wrote(_, let outcome)) = kind, let target = run.target {
            run.target = nil
            writes.append(Write(target: target, outcome: outcome))
        }
        if case .completed(_, .server(_, .cancelledBeforeCall)) = kind { run.cancelled = true }
        run.steps += 1
        if run.steps > 32 { run.error = CoreRig.Failure.unterminated }
        if case .perform(let effect) = step {
            if !expects(effect, in: run) { run.error = CoreRig.Failure.unexpectedCommand }
        } else if case .openEmptyWordRegister = step {
            run.error = CoreRig.Failure.unexpectedCommand
        }
        return run.error == nil
    }

    private func expects(_ effect: Effect, in run: Run) -> Bool {
        switch effect {
        case .prepare, .recover, .observe, .present, .check(_, .mark): return true
        case .refreshSettings(_, let caps):
            #expect(caps == rig.core.capabilities)
            return true
        case .write(let plan):
            run.target = plan.target
            return true
        case .send(let request):
            switch request.kind {
            case .resetContext, .mode: return true
            case .key, .testKey: return !run.replies.isEmpty
            default: return false
            }
        case .check, .readSelection, .schedule, .external: return false
        }
    }

    // Never asked: observe stops the steps that lead here.
    func open(_ url: String, from client: AnyObject, current: () -> Bool) { Issue.record("opened a page") }
    func launch(_ tool: Reply.Tool, selection: String?) { Issue.record("launched a tool") }
    func openEmptyWordRegister() { Issue.record("launched a tool") }
    func startTimer(after seconds: Double, _ fire: @escaping () -> Void) { Issue.record("started a timer") }
    func stopTimer() { Issue.record("stopped a timer") }

    #if TITIQ_SECURE_PROBE
    func didRun(_ initial: Event.Kind, _ client: AnyObject) {}
    #endif
}
