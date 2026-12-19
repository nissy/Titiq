// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// The notice a reservation's timer delivers: the operation that reserved it
// and its number, fixed when it is made. Only CallbackReservation.reserve
// makes one, and notices are told apart by identity, so a notice fits no
// other reservation. It holds no callback or text. A class, so no
// initializer elsewhere in the module can fill its fields (#360).
final class DueNotice: Equatable, Sendable {
    let token: Token
    let id: ReservationID

    fileprivate init(_ token: Token, _ id: ReservationID) {
        self.token = token
        self.id = id
    }

    static func == (lhs: DueNotice, rhs: DueNotice) -> Bool { lhs === rhs }
}

// The one record of the reserved callback (#237, #360): what runs when the
// timer it set fires, for the mark it was reserved with. Core holds the one
// instance as a constant, and its state is private to this file: outside
// it, only its transitions change it. A due notice is matched and taken in
// one transition (receive); a reservation that came due while an operation
// ran is reserved again when that operation finishes (takeElapsed).
final class CallbackReservation {
    struct Pending {
        let notice: DueNotice
        let callback: Reply.Callback
        let due: UInt64
        // The mark it was reserved with (Core's phase, not the token's).
        let edit: EditVersion?
        var id: ReservationID { notice.id }
    }

    private enum State {
        // Its timer is set, or being set.
        case waiting(Pending)
        // Its timer fired while an operation ran.
        case elapsed(Pending)
    }

    private var state: State?

    // The reservation, whatever its mark.
    var pending: Pending? {
        switch state {
        case .waiting(let pending), .elapsed(let pending): return pending
        case nil: return nil
        }
    }

    // The reservation made with this mark.
    func current(edit: EditVersion?) -> Pending? {
        pending.flatMap { $0.edit == edit ? $0 : nil }
    }

    // Replace any reservation with a new one, and give the timer effect
    // that carries its notice: no reservation is made without its timer.
    func reserve(_ token: Token, _ id: ReservationID, _ callback: Reply.Callback,
                 due: UInt64, edit: EditVersion?) -> CorrectionSchedule {
        let notice = DueNotice(token, id)
        state = .waiting(Pending(notice: notice, callback: callback, due: due, edit: edit))
        return .reserve(notice, atUptimeNanoseconds: due)
    }

    func clear() { state = nil }

    // A timer that could not be set leaves no reservation behind; an older
    // one's failure leaves a newer reservation alone.
    func failed(_ id: ReservationID) {
        if pending?.id == id { state = nil }
    }

    // Leaving the field ends a callback other than a correction.
    func leave() {
        if pending?.callback.isCorrection != true { state = nil }
    }

    // The timer's notice. Only the notice of the reservation made with this
    // mark is taken: during an operation it waits for the operation to end;
    // otherwise its callback runs now. A correction stays reserved until its
    // request starts (Core.sendingStarted); any other callback is used up.
    func receive(_ notice: DueNotice, edit: EditVersion?, busy: Bool) -> Reply.Callback? {
        guard let pending = current(edit: edit), pending.notice == notice else { return nil }
        if busy {
            state = .elapsed(pending)
            return nil
        }
        if !pending.callback.isCorrection { state = nil }
        return pending.callback
    }

    // When an operation ends, a reservation that came due during it waits
    // again; it is given back to reserve anew if it was made with this mark.
    func takeElapsed(edit: EditVersion?) -> Pending? {
        guard case .elapsed(let pending) = state else { return nil }
        state = .waiting(pending)
        return pending.edit == edit ? pending : nil
    }
}

extension CorrectionSchedule {
    var id: ReservationID {
        switch self {
        case .reserve(let notice, _): return notice.id
        case .cancel(let id): return id
        }
    }

    var notice: DueNotice? {
        if case .reserve(let notice, _) = self { return notice }
        return nil
    }
}
