// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge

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
    private static func matches(_ client: AnyObject, range: DocumentRange, text: String,
                                knownLength: Int? = nil, stable: () -> Bool) -> Bool {
        guard range.length == text.utf16.count, stable() else { return false }
        let actual = TitiqReadText(client, range.native, false)
        guard stable() else { return false }
        if let actual { return actual.utf16.elementsEqual(text.utf16) }
        guard let limit = knownLength, limit > 0, limit < range.length else { return false }
        let units = Array(text.utf16)
        var start = 0
        while start < range.length {
            var end = start + min(limit, range.length - start)
            if end < range.length, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            guard end > start, stable() else { return false }
            let slice = NSRange(location: range.location + start, length: end - start)
            let answer = TitiqReadText(client, slice, false)
            guard stable() else { return false }
            guard let part = answer else { return false }
            guard part.utf16.elementsEqual(units[start..<end]) else { return false }
            start = end
        }
        return true
    }

    static func verify(_ client: AnyObject, range: DocumentRange, text: String, protection initial: Protection,
                       knownLength: Int? = nil, previousCaret: DocumentRange? = nil,
                       current: () -> Bool) -> Bool {
        func valid() -> Bool { current() && protection == initial }
        guard valid(), !text.isEmpty, text.utf16.count == range.length else { return false }
        if initial == .protected { return mark(in: client) == .value(range) && valid() }
        let before = observe(client, current: valid)
        guard case .normal(.value(let reported), .value(let selection)) = before,
              EditProof.identifies(range, mark: reported, selection: selection, previousCaret: previousCaret),
              valid()
        else { return false }
        guard capabilities(client, current: valid).contains([.selectedRange, .surroundingText]),
              valid() else { return false }
        return matches(client, range: range, text: text, knownLength: knownLength) {
            valid() && observe(client, current: valid) == before && valid()
        }
    }

    static func verifyCommit(_ client: AnyObject, range: DocumentRange, text: String,
                             selection: DocumentRange, documentLength: Int? = nil, current: () -> Bool) -> Bool {
        func valid() -> Bool { current() && protection == .normal }
        guard capabilities(client, current: valid).contains([.selectedRange, .surroundingText]) else { return false }
        return matches(client, range: range, text: text) {
            guard valid() else { return false }
            if let documentLength, Self.documentLength(client, current: valid) != documentLength { return false }
            // End on selection. Asking for the mark can itself move the caret.
            guard case .normal(let report, .value(let actual)) = observe(client, current: valid)
            else { return false }
            return valid() && EditProof.noMark(report) && actual == selection
        }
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
                                documentLength: anchor.documentLength, current: current)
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
        }
        guard current() else { return nil }
        switch plan.target {
        case .selection(let span):
            guard EditProof.noMark(reported), canReplace(client, plan: plan, span: span, current: current)
            else { return nil }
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
                             current: current) else { return nil }
            } else if span != observed { return nil }
        }
        return current() && observe(client, current: current) == before ? before : nil
    }

    static func confirm(_ plan: WritePlan, client: AnyObject, before: Observation, current: () -> Bool) -> Bool {
        let after = observe(client, current: current)
        guard current() else { return false }
        let report: ObservedRange
        switch after {
        case .normal(let mark, _), .protected(let mark): report = mark
        }
        guard case .mark(let text, _) = plan.action else { return false }
        if text.isEmpty { return EditProof.noMark(report) }
        guard case .value(let marked) = report, marked.length == text.utf16.count else { return false }
        if plan.protection == .protected { return true }
        guard let change = plan.expectedChange else { return plan.anchor == nil }
        let oldCaret = plan.anchor?.priorSelection
        var inferred: DocumentRange?
        if case .normal(.value(let previous), _) = before, previous == oldCaret { inferred = previous }
        return verify(client, range: change.written, text: text, protection: plan.protection,
                      knownLength: plan.anchor?.knownLength ?? plan.anchor?.original.length,
                      previousCaret: inferred,
                      current: current)
    }
}
