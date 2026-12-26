// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Carbon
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
struct HostAdapter {
    let capabilities: FieldCapabilities
    // Reads protection anew on every call; nothing is cached. The model in
    // the tests supplies its own field state here.
    private let secureInput: () -> Bool

    init(capabilities: FieldCapabilities, secureInput: @escaping () -> Bool = HostAdapter.secureInput) {
        self.capabilities = capabilities
        self.secureInput = secureInput
    }

    // Every path reads protection here, so the model drives the same checks
    // as the application (#255).
    var protection: Protection { secureInput() ? .protected : .normal }

    static func prepare(_ client: AnyObject, token: Token, current: () -> Bool,
                        suppressSuggestion: () -> Bool,
                        configure: (FieldCapabilities) -> SettingsReading) -> Event.Kind {
        guard var caps = capabilities(client, current: current) else {
            return .completed(token, .prepared(succeeded: false))
        }
        if suppressSuggestion() { caps.insert(.suppressSuggestion) }
        guard current() else { return .completed(token, .prepared(succeeded: false)) }
        let settings = configure(caps)
        if case .refused = settings { return .completed(token, .prepared(succeeded: false)) }
        guard current() else { return .completed(token, .prepared(succeeded: false)) }
        return .completed(token, .prepared(succeeded: true, capabilities: caps, settings: settings))
    }

    static func capabilities(_ client: AnyObject, current: () -> Bool = { true }) -> FieldCapabilities? {
        guard current(), let bundle = TitiqFieldBundle(client), current() else { return nil }
        var supported = EditProof.capabilities(bundle: bundle, prefix: TitiqBundlePrefix())
        if TitiqSupportsReplacement(client) { supported.insert(.explicitReplacement) }
        return current() ? supported : nil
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

    func observe(_ client: AnyObject, current: () -> Bool) -> Observation {
        let initial = protection
        func stable() -> Bool { current() && protection == initial }
        let raw = stable() ? Self.queryMark(client) : nil
        let reported = Self.markReport(raw)
        guard stable() else { return .changed }
        if initial == .protected { return .protected(mark: reported) }
        let allowed = capabilities.contains(.selectedRange)
        let selection = allowed && stable() ? Self.selected(client) : .forbidden
        guard stable() else { return .changed }
        return .normal(mark: reported, selection: selection)
    }

    // A lost permission invalidates the entire observation, even when
    // protection ends before the next query. An unknown length does not.
    func documentLength(_ client: AnyObject, current: () -> Bool) -> Observed<Int> {
        guard current(), protection == .normal else { return .forbidden }
        let length = TitiqDocumentLength(client)
        guard current(), protection == .normal else { return .forbidden }
        return length >= 0 && length != NSNotFound ? .value(length) : .unavailable
    }

    // This is the sole explicit re-edit path. A cursor is not a failed read:
    // it allows the caller to consider Undo instead of reconversion.
    func selection(_ client: AnyObject, protection initial: Protection,
                   current: () -> Bool) -> Observed<SelectedText> {
        func stable() -> Bool { current() && protection == initial }
        guard capabilities.contains(.selectedRange), stable() else { return .forbidden }
        guard case .value(let range) = Self.selected(client), stable() else { return .unavailable }
        guard range.length > 0 else { return .absent }
        guard let text = TitiqReadText(client, range.native, false, nil), stable(),
              Self.selected(client) == .value(range), stable(),
              let result = SelectedText(range: range, text: text) else { return .unavailable }
        return .value(result)
    }
}

// Writing requires a fresh permit even when undoing a failed preview.
extension HostAdapter {
    // A failed SDK call can still have changed the application. Only the
    // observations below can confirm whether it accepted the requested edit.
    func apply(_ plan: WritePlan, to client: AnyObject, current: () -> Bool,
               issue: (Observation) -> WriteAuthorization) -> WriteOutcome {
        func stable() -> Bool { current() && protection == plan.protection }
        // The same field changed only its protection before anything was written.
        func unwritten() -> WriteOutcome {
            current() && protection != plan.protection ? .protectionChanged : .notAttempted
        }
        let undoLength = previewLength(plan, client: client, current: stable)
        guard plan.verification != .undoPreview || undoLength != nil else { return unwritten() }
        let ready: ReadyWrite
        switch prepareWrite(plan, client: client, current: stable) {
        case .ready(let value): ready = value
        case .unproven: return .unproven
        case .occupied(let seen): return .occupied(seen)
        case .conflict: return .notAttempted
        case .stopped: return unwritten()
        }
        // Nothing is asked of the field between the permit and the write.
        let returned: Bool
        switch issue(ready.before) {
        case .rejected: return .notAttempted
        case .issued(let permit):
            #if TITIQ_SWIFT_TRACE
            TitiqTrace("write.issued id=\(plan.ordinal.rawValue)")
            #endif
            returned = Self.write(permit, to: client)
        }
        guard returned else { return .unconfirmed }
        guard stable() else { return plan.splitPrefix && !ready.positioned ? .unlocatedPrefix : .targetChanged }
        return verifyWrite(plan, ready, undoLength: undoLength, client: client, current: stable)
    }

