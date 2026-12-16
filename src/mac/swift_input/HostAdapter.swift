// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge

// The Core issues the permit only after the final observation. A concrete
// noncopyable result keeps the permit out of closures and generic containers.
enum WriteAuthorization: ~Copyable {
    case issued(Permit)
    case rejected
}

extension DocumentRange {
    var native: NSRange { NSRange(location: location, length: length) }
}

@MainActor
enum HostAdapter {
    static var protection: Protection {
        TitiqSecureInput() ? .protected : .normal
    }

    static func capabilities(_ client: AnyObject, current: () -> Bool = { true }) -> FieldCapabilities {
        guard current(), let bundle = TitiqFieldBundle(client), current() else { return [] }
        var supported = EditProof.capabilities(bundle: bundle, prefix: TitiqBundlePrefix())
        if TitiqSupportsReplacement(client) { supported.insert(.explicitReplacement) }
        return current() ? supported : []
    }

    private static func queryMark(_ client: AnyObject) -> NSRange? {
        var value = NSRange()
        return TitiqReadMark(client, &value) ? value : nil
    }

    private static func markReport(_ raw: NSRange?) -> ObservedRange {
        guard let raw else { return .unavailable }
        return .reportedMark(location: raw.location, length: raw.length)
    }

    static func mark(in client: AnyObject) -> ObservedRange {
        markReport(queryMark(client))
    }

    private static func selected(_ client: AnyObject) -> ObservedRange {
        var value = NSRange()
        guard TitiqReadSelection(client, &value),
              let range = DocumentRange(location: value.location, length: value.length)
        else { return .unavailable }
        return .value(range)
    }

    static func observe(_ client: AnyObject, current: () -> Bool) -> Observation {
        let initial = protection
        func stable() -> Bool { current() && protection == initial }
        let raw = stable() ? queryMark(client) : nil
        let reported = markReport(raw)
        if initial == .protected || !stable() {
            return .protected(mark: stable() ? reported : .unavailable)
        }
        let allowed = capabilities(client, current: stable).contains(.selectedRange)
        let selection = allowed && stable() ? selected(client) : .forbidden
        guard stable() else { return .protected(mark: .unavailable) }
        return .normal(mark: reported, selection: selection)
    }

    static func documentLength(_ client: AnyObject, current: () -> Bool) -> Int? {
        guard current(), protection == .normal else { return nil }
        let length = TitiqDocumentLength(client)
        return current() && protection == .normal && length >= 0 && length != NSNotFound ? length : nil
    }

    // This is the sole explicit re-edit path. A cursor is not a failed read:
    // it allows the caller to consider Undo instead of reconversion.
    static func selection(_ client: AnyObject, protection initial: Protection,
                          current: () -> Bool) -> Observed<SelectedText> {
        func stable() -> Bool { current() && protection == initial }
        guard capabilities(client, current: stable).contains(.selectedRange),
              stable() else { return .forbidden }
        guard case .value(let range) = selected(client), stable() else { return .unavailable }
        guard range.length > 0 else { return .absent }
        guard let text = TitiqReadText(client, range.native, false), stable(),
              selected(client) == .value(range), stable(),
              let result = SelectedText(range: range, text: text) else { return .unavailable }
        return .value(result)
    }

    // A key that encountered protection during acquisition never gets its
    // preceding text back, even if protection ends before the next call.
    static func context(_ client: AnyObject, settings: InputSettings, correctionLength: UInt32 = 0,
                        readPreceding: Bool = true, current: () -> Bool) -> RequestContext? {
        var protected = protection == .protected
        func readable() -> Bool {
            protected = protected || protection == .protected
            return current() && !protected
        }
        let supported = capabilities(client) {
            protected = protected || protection == .protected
            return current()
        }
        guard current() else { return nil }
        let limit = settings.correctionContext ? correctionLength : 0
        var prefix: String?
        if readPreceding, supported.contains([.selectedRange, .surroundingText]), readable(),
           case .value(let caret) = selected(client), readable() {
            prefix = preceding(client, position: caret.location, limit: limit, current: readable)
            guard current() else { return nil }
            if readable(), selected(client) != .value(caret) { prefix = nil }
        }
        guard current() else { return nil }
        let text: RequestContext.Text
        if readable() {
            text = EditProof.contextText(prefix, ordinaryLimit: Int(TitiqOrdinaryContextLimit()),
                                         correctionLength: limit)
        } else {
            text = .protected
        }
        return RequestContext(settings: settings, capabilities: supported, text: text, privateInput: nil)
    }

    private static func preceding(_ client: AnyObject, position: Int, limit: UInt32,
                                  current: () -> Bool) -> String? {
        if position == 0 { return "" }
        for read in TitiqPrecedingReads(UInt(position), limit) {
            guard current() else { return nil }
            let answer = TitiqReadText(client, read.rangeValue, true)
            guard current() else { return nil }
            if let answer, !answer.isEmpty { return answer }
        }
        return nil
    }

    // A failed SDK call can still have changed the application. Only the
    // observations below can confirm whether it accepted the requested edit.
    static func apply(_ plan: WritePlan, to client: AnyObject, current: () -> Bool,
                      issue: () -> WriteAuthorization) -> WriteOutcome {
        func stable() -> Bool { current() && protection == plan.protection }
        guard let before = destination(plan, client: client, current: stable), stable() else {
            return .notAttempted
        }
        let returned: Bool
        switch issue() {
        case .rejected: return .notAttempted
        case .issued(let permit): returned = write(permit, to: client)
        }
        guard stable() else { return .targetChanged }
        guard returned else { return .unconfirmed }
        // IMK can return the previous mark until the event has finished.
        // Undo must prove acceptance before undoing learning. The split's
        // prefix is checked at the destination of its separate second write.
        guard plan.verification == .undoPreview else { return .confirmed }
        let accepted = confirm(plan, client: client, before: before, current: stable)
        guard stable() else { return .targetChanged }
        return accepted ? .confirmed : .unconfirmed
    }

    private static func write(_ permit: consuming Permit, to client: AnyObject) -> Bool {
        let replacement: NSRange
        switch permit.plan.target {
        case .mark(let original) where permit.plan.verification == .anchored:
            // continuingReplacement uses the original, verified position.
            replacement = original.native
        case .mark, .implicitMark, .noMark:
            // TextEdit may report the end caret as the start of a mark.
            replacement = NSRange(location: NSNotFound, length: 0)
        case .selection(let span):
            replacement = span.native
        }
        switch permit.plan.action {
        case .commit(let text):
            return TitiqInsertText(client, text, replacement)
        case .mark(let text, let selection):
            let style = permit.plan.styling
            let cursor = style.unspecifiedSelection ? NSRange(location: NSNotFound, length: 0)
                                                     : NSRange(location: selection.location, length: selection.length)
            let highlights = style.highlights.map { NSValue(range: NSRange($0)) }
            return TitiqSetMarkedText(client, text, cursor, replacement, highlights)
        }
    }
}
