// expect: missing argument for parameter #2 in call
// However the call is spelled, a list is shown only with a receipt (#370).
private final class Holder {
    let candidates = CandidateDisplay()
    func forge(_ request: CandidateRequestID) { candidates.`answer`(request) }
}
