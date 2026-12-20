// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// What a second user edit owes each stage (EditStage.replacement). A wrong
// answer here leaves a mark of a retired write out of recovery, or a server
// session that still holds it (#237, #360).
@MainActor
struct EditStageTests {
    private enum Owed: Equatable { case decline, keep, retire(Replacement) }

    private func owed(_ script: StageScript) -> Owed {
        switch script.state.stage.replacement(script.state.evidence) {
        case .decline: return .decline
        case .keep: return .keep
        case .retire(let obligation): return .retire(obligation.replacement)
        }
    }

    @Test func aStageWithNoOperationRetiresNothing() throws {
        let script = StageScript()
        #expect(owed(script) == .keep)
        try #require(script.state.prepare(StageScript.context()))
        #expect(owed(script) == .decline)
        let failed = StageScript()
        let context = StageScript.context()
        try #require(failed.state.prepare(context) && failed.state.prepared(false, context))
        #expect(owed(failed) == .decline)
        let resetting = StageScript()
        resetting.state.awaitReset()
        #expect(owed(resetting) == .decline)
    }

    // Only a started request bound to another insertion point must stop the
    // typing there.
    @Test(arguments: [false, true], [false, true])
    func aRequestIsDetachedOnlyOnceStartedElsewhere(elsewhere: Bool, started: Bool) throws {
        let script = StageScript()
        var request = StageScript.request(.key)
        if elsewhere {
            request.typingTarget = TypingTarget(range: try #require(DocumentRange(location: 4, length: 0)),
                                                text: "", report: .absent)
        }
        guard case .sent = script.state.send(request, StageScript.context(), then: .finish) else {
            Issue.record("the request was not sent")
            return
        }
        if started { try #require(script.state.startRequest(request.id, admit: { _ in true }) != nil) }
        #expect(owed(script) == .retire(elsewhere && started ? .detach : .proceed))
    }

    @Test func aPreviewBeingConfirmedIsDetached() throws {
        let script = StageScript()
        var mark = try StageScript.mark()
        mark.undo = .preview(try StageScript.committed(7), inferred: nil)
        script.state.enterRecovery(mark)
        guard case .sent = script.state.send(StageScript.request(.undo(7)), StageScript.context(), then: .finish) else {
            Issue.record("the preview was not confirmed")
            return
        }
        #expect(owed(script) == .retire(.detach))
    }

    private enum Write: CaseIterable { case mark, repliedMark, preview, commit, repliedCommit, split, rest }

    private func plan(_ write: Write) throws -> WritePlan {
        switch write {
        case .mark, .repliedMark: return StageScript.plan(1, try StageScript.marking())
        case .preview:
            var plan = StageScript.plan(1, try StageScript.marking())
            plan.verification = .undoPreview
            return plan
        case .commit, .repliedCommit: return StageScript.plan()
        case .split:
            var plan = StageScript.plan()
            plan.split = try StageScript.suffix()
            return plan
        case .rest:
            var plan = StageScript.plan(1, try StageScript.marking())
            plan.split = .immediate(.init(edit: EditID(1), path: .implicit))
            return plan
        }
    }

    // A planned write of a reply detaches: the session already went on to
    // what the field will not show (#399). Once written, the field shows it
    // too. A preview and a redrawn mark changed nothing there. A commit
    // resets in any case: requests wait while it is written.
    @Test func aWriteOwesWhatItLeftOnTheServer() throws {
        for write in Write.allCases {
            let script = StageScript()
            script.state.committed(nil, leaving: .committed(try StageScript.committed()))
            // A commit the application asks for keeps no reply to display.
            if write == .repliedMark || write == .preview { script.state.evidence.reply = scriptedReply("仮") }
            if [.repliedMark, .repliedCommit, .preview].contains(write) { script.state.evidence.fallOutOfStep() }
            let plan = try plan(write)
            try #require(script.state.plan(plan, StageScript.context(), then: .finish))
            let planned: Replacement, written: Replacement
            switch write {
            case .mark, .preview: (planned, written) = (.proceed, .proceed)
            case .repliedMark: (planned, written) = (.detach, .proceed)
            case .commit: (planned, written) = (.reset, .reset)
            case .repliedCommit: (planned, written) = (.detach, .reset)
            case .split, .rest: (planned, written) = (.detach, .detach)
            }
            #expect(owed(script) == .retire(planned), "planned \(write)")
            try #require(script.state.issue(plan, admit: { _ in true }, offering: { prior, _ in prior }) != nil)
            #expect(owed(script) == .retire(written), "running \(write)")
            script.state.callReturned(plan)
            #expect(script.call == .returned && owed(script) == .retire(written), "returned \(write)")
        }
    }
}
