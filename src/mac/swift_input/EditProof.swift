// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge
import TitiqSplitMark

enum EditProof {
    // Match only the application-specific restrictions of the existing IMK
    // receiver. In particular Office can crash on a selectedRange query.
    static func capabilities(bundle: String, prefix: String) -> FieldCapabilities {
        var features: FieldCapabilities = []
        if TitiqCanSelect(bundle) { features.insert(.selectedRange) }
        if TitiqCanRead(bundle) { features.insert(.surroundingText) }
        if TitiqCanSwitchMode(bundle) { features.insert(.displayModeSwitch) }
        if TitiqSuppressesLiveConversion(bundle, prefix) {
            features.insert(.suppressLiveConversion)
        }
        return features
    }

    static func contextText(_ prefix: String?, ordinaryLimit: Int, correctionLength: UInt32) -> RequestContext.Text {
        guard let prefix else { return .normal(preceding: nil, correctionPreceding: nil) }
        var suffix = prefix.utf16.suffix(ordinaryLimit)
        if let first = suffix.first, UTF16.isTrailSurrogate(first) { suffix = suffix.dropFirst() }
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

    // What a mark report right after a recovery write says (#312). Both
    // recovery writes, .finish (an explicit or implicit replacement that
    // commits the interrupted mark) and .endProtected (an empty insertion in
    // a protected field), use this one rule. It shares the report classes of
    // split_mark.h but not the split permit (TitiqSplitAllowsImmediate),
    // which recovery may not reuse (docs/titiq_swift_design.md, #312 table):
    // - ended (length 0): the mark went.
    // - a positive mark or both NSNotFound (hidden) first: ask once more;
    //   an ended mark then counts.
    // - hidden twice: no proof. A field that ignored the write can answer
    //   exactly as TextEdit does after a correct one (the limit in the same
    //   document), so only .finish, which always took it, takes it
    //   (takesHidden). Any other second answer is no end.
    // - a failed query (an exception) or a range that is not a range: the
    //   mark may still be there.
    enum RecoveryEnd: Equatable { case ended, askAgain, open }

    // first: the earlier answer when this one is the second; nil for the first.
    static func recoveryEnd(_ raw: NSRange?, takesHidden: Bool, after first: NSRange?) -> RecoveryEnd {
        guard let raw else { return .open }
        let report = TitiqSplitReport(raw)
        if report == .ended { return .ended }
        guard let first else {
            if report == .hidden || DocumentRange(location: raw.location, length: raw.length) != nil {
                return .askAgain
            }
            return .open
        }
        return takesHidden && report == .hidden && TitiqSplitReport(first) == .hidden ? .ended : .open
    }

    static func noMark(_ report: ObservedRange) -> Bool {
        switch report {
        case .absent: return true
        case .value(let range): return TitiqSplitReport(range.native) == .ended
        case .unavailable, .forbidden: return false
        }
    }
}

// What a read of an exact range gave. contradicted: the application named
// another range for its text (TitiqReadAnswerContradicted), so the field is
// not as the caller assumed: like a change during the read, it may neither
// vouch for the range nor let the caller fall back to what it showed before.
enum TextRead: Equatable {
    case text(String)
    case unreadable
    case contradicted

    var string: String? {
        if case .text(let value) = self { return value }
        return nil
    }
}

extension HostAdapter {
    static func matchesReplacement(_ held: HeldText, expected: Observation,
                                   plan: WritePlan, client: AnyObject, current: () -> Bool) -> Bool {
        guard case .normal(let report, let selection) = expected else { return false }
        func stable() -> Bool { current() && selected(client) == selection && current() }
        // The span written over: the named range, or the mark.
        var span = report
        if case .selection(let target) = plan.target { span = .value(target) }
        func matchesText() -> Bool {
            let read = readText(client, range: held.range, text: held.text, knownLength: held.knownLength,
                                stable: stable)
            return read.string.map { $0.utf16.elementsEqual(held.text.utf16) }
                ?? (held.withheld && read == .unreadable && stable())
        }
        guard span == .value(held.range), matchesText(),
              mark(in: client) == report, current() else { return false }
        // The mark query can replace text without moving either
        // range. Check what this split write will overwrite again.
        switch plan.recovery {
        case .preserve, .insert:
            return matchesText()
        default: return true
        }
    }

