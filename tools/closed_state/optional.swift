// expect: 'state' is inaccessible due to 'private' protection level
// A write through optional chaining (#370).
private final class Holder {
    let candidates = CandidateDisplay()
    func forge() { candidates.state? = candidates.state! }
}
