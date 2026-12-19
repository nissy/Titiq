// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// One request to show a list: the list, its reply and the operation that
// asks for it. Only CandidateDisplay.request makes one. A redrawn list keeps
// its ID, not its request. A class, so no initializer elsewhere in the
// module can fill its fields (a struct's extension could).
final class CandidateRequest: Sendable {
    let id: CandidateRequestID
    let token: Token
    let list: ListID
    let reply: Reply

    fileprivate init(_ token: Token, _ list: ListID, _ reply: Reply) {
        id = CandidateRequestID()
        self.token = token
        self.list = list
        self.reply = reply
    }
}

// Which request an answer and a receipt belong to, told apart by identity,
// so a receipt fits no other request, list or record. It holds nothing
// else: what a retired operation keeps of the call holds no text (Ledger).
final class CandidateRequestID: Equatable, Sendable {
    fileprivate init() {}
    static func == (lhs: CandidateRequestID, rhs: CandidateRequestID) -> Bool { lhs === rhs }
}

// The one record of the candidate list (#238, #370): what to redraw or
// withdraw, and which list authorizes candidate actions. Only a list the
// bridge accepted (shown) does, and only through the receipt of the very
// request that showed it (CandidateReceipt, which only Executor.present
// makes from the bridge's answer). Whether the window is on screen is not
// known.
//
// Core holds the one instance as a constant, and its state is private to
// this file. Outside it, no write, swap, move or earlier copy can put a
// list in place, and no spelling of a call shows one without the receipt
// of the request awaited. The bridge is shown that request's own list.
// What this file and Executor.present do, and a request Core presents but
// does not await (one of another record, or made inside `send`), are held
// by the tests: the bridge may draw such a list, but the record never
// makes it the list that authorizes candidate actions.
final class CandidateDisplay {
    struct Shown {
        let token: Token
        let list: ListID
        let reply: Reply
    }

    private enum State {
        case staged(previous: ListID?, next: Reply?)
        // Presented, its answer awaited.
        case awaiting(CandidateRequest)
        // Kept to redraw or withdraw. It authorizes nothing.
        case offered(ListID, Reply)
        case shown(Shown)
    }

    private var state: State?

    var isEmpty: Bool {
        if case .none = state { return true }
        return false
    }

    // The list to redraw or withdraw: the last one offered, or before the
    // next one, the previous.
    var list: ListID? {
        switch state {
        case .staged(let previous, _): return previous
        case .awaiting(let request): return request.list
        case .offered(let id, _): return id
        case .shown(let shown): return shown.list
        case nil: return nil
        }
    }

    var reply: Reply? {
        switch state {
        case .staged(_, let next): return next
        case .awaiting(let request): return request.reply
        case .offered(_, let reply): return reply
        case .shown(let shown): return shown.reply
        case nil: return nil
        }
    }

    // The last list offered, whether or not it authorizes candidate actions.
    var offered: (ListID, Reply)? {
        switch state {
        case .awaiting(let request): return (request.list, request.reply)
        case .offered(let list, let reply): return (list, reply)
        case .shown(let shown): return (shown.list, shown.reply)
        case .staged, nil: return nil
        }
    }

    // The list that authorizes candidate actions, and the operation that
    // showed it.
    var shown: Shown? {
        if case .shown(let shown) = state { return shown }
        return nil
    }

    // A list withdrawn with nothing to follow it: its window is still up.
    var awaitsWithdrawal: Bool {
        if case .staged(.some, nil) = state { return true }
        return false
    }

    // The next list's reply, before it is presented.
    func stage(_ next: Reply?) {
        state = .staged(previous: list, next: next)
    }

    // Ask the bridge to present a list: `send` makes the call with a new
    // request, which is what the bridge is shown, and the list awaits its
    // answer if the call is made. It authorizes nothing yet.
    func request(_ token: Token, _ list: ListID, _ reply: Reply, _ send: (CandidateRequest) -> Step) -> Step {
        let request = CandidateRequest(token, list, reply)
        let step = send(request)
        if case .perform = step { state = .awaiting(request) }
        return step
    }

    // The bridge's answer to a request. Only the receipt of the very
    // request awaited shows its list; any other answer to it leaves the list
    // to redraw.
    func answer(_ request: CandidateRequestID, _ receipt: CandidateReceipt?) {
        guard case .awaiting(let awaited) = state, awaited.id == request else { return }
        guard let receipt, receipt.request == awaited.id else {
            state = .offered(awaited.list, awaited.reply)
            return
        }
        state = .shown(Shown(token: awaited.token, list: awaited.list, reply: awaited.reply))
    }

    // A list authorizes actions only within the activation that presented
    // it, and an answer that arrives after leaving shows nothing. Its reply
    // stays for a later redisplay, which is then a new list.
    func leave() {
        switch state {
        case .awaiting(let request): state = .offered(request.list, request.reply)
        case .shown(let shown): state = .offered(shown.list, shown.reply)
        case .staged, .offered, nil: break
        }
    }

    // The list goes, its window hidden or already gone. Returns its ID.
    func withdraw() -> ListID? {
        defer { state = nil }
        return list
    }
}
