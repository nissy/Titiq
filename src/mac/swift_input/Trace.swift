// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqBridge

// Fixed diagnostic vocabulary for the isolated #221 run. The sink also
// rejects any line outside this vocabulary. Never serialize input or replies.
enum Trace {
    enum Activation: String {
        case coreAccepted = "core-accepted"
        case coreNotAccepted = "core-not-accepted"
        case fieldFailed = "field-failed"
        case settingsFailed = "settings-failed"
        case bindFailed = "bind-failed"
        case prepared
        case prepareFailed = "prepare-failed"
    }

    enum Input: String {
        case driverRejected = "driver-rejected"
        case inactive, preparing, unprepared, character, unmapped, other
        case handled, returned
    }

    static func input(_ point: Input) {
        TitiqTrace("t221-v2 input \(point.rawValue)")
    }

    static func routing(_ input: Event.Kind, block: Input?) {
        if case .key(_, let kind) = input {
            if let block { Trace.input(block) }
            switch kind {
            case .character, .shiftCharacter: Trace.input(.character)
            case .unmapped: Trace.input(.unmapped)
            case .kana: break
            default: Trace.input(.other)
            }
        }
    }

    static func consumption(_ reply: Reply) {
        let flag = reply.consumed.map { $0 ? "yes" : "no" } ?? "missing"
        TitiqTrace("t221-v2 consumed \(flag)")
    }

    enum ConverterResult: String {
        case notDispatched = "not-dispatched"
        case noReply = "no-reply"
        // A Swift Reply exists. Its sent flag is not a transport receipt.
        case sent, failed
    }

    static func activation(_ point: Activation) {
        TitiqTrace("t221-v2 activation \(point.rawValue)")
    }

    static func kana(before: Bool, mode: InputMode) {
        TitiqTrace("t221-v2 kana \(before ? "before" : "after") \(mode.rawValue)")
    }

    static func converter(_ kind: Request.Kind, result: ConverterResult) {
        let name: String
        switch kind {
        case .testKey: name = "testKey"
        case .key: name = "key"
        case .submit: name = "submit"
        case .resetContext: name = "resetContext"
        case .toggleKana: name = "toggleKana"
        case .commitRaw: name = "commitRaw"
        case .getStatus: name = "getStatus"
        case .turnOff: name = "turnOff"
        case .turnOn: name = "turnOn"
        case .mode: name = "mode"
        case .correct: name = "correct"
        case .callback: name = "callback"
        case .candidate: name = "candidate"
        case .reconvert: name = "reconvert"
        case .prepareUndo: name = "prepareUndo"
        case .undo: name = "undo"
        }
        TitiqTrace("t221-v2 converter \(name) \(result.rawValue)")
    }

    static func mark(_ observation: Observation) {
        let label: String
        switch observation {
        case .normal(let reported, _):
            switch reported {
            case .value(let range): label = range.length == 0 ? "absent" : "present"
            case .absent: label = "absent"
            case .unavailable, .forbidden: label = "unknown"
            }
        case .changed: label = "unknown"
        case .protected: return
        }
        TitiqTrace("t221-v2 mark \(label)")
    }
}
