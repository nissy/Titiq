// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqBridge

enum MarkStatus { case current, changed, unavailable }

// withheld: the mark was taken by its place, its text not answered.
private struct AnchoredResult {
    let status: MarkStatus
    var observation: Observation?
    var withheld = false
}

extension HostAdapter {
    // CheckAnchoredMark. In particular, a failed read is not proof the
    // application changed the text. Never retry that read at a new location.
    func checkAnchoredMark(_ client: AnyObject, _ span: AnchoredSpan, withheld: WithheldText = .unproven,
                           proven: (DocumentRange) -> Void = { _ in }, current: () -> Bool) -> MarkStatus {
        let result = anchoredStatus(client, span, withheld: withheld, current: current)
        if !result.withheld, case .normal(.value(let report), _) = result.observation { proven(report) }
        return result.status
    }

    // A mark visibly elsewhere is rejected before the selection is read.
    private func anchoredStatus(_ client: AnyObject, _ span: AnchoredSpan, withheld: WithheldText = .unproven,
                                current: () -> Bool) -> AnchoredResult {
        func valid() -> Bool { current() && protection == .normal }
        let range = span.range
        guard valid(), range.length > 0, range.length == span.text.utf16.count,
              capabilities.contains(.selectedRange)
        else { return AnchoredResult(status: .unavailable) }
        let report = Self.mark(in: client)
        guard valid() else { return AnchoredResult(status: .unavailable) }
        if EditProof.noMark(report) { return AnchoredResult(status: .changed) }
        guard case .value(let actual) = report else { return AnchoredResult(status: .unavailable) }
        if !span.placed(actual) { return AnchoredResult(status: .changed) }
        guard case .value(let selection) = Self.selected(client), valid()
        else { return AnchoredResult(status: .unavailable) }
        if !span.identified(actual, selection: selection) { return AnchoredResult(status: .changed) }
        let read = Self.readMark(client, range: range, text: span.text, knownLength: span.knownLength,
                                 stable: { valid() && Self.selected(client) == .value(selection) && valid() })
        let observation = Observation.normal(mark: report, selection: .value(selection))
        guard valid(), Self.mark(in: client) == report, valid() else { return AnchoredResult(status: .unavailable) }
        guard let result = read.string else {
            let placed = accepts(withheld, client: client, current: valid) && read == .unreadable && actual == range
                && Self.selected(client) == .value(selection) && valid()
            return Self.withheldStatus(placed: placed, observation)
        }
        guard result.utf16.elementsEqual(span.text.utf16) else { return AnchoredResult(status: .changed) }
        return AnchoredResult(status: .current, observation: observation)
    }

    private func accepts(_ withheld: WithheldText, client: AnyObject, current: () -> Bool) -> Bool {
        switch withheld {
        case .unproven: return false
        case .acceptsWrittenPlace: return true
        case .acceptsSilentField: return isSilent(client, current: current)
        }
    }

    private func isSilent(_ client: AnyObject, current: () -> Bool) -> Bool {
        guard capabilities.contains(.surroundingText) else { return false }
        switch documentLength(client, current: current) {
        case .value(0), .unavailable: return true
        case .value, .absent, .forbidden: return false
        }
    }

    // A mark whose text was withheld: accepted only at the exact place it was
    // written, with the selection still identifying it after the read, and no
    // text named for another range (#435).
    private static func withheldStatus(placed: Bool, _ observation: Observation) -> AnchoredResult {
        placed ? AnchoredResult(status: .current, observation: observation, withheld: true)
            : AnchoredResult(status: .unavailable)
    }

    // ResolveProtectedMark. There is no document or selection access here.
    // The application may have edited a mark that is in doubt.
    static func resolveProtectedMark(_ report: ObservedRange, query: RecoveryQuery) -> RecoveryResult {
        if EditProof.noMark(report) { return .ended(report) }
        guard case .value(let span) = report, span == query.mark.range,
              span.length == query.mark.text.utf16.count else { return .unresolved }
        if query.mark.anchoring == .doubted {
            return query.interrupted ? .endProtected(span) : .unresolved
        }
        let held = HeldText(range: span, text: query.mark.text, knownLength: nil)
        return .commit(query.mark.text, replacing: span, held: held, observed: .protected(mark: report))
    }

