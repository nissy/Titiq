// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Script only the external Client's replies. Neither these replies nor the
// IME-side insertions below are observations of Session or learning.
func scriptedReply(_ mark: String? = nil, commit: String? = nil,
                   mode: InputMode = .hiragana, comeback: InputMode? = nil, consumed: Bool? = true,
                   sent: Bool = true, error: Reply.Error? = .success,
                   candidates: CandidatePage? = nil, callback: Reply.Callback? = nil,
                   undoID: UInt64? = nil, deletion: Reply.Deletion? = nil) -> Reply {
    let result = commit.map {
        Reply.Commit(type: 1, text: $0, key: nil, cursorOffset: nil, undoID: undoID)
    }
    let preedit = mark.map { text in
        let count = UInt32(text.unicodeScalars.count)
        let segment = Reply.Segment(annotation: 1, value: text, scalarCount: count,
                                    key: nil, pendingRoman: nil, correctedReading: nil,
                                    readingCorrectionType: nil)
        return Reply.Preedit(cursor: count, highlightedPosition: nil, toggleable: nil,
                             segments: [segment])
    }
    return Reply(sent: sent, sessionID: 1, error: error, consumed: consumed, privateInput: nil,
                 mode: mode, status: .init(activated: mode != .direct, mode: mode,
                                           comebackMode: comeback, undoAvailable: nil),
                 result: result, preedit: preedit, deletion: deletion, candidates: candidates,
                 callback: callback, live: .init(conversion: nil, pending: nil, reading: nil,
                                                 correctionPending: callback != nil,
                                                 precedingTextRequestLength: nil),
                 replayKeyAfterCommit: nil)
}

@MainActor
final class CoreRig {
    enum Failure: Error {
        case unterminated, noKeyAnswer, extraKeyAnswer, missingReply, unusedReply
        case invalidRequest, unauthorizedWrite, unexpectedCommand
    }

    enum Action: Equatable {
        case observe, readSelection, check, prepare, testKey, key, submit, reset
        case callback(Int32?), external, toggle, mode(InputMode), reconvert, candidate, correct
        case prepareUndo(UInt64), undo(UInt64)
        case permit, mark, commit, show, hide, displayMode, reserve, cancel
        case finish(Disposition), delegate
    }

    let core: Core
    var document: FakeDocument
    var owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
    var now: UInt64 = 0
    var log: [Action] = []
    var requests: [Request] = []
    var writes: [WritePlan] = []
    var page: (Token, ListID, CandidatePage)?
    var reservation: (Token, ReservationID, UInt64)?
    var duringSend: ((CoreRig) throws -> Void)?
    var afterWrite: ((CoreRig) throws -> Void)?
    var nextWriteUnconfirmed = false
    var probeSucceeds = true

    init(_ document: FakeDocument = FakeDocument(), mode: InputMode = .hiragana,
         live: Bool = false, probe: Bool = false) throws {
        self.document = document
        core = Core(settings: InputSettings(mode: mode, liveConversion: live,
                                           correctionContext: probe, yenAsBackslash: false))
        try notify(.activate(owner))
        clearLog()
    }

    func clearLog() {
        log.removeAll()
        requests.removeAll()
        writes.removeAll()
    }

    func notify(_ event: Event.Kind, reply: Reply? = nil, then second: Reply? = nil) throws {
        guard try drive(event, reply: reply, then: second) == nil else { throw Failure.extraKeyAnswer }
    }

    @discardableResult
    func key(_ key: KeyKind, _ reply: Reply? = nil, then second: Reply? = nil,
             third: Reply? = nil, character: String = "a") throws -> Disposition {
        let target = document
        guard let answer = try drive(.key(owner, key), reply: reply, then: second, third: third)
        else { throw Failure.noKeyAnswer }
        if answer == .passThrough {
            log.append(.delegate)
            try target.delegated(key, character: character)
        }
        return answer
    }

    func step(_ kind: Event.Kind) -> Step {
        now += 1
        return core.reduce(Event(uptimeNanoseconds: now, kind: kind))
    }

    func drive(_ event: Event.Kind, reply: Reply?, then second: Reply?, third: Reply? = nil) throws -> Disposition? {
        // Each explicit call has its own script, even during synchronous reentry.
        var pending = [reply, second, third].compactMap { $0 }
        var next = event
        for _ in 0..<64 {
            switch step(next) {
            case .perform(let effect):
                next = try complete(effect, reply: &pending)
            case .finish(let disposition):
                guard pending.isEmpty else { throw Failure.unusedReply }
                log.append(.finish(disposition))
                return disposition
            case .idle:
                guard pending.isEmpty else { throw Failure.unusedReply }
                return nil
            }
        }
        throw Failure.unterminated
    }

