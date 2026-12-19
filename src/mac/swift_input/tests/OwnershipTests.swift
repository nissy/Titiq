// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// #346: which input holds the field when the previous one's field went away
// without a deactivation. The holders stand for InputDriver: `Seat` is the
// field IMK's activation claims (claims/beginActivation), `switching` the
// serial of each holder's latest activation or deactivation.
@MainActor
struct OwnershipTests {
    @MainActor
    final class Seat {
        weak var holder: Holder?
        weak var field: AnyObject?
        var log: [String] = []
    }

    @MainActor
    final class Holder: OwnershipHolder {
        let name: String
        let ownership: Ownership<Holder>
        let seat: Seat
        weak var field: AnyObject?
        var switching = 0
        // Runs inside leave or release, once: a nested IMK call.
        var nested: (() -> Void)?

        init(_ name: String, _ ownership: Ownership<Holder>, _ seat: Seat) {
            self.name = name
            self.ownership = ownership
            self.seat = seat
        }

        @discardableResult
        func activate(_ sender: AnyObject) -> Bool {
            switching += 1
            seat.holder = self
            seat.field = sender
            let serial = switching
            let current = { [unowned self] in
                switching == serial && seat.holder === self && seat.field === sender
            }
            guard ownership.take(self, sender, current: current) else { return false }
            field = sender
            return true
        }

        func deactivate() {
            guard seat.holder === self else { return }
            switching += 1
            seat.holder = nil
            seat.field = nil
            if let field { leave(field) }
        }

        func leave(_ field: AnyObject) {
            guard ownership.active === self else { return }
            seat.log.append("leave \(name)")
            ownership.end(self)
            runNested()
        }

        func abandon() {
            guard ownership.active === self else { return }
            seat.log.append("release \(name)")
            ownership.end(self)
            runNested()
        }

        private func runNested() {
            let run = nested
            nested = nil
            run?()
        }
    }

    @MainActor
    struct World {
        let ownership = Ownership<Holder>()
        let seat = Seat()
        let first: Holder, second: Holder, third: Holder
        init() {
            first = Holder("A", ownership, seat)
            second = Holder("B", ownership, seat)
            third = Holder("C", ownership, seat)
        }
    }

    // A holds a field. It stays, or goes away without a deactivation. B
    // either had no field yet, or held another one before A took over.
    @Test(arguments: [false, true], [false, true])
    func theNextInputHoldsWhateverHappenedToThePreviousField(released: Bool, bHadField: Bool) {
        let world = World()
        let earlier = NSObject(), next = NSObject()
        if bHadField { #expect(world.second.activate(earlier)) }
        var kept: NSObject?
        autoreleasepool {
            let field = NSObject()
            #expect(world.first.activate(field))
            if !released { kept = field }
        }
        world.seat.log.removeAll()
        #expect(world.second.activate(next))
        #expect(world.ownership.active === world.second)
        #expect(world.seat.log == [released ? "release A" : "leave A"])
        withExtendedLifetime(kept) {}
    }

    // A comes back in another field after its own field went away.
    @Test func theSameInputHoldsAnotherFieldAfterItsOwnWentAway() {
        let world = World()
        autoreleasepool { #expect(world.first.activate(NSObject())) }
        let next = NSObject()
        #expect(world.first.activate(next))
        #expect(world.ownership.active === world.first && world.first.field === next)
        #expect(world.seat.log == ["release A"])
    }

    // The same field activated again ends nothing.
    @Test func theSameFieldAgainEndsNothing() {
        let world = World()
        let field = NSObject()
        #expect(world.first.activate(field))
        #expect(world.first.activate(field))
        #expect(world.ownership.active === world.first && world.seat.log.isEmpty)
    }

    // While A is ended, C is activated, and may leave again at once. B's
    // older activation never revives, whether A's field was there or not.
    @Test(arguments: [false, true], [false, true])
    func aNestedActivationWinsOverTheOneItInterrupted(released: Bool, cLeaves: Bool) {
        let world = World()
        let other = NSObject(), next = NSObject()
        var kept: NSObject?
        autoreleasepool {
            let field = NSObject()
            #expect(world.first.activate(field))
            if !released { kept = field }
        }
        world.first.nested = {
            #expect(world.third.activate(other))
            if cLeaves { world.third.deactivate() }
        }
        #expect(!world.second.activate(next))
        #expect(world.second.field == nil)
        #expect(world.ownership.active === (cLeaves ? nil : world.third))
        withExtendedLifetime(kept) {}
    }
}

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
        try rig.key(.character, scriptedReply("とうきょう", live: live))
        try #require(gone.markedText == "とうきょう")
        rig.clearLog()
        let reads = (gone.textReads, gone.selectedRangeReads)
        rig.executor.leave()
        rig.core.releaseField()
        #expect(rig.log.isEmpty && rig.writes.isEmpty && rig.session.requests.isEmpty)
        #expect(gone.textReads == reads.0 && gone.selectedRangeReads == reads.1)
        #expect(rig.core.owner == nil && !rig.core.active && rig.core.phase.mark == nil)
        #expect(rig.core.reservation == nil)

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
}

// A temporary mode is restored, and shown, by the next activation whether
// the field it began in went away or is still there (same driver, another
// field; no deactivation in between).
extension OwnershipTests {
    @Test(arguments: [false, true])
    func temporaryModeIsRestoredAndShownInTheNextField(released: Bool) throws {
        let rig = try CoreRig()
        try rig.key(.shiftCharacter, scriptedReply("A", mode: .halfASCII, comeback: .hiragana))
        try #require(rig.core.mode == .halfASCII)
        if released {
            rig.executor.leave()
            rig.core.releaseField()
            #expect(rig.core.mode == .halfASCII, "kept for the next activation to restore")
        }
        rig.clearLog()
        try rig.activate(FakeDocument(), deactivateFirst: false)
        #expect(rig.core.mode == .hiragana)
        #expect(rig.modeSelections == [.hiragana], "\(rig.log)")
    }
}
