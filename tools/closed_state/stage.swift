// expect: cannot assign to property: 'stage' setter is inaccessible
// expect: cannot assign to property: 'dispatch' setter is inaccessible
// expect: 'Exchange' initializer is inaccessible due to 'fileprivate' protection level
// expect: 'PlannedWrite' initializer is inaccessible due to 'fileprivate' protection level
// expect: 'start' is inaccessible due to 'fileprivate' protection level
// expect: inheritance from a final class 'Exchange'
// The stage changed, a request made or started, or a write planned outside
// EditState's transitions: each skips the ready check it makes (#360).
@MainActor
private extension EditState {
    func skipCheck() { stage = .ready(.idle(.unknown)) }
}

@MainActor
private func forge(_ request: Request, _ context: InputContext, _ plan: WritePlan, _ call: Exchange) {
    _ = Exchange(request, context, then: .finish)
    _ = PlannedWrite(plan, context, then: .finish, revision: 0)
    call.start()
    call.dispatch = .started
}

private final class ForgedCall: Exchange {}
