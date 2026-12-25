// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// The synchronous call that accepted a key is the only one that can
// release it (#408). No key, event or document is kept by Core.
@MainActor
final class FollowingInput {
    let owner: Owner
    private(set) var revision: UInt32
    private enum Stage {
        case pending, written(Destination), completed(Destination), continuing(Destination)
    }
    private var stage = Stage.pending

    var completed: Bool {
        if case .completed = stage { return true }
        return false
    }

    enum Evidence {
        case proof(Proof, selection: DocumentRange)
        // The rest of an unnamed split, as it was written.
        case unplaced(Mark)
    }

    struct Destination {
        let evidence: Evidence
        let version: EditVersion?
    }

    init(_ frame: InputContext) {
        owner = frame.token.owner
        revision = frame.revision
    }

    var previous: Destination? {
        if case .continuing(let previous) = stage { return previous }
        return nil
    }

    func accepts(_ observation: Observation, in core: Core) -> Bool {
        guard let previous, core.revision == revision,
              case .normal(let mark, .value(let selection)) = observation else { return false }
        switch previous.evidence {
        case .unplaced(let written):
            guard case .value(let report) = mark else { return false }
            return core.phase.mark?.version == previous.version && written.agrees(report, selection: selection)
        case .proof(_, let expected): guard selection == expected else { return false }
        }
        if previous.version == nil { return EditProof.noMark(mark) }
        guard let current = core.phase.mark, current.version == previous.version,
              let range = current.range else { return false }
        return mark == .value(range)
    }

    func take(in core: Core) -> Bool {
        guard core.owner == owner, core.revision == revision, core.mode == .hiragana,
              case .completed(let completed) = stage, completed.version == core.phase.mark?.version
        else { return false }
        stage = .continuing(completed)
        return true
    }

    func wrote(_ plan: WritePlan, _ change: ExpectedChange?, in phase: EditPhase) {
        stage = .pending
        if plan.immediate?.unnamed != nil, case .editing(let mark) = phase, !mark.anchored {
            stage = .written(Destination(evidence: .unplaced(mark), version: mark.version))
            return
        }
        guard let change, change.selection.length == 0, !plan.plannedAgain else { return }
        switch (plan.action, phase) {
        case (.commit(let text), .idle) where !text.isEmpty:
            let proof = Proof.commit(range: change.written, text: text, selection: change.selection)
            stage = .written(Destination(evidence: .proof(proof, selection: change.selection), version: nil))
        case (.mark, .editing(let mark)) where mark.range == change.written && !mark.anchored:
            let proof = mark.proof(change.written, .normal)
            stage = .written(Destination(evidence: .proof(proof, selection: change.selection),
                                         version: mark.version))
        default: break
        }
    }

    func finish(_ frame: InputContext, in core: Core) {
        guard core.active, core.owner == owner, core.continues(frame), core.mode == .hiragana,
              core.facts.privacy == .normal, !core.facts.invalidated,
              case .written(let destination) = stage, core.phase.mark?.version == destination.version else { return }
        guard destination.version == nil ? core.phase.isIdle : core.phase.isEditing else { return }
        revision = frame.revision
        stage = .completed(destination)
    }
}

extension EditStage {
    // A split has both the committed part and a new reading. A tool has
    // the replacement, and the session still holds the older spelling.
    // While recovering a mark the current character is not yet sent.
    @MainActor
    func beforeFollowingCharacter(_ facts: EditEvidence) -> InputContext? {
        guard let frame = context else { return nil }
        if frame.following != nil { return frame }
        if facts.selected != nil, frame.key == .return, case .commits = unwritten(facts) { return frame }
        guard case .planned(_, let write) = self else { return nil }
        switch frame.trigger {
        case .toolResult where !write.plan.isMark: return frame
        case .key(.character):
            if write.plan.splitPrefix { return frame }
            if case .finish = write.plan.recovery { return frame }
            return nil
        default: return nil
        }
    }
}

extension Core {
    // No reply for this character may be retried after losing the proof.
    // The next physical key must check even a mark at the very same range.
    func stopFollowing(_ frame: InputContext) -> Step {
        frame.following = nil
        facts.followingFrom = nil
        if var mark = phase.mark {
            mark.anchored = true
            recover(mark)
        }
        return discardSession(frame)
    }

    func waitForWrite(_ input: Event.Kind) -> FollowingInput? {
        // With the settings unread the first key may go to the application,
        // and one that waited could not follow it there (#478).
        guard case .input(let field, .key(.character)) = input, field == owner, active, mode == .hiragana,
              !settingsUnread,
              capabilities.contains([.selectedRange, .surroundingText, .explicitReplacement]),
              facts.privacy == .normal, !facts.invalidated,
              let frame = beforeFollowingCharacter, continues(frame) else { return nil }
        if let waiting = frame.following { return waiting }
        let waiting = FollowingInput(frame)
        frame.following = waiting
        return waiting
    }
}

extension HostAdapter {
    func atDestination(_ destination: FollowingInput.Destination, in client: AnyObject,
                       current: () -> Bool) -> Bool {
        func valid() -> Bool { current() && protection == .normal }
        guard valid() else { return false }
        let selection: DocumentRange
        switch destination.evidence {
        case .unplaced(let written):
            guard case .value(let report) = Self.mark(in: client), valid(),
                  case .value(let selected) = Self.selected(client), valid() else { return false }
            return written.agrees(report, selection: selected)
        case .proof(let proof, let expected):
            guard check(proof, in: client, current: valid) == .current, valid() else { return false }
            selection = expected
        }
        if destination.version == nil {
            guard EditProof.noMark(Self.mark(in: client)), valid() else { return false }
        }
        return Self.selected(client) == .value(selection) && valid()
    }
}