    // What the checks before a write found. It allows nothing by itself:
    // only the permit does.
    private struct ReadyWrite {
        let before: Observation
        let positioned: Bool
        let origin: TitiqSplitOrigin
    }

    private enum Preparation {
        case ready(ReadyWrite), unproven, occupied(Observation), conflict, stopped
    }

    private func prepareWrite(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Preparation {
        let found = destination(plan, client: client, current: current)
        guard current(), case .observed(let before) = found else {
            if current(), case .occupied(let seen) = found { return .occupied(seen) }
            if current(), case .unproven = found { return .unproven }
            return .stopped
        }
        if Self.conflicts(plan, before: before) { return .conflict }
        let positioned = canLocateCommit(plan, before: before)
        if positioned, !matchesPrefixLength(plan, client: client, current: current) {
            return current() ? .unproven : .stopped
        }
        #if TITIQ_SWIFT_TRACE
        TitiqTrace("write.position id=\(plan.ordinal.rawValue) located=\(positioned) anchor=\(plan.anchor != nil) "
                   + "requiresLength=\(plan.requiresDocumentLength) hasLength=\(plan.anchor?.documentLength != nil)")
        #endif
        guard current() else { return .stopped }
        // No stale implicit destination after a potentially reentrant length query.
        var origin = TitiqSplitOrigin.unknown
        if plan.splitPrefix, case .mark(let original) = plan.target,
           case .normal(let report, _) = before {
            if plan.anchor?.documentLength != nil {
                guard Self.mark(in: client) == report, current() else { return .stopped }
            }
            if positioned, case .value(let raw) = report {
                origin = TitiqSplitOriginForWrite(original.native, raw.native, Self.replacement(for: plan),
                                                  plan.verification == .anchored)
            }
        }
        return .ready(ReadyWrite(before: before, positioned: positioned, origin: origin))
    }

    // A split and a mark holding its committed prefix (#211) both replace
    // exactly the original mark: never one the application moved or cut.
    private static func conflicts(_ plan: WritePlan, before: Observation) -> Bool {
        let splitPath = plan.suffix.map { $0.destination.path == .located || $0.destination.path == .caret }
        guard splitPath == true || plan.held > 0,
              plan.verification == .continuing, case .mark(let original) = plan.target,
              case .normal(.value(let reported), _) = before else { return false }
        return TitiqSplitPositionOfMark(original.native, reported.native) == .conflict
    }

    // What is known once the call returned without an exception, in the same
    // field and under the same protection. That alone proves no acceptance.
    private func verifyWrite(_ plan: WritePlan, _ ready: ReadyWrite, undoLength: Int?, client: AnyObject,
                             current: () -> Bool) -> WriteOutcome {
        if let takesHidden = plan.recovery?.takesHiddenEnd {
            if let open = Self.unendedRecovery(client, takesHidden: takesHidden, current: current) { return open }
            if case .endProtected = plan.recovery { return .confirmed }
        }
        if plan.verification == .undoPreview {
            let result = verifyPreview(plan, before: ready.before, length: undoLength,
                                       client: client, current: current)
            guard current() else { return .targetChanged }
            return .undo(result)
        }
        if plan.anchor?.prefix != nil, case .mark(let text, _) = plan.action {
            guard let span = plan.expectedChange?.written else { return .unconfirmed }
            let accepted = checkAnchoredMark(client, AnchoredSpan(range: span, text: text),
                                             withheld: .acceptsWrittenPlace, current: current)
            guard current() else { return .targetChanged }
            return accepted == .current ? .confirmed : .unconfirmed
        }
        return located(plan, ready, client: client, current: current)
    }

    // A successful SDK return does not prove that the client removed
    // the interrupted mark. Never follow a still visible one with an
    // implicit first character. Ordinary continuous typing skips this.
    private static func unendedRecovery(_ client: AnyObject, takesHidden: Bool,
                                        current: () -> Bool) -> WriteOutcome? {
        var first: NSRange?
        while true {
            let raw = queryMark(client)
            guard current() else { return .targetChanged }
            switch EditProof.recoveryEnd(raw, takesHidden: takesHidden, after: first) {
            case .ended: return nil
            case .askAgain: first = raw
            case .open: return .unconfirmed
            }
        }
    }

    // Where a split or a write that ends the edit went. A split whose rest follows
    // at once, implicitly or at a caret already checked, asks for no place;
    // nor does any other write, as IMK can report the preceding mark until
    // this event returns.
    private func located(_ plan: WritePlan, _ ready: ReadyWrite, client: AnyObject,
                         current: () -> Bool) -> WriteOutcome {
        if let path = plan.suffix?.destination.path {
            if path == .implicit || (path == .caret && ready.positioned) { return .confirmed }
        }
        guard plan.splitPrefix || plan.settles else { return .confirmed }
        guard ready.positioned else { return .unlocatedPrefix }
        if plan.splitPrefix { return .prefix(ready.origin) }
        return settledAt(plan, client: client, before: ready.before, current: current)
    }

    // A reported mark at the end is useful only in conjunction with the
    // independently known start. Never use an arbitrary moved mark as a
    // destination for Undo or the rest of this response.
    private func canLocateCommit(_ plan: WritePlan, before: Observation) -> Bool {
        guard plan.splitPrefix || plan.settles else { return true }
        guard plan.protection == .normal, let anchor = plan.anchor, plan.expectedChange != nil else { return false }
        if case .mark(let original) = plan.target, plan.verification != .anchored {
            guard case .normal(.value(let reported), _) = before,
                  TitiqSplitCanLocateMark(original.native, reported.native,
                                          capabilities.contains(.surroundingText)) else { return false }
        }
        if plan.suffix?.destination.path == .located, plan.requiresDocumentLength,
           anchor.documentLength == nil { return false }
        if case .commit("") = plan.action { return false }
        return true
    }

    private func settledAt(_ plan: WritePlan, client: AnyObject, before: Observation,
                           current: () -> Bool) -> WriteOutcome {
        guard let expected = plan.expectedChange else { return .unlocatedPrefix }
        var verify = false
        if case .mark(let original) = plan.target, plan.verification == .continuing,
           case .normal(.value(let reported), _) = before {
            verify = reported.location != original.location
        }
        // An empty mark leaves no text to find it by, only the caret.
        var text: String?
        if case .commit(let committed) = plan.action { text = committed }
        if plan.anchor?.commitCursorOffset != 0 || (verify && text == nil) {
            guard capabilities.contains(.selectedRange), current(),
                  case .value(let caret) = Self.selected(client), current(),
                  caret.length == 0 else { return .unlocatedPrefix }
            if caret != expected.selection {
                return !verify && caret.location == expected.written.end ? .insertedAtEnd : .unlocatedPrefix
            }
        }
        if verify, let text {
            guard capabilities.contains(.surroundingText),
                  verifyCommit(client, range: expected.written, text: text,
                               selection: expected.selection, current: current) == .current
            else { return .unlocatedPrefix }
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
        permit.call { plan in
            switch plan.action {
            case .commit(let text):
                return TitiqInsertText(client, text, replacement(for: plan))
            case .mark(let text, let selection):
                let cursor = plan.styling.unspecifiedSelection ? NSRange(location: NSNotFound, length: 0)
                    : NSRange(location: selection.location, length: selection.length)
                guard let mark = MarkLook.current.mark(text, highlights: plan.styling.highlights) else { return false }
                return TitiqSetMarkedText(client, mark, cursor, replacement(for: plan))
            }
        }
    }
}

extension HostAdapter {
    // The process-wide secure input state (Carbon). It throws nothing (#302).
    nonisolated static func secureInput() -> Bool {
        #if TITIQ_SWIFT_TRACE
        TitiqTrace("host.secure begin")
        #endif
        let secure = IsSecureEventInputEnabled()
        #if TITIQ_SWIFT_TRACE
        if !secure { TitiqTrace("host.secure end protected=0") }
        #endif
        return secure
    }
}

extension HostAdapter {
    private func matchesPrefixLength(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Bool {
        guard plan.suffix?.destination.path == .located, let length = plan.anchor?.documentLength else { return true }
        let observed = documentLength(client, current: current)
        return current() && observed == .value(length)
    }
}
