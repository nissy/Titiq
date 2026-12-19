// expect: 'state' is inaccessible due to 'private' protection level
// A write through another name for the record (#370).
private final class Holder {
    let candidates = CandidateDisplay()
    func forge() {
        let other = candidates
        other.state = nil
    }
}
