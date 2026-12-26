// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// Compiled only for the synthetic TextEdit run and for trace_words_unit_test.
// Only case names and structural metadata cross this boundary. Never
// stringify an event or reply.
enum Trace {
    private static func label<T>(_ value: T) -> String {
        Mirror(reflecting: value).children.first?.label ?? "unknown"
    }

    // Each event by the word trace_words.awk reads (#362).
    static func event(_ event: Event.Kind) -> String {
        switch event {
        case .focus(_, .activate): return "activate"
        case .focus(_, .deactivate): return "deactivate"
        case .input(_, let input): return name(input)
        case .addressed(_, .candidate): return "candidate"
        case .addressed(_, .correctionDue): return "correctionDue"
        case .completed(_, let outcome): return name(outcome)
        }
    }

    // A completion is named as its answer, as before the answers were
    // grouped by the call they answer (#362): trace_words.awk reads these.
    private static func name(_ outcome: Outcome) -> String {
        switch outcome {
        case .prepared: return "prepared"
        case .host(let answer): return name(answer)
        case .server(_, .cancelledBeforeCall): return "cancelledBeforeCall"
        case .server(let id, .replied(let reply, let protection, _)):
            let summary = "replied id=\(id.rawValue) sent=\(reply.sent) consumed=\(reply.consumed == true)"
            guard protection == .normal, reply.privateInput != true else { return summary }
            let commit = reply.result?.text.utf16.count ?? 0, preedit = reply.preedit?.text.utf16.count ?? 0
            return summary + " commit=\(commit) preedit=\(preedit)"
        case .wrote(let ordinal, let outcome): return "wrote id=\(ordinal.rawValue) outcome=\(name(outcome))"
        }
    }

    // Each answer by a word of its own, never by its value (#362).
    private static func name(_ answer: HostAnswer) -> String {
        switch answer {
        case .settingsRefreshed: return "settingsRefreshed"
        case .observed: return "observed"
        case .recovered: return "recovered"
        case .checked: return "checked"
        case .readSelection: return "readSelection"
        case .externalDone: return "externalDone"
        case .presented: return "presented"
        case .candidatesPresented: return "candidatesPresented"
        case .scheduled: return "scheduled"
        }
    }

    private static func name(_ outcome: WriteOutcome) -> String {
        switch outcome {
        case .undo: return "undo"
        case .insertedAtEnd: return "insertedAtEnd"
        case .unlocatedPrefix: return "unlocatedPrefix"
        case .notAttempted, .occupied: return outcome == .notAttempted ? "notAttempted" : "occupied"
        case .protectionChanged: return "protectionChanged"
        case .unproven: return "unproven"
        case .confirmed: return "confirmed"
        case .prefix(let origin): return "prefix(\(origin.rawValue))"
        case .targetChanged: return "targetChanged"
        case .unconfirmed: return "unconfirmed"
        }
    }

    static func step(_ step: Step) -> String {
        switch step {
        case .idle: return "idle"
        case .openEmptyWordRegister: return "openEmptyWordRegister"
        case .finish(let result): return "finish \(result)"
        case .perform(.send(let request)): return "send id=\(request.id.rawValue) kind=\(name(request.kind))"
        case .perform(.write(let plan)):
            let part = plan.splitPrefix ? "prefix" : (plan.splitMark ? "remainder" : "single")
            return "write id=\(plan.ordinal.rawValue) action=\(label(plan.action)) part=\(part) proof="
                + "\(plan.verification) held=\(plan.held)"
        case .perform(let effect): return label(effect)
        }
    }

    private static func name(_ kind: Request.Kind) -> String {
        switch kind {
        case .testKey: return "testKey"
        case .key: return "key"
        case .submit: return "submit"
        case .resetContext: return "resetContext"
        case .toggleKana: return "toggleKana"
        case .commitRaw: return "commitRaw"
        case .turnOff: return "turnOff"
        // A kind with a value is named by its case label, never by the value.
        case .turnOn, .mode, .correct, .callback, .candidate, .reconvert, .prepareUndo, .undo: return label(kind)
        }
    }

    private static func name(_ input: Input) -> String {
        switch input {
        case .key, .native: return "key"
        case .modifier: return "modifier"
        case .mode: return "mode"
        case .submit: return "submit"
        case .reedit: return "reedit"
        case .click: return "click"
        case .cursor: return "cursor"
        case .registerWord: return "registerWord"
        case .toolResult: return "toolResult"
        }
    }
}
