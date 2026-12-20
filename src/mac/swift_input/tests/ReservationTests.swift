// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The transitions of CallbackReservation (#237, #360): a notice is matched
// and taken in one step, and what expires a reservation expires it whether
// it waits or came due during an operation. Each counterexample has the
// control that takes the same path with the right notice or mark.
@MainActor
struct ReservationTests {
    private let token = Token(owner: Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1)),
                              operation: OperationID(1), edit: nil)
    private let mark = EditVersion(edit: EditID(1), revision: RevisionID(1))
    private let later = EditVersion(edit: EditID(1), revision: RevisionID(2))

    private func reserve(_ record: CallbackReservation, _ id: UInt64, _ action: Reply.CallbackAction,
                         due: UInt64) throws -> DueNotice {
        let callback = Reply.Callback(action: action, generation: 0, reading: "かり", delayMilliseconds: 10)
        return try #require(record.reserve(token, ReservationID(id), callback, due: due, edit: mark).notice)
    }

    @Test(arguments: [Reply.CallbackAction.correction, .other])
    func onlyTheNoticeOfTheReservationMadeWithThisMarkRuns(action: Reply.CallbackAction) throws {
        let record = CallbackReservation()
        let first = try reserve(record, 1, action, due: 5)
        let stray = try reserve(CallbackReservation(), 1, action, due: 5)
        #expect(record.receive(stray, edit: mark, busy: false) == nil, "another record's notice, same number")
        #expect(record.receive(first, edit: later, busy: false) == nil, "the notice under another mark")
        #expect(record.pending?.notice == first)
        let second = try reserve(record, 2, action, due: 6)
        #expect(record.receive(first, edit: mark, busy: false) == nil, "a replaced reservation's notice")
        #expect(record.receive(second, edit: mark, busy: false) != nil, "its own notice runs")
        #expect((record.pending != nil) == (action == .correction), "a correction waits for its request")
    }

    // Due during an operation, it is reserved again when that operation
    // ends, and only with the mark it was made with.
    @Test func aReservationDueDuringAnOperationWaitsForItsEnd() throws {
        let record = CallbackReservation()
        let notice = try reserve(record, 1, .correction, due: 5)
        #expect(record.receive(notice, edit: mark, busy: true) == nil)
        #expect(record.takeElapsed(edit: mark)?.notice == notice, "the control: it is given back")
        #expect(record.takeElapsed(edit: mark) == nil, "once")
        _ = record.receive(notice, edit: mark, busy: true)
        #expect(record.takeElapsed(edit: later) == nil, "not under another mark")
        #expect(record.pending?.notice == notice, "it still waits")
    }

    // A new reservation after one came due does not bring the old one back.
    @Test func aNewReservationEndsTheElapsedOne() throws {
        let record = CallbackReservation()
        let old = try reserve(record, 1, .correction, due: 5)
        _ = record.receive(old, edit: mark, busy: true)
        let new = try reserve(record, 2, .correction, due: 6)
        #expect(record.takeElapsed(edit: mark) == nil)
        #expect(record.receive(old, edit: mark, busy: false) == nil)
        #expect(record.pending?.notice == new)
    }

    @Test func anOlderTimersFailureKeepsTheNewerReservation() throws {
        let record = CallbackReservation()
        let old = try reserve(record, 1, .correction, due: 5)
        let new = try reserve(record, 2, .correction, due: 6)
        record.failed(old.id)
        #expect(record.pending?.notice == new)
        record.failed(new.id)
        #expect(record.pending == nil, "the control: its own failure ends it")
    }

    // Recovery and a blocking retire (#371) end it, waiting or elapsed.
    @Test(arguments: [false, true])
    func clearingEndsAWaitingOrElapsedReservation(elapsed: Bool) throws {
        let record = CallbackReservation()
        let notice = try reserve(record, 1, .correction, due: 5)
        if elapsed { _ = record.receive(notice, edit: mark, busy: true) }
        record.clear()
        #expect(record.pending == nil && record.takeElapsed(edit: mark) == nil)
        #expect(record.receive(notice, edit: mark, busy: false) == nil)
    }

    // Leaving the field keeps a correction for the field's return and ends
    // any other callback, waiting or elapsed.
    @Test(arguments: [false, true])
    func leavingKeepsOnlyACorrection(elapsed: Bool) throws {
        for action in [Reply.CallbackAction.correction, .other] {
            let record = CallbackReservation()
            let notice = try reserve(record, 1, action, due: 5)
            if elapsed { _ = record.receive(notice, edit: mark, busy: true) }
            record.leave()
            #expect((record.pending != nil) == (action == .correction))
        }
    }

    // Core takes a notice only with the operation that reserved it: the
    // same notice under another operation of the same field runs nothing.
    // The control delivers it with its own token.
    @Test(arguments: [false, true])
    func aNoticeArrivesOnlyWithItsOwnOperation(live: Bool) throws {
        let (rig, _) = try ReceiverTests().prepared(.correction, live: live)
        let pending = try #require(rig.timer.reservation)
        let own = pending.notice.token
        let other = Token(owner: own.owner, operation: OperationID(own.operation.rawValue + 100), edit: own.edit)
        let requests = rig.requests.count
        try rig.notify(.correctionDue(other, pending.notice))
        #expect(rig.requests.count == requests && rig.core.currentReservation?.notice == pending.notice)
        try rig.notify(.correctionDue(pending.notice), reply: scriptedReply("仮"))
        #expect(rig.requests.count > requests, "its own token runs it")
    }

    // Core makes a reservation only with its timer: one refused because an
    // operation is under way keeps the reservation in place.
    @Test(arguments: [false, true])
    func aRefusedReservationLeavesTheCurrentOne(live: Bool) throws {
        let (rig, _) = try ReceiverTests().prepared(.correction, live: live)
        let pending = try #require(rig.core.currentReservation)
        var refused: Step?
        rig.duringSend = { driver in
            let frame = InputContext(token: pending.notice.token, trigger: .click, time: 0, revision: 0)
            refused = driver.core.reserve(pending.callback, due: 99, frame)
            #expect(driver.core.reservation?.notice == pending.notice, "the reservation is kept")
        }
        try rig.key(.character, scriptedReply("かりに", live: live))
        if case .perform? = refused { Issue.record("a reservation was made during an operation") }
        #expect(refused != nil, "the reservation was tried during the send")
    }

}
