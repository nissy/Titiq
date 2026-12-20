// expect: 'EditEvidence' initializer is inaccessible due to 'fileprivate' protection level
// expect: cannot assign to property: 'current' setter is inaccessible
// expect: cannot assign to property: 'evidence' is a get-only property
// expect: cannot assign to property: 'facts' is a get-only property
// expect: 'slot' is inaccessible due to 'private' protection level
// expect: inheritance from a final class 'EditEvidence'
// expect: inheritance from a final class 'EvidenceSlot'
// An operation's evidence put back from a saved one, or made outside its
// slot: a field seen protected could be read as normal again (#257, #360).
@MainActor
private extension EditState {
    func restore(_ saved: EditEvidence, into other: EvidenceSlot) {
        _ = EditEvidence(previousMode: mode)
        other.current = saved
        evidence = saved
    }
}

@MainActor
private extension Core {
    func forget(_ saved: EditEvidence, _ state: EditState) {
        facts = saved
        _ = state.slot
    }
}

private final class ForgedEvidence: EditEvidence {}
private final class ForgedSlot: EvidenceSlot {}
