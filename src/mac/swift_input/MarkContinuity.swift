// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// A repeated report at the start can lag several keys. Some fields
// instead report the end caret as the start. Neither justifies a move
// when the selection itself has gone with the reported range (#264).
extension Mark {
    var expectedSelection: DocumentRange? {
        guard let range, selection.end <= range.length else { return nil }
        return DocumentRange(location: range.location + selection.location, length: selection.length)
    }

    struct Continuation: Sendable {
        let selection: DocumentRange?
        let previousLengths: Set<Int>
        let provenStart: Int?

        func permits(_ report: DocumentRange, over original: DocumentRange, selected: DocumentRange?) -> Bool {
            if report.location == original.location {
                return previousLengths.contains(report.length) && (selected == nil || selected == selection)
            }
            if staysProven(report, over: original, selected: selected) { return true }
            guard report.length == original.length else { return false }
            guard let selected else { return report.location == original.end }
            return selected.length == 0 && report.location == selected.location &&
                (selected.location == original.end || selection == selected)
        }

        // The mark is still reported from where its text was last read, with
        // its own length and with the caret where the last write left it (#499).
        func staysProven(_ report: DocumentRange, over original: DocumentRange, selected: DocumentRange?) -> Bool {
            guard let selected, selected == selection, report.location == provenStart else { return false }
            return report.length == original.length || previousLengths.contains(report.length)
        }
    }

    var continuation: Continuation {
        var previous: Set<Int> = []
        if case .tracked(_, let length) = continuity { previous = length }
        return Continuation(selection: expectedSelection, previousLengths: previous, provenStart: provenStart)
    }

    mutating func recordContinuation(_ plan: WritePlan, length: Int?, reported: Int?) {
        guard let original = plan.anchor?.original, let range, plan.protection == .normal else { return }
        let tail = length.flatMap { $0 >= original.end ? $0 - original.end : nil }
        // A lagging client can advance through intermediate lengths. Forget
        // them as soon as its report catches up, or the edit changes.
        var previous: Set<Int> = []
        if let proof = plan.continuation, let reported {
            // An older, longer span could now include adjacent text.
            if reported != original.length { previous = proof.previousLengths.filter { $0 < range.length } }
            if original.length < range.length { previous.insert(original.length) }
        }
        continuity = .tracked(tail: tail, previous: previous)
    }

    // Observation can finish without a write (for example, a modifier).
    // Retire stale reports on the mark itself, beyond this key's lifetime.
    func aligned(to actual: DocumentRange) -> Mark {
        var copy = self
        if actual.location != range?.location { copy.provenStart = nil }
        copy.place = .reported(actual)
        if case .tracked(let tail, _) = continuity {
            copy.continuity = .tracked(tail: tail, previous: [])
        }
        return copy
    }

    func canResume(_ report: ObservedRange, selection: DocumentRange?) -> Bool {
        guard case .interrupted = continuity, !place.isUnreliable else { return true }
        if EditProof.noMark(report) || endsUnplaced(report) { return true }
        guard case .value(let actual) = report else { return false }
        return range == actual || staysProven(actual, selection: selection)
    }

    // Only a late key interrupted it, and no click: with no place to compare,
    // as in Office, it ends as one whose answer was lost. The next key would
    // type over it.
    func endsUnplaced(_ report: ObservedRange) -> Bool {
        guard overtyped > 0, range == nil, !questioned, !left, case .value(let actual) = report else { return false }
        return actual.length == text.utf16.count
    }

    func staysProven(_ report: DocumentRange, selection: DocumentRange?) -> Bool {
        guard let range, original == nil else { return false }
        return continuation.staysProven(report, over: range, selected: selection)
    }
}

extension Core {
    func interruptContinuation(_ mark: Mark, _ frame: InputContext) -> Step {
        if mark.overtyped > 0 { loseShown() } else { dropUnsent() }
        var interrupted = mark
        interrupted.continuity = .interrupted
        recover(interrupted)
        return discardSession(frame)
    }

    func failedWrite(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext) -> Step {
        if facts.followingFrom != nil { return stopFollowing(frame) }
        if facts.late { return lateWrite(frame) }
        if !outcome.attempted, outcome != .protectionChanged, holdsUnsent {
            // A letter waits with the others. Another key does so once.
            if frame.key?.isLetter == true || unsent?.refuse() == true { return scheduleUnsent(frame) }
        }
        dropUnsent()
        if let mark = phase.mark {
            // An implicit replacement was refused. Do not let the next
            // recovery commit the range which just displaced this one.
            if outcome == .notAttempted, plan.verification == .continuing, mark.range != nil {
                return interruptContinuation(mark, frame)
            }
            recover(mark)
        }
        return discardSession(frame)
    }

    func acceptsContinuation(_ mark: Mark, _ report: ObservedRange) -> Bool {
        guard let original = mark.range, case .value(let actual) = report else { return true }
        facts.reportedLength = actual.length
        if actual == original {
            if !mark.continuation.previousLengths.isEmpty { reconciled(mark.aligned(to: actual)) }
            return true
        }
        let selection = facts.selection
        if mark.continuation.permits(actual, over: original, selected: selection) {
            return true
        }
        // Inserting text before the composition shifts its bounds, caret and
        // document end together. Retain the original reading only in that case.
        guard facts.privacy == .normal, actual.length == original.length, let length = facts.documentLength,
              case .tracked(let tail?, _) = mark.continuity, length - actual.end == tail, selection != nil
        else { return false }
        let shifted = mark.aligned(to: actual)
        guard shifted.expectedSelection == selection else { return false }
        facts.shiftedMark = true
        reconciled(shifted)
        return true
    }
}

extension HostAdapter {
    // Check again at the permit boundary. Do not relocate after conversion.
    func permitsContinuation(_ plan: WritePlan, _ report: ObservedRange, _ client: AnyObject,
                             _ current: () -> Bool) -> Bool {
        if case .implicitMark(let length) = plan.target, case .commit = plan.action,
           case .value(let actual) = report {
            return length == nil || actual.length == length
        }
        guard case .mark(let original) = plan.target, case .value(let actual) = report,
              actual != original else { return true }
        guard let proof = plan.continuation else { return false }
        if plan.protection == .protected || !capabilities.contains(.selectedRange) {
            return proof.permits(actual, over: original, selected: nil)
        }
        guard current(),
              case .value(let selection) = Self.selected(client), current(),
              proof.permits(actual, over: original, selected: selection)
        else { return false }
        return Self.mark(in: client) == report && current()
    }
}
