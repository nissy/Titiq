// expect: 'state' is inaccessible due to 'private' protection level
// A write through a tuple assignment (#370).
private final class Holder {
    let candidates = CandidateDisplay()
    func forge() { (candidates.state, _) = (nil, 0) }
}