    // Known read limits are useful when an Undo restores a longer reading
    // than the committed spelling. Check stability after *every* host call.
    static func readText(_ client: AnyObject, range: DocumentRange, text: String? = nil,
                         knownLength: Int? = nil, stable: () -> Bool) -> TextRead {
        guard stable() else { return .unreadable }
        if case .finished(let read) = readOnce(client, range.native, stable: stable) { return read }
        guard let limit = knownLength, limit > 0, limit < range.length,
              let text, text.utf16.count == range.length else { return .unreadable }
        return readPieces(client, range: range, text: text, limit: limit, stable: stable)
    }

    private enum ReadAttempt {
        case finished(TextRead), noText
    }

    // One read of exactly this range. Only a steady field that returned no
    // usable text for it (noText) may be read in pieces. A usable text of
    // another length is unreadable, and is not read in pieces.
    private static func readOnce(_ client: AnyObject, _ range: NSRange, stable: () -> Bool) -> ReadAttempt {
        var answer = TitiqReadAnswer.unanswered
        let actual = TitiqReadText(client, range, false, &answer)
        // A contradiction stands even if the field then changes or cannot
        // be read: it must not turn into an unreadable text.
        let steady = stable()
        if answer == .contradicted { return .finished(.contradicted) }
        guard steady else { return .finished(.unreadable) }
        guard let actual else { return .noText }
        return .finished(actual.utf16.count == range.length ? .text(actual) : .unreadable)
    }

    // A field that gave no usable text for the whole range is read in pieces of
    // the length it is known to answer, never splitting a surrogate pair.
    private static func readPieces(_ client: AnyObject, range: DocumentRange, text: String, limit: Int,
                                   stable: () -> Bool) -> TextRead {
        let units = Array(text.utf16)
        var parts = ""
        var start = 0
        while start < range.length {
            var end = start + min(limit, range.length - start)
            if end < range.length, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            guard end > start, stable() else { return .unreadable }
            let slice = NSRange(location: range.location + start, length: end - start)
            guard case .finished(let read) = readOnce(client, slice, stable: stable) else { return .unreadable }
            guard let part = read.string else { return read }
            parts += part
            start = end
        }
        return .text(parts)
    }

    func check(_ proof: Proof, in client: AnyObject, current: () -> Bool) -> MarkStatus {
        switch proof {
        case .mark(let span, let protection):
            return verify(client, span, protection: protection, current: current)
        case .commit(let range, let text, let selection):
            return verifyCommit(client, range: range, text: text, selection: selection,
                                current: current) == .current ? .current : .unavailable
        case .selection(let original, let protection):
            return holds(original, client, protection: protection, current: current)
        }
    }

    func verify(_ client: AnyObject, _ span: AnchoredSpan, protection initial: Protection,
                current: () -> Bool) -> MarkStatus {
        func valid() -> Bool { current() && protection == initial }
        guard valid(), !span.text.isEmpty, span.text.utf16.count == span.range.length else { return .unavailable }
        if initial == .protected {
            return Self.mark(in: client) == .value(span.range) && valid() ? .current : .unavailable
        }
        return checkAnchoredMark(client, span, current: valid)
    }

