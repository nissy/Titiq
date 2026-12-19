// expect: 'CandidateRequest' initializer is inaccessible due to 'fileprivate' protection level
// A request made by hand, for a list or an operation of one's choosing
// (#370).
private func forge(_ token: Token, _ reply: Reply) -> CandidateRequest { CandidateRequest(token, ListID(999), reply) }