    // Ends a mark that has no place to name (MarkEnding). The same rule while
    // protection lasts and once it has ended: reading the text at a reported
    // place could copy what stands next to the mark.
    static func finishUnplaced(_ report: ObservedRange, query: RecoveryQuery) -> RecoveryResult {
        if EditProof.noMark(report) { return .ended(report) }
        let mark = query.mark
        switch mark.ending(in: query.scene(report)) {
        case .released: return .released
        case .elsewhere: return .interrupted
        case .named, .held: return .unresolved
        case .overMark:
            // A key that would not replace the mark leaves it as it is.
            guard !query.interrupted || query.replacing || query.last || mark.place.isUnreliable
            else { return .unresolved }
            return .commit(mark.text, replacing: nil, held: nil,
                           observed: query.protection == .protected ? .protected(mark: report)
                               : .normal(mark: report, selection: .forbidden))
        }
    }

    func resolve(_ query: RecoveryQuery, client: AnyObject, current: () -> Bool) -> RecoveryResult {
        func valid() -> Bool { current() && protection == query.protection }
        guard valid() else { return .interrupted }
        let unplaced = query.mark.unplaced != .never
        let needsReport = unplaced || query.protection == .protected || query.interrupted
        let report = needsReport ? Self.mark(in: client) : .unavailable
        guard valid() else { return .interrupted }
        // An interrupted key cannot rely on a mark that disappeared from
        // view, including one that had no known origin under protection.
        if query.typing, case .value(let first) = query.initialReport,
           first.length > 0, report != query.initialReport, !EditProof.noMark(report) { return .interrupted }
        guard query.mark.canResume(report, selection: query.selection) else { return .interrupted }
        if unplaced { return Self.finishUnplaced(report, query: query) }
        if query.protection == .protected { return Self.resolveProtectedMark(report, query: query) }
        if let result = finishProvenMark(query, report, client: client, current: valid) { return result }
        // The proven start alone lets nothing else be written.
        guard query.mark.canResume(report, selection: nil) else { return .interrupted }
        let result = finishInterruptedMark(query, report, client: client, current: valid)
        guard valid() else { return .interrupted }
        guard case .unresolved = result, query.typing else { return result }
        return separateTarget(query, report, client: client, current: valid)
    }

    // Reported from the start seen when its text was last read, not from its
    // own range: only that range, where the text was read, is named, and
    // only while it still reads as ours (#499).
    func finishProvenMark(_ query: RecoveryQuery, _ report: ObservedRange, client: AnyObject,
                          current: () -> Bool) -> RecoveryResult? {
        let old = query.mark
        guard query.protection == .normal, case .value(let actual) = report, let range = old.range, actual != range,
              capabilities.contains([.selectedRange, .surroundingText]),
              case .value(let selection) = Self.selected(client), current(),
              old.staysProven(actual, selection: selection) else { return nil }
        let read = Self.readMark(client, range: range, text: old.text, knownLength: old.knownLength,
                                 stable: { current() && Self.selected(client) == .value(selection) && current() })
        guard let text = read.string, text.utf16.elementsEqual(old.text.utf16), current() else { return nil }
        let held = HeldText(range: range, text: old.text, knownLength: old.knownLength)
        return .commit(old.text, replacing: range, held: held,
                       observed: .normal(mark: report, selection: .value(selection)))
    }

    private func finishInterruptedMark(_ query: RecoveryQuery, _ report: ObservedRange,
                                       client: AnyObject, current: () -> Bool) -> RecoveryResult {
        let old = query.mark
        let canSelect = capabilities.contains(.selectedRange)
        if query.interrupted {
            if EditProof.noMark(report) { return .ended(report) }
            guard case .value = report, canSelect || old.endsUnplaced(report) else { return .unresolved }
        }
        if old.anchored, let result = finishAnchoredMark(query, client: client, current: current) {
            return result
        }
        guard canSelect else {
            if let ended = endedMeanwhile(query, client: client, current: current) { return ended }
            return .commit(old.text, replacing: nil, held: nil,
                           observed: .normal(mark: .forbidden, selection: .forbidden))
        }
        let selection = query.interrupted ? Self.selected(client)
            : query.selection.map(ObservedRange.value) ?? .unavailable
        guard current() else { return .interrupted }
        return Self.resolveComposition(query, client: client, selection: selection, current: current)
    }

