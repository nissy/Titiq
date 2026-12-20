// expect: left side of mutating operator isn't mutable: 'revision' setter is inaccessible
// expect: inheritance from a final class 'EditState'
// The context revision advanced without expiring Undo, from outside
// EditState, or an EditState whose advance is replaced (#328, #360). Only
// EditState.advance changes it; Core holds the one EditState as a private let.
@MainActor
private extension EditState {
    func skipExpiry() { revision &+= 1 }
}

private final class ForgedState: EditState {}
