// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The product's Executor on a ProofClient, for tests of what crosses the SDK
// boundary. Core, the clock and the settings are the rig's; the converter
// answers only a key, with the replies of the run, and a reset. An effect no
// such test expects stops the run before it happens.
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
        init(_ replies: [Reply]) { self.replies = replies }
    }

    let rig: CoreRig
    let client: ProofClient
    // In the order their calls returned: a nested write before its outer one.
    private(set) var writes: [Write] = []
    private lazy var executor = Executor(host: self, core: rig.core)
    private var runs: [Run] = []

    init(_ rig: CoreRig, _ client: ProofClient) {
        self.rig = rig
        self.client = client
    }

    // A key the field keeps for itself leaves its replies unused.
    func run(_ event: Event.Kind, _ replies: Reply...) throws -> Disposition? {
        let run = Run(replies)
        runs.append(run)
        defer { runs.removeLast() }
        executor.client = client
        // The executor does not own its host.
        let answer = withExtendedLifetime(self) { executor.run(event, client) }
        if let error = run.error { throw error }
        return answer
    }

    func key(_ text: String) throws -> Disposition? {
        try run(.key(rig.owner, .character), scriptedReply(text))
    }

    var secureInput: () -> Bool { rig.secureInput }
    var reconversionLength: UInt32 { rig.reconversionLength }

    func suppressSuggestion() -> Bool {
        client.windowReads += 1
        return true
    }

    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? {
        rig.preparedSettings
    }

    func prepareConverter() -> Bool { true }

    func convert(_ request: Request, key: FakeSession.Input?) -> Reply? {
        guard let run = runs.last else { return nil }
        let reply: Reply
        switch request.kind {
        case .resetContext:
            rig.log.append(.reset)
            reply = scriptedReply()
        case .key where !run.replies.isEmpty:
            rig.log.append(.key)
            reply = run.replies.removeFirst()
        default:
            run.error = CoreRig.Failure.unexpectedCommand
            return nil
        }
        _ = rig.accept(reply, for: request)
        if case .key = request.kind, let hook = rig.duringSend {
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
        guard let run = runs.last, run.error == nil else { return false }
        if case .completed(_, .wrote(_, let outcome)) = kind, let target = run.target {
            run.target = nil
            writes.append(Write(target: target, outcome: outcome))
        }
        run.steps += 1
        if run.steps > 32 { run.error = CoreRig.Failure.unterminated }
        switch step {
        case .perform(.refreshSettings(_, let caps)): #expect(caps == rig.core.capabilities)
        case .perform(.write(let plan)): run.target = plan.target
        case .perform(.check(_, .commit)), .perform(.readSelection), .perform(.schedule), .perform(.external),
             .openEmptyWordRegister:
            run.error = CoreRig.Failure.unexpectedCommand
        case .perform, .finish, .idle: break
        }
        return run.error == nil
    }

    // Never asked: observe stops the steps that lead here.
    func open(_ url: String, from client: AnyObject, current: () -> Bool) { Issue.record("opened a page") }
    func launch(_ tool: Reply.Tool, selection: String?) { Issue.record("launched a tool") }
    func openEmptyWordRegister() { Issue.record("launched a tool") }
    func startTimer(after seconds: Double, _ fire: @escaping () -> Void) { Issue.record("started a timer") }
    func stopTimer() { Issue.record("stopped a timer") }

    #if TITIQ_SWIFT_TRACE
    func didRun(_ initial: Event.Kind, _ client: AnyObject) {}
    #endif
}
