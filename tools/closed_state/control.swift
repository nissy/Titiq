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
