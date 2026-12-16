// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge
import TitiqSplitMark

enum EditProof {
    // Match only the application-specific restrictions of the existing IMK
    // receiver. In particular Office can crash on a selectedRange query.
    static func capabilities(bundle: String, prefix: String) -> FieldCapabilities {
        var features: FieldCapabilities = [.selectedRange, .surroundingText, .displayModeSwitch]
        if ["com.microsoft.Excel", "com.microsoft.Powerpoint", "com.microsoft.Word"].contains(bundle) {
            features.remove(.selectedRange)
        }
        if bundle == "com.microsoft.Word" { features.remove(.displayModeSwitch) }
        if bundle == "com.evernote.Evernote" { features.remove(.surroundingText) }
        if ["DictionaryCostInspector", "DictionaryTool", "WordRegisterDialog"].contains(where: {
            bundle == prefix + ".Tool." + $0
        }) {
            features.insert(.suppressLiveConversion)
        }
        return features
    }

    static func contextText(_ prefix: String?, ordinaryLimit: Int, correctionLength: UInt32) -> RequestContext.Text {
        guard let prefix else { return .normal(preceding: nil, correctionPreceding: nil) }
        var suffix = prefix.utf16.suffix(ordinaryLimit)
        if let first = suffix.first, (0xDC00...0xDFFF).contains(first) { suffix = suffix.dropFirst() }
        let ordinary = String(decoding: suffix, as: UTF16.self)
        let correction = correctionLength == 0 ? nil : String(prefix.unicodeScalars.suffix(Int(correctionLength)))
        return .normal(preceding: ordinary, correctionPreceding: correction)
    }

    // The reported origin may be the end caret or, after undo, the original
    // insertion point. Both forms require a separate read at the original
    // absolute range. A report alone can never authorize moving the read.
    static func identifies(_ range: DocumentRange, mark: DocumentRange, selection: DocumentRange,
                           previousCaret: DocumentRange?) -> Bool {
        guard range.length > 0, range.length == mark.length else { return false }
        if mark == range {
            return selection.location >= range.location && selection.end <= range.end
        }
        let oldCaret = previousCaret?.length == 0 && previousCaret?.location == mark.location
        guard mark.location == range.end || oldCaret else { return false }
        return selection == range || (selection.length == 0 && selection.location == mark.location)
    }

    static func noMark(_ report: ObservedRange) -> Bool {
        switch report {
        case .absent: return true
        case .value(let range): return range.length == 0
        case .unavailable, .forbidden: return false
        }
    }
}

extension HostAdapter {
    // Known read limits are useful when an Undo restores a longer reading
    // than the committed spelling. Check stability after *every* host call.
    static func readText(_ client: AnyObject, range: DocumentRange, text: String? = nil,
                         knownLength: Int? = nil, stable: () -> Bool) -> String? {
        guard stable() else { return nil }
        let actual = TitiqReadText(client, range.native, false)
        guard stable() else { return nil }
        if let actual { return actual.utf16.count == range.length ? actual : nil }
        guard let limit = knownLength, limit > 0, limit < range.length,
              let text, text.utf16.count == range.length else { return nil }
        let units = Array(text.utf16)
        var parts = ""
        var start = 0
        while start < range.length {
            var end = start + min(limit, range.length - start)
            if end < range.length, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            guard end > start, stable() else { return nil }
            let slice = NSRange(location: range.location + start, length: end - start)
            guard let part = TitiqReadText(client, slice, false), stable(),
                  part.utf16.count == slice.length else { return nil }
            parts += part
            start = end
        }
        return parts
    }

    static func check(_ proof: Proof, in client: AnyObject, current: () -> Bool) -> MarkStatus {
        switch proof {
        case .mark(let range, let text, let protection, let length, let caret):
            return verify(client, range: range, text: text, protection: protection,
                          knownLength: length, previousCaret: caret, current: current)
        case .commit(let range, let text, let selection):
            return verifyCommit(client, range: range, text: text, selection: selection,
                                current: current) ? .current : .unavailable
        case .selection(let original, let protection):
            let selected = selection(client, protection: protection, current: current)
            return selected == .value(original) ? .current : .unavailable
        }
    }

    static func verify(_ client: AnyObject, range: DocumentRange, text: String, protection initial: Protection,
                       knownLength: Int? = nil, previousCaret: DocumentRange? = nil,
                       current: () -> Bool) -> MarkStatus {
        func valid() -> Bool { current() && protection == initial }
        guard valid(), !text.isEmpty, text.utf16.count == range.length else { return .unavailable }
        if initial == .protected {
            return mark(in: client) == .value(range) && valid() ? .current : .unavailable
        }
        return checkAnchoredMark(client, range: range, text: text, knownLength: knownLength,
                                 previousCaret: previousCaret, current: valid)
    }

