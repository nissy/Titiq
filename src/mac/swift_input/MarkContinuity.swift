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

    mutating func recordTail(_ plan: WritePlan, length: Int?) {
        guard let original = plan.anchor?.original, let length, length >= original.end,
              range != nil, plan.protection == .normal else { return }
        continuity = .trailing(length - original.end)
    }

    func canResume(_ report: ObservedRange) -> Bool {
        guard case .interrupted = continuity else { return true }
        if EditProof.noMark(report) { return true }
        guard case .value(let actual) = report else { return false }
        return range == actual
    }

    static func compatible(_ report: DocumentRange, with original: DocumentRange,
                           expected: DocumentRange?, selected: DocumentRange?) -> Bool {
        if report.location == original.location { return expected != nil && selected == expected }
        guard report.length == original.length else { return false }
        // Under protection only the established end-caret convention can be checked.
        guard let selected else { return report.location == original.end }
        return selected.length == 0 && report.location == selected.location &&
            (original.location...original.end).contains(selected.location)
    }
}

extension Core {
    func failedWrite(_ plan: WritePlan, _ outcome: WriteOutcome, _ frame: InputContext) -> Step {
        if facts.followingFrom != nil { return stopFollowing(frame) }
        if var mark = phase.mark {
            // An implicit replacement was refused. Do not let the next
            // recovery commit the range which just displaced this one.
            if outcome == .notAttempted, plan.verification == .continuing, mark.range != nil {
                mark.continuity = .interrupted
            }
            recover(mark)
        }
        return discardSession(frame)
    }

    func acceptsContinuation(_ mark: Mark, _ report: ObservedRange) -> Bool {
        guard let original = mark.range, case .value(let actual) = report, actual != original else { return true }
        let selection = facts.selection
        if Mark.compatible(actual, with: original, expected: mark.expectedSelection, selected: selection) {
            return true
        }
        // Inserting text before the composition shifts its bounds, caret and
        // document end together. Retain the original reading only in that case.
        guard facts.privacy == .normal, actual.length == original.length, let length = facts.documentLength,
              case .trailing(let tail) = mark.continuity, length - actual.end == tail, selection != nil
        else { return false }
        var shifted = mark
        shifted.range = actual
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
        guard case .mark(let original) = plan.target, case .value(let actual) = report,
              actual != original else { return true }
        if plan.protection == .protected {
            return Mark.compatible(actual, with: original, expected: nil, selected: nil)
        }
        guard capabilities.contains(.selectedRange), current(),
              case .value(let selection) = Self.selected(client), current(),
              Mark.compatible(actual, with: original, expected: plan.continuingSelection, selected: selection)
        else { return false }
        return Self.mark(in: client) == report && current()
    }
}
