// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// What the converter of a CoreRig answers: a reply set here, the session's
// own for typed input, or the next reply of the call.
struct ConverterScript {
    // For the next request that changes the mode.
    var nextModeReply: Reply?
    // A rejected edit can prevent SEND_KEY entirely. Do not require a reply
    // or skip applying a delegated key just because we prepared one.
    var replyIfKeySent: Reply?
    // A timer may drop a stale correction before asking the converter.
    var replyIfCorrectionSent: Reply?
    var resetSucceeds = true
    var probeSucceeds = true

    mutating func reply(to kind: Request.Kind, input: FakeSession.Input?, session: FakeSession,
                        pending: inout [Reply]) throws -> Reply {
        if let fixed = fixedReply(to: kind, session) { return fixed }
        if let input, let typed = session.response(to: kind, input: input) { return typed }
        guard !pending.isEmpty else { throw CoreRig.Failure.missingReply }
        return pending.removeFirst()
    }

    private mutating func fixedReply(to kind: Request.Kind, _ session: FakeSession) -> Reply? {
        switch kind {
        case .testKey: return scriptedReply(consumed: false, sent: probeSucceeds)
        case .resetContext: return session.resetReply(succeeds: resetSucceeds)
        case .turnOff: return takeModeReply() ?? scriptedReply(mode: .direct)
        case .mode(let mode), .turnOn(let mode):
            return takeModeReply() ?? scriptedReply(session.reading.isEmpty ? nil : session.reading, mode: mode)
        case .correct:
            defer { replyIfCorrectionSent = nil }
            return replyIfCorrectionSent
        case .key:
            defer { replyIfKeySent = nil }
            return replyIfKeySent
        default: return nil
        }
    }

    private mutating func takeModeReply() -> Reply? {
        defer { nextModeReply = nil }
        return nextModeReply
    }
}
