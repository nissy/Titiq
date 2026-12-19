// expect: 'state' is inaccessible due to 'private' protection level
// A helper of the type, declared in another file (#370).
extension CandidateDisplay {
    func forge() { state = nil }
}
