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
                        configure: (FieldCapabilities) -> InputSettings?) -> Event.Kind {
        guard var caps = capabilities(client, current: current) else {
            return .prepared(token, succeeded: false)
        }
        if suppressSuggestion() { caps.insert(.suppressSuggestion) }
        guard current(), let settings = configure(caps), current() else {
            return .prepared(token, succeeded: false)
        }
        return .prepared(token, succeeded: true, capabilities: caps, settings: settings)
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

    func documentLength(_ client: AnyObject, current: () -> Bool) -> Int? {
        guard current(), protection == .normal else { return nil }
        let length = TitiqDocumentLength(client)
        return current() && protection == .normal && length >= 0 && length != NSNotFound ? length : nil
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

    // A key that encountered protection during acquisition never gets its
    // preceding text back, even if protection ends before the next call.
    func context(_ client: AnyObject, settings: InputSettings, correctionLength: UInt32 = 0,
                 readPreceding: Bool = true, current: () -> Bool) -> RequestContext? {
        var protected = protection == .protected
        func readable() -> Bool {
            protected = protected || protection == .protected
            return current() && !protected
        }
        guard current() else { return nil }
        let limit = settings.correctionContext ? correctionLength : 0
        var prefix: String?
        if readPreceding, capabilities.contains([.selectedRange, .surroundingText]), readable(),
           case .value(let caret) = Self.selected(client), readable() {
            prefix = Self.preceding(client, position: caret.location, limit: limit, current: readable)
            guard current() else { return nil }
            if readable(), Self.selected(client) != .value(caret) { prefix = nil }
        }
        guard current() else { return nil }
        let text: RequestContext.Text
        if readable() {
            text = EditProof.contextText(prefix, ordinaryLimit: Int(TitiqOrdinaryContextLimit()),
                                         correctionLength: limit)
        } else {
            text = .protected
        }
        return RequestContext(settings: settings, capabilities: capabilities, text: text, privateInput: nil)
    }

    // The context a request is sent with, read once just before the call.
    // The application and the model both build it here (#255).
    func requestContext(_ client: AnyObject, request: Request, reconversionLength: UInt32,
                        current: () -> Bool) -> RequestContext? {
        var context = request.context
        if case .reconvert(let original) = request.kind {
            return reconversionContext(client, original: original, context: context,
                                       correctionLength: reconversionLength, current: current)
        }
        if let length = request.precedingLength {
            guard let value = self.context(client, settings: context.settings,
                                           correctionLength: length, current: current) else { return nil }
            context = value
        }
        if protection == .protected {
            context = RequestContext(settings: context.settings, capabilities: context.capabilities,
                                     text: .protected, privateInput: context.privateInput)
        }
        return context
    }

    // Reconversion sends the selection with the text before it. Both are
    // read under the protection the request began with, and the selection
    // is compared once more after the text before it.
    func reconversionContext(_ client: AnyObject, original: SelectedText, context: RequestContext,
                             correctionLength: UInt32, current: () -> Bool) -> RequestContext? {
        let initial: Protection = context.text == .protected ? .protected : .normal
        func stable() -> Bool { current() && protection == initial }
        guard stable() else { return nil }
        var result = context
        if initial == .normal {
            guard let checked = self.context(client, settings: context.settings,
                                             correctionLength: correctionLength, current: stable) else { return nil }
            result = checked
        }
        guard stable(), selection(client, protection: initial, current: stable) == .value(original),
              stable() else { return nil }
        return result
    }

    private static func preceding(_ client: AnyObject, position: Int, limit: UInt32,
                                  current: () -> Bool) -> String? {
        if position == 0 { return "" }
        for read in TitiqPrecedingReads(UInt(position), limit) {
            guard current() else { return nil }
            let answer = TitiqReadText(client, read.rangeValue, true, nil)
            guard current() else { return nil }
            if let answer, !answer.isEmpty { return answer }
        }
        return nil
    }

    // A failed SDK call can still have changed the application. Only the
    // observations below can confirm whether it accepted the requested edit.
    func apply(_ plan: WritePlan, to client: AnyObject, current: () -> Bool,
               issue: () -> WriteAuthorization) -> WriteOutcome {
        func stable() -> Bool { current() && protection == plan.protection }
        // The same field changed only its protection before anything was written.
        func unwritten() -> WriteOutcome {
            current() && protection != plan.protection ? .protectionChanged : .notAttempted
        }
        let found = destination(plan, client: client, current: stable)
        guard stable(), case .observed(let before) = found else {
            if stable(), case .unproven = found { return .unproven }
            return unwritten()
        }
        // A split and a mark holding its committed prefix (#211) both replace
        // exactly the original mark: never one the application moved or cut.
        let splitPath = plan.suffix.map { $0.destination.path == .located || $0.destination.path == .caret }
        if splitPath == true || plan.held > 0,
           plan.verification == .continuing, case .mark(let original) = plan.target,
           case .normal(.value(let reported), _) = before,
           TitiqSplitPositionOfMark(original.native, reported.native) == .conflict {
            return .notAttempted
        }
        let positioned = canLocateCommit(plan, client: client, before: before, current: stable)
        #if TITIQ_SWIFT_TRACE
        TitiqTrace("write.position id=\(plan.ordinal.rawValue) located=\(positioned) anchor=\(plan.anchor != nil) requiresLength=\(plan.requiresDocumentLength) hasLength=\(plan.anchor?.documentLength != nil)")
        #endif
        guard stable() else { return unwritten() }
        // No stale implicit destination after a potentially reentrant length query.
        var origin = TitiqSplitOrigin.unknown
        if plan.splitPrefix, case .mark(let original) = plan.target,
           case .normal(let report, _) = before {
            if plan.anchor?.documentLength != nil {
                guard Self.mark(in: client) == report, stable() else { return unwritten() }
            }
            if positioned, case .value(let raw) = report {
                origin = TitiqSplitOriginForWrite(original.native, raw.native, Self.replacement(for: plan),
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
            returned = Self.write(permit, to: client)
        }
        guard returned else { return .unconfirmed }
        guard stable() else { return plan.splitPrefix && !positioned ? .unlocatedPrefix : .targetChanged }
        // A successful SDK return does not prove that the client removed
        // the interrupted mark. Never follow a still visible one with an
        // implicit first character. Ordinary continuous typing skips this.
        if case .finish = plan.recovery {
            let report = Self.mark(in: client)
            guard stable() else { return .targetChanged }
            if case .value(let span) = report, span.length > 0 {
                let latest = Self.mark(in: client)
                guard stable() else { return .targetChanged }
                guard EditProof.noMark(latest) else { return .unconfirmed }
            }
        }
        if case .endProtected = plan.recovery {
            let done = EditProof.noMark(Self.mark(in: client))
            guard stable() else { return .targetChanged }
            return done ? .confirmed : .unconfirmed
        }
        if plan.verification == .undoPreview {
            let result = Self.checkUndoMark(plan, client: client, before: before, current: stable)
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
    private func canLocateCommit(_ plan: WritePlan, client: AnyObject, before: Observation,
                                 current: () -> Bool) -> Bool {
        guard plan.splitPrefix || plan.undoID != nil else { return true }
        guard plan.protection == .normal, let anchor = plan.anchor,
              case .commit(let text) = plan.action, plan.expectedChange != nil else { return false }
        if case .mark(let original) = plan.target, plan.verification != .anchored {
            guard case .normal(.value(let reported), _) = before,
                  TitiqSplitCanLocateMark(original.native, reported.native,
                                          capabilities.contains(.surroundingText)) else { return false }
        }
        if plan.suffix?.destination.path == .located {
            if plan.requiresDocumentLength && anchor.documentLength == nil { return false }
            if let length = anchor.documentLength {
                return self.documentLength(client, current: current) == length && current()
            }
        }
        return !text.isEmpty
    }

    private func committedAt(_ plan: WritePlan, client: AnyObject, before: Observation,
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
            guard current(), case .value(let caret) = Self.selected(client), current(),
                  caret.length == 0 else { return .unlocatedPrefix }
            if caret != expected.selection {
                return !verify && caret.location == expected.written.end ? .insertedAtEnd : .unlocatedPrefix
            }
        }
        if verify {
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
