// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput
import TitiqReplyFixture

// Script only the external Client's replies. Neither these replies nor the
// IME-side insertions below are observations of Session or learning.
func scriptedReply(_ mark: String? = nil, commit: String? = nil,
                   mode: InputMode? = .hiragana, comeback: InputMode? = nil, consumed: Bool? = true,
                   sent: Bool = true, error: Reply.Error? = .success,
                   candidates: CandidatePage? = nil, callback: Reply.Callback? = nil,
                   undoID: UInt64? = nil, deletion: Reply.Deletion? = nil,
                   cursorOffset: Int32? = nil, preeditCursor: UInt32? = nil, live: Bool? = nil,
                   precedingLength: UInt32? = nil, replayKeyAfterCommit: Bool? = nil) -> Reply {
    let result = commit.map {
        Reply.Commit(type: 1, text: $0, key: nil, cursorOffset: cursorOffset, undoID: undoID)
    }
    let preedit = mark.map { text in
        let count = UInt32(text.unicodeScalars.count)
        let segment = Reply.Segment(annotation: 1, value: text, scalarCount: count,
                                    key: nil, pendingRoman: nil, correctedReading: nil,
                                    readingCorrectionType: nil)
        return Reply.Preedit(cursor: preeditCursor ?? count, highlightedPosition: nil, toggleable: nil,
                             segments: [segment])
    }
    return Reply(sent: sent, sessionID: 1, error: error, consumed: consumed, privateInput: nil,
                 mode: mode, status: mode.map {
                     .init(activated: $0 != .direct, mode: $0, comebackMode: comeback, undoAvailable: nil)
                 },
                 result: result, preedit: preedit, deletion: deletion, candidates: candidates,
                 callback: callback, live: .init(conversion: live, pending: nil, reading: nil,
                                                 correctionPending: callback != nil,
                                                 precedingTextRequestLength: precedingLength),
                 replayKeyAfterCommit: replayKeyAfterCommit)
}

@MainActor
final class CoreRig {
    enum Failure: Error {
        case unterminated, noKeyAnswer, extraKeyAnswer, missingReply, unusedReply
        case invalidRequest, unauthorizedWrite, unexpectedCommand
    }

    enum Action: Equatable {
        case observe, readSelection, check, prepare, refreshSettings, testKey, key, submit, reset
        case callback(Int32?), external, toggle, mode(InputMode), reconvert, candidate, correct
        case prepareUndo(UInt64), undo(UInt64), commitRaw
        case permit, mark, commit, show, hide, displayMode, reserve, cancel
        case finish(Disposition), delegate
    }

    let core: Core
    // Protection is the fake field's, read anew on each call as the system's
    // is in the product: the rig drives the same checks (#268).
    var host: HostAdapter {
        HostAdapter(capabilities: core.capabilities) { [unowned self] in document.secure }
    }
    private(set) var session: FakeSession

    // A step-by-step test may delay delivery of the returned event.
    func accept(_ response: Reply, for request: Request, protection: Protection? = nil) -> Event.Kind {
        session.apply(response, to: request)
        return .replied(request.token, request.id, response, protection: protection)
    }

