// expect: 'candidates' is inaccessible due to 'private' protection level
// Core's record reached from another file (#370).
extension Core {
    func forge() { _ = candidates.withdraw() }
}
