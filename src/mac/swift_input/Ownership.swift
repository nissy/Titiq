// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// An input that can hold a field: the product's InputDriver, and the
// tests' CoreRig, which take the same Ownership with the same executor.
@MainActor
protocol OwnershipHolder: AnyObject {
    associatedtype Host: ExecutorHost
    var executor: Executor<Host> { get }
    // The process-wide serial of this holder's latest IMK activation or
    // deactivation, set by Ownership only. A nested one changes it while
    // IMK is still running.
    var switching: UInt64 { get set }
    // Another holder claimed a field, or IMK deactivates this one's: the
    // display claim of this holder ends.
    func didLoseClaim()
    // This holder left a field that is still there, its owner ended, and no
    // nested activation made it active again meanwhile: what the host does
    // beyond Core, such as taking its display down.
    func didLeave(_ field: AnyObject)
}

extension OwnershipHolder {
    // The field this holder last took, held weakly by its executor.
    var field: AnyObject? { executor.client }
}

// The only place that changes which holder is active and which field IMK's
// activation claims (#346, #353). The two live apart: the claim begins
// when IMK starts an activation, before the holder takes the field, and
// the display asks for it; `active` is the holder whose Core took the field.
// A hold ends here, once, before the holder's executor clears up.
@MainActor
final class Ownership<Holder: OwnershipHolder> {
    private(set) weak var active: Holder?
    private weak var claimant: Holder?
    private weak var claimedField: AnyObject?
    private var serial: UInt64 = 0

    // A new process-wide serial, also for fields and activations.
    func next() -> UInt64 {
        serial += 1
        return serial
    }

    func claims(_ holder: Holder, _ field: AnyObject) -> Bool {
        claimant === holder && claimedField === field
    }

    // Whether `holder` holds `field`, as both IMK and Ownership see it.
    func holds(_ holder: Holder, _ field: AnyObject) -> Bool {
        active === holder && claims(holder, field)
    }

    // IMK starts activating `field` for `holder`: the claim is its from
    // now on, so a nested activation of another one is seen afterwards.
    func beginActivation(_ holder: Holder, _ field: AnyObject) -> UInt64 {
        let serial = next()
        holder.switching = serial
        if !claims(holder, field) {
            let old = claimant
            claimant = holder
            claimedField = field
            old?.didLoseClaim()
        }
        return serial
    }

    // IMK starts deactivating `field`. A field the holder does not claim,
    // such as the one it is leaving while IMK activates the next, neither
    // ends the claim nor cancels that activation.
    func beginDeactivation(_ holder: Holder, _ field: AnyObject) -> UInt64 {
        guard claims(holder, field) else { return holder.switching }
        let serial = next()
        holder.switching = serial
        claimant = nil
        claimedField = nil
        holder.didLoseClaim()
        return serial
    }

    // `next` takes `field`: first end the active holder unless it is `next`
    // on that same field. A nested activation that ran while the old holder
    // left wins, even if it has ended since. True when `next` holds.
    func take(_ next: Holder, _ field: AnyObject) -> Bool {
        let serial = next.switching
        if let holder = active, !(holder === next && holder.field === field) {
            end(holder)
            guard active == nil, next.switching == serial, claims(next, field) else { return false }
        }
        active = next
        return true
    }

    // IMK deactivates `field` for `holder`. False when it does not hold it.
    @discardableResult
    func leave(_ holder: Holder, _ field: AnyObject) -> Bool {
        guard active === holder, holder.field === field else { return false }
        end(holder)
        return true
    }

    // The hold ends before anything of the holder runs, so nothing it runs
    // can keep it. A field still there is left as IMK's deactivation does;
    // one that went away without a deactivation is released without
    // touching it (#346).
    private func end(_ holder: Holder) {
        active = nil
        if let field = holder.field {
            holder.executor.deactivate(field)
            if active !== holder { holder.didLeave(field) }
        } else {
            holder.executor.release()
        }
    }
}
