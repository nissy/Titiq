// expect: 'state' is inaccessible due to 'private' protection level
// A write through swap of the state (#370).
private final class Holder {
    let candidates = CandidateDisplay()
    func forge() {
        let other = CandidateDisplay()
        swap(&candidates.state, &other.state)
    }
}