    private var fields: [FakeDocument]
    private var activation: UInt64 = 1
    var document: FakeDocument
    var owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
    var now: UInt64 = 0
    var log: [Action] = []
    struct Launch: Equatable { let mode: Int32; let selection: String? }
    // Tools the fake executor would have launched, with their initial text.
    var launches: [Launch] = []
    // The edit each display or hide named (#259).
    var presentedEdits: [EditID?] = []
    var presentedHeld: [Int] = []
    var requests: [Request] { session.requests }
    var writes: [WritePlan] = []
    var page: (Token, ListID, CandidatePage)?
    private(set) var modeSelections: [InputMode] = []
    var reservation: (Token, ReservationID, UInt64)?
    typealias Hook = (CoreRig) throws -> Void
    var preparedSettings: InputSettings?
    var duringPrepare: Hook?
    var duringObservation: Hook?
    var duringSelectionRead: Hook?
    var beforeTypingCheck: Hook?
    var contextAtSend: RequestContext?
    var beforeSend: Hook?
    var duringSend: Hook?
    var beforeWrite: Hook?
    var duringWrite: Hook?
    var afterWrite: Hook?
    var nextWriteApplies = true
    // When it answers true, a mark query of the client that writes raises
    // (TitiqMarkRaisingClient), as a host whose query fails (#312).
    var markQueryRaises: (() -> Bool)?
    var nextWriteOutcome: WriteOutcome?
    var nextWriteUnconfirmed: Bool {
        get { nextWriteOutcome == .unconfirmed }
        set { nextWriteOutcome = newValue ? .unconfirmed : nil }
    }
    var viaHost = false
    // The correction length the converter asks for with a reconversion.
    var reconversionLength: UInt32 = 0
    private(set) var outcomes: [WriteOutcome] = []
    // What the adapter answered for each selection read.
    private(set) var selectionAnswers: [Observed<SelectedText>] = []
    var nextModeReply: Reply?
    // A rejected edit can prevent SEND_KEY entirely. Do not require a reply
    // or skip applying a delegated key just because we prepared one.
    var replyIfKeySent: Reply?
    var resetSucceeds = true
    var probeSucceeds = true

    init(_ document: FakeDocument = FakeDocument(), mode: InputMode = .hiragana,
         live: Bool = false, probe: Bool = false) throws {
        self.document = document
        fields = [document]
        session = FakeSession(live: live, mode: mode)
        let settings = InputSettings(mode: mode, liveConversion: live,
                                     correctionContext: probe, yenAsBackslash: false)
        preparedSettings = settings
        core = Core(settings: settings)
        try notify(.activate(owner))
        clearLog()
    }

    func clearLog() {
        log.removeAll()
        session.clearLog()
        writes.removeAll()
        modeSelections.removeAll()
        outcomes.removeAll()
    }

    func deactivate() throws {
        page = nil
        reservation = nil
        try notify(.deactivate(owner))
    }

    // Preserve the identity of each field across A → B → A. A repeated
    // activation can be ignored by Core while the field is being prepared.
    func activate(_ target: FakeDocument, deactivateFirst: Bool = true) throws {
        if deactivateFirst && document !== target && core.active { try deactivate() }
        if !fields.contains(where: { $0 === target }) { fields.append(target) }
        let index = try #require(fields.firstIndex { $0 === target })
        activation += 1
        document = target
        owner = Owner(controller: owner.controller, field: FieldID(UInt64(index + 1)),
                      activation: ActivationID(activation))
        try notify(.activate(owner))
        if let current = core.owner { owner = current }
    }

    func notify(_ event: Event.Kind, reply: Reply? = nil, then second: Reply? = nil) throws {
        guard try drive(event, reply: reply, then: second) == nil else { throw Failure.extraKeyAnswer }
    }

    @discardableResult
    func key(_ key: KeyKind, _ reply: Reply? = nil, then second: Reply? = nil,
             third: Reply? = nil, character: String = "a") throws -> Disposition {
        try dispatch(key, character: character, reply: reply, then: second, third: third)
    }

    @discardableResult
    func press(_ input: FakeSession.Input, character: String = "a") throws -> Disposition {
        let key: KeyKind
        switch input {
        case .text: key = .character
        case .enter: key = .return
        case .escape: key = .escape
        case .delete: key = .delete
        case .modifier: key = .other
        case .kana: key = .kana
        }
        return try dispatch(key, character: character, input: input)
    }

    private func dispatch(_ key: KeyKind, character: String, reply: Reply? = nil,
                          then second: Reply? = nil, third: Reply? = nil,
                          input: FakeSession.Input? = nil) throws -> Disposition {
        let event: Event.Kind
        if case .modifier? = input { event = .modifier(owner, key) } else { event = .key(owner, key) }
        let target = document
        guard let answer = try drive(event, reply: reply, then: second, third: third, input: input)
        else { throw Failure.noKeyAnswer }
        if answer == .passThrough {
            log.append(.delegate)
            if case .modifier? = input { return answer }
            try target.delegated(key, character: character)
        }
        return answer
    }

