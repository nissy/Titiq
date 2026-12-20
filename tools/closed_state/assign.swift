// expect: 'state' is inaccessible due to 'private' protection level
// A direct write to the record from outside its file (#370).
private final class Holder {
    let candidates = CandidateDisplay()
    func forge() { candidates.state = nil }
}