    // An anchored mark is checked where it was proven. Only a change seen
    // during an interruption goes on to place it anew (nil); one that could
    // not be read stays unresolved.
    private func finishAnchoredMark(_ query: RecoveryQuery, client: AnyObject,
                                    current: () -> Bool) -> RecoveryResult? {
        let old = query.mark
        guard capabilities.contains(.selectedRange), let range = old.range else { return .unresolved }
        let result = anchoredStatus(client, old.span(at: range), withheld: .acceptsSilentField, current: current)
        guard current() else { return .interrupted }
        switch result.status {
        case .unavailable: return .unresolved
        case .changed: return query.interrupted ? nil : .unresolved
        case .current:
            let text = query.interrupted ? old.original?.text ?? old.text : old.text
            guard let observation = result.observation else { return .unresolved }
            let held = HeldText(range: range, text: old.text, knownLength: old.knownLength, withheld: result.withheld)
            let named = Self.names(query, client)
            guard current() else { return .unresolved }
            return .commit(text, replacing: named ? range : nil, held: held, observed: observation)
        }
    }

    // ResolveComposition. An end-caret report is not a new origin. Keep the
    // exact original range until the independent selection proves otherwise.
    private static func resolveComposition(_ query: RecoveryQuery, client: AnyObject,
                                           selection: ObservedRange, current: () -> Bool) -> RecoveryResult {
        let report = mark(in: client)
        return withoutActuallyEscaping(current) { current in
            CompositionProbe(query: query, client: client, report: report, selection: selection,
                             current: current).resolve()
        }
    }

    // newTypingTarget. Even a verified range must be distinct from both the
    // abandoned edit and a real application mark covering the new selection.
    static func newTypingTarget(_ query: RecoveryQuery, client: AnyObject,
                                current: () -> Bool) -> TypingTarget? {
        guard query.interrupted, let origin = query.mark.range,
              current(), TitiqSupportsReplacement(client), current() else { return nil }
        let report = mark(in: client)
        guard current(), case .value(let selection) = selected(client), current() else { return nil }
        func overlaps(_ span: DocumentRange) -> Bool {
            selection.location < span.end && selection.end > span.location
        }
        if overlaps(origin) { return nil }
        if case .value(let span) = report, span.length > 0, overlaps(span),
           !(span.location == origin.end && span.length == origin.length) { return nil }
        let text = selection.length == 0 ? "" : readText(client, range: selection, stable: current).string
        guard let text, current() else { return nil }
        return TypingTarget(range: selection, text: text, report: report)
    }

    func matchesTypingTarget(_ target: TypingTarget, client: AnyObject, current: () -> Bool) -> Bool {
        func valid() -> Bool { current() && protection == .normal }
        guard valid(), TitiqSupportsReplacement(client), valid(),
              Self.mark(in: client) == target.report, valid(),
              Self.selected(client) == .value(target.selection), valid() else { return false }
        if target.range.length == 0 { return true }
        guard let text = Self.readText(client, range: target.range, stable: {
            valid() && Self.selected(client) == .value(target.range) && valid()
        }).string else { return false }
        return text.utf16.elementsEqual(target.text.utf16) && valid()
    }

    // endProtectedMark may insert only an empty string at the end, never
    // over the mark. HostAdapter.apply must then observe a zero-length mark.
    private static func endProtectedMark(_ span: DocumentRange, plan: WritePlan,
                                         client: AnyObject, current: () -> Bool) -> Observation? {
        guard plan.protection == .protected, case .commit("") = plan.action,
              case .selection(let caret) = plan.target, caret.location == span.end, caret.length == 0,
              TitiqSupportsReplacement(client), current(),
              mark(in: client) == .value(span), current() else { return nil }
        return .protected(mark: .value(span))
    }

    // The permit is issued only after the last ownership and range check.
    func recoveryDestination(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Observation? {
        guard current(), let recovery = plan.recovery else { return nil }
        switch recovery {
        case .preserve(let typing), .insert(let typing):
            return splitDestination(typing, plan: plan, client: client, current: current)
        case .typing(let target):
            guard plan.target == .selection(target.range),
                  matchesTypingTarget(target, client: client, current: current) else { return nil }
            return .normal(mark: target.report, selection: .value(target.selection))
        case .endProtected(let span):
            return Self.endProtectedMark(span, plan: plan, client: client, current: current)
        case .finish(let expected, let held, _):
            return Self.finishDestination(expected, held: held, plan: plan, client: client, current: current)
        }
    }

    // A recovery that finishes a mark writes only where it observed the
    // mark and the selection, and over the text it read there (HeldText).
    static func finishDestination(_ expected: Observation, held: HeldText?, plan: WritePlan,
                                  client: AnyObject, current: () -> Bool) -> Observation? {
        switch expected {
        case .normal(.forbidden, .forbidden): break
        case .normal(let report, .forbidden), .protected(let report):
            guard mark(in: client) == report, current() else { return nil }
        case .normal(let report, let selection):
            guard selected(client) == selection, current(),
                  mark(in: client) == report, current() else { return nil }
            if let held {
                guard matchesReplacement(held, expected: expected,
                                         plan: plan, client: client, current: current) else { return nil }
            }
        case .changed: return nil
        }
        return expected
    }
}

// One recovery's reading of the field, used only within resolveComposition:
// the mark and selection it read first, and whether they still say the same
// after each read (#360).
@MainActor
private struct CompositionProbe {
    let query: RecoveryQuery
    let client: AnyObject
    let report: ObservedRange
    let selection: ObservedRange
    let current: () -> Bool