    // ClientText::ReadAtAnchor for the original commit, before and after a
    // preview. Unlike the remainder, Undo does not require a reported empty
    // mark until the preview has returned, or surrounding context support.
    static func verifyCommit(_ client: AnyObject, range: DocumentRange, text: String,
                             selection: DocumentRange, documentLength: Int? = nil,
                             forRemainder: Bool = false, splitOrigin: TitiqSplitOrigin = .unknown, current: () -> Bool) -> Bool {
        func valid() -> Bool { current() && protection == .normal }
        let split = forRemainder || documentLength != nil
        let required: FieldCapabilities = split ? [.selectedRange, .surroundingText] : .selectedRange
        guard valid(), capabilities(client, current: valid).contains(required) else { return false }
        func target() -> Bool {
            guard valid() else { return false }
            if split {
                if let documentLength, Self.documentLength(client, current: valid) != documentLength { return false }
                guard valid(), let raw = queryMark(client), valid(),
                      TitiqSplitMarkEnded(raw, splitOrigin) else { return false }
            }
            // Querying the last mark can itself move the insertion point.
            return selected(client) == .value(selection) && valid()
        }
        guard target(), let actual = readText(client, range: range, stable: valid),
              actual.utf16.elementsEqual(text.utf16) else { return false }
        return target()
    }

    // A write targeting a selection can be a new reconversion, a restored
    // commit, or an insertion *after* a verified prefix. They have different
    // evidence even though IMK receives an explicit replacement in each case.
    private static func canReplace(_ client: AnyObject, plan: WritePlan, span: DocumentRange,
                                   current: () -> Bool) -> Bool {
        guard let anchor = plan.anchor, span == anchor.original else { return false }
        if let prefix = anchor.prefix {
            guard plan.protection == .normal, span.length == 0 else { return false }
            return verifyCommit(client, range: prefix.range, text: prefix.text, selection: span,
                                documentLength: anchor.documentLength, forRemainder: true,
                                splitOrigin: plan.splitOrigin, current: current)
        }
        guard let text = anchor.priorText, let expected = SelectedText(range: span, text: text) else { return false }
        if let caret = anchor.priorSelection, caret != span {
            guard plan.protection == .normal, caret.length == 0 else { return false }
            return verifyCommit(client, range: span, text: text, selection: caret, current: current)
        }
        return selection(client, protection: plan.protection, current: current) == .value(expected)
    }

    static func destination(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Observation? {
        guard current() else { return nil }
        if case .mark(let text, let selection) = plan.action,
           MarkedRange(location: selection.location, length: selection.length, in: text) == nil {
            return nil
        }
        if let suffix = plan.immediate {
            guard current(), let raw = queryMark(client), current() else { return nil }
            let none = NSRange(location: NSNotFound, length: 0)
            let report = ObservedRange.reportedMark(location: raw.location, length: raw.length)
            let selection: ObservedRange = suffix.path == .caret ? selected(client) : .forbidden
            let actual: NSRange
            if case .value(let value) = selection { actual = value.native } else { actual = none }
            guard current(), TitiqSplitAllowsImmediate(suffix.path, raw, plan.anchor?.original.native ?? none,
                                                       actual) else { return nil }
            return plan.protection == .protected ? .protected(mark: report) :
                .normal(mark: report, selection: selection)
        }
        if plan.recovery != nil { return recoveryDestination(plan, client: client, current: current) }
        if plan.undoRollback != nil {
            return rollbackDestination(plan, client: client, current: current)
        }
        if plan.verification == .continuing {
            let reported = mark(in: client)
            guard current(), !EditProof.noMark(reported) else { return nil }
            return plan.protection == .protected ? .protected(mark: reported)
                : .normal(mark: reported, selection: .unavailable)
        }
        let before = observe(client, current: current)
        let reported: ObservedRange
        let selected: ObservedRange
        switch before {
        case .normal(let mark, let selection): reported = mark; selected = selection
        case .protected(let mark): reported = mark; selected = .forbidden
        case .changed: return nil
        }
        guard current() else { return nil }
        switch plan.target {
        case .selection(let span):
            // A re-edited selection is an explicit destination in its own
            // right. An unrelated or unavailable markedRange cannot veto it.
            if plan.verification == .undoPreview, case .value(let mark) = reported, mark.length > 0 {
                return nil
            }
            guard canReplace(client, plan: plan, span: span, current: current), current() else { return nil }
            return before
        case .noMark:
            guard plan.verification == .initial || EditProof.noMark(reported) else { return nil }
            if let anchor = plan.anchor, selected != .value(anchor.original) { return nil }
        case .implicitMark(let length):
            guard case .value(let mark) = reported, length > 0, mark.length == length else { return nil }
        case .mark(let span):
            guard span.length > 0, case .value(let observed) = reported else { return nil }
            if let anchor = plan.anchor, let text = anchor.priorText {
                guard verify(client, range: anchor.original, text: text, protection: plan.protection,
                             knownLength: anchor.knownLength, previousCaret: anchor.priorSelection,
                             current: current) == .current else { return nil }
            } else if span != observed { return nil }
        }
        return current() && observe(client, current: current) == before ? before : nil
    }

}