    func undoLastCommit() throws {
        guard try drive(.reedit(owner), reply: nil, then: nil, input: .kana) == nil else {
            throw Failure.extraKeyAnswer
        }
    }

    func step(_ kind: Event.Kind) -> Step {
        now += 1
        return core.reduce(Event(uptimeNanoseconds: now, kind: kind))
    }

    func drive(_ event: Event.Kind, reply: Reply?, then second: Reply?, third: Reply? = nil,
               input: FakeSession.Input? = nil) throws -> Disposition? {
        // Each explicit call has its own script, even during synchronous reentry.
        var pending = [reply, second, third].compactMap { $0 }
        var next = event
        for _ in 0..<64 {
            switch step(next) {
            case .perform(let effect):
                next = try complete(effect, reply: &pending, input: input)
            case .finish(let disposition):
                guard pending.isEmpty else { throw Failure.unusedReply }
                log.append(.finish(disposition))
                return disposition
            case .idle:
                guard pending.isEmpty else { throw Failure.unusedReply }
                return nil
            case .openEmptyWordRegister:
                guard pending.isEmpty else { throw Failure.unusedReply }
                log.append(.external)
                if let tool = ExternalAction.emptyWordRegister {
                    launches.append(Launch(mode: tool.mode, selection: tool.selection))
                }
                return nil
            }
        }
        throw Failure.unterminated
    }

