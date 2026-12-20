// expect: cannot assign to property: 'evidence' setter is inaccessible
// expect: 'EditEvidence' initializer is inaccessible due to 'fileprivate' protection level
// expect: cannot assign to property: 'facts' is a get-only property
// expect: inheritance from a final class 'EditEvidence'
// An operation's evidence put back from a saved one, or made anew, outside
// EditState.renewEvidence: a field seen protected could be read as normal
// again (#257, #360).
@MainActor
private extension EditState {
    func restore(_ saved: EditEvidence) { evidence = saved }
}

@MainActor
private extension Core {
    func forget(_ saved: EditEvidence) {
        _ = EditEvidence(previousMode: mode)
        facts = saved
    }
}

private final class ForgedEvidence: EditEvidence {}
