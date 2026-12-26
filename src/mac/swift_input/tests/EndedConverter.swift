// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// What the client answers for a converter that ended, for the CoreRig that is
// given one (#478). It keeps to the table that client_wait_test asks the
// client itself (converter_ended.tsv); how long the client waits, and when it
// starts one, are tested there.
@MainActor
final class EndedConverter {
    enum Power {
        case running
        case ended          // Runs once an event waited for it or asked.
        case refused        // Cannot be started.
    }
    private(set) var power = Power.running
    // The session was lost with the converter that had it.
    private var lost = false
    // An event asked for the start and went on. It runs at the next event.
    private var starting = false
    // Whether an edit is itself again after it was replayed.
    var replays = true
    // Whether a request gets no answer in time, and is acted on later.
    var late: ((Request.Kind) -> Bool)?
    // Set where time matters: when it answers again, and what passes time.
    var delay: ConverterDelay?
    // An assigned key turns the input method on and off.
    var toggles = false

    private(set) var allowed: [Patience] = []
    private(set) var starts = 0
    private(set) var waits = 0
    private(set) var reads = 0
    // What reached the converter.
    private(set) var received: [Request.Kind] = []

    func stop(_ power: Power = .ended) {
        self.power = power
        lost = true
        starting = false
    }

    func recover() {
        power = .running
        starting = false
    }

    func clearLog() {
        allowed.removeAll()
        received.removeAll()
        (starts, waits, reads) = (0, 0, 0)
    }

    // Each event finds the converter's own clock a little later.
    private(set) var spent: UInt64 = 0
    func time() -> UInt64 {
        spent += 1
        return spent
    }

    func allow(_ patience: Patience) {
        if starting, patience.deadline != allowed.last?.deadline { recover() }
        allowed.append(patience)
    }

    // Only a converter with a delay is one that letters are held for.
    var mayAnswerLater: Bool { delay?.mayAnswerLater == true }
    var heldEdits = 0
    func connect() -> Bool { delay?.isMissing == true ? reaches() : true }

    func readsSettings() -> Bool {
        reads += 1
        return reaches()
    }

    private func reaches() -> Bool {
        if delay != nil {
            guard let patience = allowed.last else { return true }
            let left = patience.deadline > spent ? patience.deadline - spent : 0
            guard let took = delay?.reach(patience.answer, within: left) else { return delay?.isBack == true }
            spent += took
            return delay?.isBack == true
        }
        guard power != .running else { return true }
        guard let answer = allowed.last?.answer, answer != .leave, !starting else { return false }
        starts += 1
        guard power == .ended else { return false }
        if answer == .wait {
            waits += 1
            recover()
        } else {
            starting = true
        }
        return power == .running
    }

    // Nil: the converter answers this itself.
    func failure(of request: Request, _ key: KeyKind?, _ session: inout FakeSession,
                 _ input: FakeSession.Input? = nil) -> Reply? {
        if delay != nil { return delayed(request, input, &session) }
        if case .resetContext = request.kind {
            return power == .running && !lost ? nil : session.resetReply(succeeds: true)
        }
        let patience = allowed.last
        let kept = scriptedReply(mode: nil, consumed: nil, sent: false, error: .failure)
        let given = session.reading.isEmpty ? kept
            : scriptedReply(mode: nil, consumed: nil, sent: false, error: .restoreFailed)
        guard reaches() else { return patience?.answer == .leave ? kept : given }
        if lost {
            guard patience?.newSession == true else { return kept }
            lost = false
            if session.reading.isEmpty { session.begin(.hiragana) } else if !replays { return given }
        }
        received.append(request.kind)
        if late?(request.kind) == true {
            if case .mode(let mode) = request.kind { session.begin(mode) }
            return patience?.answer == .leave ? kept : given
        }
        return answer(request, key, &session)
    }

    // As above, with the time it takes. A session is lost with the process
    // that had it, and the client does not use one again that did not answer.
    private func delayed(_ request: Request, _ input: FakeSession.Input?, _ session: inout FakeSession) -> Reply? {
        if case .resetContext = request.kind {
            if delay?.isBack == true { return nil }
            lost = true
            return session.resetReply(succeeds: true)
        }
        let kept = scriptedReply(mode: nil, consumed: nil, sent: false, error: .failure)
        let given = session.reading.isEmpty ? kept
            : scriptedReply(mode: nil, consumed: nil, sent: false, error: .restoreFailed)
        guard reaches() else {
            lost = true
            return allowed.last?.answer == .leave ? kept : given
        }
        if lost {
            lost = false
            if session.reading.isEmpty { session.begin(.hiragana) }
        }
        received.append(request.kind)
        guard case .key = request.kind, case .text(let text)? = input else { return nil }
        delay?.answered()
        return delay?.converts == true ? scriptedReply(Romaji.kana(session.reading + text)) : nil
    }

    private func answer(_ request: Request, _ key: KeyKind?, _ session: inout FakeSession) -> Reply? {
        guard case .key = request.kind else { return nil }
        // A character brings its own mode along.
        if key == .character { session.begin(request.context.settings.mode) }
        guard key == .directCommand, toggles else { return nil }
        return scriptedReply(mode: session.mode == .direct ? .hiragana : .direct)
    }
}
