// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// One input holds the active field at a time. The holder whose field is
// still there leaves it as IMK's deactivation does; one whose field went
// away without a deactivation is released without touching it (#346).
@MainActor
protocol OwnershipHolder: AnyObject {
    // The field this holder last took, held weakly by the holder.
    var field: AnyObject? { get }
    func leave(_ field: AnyObject)
    func abandon()
}

// The only place that changes which holder is active.
@MainActor
final class Ownership<Holder: OwnershipHolder> {
    private(set) weak var active: Holder?

    // Before `next` takes `sender`: end the active holder unless it is
    // `next` on that same field. `current` answers whether this activation
    // is still the latest one; a nested activation that ran while the old
    // holder left wins, even if it has ended since. True when `next` holds.
    func take(_ next: Holder, _ sender: AnyObject, current: () -> Bool) -> Bool {
        if let holder = active, !(holder === next && holder.field === sender) {
            if let field = holder.field { holder.leave(field) } else { holder.abandon() }
            guard active == nil, current() else { return false }
        }
        active = next
        return true
    }

    // `holder` ends its own hold, from leave or abandon.
    func end(_ holder: Holder) {
        if active === holder { active = nil }
    }
}
