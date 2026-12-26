// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqBridge
import TitiqSplitMark

// A key that commits one word and begins the next, in a field whose reported
// places cannot be relied on (Core.splitsUnnamed): neither part names one.
extension HostAdapter {
    // The first part of an unnamed split goes over the mark only while it is
    // reported as the key found it: one that moved since is another (#264).
    func unnamedPrefix(_ plan: WritePlan, over report: ObservedRange, client: AnyObject,
                       current: () -> Bool) -> Destination {
        guard current(), plan.protection == .normal, case .commit = plan.action, !EditProof.noMark(report),
              Self.mark(in: client) == report, current() else { return .rejected }
        return .observed(.normal(mark: report, selection: .unavailable))
    }

    // The rest goes to the caret the first part left. It is dropped where the
    // application selected a text since (#174, #284), and waits where a mark
    // is still shown: the first part was refused (#215).
    func unnamedRest(_ plan: WritePlan, client: AnyObject, current: () -> Bool) -> Destination {
        guard current(), plan.protection == .normal, case .mark(let text, let selection) = plan.action,
              MarkedRange(location: selection.location, length: selection.length, in: text) != nil,
              let raw = Self.queryMark(client), current() else { return .rejected }
        let report = ObservedRange.reportedMark(location: raw.location, length: raw.length)
        if TitiqSplitReport(raw) == .other { return .occupied(.normal(mark: report, selection: .unavailable)) }
        let caret = Self.selected(client)
        guard current() else { return .rejected }
        if case .value(let range) = caret, range.length > 0 { return .rejected }
        return .observed(.normal(mark: report, selection: caret))
    }
}
