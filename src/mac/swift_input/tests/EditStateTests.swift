// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
import TitiqSplitMark
@testable import TitiqInput

// One EditState on its own, taken to a stage by its own transitions. Core
// matches an answer before it comes here, so only these tests reach what the
// transitions themselves refuse (#360).
@MainActor
struct StageScript {
    static let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
    let state = EditState()

    static func token(_ operation: UInt64 = 1) -> Token {
        Token(owner: owner, operation: OperationID(operation), edit: nil)
    }

    static func context(_ operation: UInt64 = 1) -> InputContext {
        InputContext(token: token(operation), trigger: .key(.character), time: 1, revision: 0)
    }

    static func mark(_ text: String = "かな", revision: UInt64 = 1) throws -> Mark {
        Mark(version: EditVersion(edit: EditID(1), revision: RevisionID(revision)), text: text,
             range: DocumentRange(location: 1, length: text.utf16.count), protection: .normal,
             selection: try #require(MarkedRange(location: 0, length: 0, in: text)), styling: .plain,
             anchored: false)
    }

    static func plan(_ ordinal: UInt64 = 1, _ action: WriteAction = .commit("仮名"),
                     operation: UInt64 = 1) -> WritePlan {
        WritePlan(token: token(operation), ordinal: WriteOrdinal(ordinal), protection: .normal,
                  target: .noMark, action: action, anchor: nil)
    }

