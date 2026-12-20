// expect: 'state' is inaccessible due to 'private' protection level
// expect: inheritance from a final class 'CallbackReservation'
// expect: 'DueNotice' initializer is inaccessible due to 'fileprivate' protection level
// expect: 'reservations' is inaccessible due to 'private' protection level
// A reservation put in place without reserve, a record whose matching is
// replaced, a notice for a reservation of one's own choosing, or Core's
// record reached from another file, to reserve with no timer (#360).
private final class ReservationHolder {
    let reservations = CallbackReservation()
    func forge() { reservations.state = nil }
}

private final class ForgedReservation: CallbackReservation {}

private func forge(_ token: Token) -> DueNotice { DueNotice(token, ReservationID(1)) }

private func reserveBehindCore(_ core: Core, _ token: Token, _ callback: Reply.Callback) {
    _ = core.reservations.reserve(token, ReservationID(1), callback, due: 0, edit: nil)
}
