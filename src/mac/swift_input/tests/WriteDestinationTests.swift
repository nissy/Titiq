// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqSplitMark
@testable import TitiqInput

// The last look at a field before a write (HostAdapter.destination, apply):
// what the field changes while Titiq checks it stops the write, so nothing
// goes where the text no longer is (#360).
@MainActor
struct WriteDestinationTests {
    private let document = FakeDocument("前かり後", selection: 3..<3)
    private var client: DocumentClient { DocumentClient(document) }
    private var host: HostAdapter {
        HostAdapter(capabilities: document.capabilities) { [document] in document.secure }
    }

    private func range(_ location: Int, _ length: Int) throws -> DocumentRange {
        try #require(DocumentRange(location: location, length: length))
    }

    private func plan(_ target: WriteTarget, _ anchor: WriteAnchor? = nil, commit: String = "仮") -> WritePlan {
        WritePlan(token: StageScript.token(), ordinal: WriteOrdinal(1), protection: .normal,
                  target: target, action: .commit(commit), anchor: anchor)
    }

    private func observed(_ plan: WritePlan) -> Bool {
        if case .observed = host.destination(plan, client: client, current: { true }) { return true }
        return false
    }

    // The caret moves once the marked text was read and found the same: the
    // field is no longer the one that was checked.
    @Test(arguments: [false, true])
    func aFieldThatChangesAfterItsTextWasReadIsNotWritten(changes: Bool) throws {
        document.reportedMark = .value(try range(1, 2))
        let anchor = WriteAnchor(original: try range(1, 2), documentLength: nil, commitCursorOffset: 0,
                                 priorText: "かり")
        if changes {
            let moved = try range(1, 0)
            document.onMarkRead = { [unowned document] in
                if document.textReads > 0 { document.reportedSelection = .value(moved) }
            }
        }
        #expect(observed(plan(.mark(try range(1, 2)), anchor)) == !changes)
        #expect(document.textReads > 0, "the control: the marked text was read")
    }

    // A mark known only by its length is the one written over only if the
    // reported one is as long.
    @Test func anUnplacedMarkIsMatchedByItsLength() throws {
        document.reportedMark = .value(try range(1, 2))
        #expect(observed(plan(.implicitMark(length: 2))))
        #expect(!observed(plan(.implicitMark(length: 3))))
        // A mark of no length is none, even where none is expected.
        document.reportedMark = .value(try range(1, 0))
        #expect(!observed(plan(.implicitMark(length: 0))))
    }

    enum Change: CaseIterable { case none, mark, protection }

    // The length of the document is read last, and the field can change
    // within that read: the permit is asked only if the mark and the
    // protection are still as they were.
    @Test(arguments: Change.allCases)
    func aChangeWhileTheLengthIsReadAsksNoPermit(change: Change) throws {
        document.reportedMark = .value(try range(1, 2))
        var plan = plan(.mark(try range(1, 2)),
                        WriteAnchor(original: try range(1, 2), documentLength: document.length,
                                    commitCursorOffset: 0, priorText: "かり"), commit: "か")
        plan.verification = .continuing
        plan.split = try StageScript.suffix()
        let client = client
        let elsewhere = try range(0, 2)
        client.queried = { [unowned document] query in
            guard query == .length else { return }
            switch change {
            case .none: break
            case .mark: document.reportedMark = .value(elsewhere)
            case .protection: document.secure = true
            }
        }
        var asked = 0
        let outcome = host.apply(plan, to: client, current: { true }, issue: { _ in
            asked += 1
            return .rejected
        })
        #expect(asked == (change == .none ? 1 : 0))
        #expect(outcome == (change == .protection ? .protectionChanged : .notAttempted))
    }

    // A change of length stops the prefix before it can remove the rest (#348).
    @Test(arguments: [false, true], [false, true])
    func aSplitInADocumentOfAnotherLengthKeepsTheWholeMark(live: Bool, changes: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("かりん", live: live))
        rig.clearLog()
        if changes { rig.beforeWrite = { $0.document.reportedLength = 99 } }
        try rig.key(.character, scriptedReply("りん", commit: "か", live: live))
        let first = try #require(rig.outcomes.first)
        if case .prefix = first { #expect(!changes) } else { #expect(changes && first == .unproven) }
        #expect(rig.log.filter { $0 == .mark }.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == (changes ? 0 : 1))
        #expect(rig.document.text == "前かりん後")
        #expect(rig.document.markedText == (changes ? "かりん" : "りん"))
        try rig.key(.return, scriptedReply("", commit: "りん", live: live))
        #expect(rig.document.text == "前かりん後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == (changes ? 1 : 2))
    }
}
