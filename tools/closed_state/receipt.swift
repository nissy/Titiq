// expect: 'CandidateReceipt' initializer is inaccessible due to 'fileprivate' protection level
// A receipt made anywhere but in the answer of the executor's call (#370).
private func forge(_ request: CandidateRequestID) -> CandidateReceipt { CandidateReceipt(request) }
