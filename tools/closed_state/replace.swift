// expect: cannot pass immutable value as inout argument: 'candidates' is a 'let' constant
// expect: cannot assign to property: 'candidates' is a 'let' constant
// The record swapped, moved or replaced whole, an earlier one kept and put
// back (#370, docs/titiq_design_principles.md). Core holds it as a
// constant, as this holder does.
private final class Holder {
    let candidates = CandidateDisplay()
    func forge() {
        var other = CandidateDisplay()
        swap(&candidates, &other)
        candidates = other
    }
}
