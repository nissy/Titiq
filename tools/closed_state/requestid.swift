// expect: 'CandidateRequestID' initializer is inaccessible due to 'fileprivate' protection level
// An identity made by hand, to answer a request with a receipt of one's own
// making or to stand for another request (#370).
private func forge() -> CandidateRequestID { CandidateRequestID() }