    var shown: String { query.mark.text }
    var missing: RecoveryResult { EditProof.noMark(report) ? .ended(report) : .unresolved }

    func stable() -> Bool {
        current() && HostAdapter.selected(client) == selection && current()
            && HostAdapter.mark(in: client) == report && current()
    }

    func read(_ range: DocumentRange) -> TextRead {
        HostAdapter.readMark(client, range: range, text: shown, stable: current)
    }

    // A text read from a range is written back over that same span, named or
    // as the mark there.
    func finish(_ text: String, at replacement: DocumentRange? = nil, read: DocumentRange? = nil) -> RecoveryResult {
        let held = (replacement ?? read).map { HeldText(range: $0, text: text, knownLength: nil) }
        return .commit(text, replacing: replacement, held: held, observed: .normal(mark: report, selection: selection))
    }

    func resolve() -> RecoveryResult {
        let count = shown.utf16.count
        var start = query.mark.range?.location
        let marked: DocumentRange?
        if case .value(let span) = report, span.length > 0 { marked = span } else { marked = nil }
        let caret: DocumentRange?
        if case .value(let span) = selection { caret = span } else { caret = nil }
        guard stable() else { return missing }
        if marked == nil && (query.interrupted || (caret?.length ?? 0) > 0) {
            return missing
        }
        if let marked, let caret, marked.location < caret.location, caret.end <= marked.end,
           start != marked.location {
            if let result = movedIntoOriginal(marked) { return result }
            start = marked.location
        }
        let length = marked?.length ?? count
        guard let start else {
            return !query.interrupted && length == count ? finish(shown) : missing
        }
        guard let range = DocumentRange(location: start, length: length) else {
            return missing
        }
        let offset = marked != nil && marked?.location != start
        if let marked, offset, query.interrupted {
            return shifted(marked, caret: caret, range: range)
        }
        return readPlaced(range, marked: marked, caret: caret, offset: offset)
    }

    // The text where the mark was placed, once the mark and the caret are
    // both inside that range.
    private func readPlaced(_ range: DocumentRange, marked: DocumentRange?, caret: DocumentRange?,
                            offset: Bool) -> RecoveryResult {
        if let marked, !(range.location...range.end).contains(marked.location) {
            return missing
        }
        if let caret, caret.location < range.location || caret.end > range.end {
            return missing
        }
        let actual = read(range)
        guard stable(), actual != .contradicted else { return missing }
        if let actual = actual.string, query.mark.overtyped > 0, actual != shown {
            // The application typed over it: what reads there is its own.
            return .ended(.absent)
        }
        if let actual = actual.string { return finish(actual, at: marked == nil || offset ? range : nil, read: range) }
        if query.interrupted { return .unresolved }
        return range.length == shown.utf16.count ? finish(shown) : missing
    }

    // The mark moved inside its original range: the original text is kept
    // only if that range still shows it. Nil places the mark where it is.
    private func movedIntoOriginal(_ marked: DocumentRange) -> RecoveryResult? {
        guard let original = query.mark.range, marked.length == shown.utf16.count,
              original.location < marked.location, marked.location < original.end else { return nil }
        let previous = read(original)
        guard stable(), previous != .contradicted else { return missing }
        if let previous = previous.string, previous.utf16.elementsEqual(shown.utf16) {
            return finish(previous, at: original)
        }
        return nil
    }

    // An interruption shifted the mark: the text is taken from the original
    // place if it is still there, or else from where the mark moved.
    private func shifted(_ marked: DocumentRange, caret: DocumentRange?, range: DocumentRange) -> RecoveryResult {
        guard let caret, marked.location == caret.location, caret.length == 0,
              range.length == shown.utf16.count else { return .unresolved }
        let original = read(range)
        guard stable(), original != .contradicted else { return .unresolved }
        if let original = original.string, original.utf16.elementsEqual(shown.utf16) {
            return finish(original, at: range)
        }
        guard let moved = read(marked).string,
              stable(), moved.utf16.elementsEqual(shown.utf16) else { return .unresolved }
        return finish(moved, at: marked)
    }
}
