// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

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
            return summary + " commit=\(reply.result?.text.utf16.count ?? 0) preedit=\(reply.preedit?.text.utf16.count ?? 0)"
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
            return "write id=\(plan.ordinal.rawValue) action=\(label(plan.action)) part=\(part) proof=\(plan.verification) held=\(plan.held)"
        case .perform(let effect): return label(effect)
        }
    }
}
