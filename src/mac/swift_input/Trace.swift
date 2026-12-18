// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Carbon
import TitiqBridge

// Compiled only for the synthetic TextEdit run. Only case names and
// structural metadata cross this boundary. Never stringify an event or reply.
enum Trace {
    private static func label<T>(_ value: T) -> String {
        Mirror(reflecting: value).children.first?.label ?? "unknown"
    }

    static func event(_ event: Event.Kind) -> String {
        switch event {
        case .replied(_, let id, let reply, let protection, _):
            let summary = "replied id=\(id.rawValue) sent=\(reply.sent) consumed=\(reply.consumed == true)"
            guard protection == .normal, reply.privateInput != true else { return summary }
            let commit = reply.result?.text.utf16.count ?? 0, preedit = reply.preedit?.text.utf16.count ?? 0
            return summary + " commit=\(commit) preedit=\(preedit)"
        case .wrote(_, let ordinal, let outcome):
            let result: String
            switch outcome {
            case .undo: result = "undo"
            case .insertedAtEnd: result = "insertedAtEnd"
            case .unlocatedPrefix: result = "unlocatedPrefix"
            case .notAttempted: result = "notAttempted"
            case .protectionChanged: result = "protectionChanged"
            case .unproven: result = "unproven"
            case .confirmed: result = "confirmed"
            case .prefix(let origin): result = "prefix(\(origin.rawValue))"
            case .targetChanged: result = "targetChanged"
            case .unconfirmed: result = "unconfirmed"
            }
            return "wrote id=\(ordinal.rawValue) outcome=\(result)"
        default: return label(event)
        }
    }

    static func step(_ step: Step) -> String {
        switch step {
        case .idle: return "idle"
        case .openEmptyWordRegister: return "openEmptyWordRegister"
        case .finish(let result): return "finish \(result)"
        case .perform(.send(let request)):
            let name: String
            switch request.kind {
            case .testKey: name = "testKey"
            case .key: name = "key"
            case .submit: name = "submit"
            case .resetContext: name = "resetContext"
            case .toggleKana: name = "toggleKana"
            case .commitRaw: name = "commitRaw"
            case .getStatus: name = "getStatus"
            case .turnOff: name = "turnOff"
            default: name = label(request.kind)
            }
            return "send id=\(request.id.rawValue) kind=\(name)"
        case .perform(.write(let plan)):
            let part = plan.splitPrefix ? "prefix" : (plan.splitMark ? "remainder" : "single")
            return "write id=\(plan.ordinal.rawValue) action=\(label(plan.action)) part=\(part) proof="
                + "\(plan.verification) held=\(plan.held)"
        case .perform(let effect): return label(effect)
        }
    }
}

// #285 measurement of what a field states about protection, for the
// disposable VM only. Kept: which fixed combinations of case names were seen,
// never how often, so nothing tells how many keys were typed while protected.
// Nothing about the text, the time, the process or the application is kept.
// The client is asked only on activation, on a mode request and when a key
// finds protection changed. A trace line is never written while any process
// holds secure input, so what was seen is written after it ends.
@MainActor
enum SecureProbe {
    private static var seen: Set<String> = []
    private static var lastSecure: Bool?
    // A query can let IMK in; an observation never nests.
    private static var observing = false

    private static func answer(_ value: Int32) -> String { value < 0 ? "unknown" : String(value) }

    // Called when an input has finished, after its last trace line: the
    // trace checker reads an IMK call and its event as adjacent lines.
    // IsSecureEventInputEnabled directly, as HostAdapter.secureInput writes
    // trace lines of its own.
    static func observe(_ kind: Event.Kind, _ client: AnyObject, current: () -> Bool) {
        guard !observing, current() else { return }
        observing = true
        defer { observing = false }
        let secure = IsSecureEventInputEnabled()
        let entry: String
        switch kind {
        case .activate: entry = "activate"
        // The mode macOS or the user requested, not proof of the selected source.
        case .mode(_, let mode): entry = "mode(\(mode.rawValue))"
        case .key where secure != lastSecure: entry = "key"
        default: return
        }
        // 'enis': enabled input sources; 'inis': input source override (TextServices.h).
        let enabled = answer(TitiqTraceSupportsProperty(client, 0x656E_6973))
        guard current() else { return }
        let override = answer(TitiqTraceSupportsProperty(client, 0x696E_6973))
        guard current() else { return }
        // Protection changing while the client answered proves neither state.
        guard IsSecureEventInputEnabled() == secure else {
            lastSecure = nil
            return
        }
        lastSecure = secure
        seen.insert("entry=\(entry) secure=\(secure ? 1 : 0) enis=\(enabled) inis=\(override)")
        guard !secure else { return }
        for observation in seen.sorted() { TitiqTrace("secure.probe \(observation)") }
        seen.removeAll()
    }
}