    private func complete(_ effect: Effect, reply: inout [Reply]) throws -> Event.Kind {
        switch effect {
        case .external(let token, _):
            log.append(.external)
            return .externalDone(token)
        case .observe(let token):
            log.append(.observe)
            core.observeLength(document.secure ? nil : document.text.utf16.count, for: token)
            return .observed(token, document.observation)
        case .readSelection(let token, let protection):
            log.append(.readSelection)
            return .readSelection(token, protection, document.selectedText())
        case .check(let token, let proof):
            log.append(.check)
            return .checked(token, document.check(proof))
        case .prepare(let token):
            log.append(.prepare)
            return .prepared(token, succeeded: true)
        case .send(let request):
            guard core.beginRequest(request) else { throw Failure.invalidRequest }
            requests.append(request)
            let response = try send(request.kind, pending: &reply)
            let hook = duringSend
            duringSend = nil
            try hook?(self)
            return .replied(request.token, request.id, response, protection: document.secure ? .protected : .normal)
        case .write(let plan):
            guard core.isCurrent(plan.token), plan.token.owner == owner,
                  case .issued(let permit) = core.issuePermit(plan) else {
                throw Failure.unauthorizedWrite
            }
            log.append(.permit)
            writes.append(plan)
            let uncertain = nextWriteUnconfirmed
            nextWriteUnconfirmed = false
            try document.write(permit)
            switch plan.action {
            case .mark: log.append(.mark)
            case .commit: log.append(.commit)
            }
            let hook = afterWrite
            afterWrite = nil
            try hook?(self)
            let protection: Protection = document.secure ? .protected : .normal
            guard core.isCurrent(plan.token), protection == plan.protection else {
                return .wrote(plan.token, plan.ordinal, .targetChanged)
            }
            // A scripted SDK result. EditProof and real SDK reads are
            // separate tests; inspect the actual UTF-16 document independently.
            return .wrote(plan.token, plan.ordinal, uncertain ? .unconfirmed : .confirmed)
        case .present(let token, let change):
            switch change {
            case .showCandidates(let id, let output, _):
                page = output.candidates.map { (token, id, $0) }
                log.append(.show)
            case .hideCandidates(let id):
                if page?.1 == id { page = nil }
                log.append(.hide)
            case .mode: log.append(.displayMode)
            }
            return .presented(token, succeeded: true)
        case .schedule(let token, let change):
            let id: ReservationID
            switch change {
            case .reserve(let next, _, let time):
                id = next
                reservation = (token, id, time)
                log.append(.reserve)
            case .cancel(let old):
                id = old
                if reservation?.1 == old { reservation = nil }
                log.append(.cancel)
            }
            return .scheduled(token, id, succeeded: true)
        }
    }

    private func send(_ kind: Request.Kind, pending: inout [Reply]) throws -> Reply {
        switch kind {
        case .testKey:
            log.append(.testKey)
            return scriptedReply(consumed: false, sent: probeSucceeds)
        case .resetContext:
            log.append(.reset)
            return scriptedReply(mode: core.mode, consumed: false)
        case .turnOff:
            log.append(.mode(.direct))
            return scriptedReply(mode: .direct)
        case .mode(let mode), .turnOn(let mode):
            log.append(.mode(mode))
            return scriptedReply(document.markedText, mode: mode)
        case .key: log.append(.key)
        case .submit: log.append(.submit)
        case .reconvert(let original):
            #expect(original.range.location == document.selection.lowerBound)
            #expect(original.range.length == document.selection.count)
            let selected = Array(document.text.utf16)[document.selection]
            #expect(selected.elementsEqual(original.text.utf16))
            log.append(.reconvert)
        case .correct: log.append(.correct)
        case .callback(let command): log.append(.callback(command.commandType))
        case .candidate: log.append(.candidate)
        case .prepareUndo(let id): log.append(.prepareUndo(id))
        case .undo(let id): log.append(.undo(id))
        case .toggleKana: log.append(.toggle)
        case .commitRaw, .getStatus:
            throw Failure.unexpectedCommand
        }
        guard !pending.isEmpty else { throw Failure.missingReply }
        return pending.removeFirst()
    }
}

