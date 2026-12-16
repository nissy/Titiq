// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge
import TitiqSplitMark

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

    static func queryMark(_ client: AnyObject) -> NSRange? {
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

    static func selected(_ client: AnyObject) -> ObservedRange {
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
        guard stable() else { return .changed }
        if initial == .protected { return .protected(mark: reported) }
        let allowed = capabilities(client, current: stable).contains(.selectedRange)
        let selection = allowed && stable() ? selected(client) : .forbidden
        guard stable() else { return .changed }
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
        let positioned = canLocateCommit(plan, client: client, before: before, current: stable)
        #if TITIQ_SWIFT_TRACE
        TitiqTrace("write.position id=\(plan.ordinal.rawValue) located=\(positioned) anchor=\(plan.anchor != nil) requiresLength=\(plan.requiresDocumentLength) hasLength=\(plan.anchor?.documentLength != nil)")
        #endif
        guard stable() else { return .notAttempted }
        // No stale implicit destination after a potentially reentrant length query.
        var origin = TitiqSplitOrigin.unknown
        if plan.splitPrefix, case .mark(let original) = plan.target,
           case .normal(let report, _) = before {
            if plan.anchor?.documentLength != nil {
                guard mark(in: client) == report, stable() else { return .notAttempted }
            }
            if positioned, case .value(let raw) = report {
                origin = TitiqSplitOriginForWrite(original.native, raw.native, replacement(for: plan),
                                                  plan.verification == .anchored)
            }
        }
        let returned: Bool
        switch issue() {
        case .rejected: return .notAttempted
        case .issued(let permit):
            #if TITIQ_SWIFT_TRACE
            TitiqTrace("write.issued id=\(plan.ordinal.rawValue)")
            #endif
            returned = write(permit, to: client)
        }
        guard returned else { return .unconfirmed }
        guard stable() else { return plan.splitPrefix && !positioned ? .unlocatedPrefix : .targetChanged }
        // A successful SDK return does not prove that the client removed
        // the interrupted mark. Never follow a still visible one with an
        // implicit first character. Ordinary continuous typing skips this.
        if case .finish = plan.recovery {
            let report = mark(in: client)
            guard stable() else { return .targetChanged }
            if case .value(let span) = report, span.length > 0 {
                let latest = mark(in: client)
                guard stable() else { return .targetChanged }
                guard EditProof.noMark(latest) else { return .unconfirmed }
            }
        }
        if case .endProtected = plan.recovery {
            let done = EditProof.noMark(mark(in: client))
            guard stable() else { return .targetChanged }
            return done ? .confirmed : .unconfirmed
        }
        if plan.verification == .undoPreview {
            let result = checkUndoMark(plan, client: client, before: before, current: stable)
            guard stable() else { return .targetChanged }
            return .undo(result)
        }
        if plan.anchor?.prefix != nil, case .mark(let text, _) = plan.action {
            guard let span = plan.expectedChange?.written else { return .unconfirmed }
            let accepted = checkAnchoredMark(client, range: span, text: text,
                                             knownLength: nil, previousCaret: nil, current: stable)
            guard stable() else { return .targetChanged }
            return accepted == .current ? .confirmed : .unconfirmed
        }
        if let path = plan.suffix?.destination.path {
            if path == .implicit || (path == .caret && positioned) { return .confirmed }
        }
        if plan.splitPrefix || plan.undoID != nil {
            guard positioned else { return .unlocatedPrefix }
            if !plan.splitPrefix {
                return committedAt(plan, client: client, before: before, current: stable)
            }
            return .prefix(origin)
        }
        // IMK can report the preceding mark until this event returns.
        return .confirmed
    }

    // A reported mark at the end is useful only in conjunction with the
    // independently known start. Never use an arbitrary moved mark as a
    // destination for Undo or the rest of this response.
    private static func canLocateCommit(_ plan: WritePlan, client: AnyObject, before: Observation,
                                        current: () -> Bool) -> Bool {
        guard plan.splitPrefix || plan.undoID != nil else { return true }
        guard plan.protection == .normal, let anchor = plan.anchor,
              case .commit(let text) = plan.action, plan.expectedChange != nil else { return false }
        if case .mark(let original) = plan.target, plan.verification != .anchored {
            guard case .normal(.value(let reported), _) = before,
                  reported.length == original.length,
                  reported.location == original.location || reported.location == original.end else { return false }
        }
        if plan.splitPrefix && plan.suffix?.destination.path != .caret {
            if plan.requiresDocumentLength && anchor.documentLength == nil { return false }
            if let length = anchor.documentLength {
                return documentLength(client, current: current) == length && current()
            }
        }
        return !text.isEmpty
    }

    private static func committedAt(_ plan: WritePlan, client: AnyObject, before: Observation,
                                    current: () -> Bool) -> WriteOutcome {
        guard let expected = plan.expectedChange, case .commit(let text) = plan.action else {
            return .unlocatedPrefix
        }
        var verify = false
        if case .mark(let original) = plan.target, plan.verification == .continuing,
           case .normal(.value(let reported), _) = before {
            verify = reported.location != original.location
        }
        if plan.anchor?.commitCursorOffset != 0 {
            guard current(), case .value(let caret) = selected(client), current(),
                  caret.length == 0 else { return .unlocatedPrefix }
            if caret != expected.selection {
                return !verify && caret.location == expected.written.end ? .insertedAtEnd : .unlocatedPrefix
            }
        }
        if verify {
            guard capabilities(client, current: current).contains(.surroundingText),
                  verifyCommit(client, range: expected.written, text: text,
                               selection: expected.selection, current: current) else { return .unlocatedPrefix }
        }
        return .confirmed
    }

    private static func replacement(for plan: WritePlan) -> NSRange {
        switch plan.target {
        case .mark(let original) where plan.verification == .anchored:
            // continuingReplacement uses the original, verified position.
            return original.native
        case .mark, .implicitMark, .noMark:
            // TextEdit may report the end caret as the start of a mark.
            return NSRange(location: NSNotFound, length: 0)
        case .selection(let span):
            return span.native
        }
    }

    private static func write(_ permit: consuming Permit, to client: AnyObject) -> Bool {
        let replacement = replacement(for: permit.plan)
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
