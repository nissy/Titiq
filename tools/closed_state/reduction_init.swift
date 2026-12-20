// expect: 'owner' is inaccessible due to 'private' protection level
// expect: cannot assign to property: 'core' is a get-only property
// A Reduction filled by an initializer outside InputState.swift: the
// protected transitions reached without Core.reduce (#360).
@MainActor
private extension Core.Reduction {
    init(other: Core) { self.owner = other }
    init(forged: Core) { self.core = forged }
}