    private func complete(_ effect: Effect, reply: inout [Reply], input: FakeSession.Input?) throws -> Event.Kind {
        switch effect {
        case .external(let token, let action):
            log.append(.external)
            // The fake field is the current one only while the token is.
            if let tool = action.launch(current: core.isCurrent(token), normal: host.protection == .normal) {
                launches.append(Launch(mode: tool.mode, selection: tool.selection))
            }
            return .externalDone(token)
        case .observe(let token):
            log.append(.observe)
            let report = document.observation
            if case .normal(_, let caret) = report, caret != .forbidden {
                core.observeLength(document.length, for: token)
            }
            let hook = duringObservation
            duringObservation = nil
            try hook?(self)
            return .observed(token, report)
        case .readSelection(let token, let protection):
            log.append(.readSelection)
            let sender = document
            sender.countSelectionRead()
            let client = DocumentClient(sender)
            // The event happens inside the adapter's last query of the
            // selection, after its answer: the adapter's own checks decide.
            if let hook = duringSelectionRead {
                duringSelectionRead = nil
                client.afterSelectionQuery = (2, { try hook(self) })
            }
            let selection = host.selection(client, protection: protection) {
                self.core.isCurrent(token) && self.document === sender
            }
            if let error = client.failure { throw error }
            // The adapter stopped before that query: the event comes after it.
            if let (_, hook) = client.afterSelectionQuery { try hook() }
            selectionAnswers.append(selection)
            return .readSelection(token, protection, selection)
        case .check(let token, let proof):
            log.append(.check)
            let sender = document
            // Protected checks always use the adapter, as protected writes do (#268).
            guard viaHost || sender.secure else { return .checked(token, sender.check(proof)) }
            let client = DocumentClient(sender)
            func current() -> Bool { core.isCurrent(token) && document === sender }
            return .checked(token, host.check(proof, in: client, current: current))
        case .recover(let token, let query):
            log.append(.check)
            return .recovered(token, resolve(query))
        case .prepare(let token):
            log.append(.prepare)
            let caps = document.capabilities
            let hook = duringPrepare
            duringPrepare = nil
            try hook?(self)
            guard core.isCurrent(token), let preparedSettings else { return .prepared(token, succeeded: false) }
            session.live = preparedSettings.liveConversion
            return .prepared(token, succeeded: true, capabilities: caps, settings: preparedSettings)
        case .refreshSettings(let token, let caps):
            log.append(.refreshSettings)
            #expect(caps == core.capabilities)
            if let preparedSettings { session.live = preparedSettings.liveConversion }
            return .settingsRefreshed(token, preparedSettings)
        case .send(var request):
            let sender = document
            // One adapter for the whole call, as in InputDriver.call.
            let host = HostAdapter(capabilities: request.context.capabilities) { sender.secure }
            func sameTarget() -> Bool {
                guard let target = request.typingTarget else { return true }
                return host.matchesTypingTarget(target, client: DocumentClient(sender)) {
                    self.document === sender && self.core.isCurrent(request.token)
                }
            }
            if request.typingTarget != nil {
                let hook = beforeTypingCheck
                beforeTypingCheck = nil
                try hook?(self)
            }
            guard sameTarget() else { return .cancelledBeforeCall(request.token, request.id) }
            if let contextAtSend {
                // Only a test that injects a change of protection replaces
                // what the application would have built.
                request.context = contextAtSend
                self.contextAtSend = nil
            } else {
                // The same context the application builds just before the call.
                let token = request.token
                guard let checked = host.requestContext(
                    DocumentClient(sender), request: request, reconversionLength: reconversionLength,
                    current: { self.document === sender && self.core.isCurrent(token) })
                else { return .cancelledBeforeCall(request.token, request.id) }
                request.context = checked
            }
            if let hook = beforeSend {
                beforeSend = nil
                try hook(self)
                guard core.beginRequest(request) else { return .cancelledBeforeCall(request.token, request.id) }
            } else {
                guard core.beginRequest(request) else { throw Failure.invalidRequest }
            }
            let response = try send(request.kind, pending: &reply, input: input)
            session.apply(response, to: request)
            let hook = duringSend
            duringSend = nil
            try hook?(self)
            return .replied(request.token, request.id, response,
                            protection: host.protection, targetValid: sameTarget())
        case .write(let plan):
            let outcome = try write(plan)
            outcomes.append(outcome)
            return .wrote(plan.token, plan.ordinal, outcome)
        case .present(let token, let change):
            switch change {
            case .showCandidates(let id, let output, _, let edit, let held):
                presentedEdits.append(edit)
                presentedHeld.append(held)
                page = output.candidates.map { (token, id, $0) }
                log.append(.show)
            case .hideCandidates(let id, let edit):
                presentedEdits.append(edit)
                log.append(.hide)
                // RendererBridge.hide rejects a different live list.
                if let visible = page, visible.1 != id { return .presented(token, succeeded: false) }
                page = nil
            case .mode(let mode):
                log.append(.displayMode)
                if let mode { modeSelections.append(mode) }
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

    // Capture the caller's field and fault script before any reentrant
    // event. A nested write gets its own script and must never consume ours.
    private func write(_ plan: WritePlan) throws -> WriteOutcome {
        let target = document
        let (before, during, after) = (beforeWrite, duringWrite, afterWrite)
        let (applies, scripted) = (nextWriteApplies, nextWriteOutcome)
        beforeWrite = nil
        duringWrite = nil
        afterWrite = nil
        nextWriteApplies = true
        nextWriteOutcome = nil

        // As InputDriver: the field and the token. The adapter compares the
        // protection itself, so any write that meets protection goes to it.
        func current() -> Bool { target === document && core.isCurrent(plan.token) }
        guard core.isCurrent(plan.token), plan.token.owner == owner else { throw Failure.unauthorizedWrite }
        try before?(self)
        guard scripted != .notAttempted else { return .notAttempted }

        func entered() throws {
            switch plan.action {
            case .mark: log.append(.mark)
            case .commit: log.append(.commit)
            }
            try during?(self)
        }

        // Pass protected writes, split destinations and explicit boundary
        // cases through the actual SDK adapter with the field's protection.
        let checked = plan.splitPrefix || plan.anchor?.prefix != nil || plan.recovery != nil || plan.undoID != nil
            || plan.verification == .undoPreview || plan.undoRollback != nil
        if viaHost || checked || target.secure || plan.protection == .protected {
            let client = DocumentClient(target)
            client.applies = applies
            client.onWrite = entered
            client.afterWrite = { try after?(self) }
            var permits = 0
            let writer: AnyObject = markQueryRaises.map { TitiqMarkRaisingClient(target: client, raises: $0) } ?? client
            let outcome = host.apply(plan, to: writer, current: current) {
                guard case .issued(let permit) = self.core.issuePermit(plan) else { return .rejected }
                permits += 1
                self.log.append(.permit)
                self.writes.append(plan)
                return .issued(permit)
            }
            if let error = client.failure { throw error }
            #expect(permits == client.calls)
            #expect(client.calls == (outcome.attempted ? 1 : 0))
            if !outcome.attempted || outcome == .targetChanged { return outcome }
            return scripted ?? outcome
        } else {
            // Normal on both sides here: only the field and the token remain.
            guard current() else { return .notAttempted }
            guard case .issued(let permit) = core.issuePermit(plan) else { throw Failure.unauthorizedWrite }
            log.append(.permit)
            writes.append(plan)
            try entered()
            if applies { try target.write(permit) }
            try after?(self)
        }
        // As HostAdapter.apply after its write.
        guard current() && host.protection == plan.protection else { return .targetChanged }
        return scripted ?? .confirmed
    }

    private func send(_ kind: Request.Kind, pending: inout [Reply], input: FakeSession.Input?) throws -> Reply {
        switch kind {
        case .testKey:
            log.append(.testKey)
            return scriptedReply(consumed: false, sent: probeSucceeds)
        case .resetContext:
            log.append(.reset)
            return session.resetReply(succeeds: resetSucceeds)
        case .turnOff:
            log.append(.mode(.direct))
            defer { nextModeReply = nil }
            return nextModeReply ?? scriptedReply(mode: .direct)
        case .mode(let mode), .turnOn(let mode):
            log.append(.mode(mode))
            defer { nextModeReply = nil }
            return nextModeReply ?? scriptedReply(session.reading.isEmpty ? nil : session.reading, mode: mode)
        case .key:
            log.append(.key)
            if let replyIfKeySent {
                self.replyIfKeySent = nil
                return replyIfKeySent
            }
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
        case .commitRaw: log.append(.commitRaw)
        case .getStatus: throw Failure.unexpectedCommand
        }
        if let input, let output = session.response(to: kind, input: input) { return output }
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

    // SecureEventInputSuppressesAllSurroundingContext, with Tab as well.
    @Test(arguments: [false, true])
    func protectedKeysOmitTheProbeAndSelection(live: Bool) throws {
        let doc = FakeDocument()
        doc.secure = true
        let rig = try CoreRig(doc, live: live, probe: true)
        try rig.key(.character, scriptedReply("あ", live: live))
        try rig.key(.tab, scriptedReply("あ", live: live))
        try rig.key(.return, scriptedReply(commit: "あ", live: live))
        #expect(rig.requests.map(\.context.text) == [.protected, .protected, .protected])
        #expect(doc.selectionReads == 0)
        #expect(doc.textReads == 0)
        #expect(doc.text == "前あ後")
        #expect(doc.mark == nil)
        #expect(!rig.log.contains(.testKey))
    }

    // ReconvertDoesNotReadTextUnderSecureInput
    @Test(arguments: [false, true])
    func protectedExplicitSelectionOnlyReadsItsOwnRange(live: Bool) throws {
        let doc = FakeDocument("前nihon後", selection: 1..<6)
        doc.secure = true
        let rig = try CoreRig(doc, live: live, probe: true)
        try rig.notify(.reedit(rig.owner), reply: scriptedReply("nihon", live: live))
        #expect(rig.requests.map(\.context.text) == [.protected])
        #expect(doc.selectionReads == 1)
        // The core reads the selection; the call compares it once more
        // (reconversionContext), the check before the write and the write of
        // the mark (EditProof.canReplace) again: each read is of the selected
        // range only (#268).
        let own = try #require(DocumentRange(location: 1, length: 5))
        #expect(doc.protectedReadSpans == Array(repeating: own, count: 4))
        #expect(doc.mark == 1..<6)
        #expect(doc.text == "前nihon後")
    }

    // splitCommitBlocksReentrantServerRequestsDuringFirstWrite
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

extension CoreTests {
    @Test(arguments: [false, true], [false, true])
    func sameFieldActivationDuringFirstMark(live: Bool, beforeMutation: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let activate: CoreRig.Hook = { driver in
            #expect(driver.document.markedText == (beforeMutation ? nil : "あ"))
            try driver.activate(driver.document)
        }
        if beforeMutation { rig.duringWrite = activate } else { rig.afterWrite = activate }
        try rig.press(.text("あ"))
        try #require(rig.document.markedText == "あ")
        #expect(rig.session.reading == "あ")
        try rig.press(.text("い"))
        #expect(rig.document.text == "前あい後", "events=\(rig.log)")
        try rig.press(.enter)
        #expect(rig.document.text == "前あい後")
        #expect(rig.document.mark == nil)
    }
}

extension CoreTests {
    @Test(arguments: [false, true])
    func modifierBetweenKanaTapsKeepsThePairAndUndoTarget(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        try rig.press(.text("日本"))
        try rig.press(.enter)
        try rig.key(.kana)
        try rig.press(.modifier)
        try rig.press(.kana)
        #expect(rig.log.filter { $0 == .readSelection }.count == 1)
        #expect(rig.session.undos == 1)
        #expect(rig.document.mark == 1..<3)
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func clickRevokesAnOtherwiseAvailableUndo(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        try rig.press(.text("日本"))
        try rig.press(.enter)
        try #require(rig.session.lastCommit?.undoID != nil)
        rig.clearLog()
        try rig.notify(.click(rig.owner))
        try rig.undoLastCommit()
        #expect(rig.requests.isEmpty)
        #expect(rig.session.undos == 0)
        #expect(rig.document.mark == nil)
        try rig.press(.text("い"))
        try rig.press(.enter)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }

    @Test(arguments: [false, true])
    func hostEndingAMarkInvalidatesBothPageAndClick(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let page = samplePage(.conversion, ["日本", "二本"], focus: 0)
        try rig.key(.character, scriptedReply("日本", candidates: page, live: live))
        let old = try #require(rig.page)
        rig.document.mark = nil
        rig.document.selection = 3..<3
        rig.clearLog()
        let answer = try rig.press(.enter)
        #expect(answer == .passThrough)
        #expect(rig.session.reading.isEmpty)
        #expect(rig.page == nil)
        #expect(rig.log.filter { $0 == .hide }.count == 1)
        let choice = CandidateAction(list: old.1, kind: .select, category: .conversion, id: 1, value: "二本")
        try rig.notify(.candidate(old.0, choice))
        #expect(!rig.log.contains(.candidate))
        #expect(rig.document.text == "前日本\n後")
        #expect(rig.document.mark == nil)
    }
}

extension CoreTests {
    @Test(arguments: [false, true], [false, true])
    func resetReportsTheSessionModeAfterAModeRequest(live: Bool, succeeds: Bool) throws {
        let rig = try CoreRig(mode: .fullKatakana, live: live)
        if !succeeds { rig.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: false, error: .failure) }
        try rig.notify(.mode(rig.owner, .hiragana))
        let expected: InputMode = succeeds ? .hiragana : .fullKatakana
        #expect(rig.session.mode == expected)
        #expect(rig.session.resetReply(succeeds: true).mode == expected)
        try rig.activate(FakeDocument("別欄"))
        #expect(rig.session.mode == expected)
        #expect(rig.session.reading.isEmpty)
    }
}

@MainActor
struct ResilienceTests {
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

    // The session has accepted Return. A synchronous activation runs before
    // Core sees the response, while the application still has the old mark.
    @Test(arguments: [false, true])
    func reactivatingBeforeDeliveryPreservesTheAcceptedCommit(live: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        try rig.press(.text("日本"))
        rig.clearLog()
        var observed = false
        rig.duringSend = { driver in
            try #require(driver.session.commits == 1)
            try #require(driver.session.reading.isEmpty)
            try #require(driver.document.markedText == "日本")
            observed = true
            try driver.activate(driver.document)
        }
        let answer = try rig.press(.enter)
        #expect(observed)
        #expect(answer == .consumed)
        #expect(rig.log.filter { $0 == .key || $0 == .commit } == [.key, .commit])
        #expect(rig.document.text == "前日本後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
        try rig.press(.text("い"))
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == 3..<4)
        try rig.press(.enter)
        #expect(rig.session.commits == 2)
        #expect(rig.document.text == "前日本い後")
        #expect(rig.document.mark == nil)
    }
}

extension CoreTests {
    enum OffReply: CaseIterable { case result, cancel, missing }

    @Test(arguments: [false, true], OffReply.allCases)
    func switchingToDirectResolvesTheMarkOnce(live: Bool, reply: OffReply) throws {
        let rig = try CoreRig(live: live)
        rig.viaHost = true
        let mark = reply == .result ? "abcdef" : "日本"
        let page = samplePage(.conversion, [mark], focus: 0)
        try rig.key(.character, scriptedReply(mark, candidates: page, live: live))
        try #require(rig.document.markedText == mark)
        try #require(rig.page != nil)
        rig.clearLog()
        let expected: String
        switch reply {
        case .result: expected = "foo"
        case .cancel: expected = ""
        case .missing: expected = mark
        }
        rig.nextModeReply = scriptedReply(commit: reply == .result ? expected : nil, mode: nil,
                                          consumed: nil, sent: reply != .missing, error: nil)
        try rig.notify(.mode(rig.owner, .direct))
        try requireTurnOff(rig, followedByReset: reply == .missing)
        #expect(rig.writes.count == 1)
        #expect(rig.log.filter { $0 == .commit }.count == (reply == .cancel ? 0 : 1))
        #expect(rig.core.phase.mark == nil)
        #expect(rig.page == nil)
        #expect(rig.document.mark == nil)
        #expect(rig.document.text == "前" + expected + "後")
        let end = 1 + expected.utf16.count
        #expect(rig.document.selection == end..<end)
    }

    @Test(arguments: [false, true], [false, true])
    func onlyLeavingDirectTurnsOnBeforeChangingMode(live: Bool, emptyReply: Bool) throws {
        let rig = try CoreRig(mode: .direct, live: live)
        let empty = Reply(sent: true, sessionID: nil, error: nil, consumed: nil, privateInput: nil,
                          mode: nil, status: nil, result: nil, preedit: nil, deletion: nil,
                          candidates: nil, callback: nil,
                          live: .init(conversion: nil, pending: nil, reading: nil,
                                      correctionPending: nil, precedingTextRequestLength: nil),
                          replayKeyAfterCommit: nil)
        if emptyReply {
            rig.nextModeReply = empty
            rig.duringSend = { $0.nextModeReply = empty }
        }
        try rig.notify(.mode(rig.owner, .hiragana))
        try requireHiraganaFromDirect(rig)
        rig.clearLog()
        if emptyReply { rig.nextModeReply = empty }
        try rig.notify(.mode(rig.owner, .halfKatakana))
        #expect(rig.core.mode == .halfKatakana)
        try #require(rig.requests.count == 1)
        guard case .mode(.halfKatakana) = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        rig.clearLog()
        try rig.notify(.mode(rig.owner, .halfKatakana))
        #expect(rig.core.mode == .halfKatakana)
        #expect(rig.requests.isEmpty)
    }

    @Test(arguments: [false, true], ["test.field", "com.microsoft.Word"])
    func modeSelectionRespectsTheApplication(live: Bool, bundle: String) throws {
        let doc = FakeDocument()
        doc.capabilities = EditProof.capabilities(bundle: bundle, prefix: "test")
        let rig = try CoreRig(doc, live: live)
        try rig.key(.eisu)
        try requireTurnOff(rig)
        #expect(rig.modeSelections == (bundle == "com.microsoft.Word" ? [] : [.direct]))
        rig.clearLog()
        try rig.key(.kana)
        try requireHiraganaFromDirect(rig)
        #expect(rig.modeSelections == (bundle == "com.microsoft.Word" ? [] : [.hiragana]))
    }

    @Test(arguments: [false, true], [false, true])
    func directEditingThenKanaKeepsEachKeyOnce(live: Bool, offSent: Bool) throws {
        let rig = try CoreRig(live: live)
        rig.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: offSent, error: nil)
        try rig.key(.eisu)
        try requireTurnOff(rig)
        rig.clearLog()
        try rig.key(.character)
        #expect(rig.document.text == "前a後")
        try rig.key(.space)
        #expect(rig.document.text == "前a 後")
        try rig.key(.delete)
        #expect(rig.document.text == "前a後")
        #expect(rig.log.filter { $0 == .delegate }.count == 3)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        try rig.key(.kana)
        try requireHiraganaFromDirect(rig)
        try rig.press(.text("あ"))
        #expect(rig.requests.last?.context.settings.mode == .hiragana)
        #expect(rig.document.mark == 2..<3)
        #expect(rig.document.markedText == "あ")
        try rig.press(.enter)
        #expect(rig.log.filter { $0 == .commit }.count == 1)
        #expect(rig.document.text == "前aあ後")
        #expect(rig.document.mark == nil)
        #expect(rig.document.selection == 3..<3)
    }

    @Test(arguments: [false, true], [false, true])
    func halfASCIIWithoutComebackDelegatesAfterReturn(live: Bool, offSent: Bool) throws {
        let rig = try CoreRig(live: live)
        try rig.press(.text("あ"))
        try rig.key(.eisu)
        #expect(rig.core.mode == .halfASCII)
        try rig.press(.text("a"))
        #expect(rig.requests.last?.context.settings.mode == .halfASCII)
        #expect(rig.document.markedText == "あa")
        #expect(!rig.log.contains(.commit))
        rig.nextModeReply = scriptedReply(mode: nil, consumed: nil, sent: offSent, error: nil)
        try rig.press(.enter)
        try #require(rig.requests.count == 5)
        guard case .key = rig.requests[0].kind,
              case .mode(.halfASCII) = rig.requests[1].kind,
              case .key = rig.requests[2].kind,
              case .key = rig.requests[3].kind,
              case .turnOff = rig.requests[4].kind else { throw CoreRig.Failure.unexpectedCommand }
        #expect(rig.log.filter { $0 == .commit || $0 == .mode(.direct) } == [.commit, .mode(.direct)])
        #expect(rig.core.mode == .direct)
        #expect(rig.document.text == "前あa後")
        #expect(rig.document.mark == nil)
        rig.clearLog()
        let answer = try rig.key(.character)
        #expect(answer == .passThrough)
        #expect(rig.requests.isEmpty)
        #expect(rig.writes.isEmpty)
        #expect(rig.document.text == "前あaa後")
        #expect(rig.document.selection == 4..<4)
    }

    private func requireTurnOff(_ rig: CoreRig, followedByReset: Bool = false) throws {
        #expect(rig.core.mode == .direct)
        try #require(rig.requests.count == (followedByReset ? 2 : 1))
        guard case .turnOff = rig.requests[0].kind else { throw CoreRig.Failure.unexpectedCommand }
        if followedByReset {
            guard case .resetContext = rig.requests[1].kind else { throw CoreRig.Failure.unexpectedCommand }
        }
    }

    private func requireHiraganaFromDirect(_ rig: CoreRig) throws {
        #expect(rig.core.mode == .hiragana)
        try #require(rig.requests.count == 2)
        guard case .turnOn(.hiragana) = rig.requests[0].kind,
              case .mode(.hiragana) = rig.requests[1].kind else { throw CoreRig.Failure.unexpectedCommand }
    }
}
