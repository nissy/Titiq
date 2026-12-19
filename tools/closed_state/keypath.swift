// expect: 'state' is inaccessible due to 'private' protection level
// A write through a key path (#370).
private final class Holder {
    let candidates = CandidateDisplay()
    func forge() { candidates[keyPath: \CandidateDisplay.state] = nil }
}
