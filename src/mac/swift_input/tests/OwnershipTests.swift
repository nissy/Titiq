// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import TitiqInput

// Which input holds the field (#346, #353). Each input is a CoreRig with its
// own Core, taken by the product's Ownership and ended through the same
// executor entries as InputDriver. The world only lays out IMK's calls in
// their order; every decision is Ownership's and Core's.
@MainActor
struct OwnershipTests {
    @MainActor
    final class World {
        let ownership = Ownership<CoreRig>()
        let first: CoreRig, second: CoreRig, third: CoreRig

        // Each input starts with no field, as a new driver does.
        init(live: Bool = false) throws {
            first = try CoreRig(live: live)
            second = try CoreRig(live: live)
            third = try CoreRig(live: live)
            for rig in [first, second, third] {
                rig.executor.release(retaken: { false })
                rig.executor.client = nil
            }
        }

        // One IMK call: whichever input it ends runs within it.
        func call<T>(_ body: () throws -> T) throws -> T {
            try first.scripted([]) { try second.scripted([]) { try third.scripted([], body) } }
        }

        // IMK's activation: beginActivation, then activate if still current.
        @discardableResult
        func activate(_ rig: CoreRig, _ document: FakeDocument) throws -> Bool {
            let field = rig.client(document)
            _ = ownership.beginActivation(rig, field)
            guard try call({ ownership.take(rig, field) }) else { return false }
            try rig.activate(document, deactivateFirst: false)
            return true
        }

        // IMK's deactivation: beginDeactivation, then deactivate.
        func deactivate(_ rig: CoreRig, _ document: FakeDocument) throws {
            let field = rig.client(document)
            _ = ownership.beginDeactivation(rig, field)
            try call { ownership.leave(rig, field) }
        }

        // The field of `rig` goes away without a deactivation.
        func lose(_ rig: CoreRig) {
            rig.holding.goneFields.insert(rig.owner.field)
            rig.executor.client = nil
        }
    }

