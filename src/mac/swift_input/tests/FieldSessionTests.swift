// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// What Core's field session keeps across fields (FieldSession, #346, #353,
// #360): a released field leaves nothing, a field left keeps its mark while
// it is there, and coming back takes the mark back.

// Core's side of a release (Core.releaseField): the field is gone, so
// nothing is read, written or run. Another field's suspended mark stays,
// and the next field starts from a reset, with none of the old reading.
extension OwnershipTests {
    @Test(arguments: [false, true])
    func releasedFieldLeavesNothingBehind(live: Bool) throws {
        let rig = try CoreRig(live: live)
        let first = rig.document
        try rig.key(.character, scriptedReply("にほん", live: live))
        let gone = FakeDocument()
        try rig.activate(gone, deactivateFirst: false)
        try rig.key(.character, scriptedReply("とうきょう", candidates: samplePage(.conversion, ["東京"], focus: 0),
                                                live: live))
        try #require(gone.markedText == "とうきょう")
        try #require(rig.core.holdsCandidates)
        rig.clearLog()
        let reads = (gone.textReads, gone.selectedRangeReads)
        rig.executor.release(retaken: { false })
        #expect(rig.log.isEmpty && rig.writes.isEmpty && rig.session.requests.isEmpty)
        #expect(gone.textReads == reads.0 && gone.selectedRangeReads == reads.1)
        #expect(rig.core.owner == nil && !rig.core.active && rig.core.phase.mark == nil)
        #expect(rig.core.reservation == nil)
        #expect(!rig.core.holdsCandidates, "the list's reply goes with the field")

        let next = FakeDocument()
        try rig.activate(next)
        #expect(rig.log.filter { $0 == .reset }.count == 1, "\(rig.log)")
        try rig.key(.character, scriptedReply("い", live: live), character: "i")
        #expect(next.text == "前い後" && next.markedText == "い")
        #expect(gone.text == "前とうきょう後")

        try rig.activate(first)
        guard case .recovering(let mark) = rig.core.phase else {
            Issue.record("lost the other field's mark \(rig.core.phase)")
            return
        }
        #expect(mark.text == "にほん")
    }

    // A field left by a deactivation and gone afterwards: the next field's
    // activation keeps no mark for it. A field still there keeps its mark.
    @Test(arguments: [false, true])
    func aFieldGoneAfterItsDeactivationKeepsNoMark(gone: Bool) throws {
        let rig = try CoreRig()
        let first = rig.owner.field
        try rig.key(.character, scriptedReply("にほん"))
        try rig.deactivate()
        try #require(rig.core.phase.mark != nil)
        if gone { rig.holding.goneFields.insert(first) }
        try rig.activate(FakeDocument("次欄"), deactivateFirst: false)
        #expect((rig.core.interruptedMark(first) == nil) == gone)
    }

    // A repeated activation of the same field, which Core ends early, still
    // drops the mark of another field that went away.
    @Test func aRepeatedActivationDropsTheMarkOfAFieldThatWentAway() throws {
        let rig = try CoreRig()
        let first = rig.owner.field
        try rig.key(.character, scriptedReply("にほん"))
        let second = FakeDocument("次欄")
        try rig.activate(second, deactivateFirst: false)
        try #require(rig.core.interruptedMark(first) != nil)
        rig.holding.goneFields.insert(first)
        try rig.notify(.activate(rig.owner, live: rig.liveFields))
        #expect(rig.core.interruptedMark(first) == nil)
    }

    // Coming back to a field from another takes its mark back: none of it is
    // kept for a later return, which would otherwise bring back a mark
    // already resolved (#353, #360). The control: the mark is kept while the
    // field is away. A field reactivated without another in between is
    // `Arrival.returning`, which keeps the mark in the stage instead.
    @Test func comingBackFromAnotherFieldTakesItsMarkBack() throws {
        let rig = try CoreRig()
        let first = rig.document, field = rig.owner.field
        try rig.key(.character, scriptedReply("にほん"))
        try rig.activate(FakeDocument("次欄"))
        try #require(rig.core.interruptedMark(field)?.text == "にほん")
        try rig.activate(first)
        guard case .recovering(let mark) = rig.core.phase else {
            Issue.record("the field came back without its mark: \(rig.core.phase)")
            return
        }
        #expect(mark.text == "にほん")
        #expect(rig.core.interruptedMark(field) == nil, "the mark is the field's again, not a copy kept aside")
    }
}
