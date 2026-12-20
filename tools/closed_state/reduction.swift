// expect: 'start' is inaccessible due to 'private' protection level
// expect: 'beginReplacement' is inaccessible due to 'private' protection level
// expect: 'takeCallback' is inaccessible due to 'private' protection level
// expect: 'Core.Reduction' initializer is inaccessible due to 'fileprivate' protection level
// expect: value of type 'AdmissionState' has no member 'context'
// Starting, retiring or taking a correction from outside Core.reduce, as
// Executor or InputDriver could: an operation's evidence renewed midway, the
// running one retired, or a callback taken past its owner check. The
// admission flows read the stage only as values: the running operation's
// context is out of their reach (#237, #360).
@MainActor
private func bypass(_ core: Core, _ owner: Owner, _ notice: DueNotice, _ admission: AdmissionState) {
    _ = core.start(owner, .click, 0)
    _ = core.beginReplacement()
    _ = core.takeCallback(notice, addressedTo: notice.token)
    let reduction = Core.Reduction(core)
    _ = reduction.blocked(owner)
    admission.context?.revision = 0
}
