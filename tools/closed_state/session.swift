// expect: cannot assign to property: 'hold' setter is inaccessible
// expect: cannot assign to property: 'capabilities' setter is inaccessible
// expect: 'interrupted' is inaccessible due to 'private' protection level
// expect: inheritance from a final class 'FieldSession'
// expect: 'session' is inaccessible due to 'private' protection level
// The field's hold, its capabilities or a left field's mark changed outside
// FieldSession's transitions: an owner could be active without entering,
// keep capabilities across fields, or restore a mark of a field that is gone
// (#346, #353, #360).
@MainActor
private extension FieldSession {
    func forge(_ owner: Owner, _ mark: Mark) {
        hold = .active(owner)
        capabilities = []
        interrupted[owner.field] = mark
    }
}

private final class ForgedSession: FieldSession {}

// Core's one session from another file: entering a field without preparing
// it, or forgetting the held field (the state lint checks its declaration).
@MainActor
private extension Core {
    func bypass(_ owner: Owner) { session.enter(owner) }
}
