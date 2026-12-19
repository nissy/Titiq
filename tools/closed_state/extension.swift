// expect: designated initializer cannot be declared in an extension of 'CandidateRequest'
// expect: designated initializer cannot be declared in an extension of 'CandidateReceipt'
// expect: designated initializer cannot be declared in an extension of 'ServerResponse'
// expect: designated initializer cannot be declared in an extension of 'DueNotice'
// expect: 'owner' is inaccessible due to 'fileprivate' protection level
// expect: 'version' is inaccessible due to 'fileprivate' protection level
// expect: 'returned' is inaccessible due to 'private' protection level
// An initializer of one's own in another file, to fill a request with another
// list under the awaited identity, a receipt the bridge never gave, or a
// server result no started request matched, a write receipt no write
// callback gave, a permit Core never issued, or a due notice no reservation
// gave (#370, #360).
private extension CandidateRequest {
    init(posing awaited: CandidateRequest, list: ListID, reply: Reply) {
        self.id = awaited.id
        self.token = awaited.token
        self.list = list
        self.reply = reply
    }
}

private extension CandidateReceipt {
    init(forging request: CandidateRequestID) { self.request = request }
}

private extension Core.ServerResponse {
    init(posing kind: Request.Kind, reply: Reply) {
        self.kind = kind
        self.reply = reply
    }
}

private extension Core.AppliedCommit {
    init(posing owner: Owner) {
        self.owner = owner
        version = nil
    }
}

private extension Permit {
    init(forging plan: WritePlan) {
        self.plan = plan
        returned = {}
    }
}

private extension DueNotice {
    init(posing token: Token, id: ReservationID) {
        self.token = token
        self.id = id
    }
}
