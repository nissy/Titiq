// The control: what a holder of the record may do compiles (#370). If this
// fails, the check is broken, not the type.
private final class Holder {
    let candidates = CandidateDisplay()

    func transitions(_ reply: Reply, _ token: Token, _ receipt: CandidateReceipt?) {
        candidates.stage(reply)
        _ = candidates.request(token, ListID(1), reply) { request in
            self.candidates.answer(request.id, receipt)
            return .perform(.present(token, .showCandidates(request, live: false, edit: nil, held: 0)))
        }
        candidates.leave()
        _ = (candidates.shown, candidates.offered, candidates.list, candidates.reply, candidates.awaitsWithdrawal)
        _ = candidates.withdraw()
    }
}

private final class ReservationHolder {
    let reservations = CallbackReservation()

    func transitions(_ token: Token, _ callback: Reply.Callback, _ edit: EditVersion?) {
        guard let notice = reservations.reserve(token, ReservationID(1), callback, due: 0, edit: edit).notice
        else { return }
        _ = reservations.receive(notice, edit: edit, busy: true)
        _ = reservations.takeElapsed(edit: edit)
        _ = (reservations.pending, reservations.current(edit: edit), notice.token, notice.id)
        reservations.failed(notice.id)
        reservations.leave()
        reservations.clear()
    }
}

@MainActor
private func revisionTransitions() -> UInt32 {
    let state = EditState()
    state.advance()
    state.expireUndo()
    return state.revision
}

// FieldSession's transitions, as Core uses them (#360).
@MainActor
private func sessionTransitions(_ owner: Owner) -> Bool {
    let session = FieldSession()
    if session.arrive(owner, live: [owner.field]) == .differentField {
        _ = session.change(leaving: nil, to: owner, live: [owner.field])
    }
    session.enter(owner)
    session.prepared([], settingsUnread: false)
    session.leave()
    session.release()
    return session.owner == nil && !session.active && session.capabilities.isEmpty
        && session.interruptedMark(owner.field) == nil
}
