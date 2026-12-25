// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// The field this input holds, as the host has told it (#346, #353, #360).
// Its hold is one of three states, so a field without an owner can never be
// active. It lives as long as the input, unlike the driver-wide Ownership,
// which ends with a client. Core holds the one session as a private `let`.
@MainActor
final class FieldSession {
    enum Hold {
        case none                 // never held, or the field went away
        case left(Owner)          // deactivated: the field may come back
        case active(Owner)
    }

    private(set) var hold = Hold.none
    private(set) var capabilities: FieldCapabilities = []
    // What the field can do is known, but the converter did not answer its
    // settings: no key is converted, and a mark left here can still end
    // (KeyExit.swift, #478).
    private(set) var settingsUnread = false
    // The mark of each field this input left while it still exists (#353).
    private var interrupted: [FieldID: Mark] = [:]

    // What the field was left with, for the tests' reading (#353).
    func interruptedMark(_ field: FieldID) -> Mark? { interrupted[field] }

    var owner: Owner? {
        switch hold {
        case .none: return nil
        case .left(let owner), .active(let owner): return owner
        }
    }

    var active: Bool {
        if case .active = hold { return true }
        return false
    }

    enum Arrival {
        case differentField     // another field, or none held before
        case returning          // the field this input left, with no other in between
        case repeated           // the field already active
    }

    // An activation forgets the marks of fields that are gone before anything
    // else, even when it turns out to repeat the current one.
    func arrive(_ target: Owner, live: Set<FieldID>) -> Arrival {
        interrupted = interrupted.filter { live.contains($0.key) }
        guard let owner, owner.field == target.field, owner.controller == target.controller else {
            return .differentField
        }
        return active ? .repeated : .returning
    }

    // Moving to another field keeps the mark of the one left, while it is
    // still there, and takes back the mark the target was left with.
    func change(leaving mark: Mark?, to target: Owner, live: Set<FieldID>) -> Mark? {
        if let old = owner, live.contains(old.field), var mark {
            mark.leave()
            interrupted[old.field] = mark
        }
        return interrupted.removeValue(forKey: target.field)
    }

    // The target is held from now on; what it can do is learnt again.
    func enter(_ target: Owner) {
        hold = .active(target)
        capabilities = []
        settingsUnread = false
    }

    func prepared(_ capabilities: FieldCapabilities, settingsUnread: Bool) {
        self.capabilities = capabilities
        self.settingsUnread = settingsUnread
    }

    func leave() {
        if case .active(let owner) = hold { hold = .left(owner) }
    }

    // The field went away (Core.releaseField): the next activation is a
    // change of field.
    func release() { hold = .none }
}