    // A holds a field. It stays, or goes away without a deactivation. B
    // either had no field yet, or held another one before A took over.
    @Test(arguments: [false, true], [false, true])
    func theNextInputHoldsWhateverHappenedToThePreviousField(released: Bool, bHadField: Bool) throws {
        let world = try World()
        let earlier = FakeDocument("前欄"), field = FakeDocument(), next = FakeDocument("次欄")
        try withExtendedLifetime(earlier) {
            if bHadField { #expect(try world.activate(world.second, earlier)) }
            #expect(try world.activate(world.first, field))
            try world.first.key(.character, scriptedReply("にほん"))
            if released { world.lose(world.first) }
            world.first.clearLog()
            #expect((world.second.executor.client != nil) == bHadField)
            #expect(try world.activate(world.second, next))
        }
        #expect(world.ownership.active === world.second)
        #expect(world.second.executor.client === world.second.client(next))
        // A left: Core ended its owner and keeps it for a later commit. A
        // released: nothing ran, and Core has no owner and no mark.
        #expect(!world.first.core.active)
        #expect((world.first.core.owner == nil) == released)
        #expect(world.first.holding.leaves == (released ? 0 : 1), "only a field still there is taken down")
        if released {
            #expect(world.first.log.isEmpty && world.first.session.requests.isEmpty, "\(world.first.log)")
            #expect(world.first.core.phase.mark == nil)
        }
    }

    // A comes back in another field after its own field went away.
    @Test func theSameInputHoldsAnotherFieldAfterItsOwnWentAway() throws {
        let world = try World()
        #expect(try world.activate(world.first, FakeDocument()))
        world.lose(world.first)
        world.first.clearLog()
        let next = FakeDocument("次欄")
        #expect(try world.activate(world.first, next))
        #expect(world.ownership.active === world.first)
        #expect(world.first.executor.client === world.first.client(next))
        #expect(world.first.log.filter { $0 == .reset }.count == 1, "\(world.first.log)")
    }

    // The same field activated again ends nothing.
    @Test func theSameFieldAgainEndsNothing() throws {
        let world = try World()
        let field = FakeDocument()
        #expect(try world.activate(world.first, field))
        let owner = try #require(world.first.core.owner)
        world.first.clearLog()
        #expect(try world.activate(world.first, field))
        #expect(world.ownership.active === world.first && world.first.core.active)
        #expect(world.first.core.owner == owner, "Core saw a repeated activation only")
    }

    // While A is ended, C is activated, and may leave again at once. B's
    // older activation never revives, whether A's field was there or not.
    @Test(arguments: [false, true], [false, true])
    func aNestedActivationWinsOverTheOneItInterrupted(released: Bool, cLeaves: Bool) throws {
        let world = try World()
        let field = FakeDocument(), other = FakeDocument("他欄"), next = FakeDocument("次欄")
        #expect(try world.activate(world.first, field))
        if released { world.lose(world.first) }
        let before = world.second.core.owner
        // Where IMK can nest: in leaving a field still there, while Core
        // leaves it; a field that went away runs nothing but the timer's stop.
        let nested: (CoreRig) -> Void = { _ in
            do {
                #expect(try world.activate(world.third, other))
                if cLeaves { try world.deactivate(world.third, other) }
            } catch { Issue.record(error) }
        }
        if released { world.first.holding.duringStop = nested } else { world.first.holding.duringDeactivate = nested }
        #expect(try !world.activate(world.second, next))
        #expect(world.second.executor.client !== world.second.client(next))
        #expect(world.second.core.owner == before, "B's Core never took the field")
        #expect(world.ownership.active === (cLeaves ? nil : world.third))
    }

    // IMK deactivates A's field, and activates it again for A while A
    // leaves, as the timer stops or as Core leaves: A holds it, Core stays
    // with it, and its display stays up.
    @Test(arguments: [false, true])
    func aNestedReactivationKeepsTheLeavingInput(duringStop: Bool) throws {
        let world = try World()
        let field = FakeDocument()
        #expect(try world.activate(world.first, field))
        let nested: (CoreRig) -> Void = { _ in
            do { #expect(try world.activate(world.first, field)) } catch { Issue.record(error) }
        }
        if duringStop { world.first.holding.duringStop = nested } else { world.first.holding.duringDeactivate = nested }
        try world.deactivate(world.first, field)
        #expect(world.first.core.active, "Core took the field again")
        #expect(world.ownership.active === world.first)
        #expect(world.ownership.holds(world.first, world.first.client(field)))
        #expect(world.first.holding.leaves == 0)
    }

    // The same field takes A again while its hold ends with a list shown, so
    // Core never departs: the list was revoked before the timer stopped (#370).
    @Test(arguments: [false, true])
    func aRetakenFieldKeepsNoListOfTheEndedHold(live: Bool) throws {
        let world = try World(live: live), field = FakeDocument()
        #expect(try world.activate(world.first, field))
        let page = samplePage(.conversion, ["胃"], focus: 0)
        try world.first.key(.character, scriptedReply("い", candidates: page), character: "i")
        try #require(world.first.core.candidateTarget != nil)
        world.first.holding.duringStop = { _ in _ = try? world.activate(world.first, field) }
        try world.deactivate(world.first, field)
        #expect(world.first.core.active && world.first.core.candidateTarget == nil)
    }

    // While A's hold ends, A is activated in another field: the ending
    // touches neither A's new owner nor its Core, whether the old field
    // was there (Executor.deactivate) or went away (Executor.release).
    @Test(arguments: [false, true])
    func aReentryWhileEndingKeepsTheNewOwner(released: Bool) throws {
        let world = try World()
        let old = FakeDocument(), newer = FakeDocument("新欄")
        #expect(try world.activate(world.first, old))
        try world.first.key(.character, scriptedReply("にほん"))
        if released { world.lose(world.first) }
        world.first.holding.duringStop = { rig in
            do {
                #expect(try world.activate(world.first, newer))
                try rig.key(.character, scriptedReply("い", candidates: samplePage(.conversion, ["胃"], focus: 0)),
                            character: "i")
            } catch { Issue.record(error) }
        }
        if released {
            #expect(try !world.activate(world.first, FakeDocument("次欄")), "the newer activation won")
        } else {
            try world.deactivate(world.first, old)
        }
        let id = try #require(world.first.fields.firstIndex { $0 === newer }).advanced(by: 1)
        #expect(world.ownership.active === world.first)
        #expect(world.first.executor.client === world.first.client(newer))
        #expect(world.first.core.active && world.first.core.owner?.field == FieldID(UInt64(id)))
        #expect(world.first.holding.leaves == 0)
        #expect(world.first.core.candidateTarget != nil, "the new owner's list stays")
    }

    // A newer activation of the same field begins while an older one is
    // still ending the previous holder: the newer one goes on, the older
    // one gives way, by the serial alone.
    @Test func aNewerActivationOfTheSameFieldWins() throws {
        let world = try World()
        let next = FakeDocument("次欄")
        #expect(try world.activate(world.first, FakeDocument()))
        let field = world.second.client(next)
        world.first.holding.duringStop = { _ in _ = world.ownership.beginActivation(world.second, field) }
        _ = world.ownership.beginActivation(world.second, field)
        #expect(try !world.call { world.ownership.take(world.second, field) })
        #expect(world.ownership.active == nil && world.ownership.claims(world.second, field))
        #expect(try world.call { world.ownership.take(world.second, field) })
    }

    // A claims a second field: only the old field's display claim ends.
    // The old field's deactivation, arriving while the new activation is
    // under way, leaves the new claim and serial as they are.
    @Test func theOldFieldsDeactivationLeavesTheNewClaim() throws {
        let world = try World()
        let old = FakeDocument(), new = FakeDocument("新欄")
        #expect(try world.activate(world.first, old))
        let lost = world.first.holding.lostClaims
        let serial = world.ownership.beginActivation(world.first, world.first.client(new))
        #expect(world.first.holding.lostClaims == lost + 1)
        #expect(world.ownership.beginDeactivation(world.first, world.first.client(old)) == serial)
        #expect(world.ownership.claims(world.first, world.first.client(new)))
        #expect(try world.call { world.ownership.leave(world.first, world.first.client(old)) })
        #expect(world.first.switching == serial)
        #expect(try world.call { world.ownership.take(world.first, world.first.client(new)) })
    }
}

// The product's record of an input's fields (InputDriver): a field that
// went away is not live, and a field keeps its ID.
extension OwnershipTests {
    @Test func aFieldThatWentAwayIsNotLive() {
        let book = FieldBook()
        var serial: UInt64 = 0
        let next = { () -> UInt64 in
            serial += 1
            return serial
        }
        let kept = NSObject()
        let keptID = book.id(kept, next: next)
        autoreleasepool { _ = book.id(NSObject(), next: next) }
        #expect(book.live == [keptID])
        #expect(book.id(kept, next: next) == keptID)
        withExtendedLifetime(kept) {}
    }
}

// What OwnershipTests set and observe on a rig as a holder.
@MainActor
final class Holding {
    // Fields a test let go, as if their objects went away.
    var goneFields: Set<FieldID> = []
    // For Ownership, as InputDriver's.
    var switching: UInt64 = 0
    // Runs once inside the next stop of the timer: as a hold ends, before
    // Core hears of it, an IMK call nested in the leaving.
    var duringStop: ((CoreRig) -> Void)?
    // Runs once inside the next deactivation's run, after Core decided it:
    // an IMK call nested in the leaving, as a write can cause.
    var duringDeactivate: ((CoreRig) -> Void)?
    fileprivate(set) var lostClaims = 0
    // Fields left with their display taken down (OwnershipHolder.didLeave).
    fileprivate(set) var leaves = 0

    func nest(_ hook: ReferenceWritableKeyPath<Holding, ((CoreRig) -> Void)?>, _ rig: CoreRig) {
        let nested = self[keyPath: hook]
        self[keyPath: hook] = nil
        nested?(rig)
    }
}

// The tests' holder: Ownership ends it through the same executor entries
// as InputDriver.
extension CoreRig: OwnershipHolder {
    var switching: UInt64 {
        get { holding.switching }
        set { holding.switching = newValue }
    }
    func didLoseClaim() { holding.lostClaims += 1 }
    func didLeave(_ field: AnyObject) { holding.leaves += 1 }

    // The executor entry Ownership takes for a field still there (#353).
    func deactivate() throws {
        page = nil
        try scripted([]) { executor.deactivate(client(document), retaken: { false }) }
    }

    // Preserve the identity of each field across A → B → A. A repeated
    // activation can be ignored by Core while the field is being prepared.
    func activate(_ target: FakeDocument, deactivateFirst: Bool = true) throws {
        if deactivateFirst && document !== target && core.active { try deactivate() }
        if !fields.contains(where: { $0 === target }) { fields.append(target) }
        let index = try #require(fields.firstIndex { $0 === target })
        activation += 1
        document = target
        owner = Owner(controller: owner.controller, field: FieldID(UInt64(index + 1)),
                      activation: ActivationID(activation))
        try notify(.activate(owner, live: liveFields))
        if let current = core.owner { owner = current }
    }

    // The fields this rig has activated, less those a test let go (field
    // IDs are positions in `fields`, from 1).
    var liveFields: Set<FieldID> {
        Set(fields.indices.map { FieldID(UInt64($0 + 1)) }).subtracting(holding.goneFields)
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
        #expect((rig.core.interrupted[first] == nil) == gone, "\(rig.core.interrupted)")
    }

    // A repeated activation of the same field, which Core ends early, still
    // drops the mark of another field that went away.
    @Test func aRepeatedActivationDropsTheMarkOfAFieldThatWentAway() throws {
        let rig = try CoreRig()
        let first = rig.owner.field
        try rig.key(.character, scriptedReply("にほん"))
        let second = FakeDocument("次欄")
        try rig.activate(second, deactivateFirst: false)
        try #require(rig.core.interrupted[first] != nil)
        rig.holding.goneFields.insert(first)
        try rig.notify(.activate(rig.owner, live: rig.liveFields))
        #expect(rig.core.interrupted[first] == nil)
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
            rig.executor.release(retaken: { false })
            #expect(rig.core.mode == .halfASCII, "kept for the next activation to restore")
        }
        rig.clearLog()
        try rig.activate(FakeDocument(), deactivateFirst: false)
        #expect(rig.core.mode == .hiragana)
        #expect(rig.modeSelections == [.hiragana], "\(rig.log)")
    }
}