    static func marking(_ text: String = "仮") throws -> WriteAction {
        .mark(text, selection: try #require(MarkedRange(location: 0, length: 0, in: text)))
    }

    static func suffix() throws -> WritePlan.Split {
        .prefix(.init(text: "名", selection: try #require(MarkedRange(location: 0, length: 0, in: "名")),
                      destination: .init(edit: EditID(1), path: .located)))
    }

    static func committed(_ id: UInt64 = 1) throws -> Committed {
        Committed(id: id, text: "仮名", span: try #require(DocumentRange(location: 1, length: 2)),
                  caret: try #require(DocumentRange(location: 3, length: 0)), cursorOffset: 0)
    }

    func edit(_ mark: Mark) {
        state.enterRecovery(mark)
        state.reconcile(mark)
    }

    @discardableResult
    func write(_ plan: WritePlan, offering offered: EditPhase = .idle(.unknown)) throws -> PlannedWrite {
        try #require(state.plan(plan, Self.context(), then: .finish))
        return try #require(state.issue(plan, admit: { _ in true }, offering: { _, _ in offered }))
    }

    var call: SDKCall? {
        if case .writing(_, _, _, let call) = state.stage { return call }
        return nil
    }
}

@MainActor
struct EditStateTests {
    private let script = StageScript()
    private var state: EditState { script.state }

    // A plan of another ordinal issues nothing, even of the same operation.
    @Test func onlyThePlannedWriteIsIssued() throws {
        let plan = StageScript.plan(1)
        try #require(state.plan(plan, StageScript.context(), then: .finish))
        var asked = 0
        let stray = state.issue(StageScript.plan(2), admit: { _ in true }, offering: { _, _ in
            asked += 1
            return .idle(.unknown)
        })
        #expect(stray == nil && asked == 0, "the stray plan offered nothing")
        #expect(!state.stage.started && state.stage.destination?.ordinal == plan.ordinal)
        #expect(state.issue(plan, admit: { _ in true }, offering: { prior, _ in prior }) != nil)
    }

    // A late return of another write, or of another operation's write with
    // the same number, does not mark this call as over.
    @Test func aCallReturnsOnlyForItsOwnWrite() throws {
        let plan = StageScript.plan(1)
        try script.write(plan)
        state.callReturned(StageScript.plan(2))
        state.callReturned(StageScript.plan(1, operation: 2))
        #expect(script.call == .running)
        state.callReturned(plan)
        #expect(script.call == .returned)
    }

    // The outcome of another issued write, equal in every value, ends nothing.
    @Test func onlyTheIssuedWriteIsAnswered() throws {
        let mark = try StageScript.mark()
        let plan = StageScript.plan()
        let issued = try script.write(plan, offering: .editing(mark))
        let stranger = try StageScript().write(plan)
        #expect(state.wrote(stranger, .unconfirmed) == nil && script.call == .running)
        let left = state.wrote(issued, .unconfirmed)
        #expect(left?.version == mark.version && left?.anchored == true)
    }

    // A commit ends the mark it was made from, and no newer one.
    @Test func aCommitEndsOnlyTheMarkItWasMadeFrom() throws {
        let mark = try StageScript.mark(revision: 2)
        script.edit(mark)
        state.committed(try StageScript.mark(revision: 1).version, leaving: .committed(try StageScript.committed()))
        #expect(state.stage.content.mark?.version == mark.version)
        state.committed(nil, leaving: .committed(try StageScript.committed()))
        #expect(state.stage.content.mark?.version == mark.version)
        state.committed(mark.version, leaving: .committed(try StageScript.committed(7)))
        #expect(state.stage.content.undoTarget?.id == 7)
    }

    // The rest of a split still waits after a commit: it is not lost.
    @Test func aCommitKeepsTheRestOfASplit() throws {
        var plan = StageScript.plan()
        plan.split = try StageScript.suffix()
        let issued = try script.write(plan)
        #expect(state.wrote(issued, .unlocatedPrefix) == nil)
        state.committed(nil, leaving: .committed(try StageScript.committed()))
        guard case .ready(.remainder(nil, _)) = state.stage else {
            Issue.record("the rest was dropped: \(state.stage)")
            return
        }
    }

    // A report read for an older mark neither ends nor replaces a newer one.
    @Test func anOlderMarkNeitherEndsNorReplacesANewerOne() throws {
        let old = try StageScript.mark("古い", revision: 1)
        let mark = try StageScript.mark(revision: 2)
        script.edit(mark)
        state.markEnded(old.version)
        state.reconcile(old)
        #expect(state.stage.content.mark?.text == "かな" && state.stage.content.mark?.version == mark.version)
        state.markEnded(mark.version)
        #expect(state.stage.content.mark == nil)
    }

    // A click in a split's write is not an ordinary one: its place is proven
    // by the split, so the mark it offers is not anchored here.
    @Test(arguments: [false, true])
    func aClickAnchorsTheMarkOfAnOrdinaryWriteOnly(split: Bool) throws {
        var plan = StageScript.plan(1, try StageScript.marking())
        if split { plan.split = .immediate(.init(edit: EditID(1), path: .implicit)) }
        try script.write(plan, offering: .editing(try StageScript.mark("仮")))
        #expect(state.anchorWrittenMark() != split)
        guard case .writing(_, .editing(let offered), _, .running) = state.stage else {
            Issue.record("the write did not go on: \(state.stage)")
            return
        }
        #expect(offered.anchored != split)
    }

    // An answer of another operation ends neither a preparation nor a query,
    // and a second request does not take the place of the first.
    @Test func anotherOperationsAnswerEndsNothing() throws {
        let (own, other) = (StageScript.context(), StageScript.context())
        try #require(state.prepare(own))
        #expect(!state.prepared(true, other) && state.stage.context === own)
        #expect(state.prepared(true, own))

        let request = StageScript.request(.key)
        guard case .sent = state.send(request, own, then: .finish) else {
            Issue.record("a ready stage refused a request")
            return
        }
        guard case .notReady = state.send(StageScript.request(.submit, id: 2), other, then: .finish) else {
            Issue.record("a second request took the first one's place")
            return
        }
        #expect(!state.answered(other) && state.stage.completion == .request(request.id))
        #expect(state.answered(own))
    }
}

extension StageScript {
    static func request(_ kind: Request.Kind, id: UInt64 = 1) -> Request {
        let settings = InputSettings(mode: .hiragana, liveConversion: false, correctionContext: false,
                                     yenAsBackslash: false)
        return Request(token: token(), id: RequestID(id), kind: kind, revision: 0,
                       context: RequestContext(settings: settings, capabilities: [],
                                               text: .normal(preceding: nil, correctionPreceding: nil),
                                               privateInput: nil))
    }
}
