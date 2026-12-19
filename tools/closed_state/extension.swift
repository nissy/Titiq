// expect: designated initializer cannot be declared in an extension of 'CandidateRequest'
// expect: designated initializer cannot be declared in an extension of 'CandidateReceipt'
// An initializer of one's own in another file, to fill a request with another
// list under the awaited identity, or a receipt the bridge never gave (#370).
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