@MainActor
struct CoreTests {
    @Test(arguments: [false, true])
    func applicationShortcutLeavesTheCurrentMarkAlone(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("あ"))
        rig.clearLog()
        try rig.key(.unmapped)
        #expect(rig.log == [.finish(.passThrough), .delegate])
        #expect(rig.document.markedText == "あ")
        try rig.key(.character, scriptedReply("あい"))
        #expect(rig.document.text == "前あい後")
    }

    @Test(arguments: [false, true])
    func failedProbeDoesNotDelegateTheKey(live: Bool) throws {
        let rig = try CoreRig(live: live, probe: true)
        rig.probeSucceeds = false
        try rig.key(.character, scriptedReply("あ"))
        try rig.key(.return, scriptedReply(commit: "あ"))
        #expect(rig.log.filter { $0 == .testKey || $0 == .key } == [.testKey, .key, .key])
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(!rig.log.contains(.delegate))
        #expect(rig.document.text == "前あ後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 2..<2)
    }

    @Test func failedSendAndNewKeyHaveSeparateDestinations() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply(consumed: nil, sent: false, error: nil))
        #expect(rig.document.text == "前a後")
        #expect(rig.log.suffix(2).elementsEqual([.finish(.passThrough), .delegate]))
        #expect(rig.writes.isEmpty)
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.requests.count == 2)
        #expect(rig.document.text == "前aあ後")
        #expect(rig.document.mark == 2..<3)
    }

    @Test(arguments: [false, true])
    func failedRestoreEndsOnlyTheOriginalReturn(live: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        let first = try rig.key(.return, scriptedReply(consumed: nil, sent: false, error: .restoreFailed))
        #expect(first == .consumed)
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == nil)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        let second = try rig.key(.return, scriptedReply(consumed: false))
        #expect(second == .passThrough)
        #expect(rig.document.text == "前日本\n後")
        #expect(rig.log.filter { $0 == .delegate }.count == 1)
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.document.text == "前日本\nい後")
        #expect(rig.document.mark == 4..<5)
    }

    @Test func rejectedProofOfChangedMarkStopsTheOldRequest() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        try rig.notify(.click(rig.owner))
        try rig.document.replace("東京", cursor: 2..<2)
        rig.document.readable = false
        rig.clearLog()
        try rig.key(.return)
        #expect(rig.log.contains(.check))
        #expect(!rig.log.contains(.key))
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前東京後")
        // The application finishes the changed mark before returning control.
        rig.document.mark = nil
        rig.document.readable = true
        try rig.key(.character, scriptedReply("あ"))
        #expect(rig.document.text == "前東京あ後")
        #expect(rig.document.mark == 3..<4)
    }

    @Test func uncertainCommitIsNotReplayedByTheNextKey() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.nextWriteUnconfirmed = true
        try rig.key(.return, scriptedReply(commit: "日本"))
        try rig.key(.character, scriptedReply("い"))
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.log.filter { $0 == .reset }.count == 1)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
    }

    // Model calibration only. These conditions can make an application
    // duplicate text despite a plausible report to the input method.
    @Test func documentDoesNotConflateTheReportWithTheActualTarget() throws {
        let doc = FakeDocument("前日本後", selection: 3..<3)
        doc.ignoresReplacement = true
        try doc.replace("日本", at: 1..<3, cursor: 2..<2)
        #expect(doc.text == "前日本日本後")
        #expect(doc.mark == 3..<5)
        let report = doc.observation
        doc.reportedMark = .value(try #require(DocumentRange(location: 3, length: 2)))
        doc.mark = nil
        #expect(doc.observation == report)
        try doc.replace("い")
        #expect(doc.text == "前日本日本い後")
    }

    @Test func protectedKeysOmitTheProbeAndSelection() throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, probe: true)
        try rig.key(.character, scriptedReply("あ"))
        try rig.key(.return, scriptedReply(commit: "あ"))
        #expect(rig.requests.map(\.context.text) == [.protected, .protected])
        #expect(doc.selectionReads == 0)
        #expect(doc.textReads == 0)
        #expect(doc.text == "前あ後")
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.testKey))
    }

    @Test func protectedExplicitSelectionOnlyReadsItsOwnRange() throws {
        let doc = FakeDocument("前nihon後", selection: 1..<6)
        doc.secure = true
        let rig = try CoreRig(doc, probe: true)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("nihon"))
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(doc.selectionReads == 2)
        #expect(doc.textReads == 0)
        #expect(doc.mark == 1..<6)
        #expect(doc.text == "前nihon後")
    }

    @Test func oldResponseCannotWriteAfterChangingFields() throws {
        let first = FakeDocument()
        let second = FakeDocument("別欄")
        let rig = try CoreRig(first)
        let old = rig.owner
        rig.duringSend = { driver in
            driver.document = second
            driver.owner = Owner(controller: old.controller, field: FieldID(2), activation: ActivationID(2))
            try driver.notify(.activate(driver.owner))
        }
        let answer = try rig.key(.character, scriptedReply("あ"))
        #expect(answer == .consumed)
        #expect(rig.writes.isEmpty)
        #expect(first.text == "前後")
        #expect(second.text == "別欄")
        try rig.key(.character, scriptedReply("い"))
        #expect(second.text == "別い欄")
        #expect(first.text == "前後")
    }

    // SplitCommitBlocksReentrantServerRequestsDuringFirstWrite
    @Test func nestedKeyDuringSplitHasItsOwnSingleAnswer() throws {
        let rig = try CoreRig()
        try rig.key(.character, scriptedReply("日本"))
        rig.clearLog()
        rig.afterWrite = { driver in
            let inner = try driver.key(.character, character: "i")
            #expect(inner == .passThrough)
        }
        let outer = try rig.key(.character, scriptedReply("あ", commit: "日本"))
        #expect(outer == .consumed)
        let actions = rig.log.filter { ![.observe, .check, .show, .hide].contains($0) }
        #expect(actions == [.key, .permit, .commit, .reset,
                            .finish(.passThrough), .delegate, .finish(.consumed)])
        #expect(rig.document.text == "前日本i後")
        #expect(rig.document.mark == nil)
    }

    @Test func unrelatedOrRepeatedCompletionsCannotAdvanceAnOperation() throws {
        let rig = try CoreRig()
        rig.duringSend = { driver in
            let request = try #require(driver.requests.last)
            #expect(!driver.core.beginRequest(request))
            let token = request.token
            guard case .idle = driver.step(.replied(token, RequestID(0), scriptedReply("別"))),
                  case .idle = driver.step(.presented(token, succeeded: true)),
                  case .idle = driver.step(.observed(token, driver.document.observation))
            else { Issue.record("Foreign completion advanced the call"); return }
        }
        rig.afterWrite = { driver in
            let plan = try #require(driver.writes.last)
            if case .issued = driver.core.issuePermit(plan) {
                Issue.record("Issued a second permit for the same write")
            }
        }
        try rig.key(.character, scriptedReply("あ"))
        let request = try #require(rig.requests.first)
        let plan = try #require(rig.writes.first)
        guard case .idle = rig.step(.replied(request.token, request.id, scriptedReply("別"))),
              case .idle = rig.step(.wrote(plan.token, plan.ordinal, .confirmed))
        else { Issue.record("Repeated completion advanced the call"); return }
        #expect(rig.document.text == "前あ後")
        #expect(rig.writes.count == 1)
    }

    @Test func replacedPageRejectsTheOldClickEvenIfTheRowsMatch() throws {
        let rig = try CoreRig()
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        let shown = scriptedReply("日本", candidates: page)
        try rig.key(.character, shown)
        let first = try #require(rig.page)
        try rig.key(.space, shown)
        let current = try #require(rig.page)
        #expect(first.1 != current.1)
        func choice(_ id: ListID) -> CandidateAction {
            CandidateAction(list: id, kind: .select, category: .conversion, id: 1, value: "二本")
        }
        rig.clearLog()
        try rig.notify(.candidate(first.0, choice(first.1)))
        #expect(rig.log.isEmpty)
        try rig.notify(.candidate(current.0, choice(current.1)), reply: scriptedReply("二本"))
        #expect(rig.log.filter { $0 == .candidate }.count == 1)
        #expect(rig.document.text == "前二本後")
    }

    @Test func replacedCorrectionCannotFireTwiceOnTheSameReading() throws {
        let rig = try CoreRig(live: true)
        func waiting(_ generation: UInt32) -> Reply {
            scriptedReply("にほん", callback: .init(commandType: 29, generation: generation,
                                               reading: "にほん", delayMilliseconds: 10))
        }
        try rig.key(.character, waiting(10))
        let first = try #require(rig.reservation)
        try rig.key(.character, waiting(11))
        let current = try #require(rig.reservation)
        #expect(first.1 != current.1)
        rig.now = current.2
        rig.clearLog()
        try rig.notify(.correctionDue(first.0, first.1))
        #expect(rig.log.isEmpty)
        try rig.notify(.correctionDue(current.0, current.1), reply: scriptedReply("日本"))
        try rig.notify(.correctionDue(current.0, current.1))
        #expect(rig.log.filter { $0 == .correct }.count == 1)
        #expect(!rig.log.contains(.commit))
        #expect(rig.document.markedText == "日本")
    }
}