    // ClientText::ReadAtAnchor for the original commit, before and after a
    // preview. Unlike the remainder, Undo does not require a reported empty
    // mark until the preview has returned, or surrounding context support.
    func verifyCommit(_ client: AnyObject, range: DocumentRange, text: String,
                      selection: DocumentRange, documentLength: Int? = nil,
                      forRemainder: Bool = false, splitOrigin: TitiqSplitOrigin = .unknown,
                      takesHidden: Bool = false, occupied: () -> Void = {}, current: () -> Bool) -> MarkStatus {
        func valid() -> Bool { current() && protection == .normal }
        let split = forRemainder || documentLength != nil
        let required: FieldCapabilities = split ? [.selectedRange, .surroundingText] : .selectedRange
        guard valid(), capabilities.contains(required) else { return .changed }
        // A hidden report contradicts nothing but does not prove that the old
        // mark ended. Every other check still runs before the rest waits.
        var ended = true
        // Decides whether a remainder is written, waits or is dropped. An
        // unreadable caret waits unless a reported mark contradicts it.
        func target() -> MarkStatus {
            guard valid() else { return .changed }
            if split {
                if let documentLength, self.documentLength(client, current: valid) != .value(documentLength) {
                    return .changed
                }
                guard valid(), let raw = Self.queryMark(client), valid() else { return .changed }
                if TitiqSplitReport(raw) == .other {
                    occupied()
                    return .changed
                }
                ended = TitiqSplitMarkEnded(raw, splitOrigin) || (takesHidden && TitiqSplitReport(raw) == .hidden)
            }
            // Querying the last mark can itself move the insertion point.
            let caret = Self.selected(client)
            guard valid() else { return .changed }
            if caret == .unavailable { return .unavailable }
            return caret == .value(selection) ? .current : .changed
        }
        let before = target()
        guard before == .current else { return before }
        guard let actual = Self.readText(client, range: range, stable: valid).string,
              actual.utf16.elementsEqual(text.utf16) else { return .changed }
        let after = target()
        return after == .current && !ended ? .unavailable : after
    }

    enum Destination {
        case observed(Observation), unproven, occupied, rejected
    }

    func destination(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Destination {
        if let anchor = plan.anchor, let prefix = anchor.prefix {
            return remainderDestination(plan, anchor, after: prefix, client: client, current: current)
        }
        return ordinaryDestination(plan, client: client, current: current).map(Destination.observed) ?? .rejected
    }

    // The rest goes right after a verified prefix and nowhere else.
    private func remainderDestination(_ plan: WritePlan, _ anchor: WriteAnchor, after prefix: SelectedText,
                                      client: AnyObject, current: () -> Bool) -> Destination {
        guard current(), plan.writesRemainder, plan.protection == .normal,
              case .selection(let span) = plan.target, span == anchor.original, span.length == 0
        else { return .rejected }
        // End successful checks with the caret itself, never a second snapshot.
        var occupied = false
        func verify() -> MarkStatus {
            verifyCommit(client, range: prefix.range, text: prefix.text, selection: span,
                         documentLength: anchor.documentLength, forRemainder: true,
                         splitOrigin: plan.splitOrigin, takesHidden: plan.last,
                         occupied: { occupied = true }, current: current)
        }
        // Only this synchronous continuation can know that an unavailable
        // result was a transient caret failure. Never retry a write (#252).
        var status = verify()
        if status == .unavailable, plan.splitOrigin != .unknown, anchor.documentLength != nil, current() {
            status = verify()
        }
        guard current() else { return .rejected }
        switch status {
        case .current: return .observed(.normal(mark: .unavailable, selection: .value(span)))
        case .unavailable: return .unproven
        case .changed:
            if occupied { return .occupied }
            if case .value(let mark) = Self.mark(in: client), mark.length > 0 { return .occupied }
            return .rejected
        }
    }

    // Whether the selection converted is still there. Its range is compared
    // first: under protection no text but the one the user chose is read.
    func holds(_ original: SelectedText, _ client: AnyObject, protection initial: Protection,
               current: () -> Bool) -> MarkStatus {
        func stable() -> Bool { current() && protection == initial }
        guard capabilities.contains(.selectedRange), stable(),
              case .value(let range) = Self.selected(client), stable() else { return .unavailable }
        guard range == original.range else { return .changed }
        guard let text = TitiqReadText(client, range.native, false, nil), stable(),
              Self.selected(client) == .value(range), stable() else { return .unavailable }
        return text.utf16.elementsEqual(original.text.utf16) ? .current : .changed
    }

    // A write targeting a selection can be a new reconversion or a restored
    // commit. They have different evidence even though IMK receives an
    // explicit replacement in each case.
    private func canReplace(_ client: AnyObject, plan: WritePlan, span: DocumentRange,
                            current: () -> Bool) -> Bool {
        guard let anchor = plan.anchor, span == anchor.original else { return false }
        guard let text = anchor.priorText, let expected = SelectedText(range: span, text: text) else { return false }
        if let caret = anchor.priorSelection, caret != span {
            guard plan.protection == .normal, caret.length == 0 else { return false }
            return verifyCommit(client, range: span, text: text, selection: caret, current: current) == .current
        }
        return holds(expected, client, protection: plan.protection, current: current) == .current
    }

    private func ordinaryDestination(_ plan: WritePlan, client: AnyObject,
                                     current: () -> Bool) -> Observation? {
        guard current() else { return nil }
        if case .mark(let text, let selection) = plan.action,
           MarkedRange(location: selection.location, length: selection.length, in: text) == nil {
            return nil
        }
        if let suffix = plan.immediate {
            return immediateDestination(plan, suffix, client: client, current: current)
        }
        if plan.recovery != nil { return recoveryDestination(plan, client: client, current: current) }
        if plan.undoRollback != nil {
            return undoDestination(plan, client: client, current: current)
        }
        if plan.verification == .continuing {
            return continuingDestination(plan, client: client, current: current)
        }
        return observedDestination(plan, client: client, current: current)
    }

    // The rest of a split that does not wait for the host's next report.
    private func immediateDestination(_ plan: WritePlan, _ suffix: WritePlan.Continuation, client: AnyObject,
                                      current: () -> Bool) -> Observation? {
        guard current(), let raw = Self.queryMark(client), current() else { return nil }
        let none = NSRange(location: NSNotFound, length: 0)
        let report = ObservedRange.reportedMark(location: raw.location, length: raw.length)
        let selection: ObservedRange = suffix.path == .caret ? Self.selected(client) : .forbidden
        let actual: NSRange
        if case .value(let value) = selection { actual = value.native } else { actual = none }
        guard current(), TitiqSplitAllowsImmediate(suffix.path, raw, plan.anchor?.original.native ?? none,
                                                   actual) else { return nil }
        return plan.protection == .protected ? .protected(mark: report) :
            .normal(mark: report, selection: selection)
    }

    // Ordinary typing over a mark that is not reported as ended. A hidden or
    // failed report does not stop it: some fields answer so while they type.
    private func continuingDestination(_ plan: WritePlan, client: AnyObject,
                                       current: () -> Bool) -> Observation? {
        let reported = Self.mark(in: client)
        guard current(), !EditProof.noMark(reported),
              permitsContinuation(plan, reported, client, current) else { return nil }
        return plan.protection == .protected ? .protected(mark: reported)
            : .normal(mark: reported, selection: .unavailable)
    }

    // Any other write goes only where the field, observed before and after
    // the check of its target, says the same. A selection is not observed
    // again: canReplace ends by comparing it once more, with the target or
    // with the caret the replaced commit left.
    private func observedDestination(_ plan: WritePlan, client: AnyObject,
                                     current: () -> Bool) -> Observation? {
        let before = observe(client, current: current)
        let reported: ObservedRange
        let selected: ObservedRange
        switch before {
        case .normal(let mark, let selection): reported = mark; selected = selection
        case .protected(let mark): reported = mark; selected = .forbidden
        case .changed: return nil
        }
        guard current(), holdsTarget(plan, reported: reported, selected: selected, client: client, current: current)
        else { return nil }
        if case .selection = plan.target { return before }
        return current() && observe(client, current: current) == before ? before : nil
    }

    // What the field reported allows the target this write was planned for.
    // A first write does not wait for an old mark to be reported as ended.
    private func holdsTarget(_ plan: WritePlan, reported: ObservedRange, selected: ObservedRange,
                             client: AnyObject, current: () -> Bool) -> Bool {
        switch plan.target {
        case .selection(let span):
            // A re-edited selection is an explicit destination in its own
            // right. An unrelated or unavailable markedRange cannot veto it.
            if plan.verification == .undoPreview, case .value(let mark) = reported, mark.length > 0 {
                return false
            }
            return canReplace(client, plan: plan, span: span, current: current) && current()
        case .noMark:
            guard plan.verification == .initial || EditProof.noMark(reported) else { return false }
            return plan.anchor.map { selected == .value($0.original) } ?? true
        case .implicitMark(let length):
            guard case .value(let mark) = reported else { return false }
            return length > 0 && mark.length == length
        case .mark(let span):
            guard span.length > 0, case .value(let observed) = reported else { return false }
            guard let prior = plan.anchor?.priorSpan else { return span == observed }
            return verify(client, prior, protection: plan.protection, current: current) == .current
        }
    }

}
