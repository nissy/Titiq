// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqBridge

// Only the outstanding setMarkedText owns this key. Retiring that write
// drops the key too. A second interruption invalidates the first target.
enum SplitInterruption { case checking, stop, type(SplitTyping) }
enum SplitTarget { case ended, unknown, selected(TypingTarget) }

struct SplitTyping: Sendable {
    let held: HeldText
    let target: TypingTarget
    enum Input: Sendable { case literal(String), currentKey }
    let input: Input
}

extension Core {
    func routeAfterObservation(_ reported: ObservedRange, _ frame: InputContext) -> Step {
        if let target = facts.typingTarget {
            guard facts.splitPath != .blocked, facts.privacy == .normal, EditProof.noMark(reported),
                  facts.selection == target.selection else { return finish(frame) }
            facts.typingTarget = target.reported(reported)
        } else {
            facts.typingTarget = targetAfterFinishedWord(reported, frame)
        }
        return route(frame)
    }

    // Chrome keeps the highlighted part of a word selected after the word is
    // finished at its range. What is typed next goes after the word, not over
    // that part (#435).
    private func targetAfterFinishedWord(_ reported: ObservedRange, _ frame: InputContext) -> TypingTarget? {
        guard case .idle(.finished(let word)) = phase, facts.privacy == .normal,
              facts.selected == nil, frame.isTyping || frame.key == .backslash,
              capabilities.contains(.explicitReplacement), let selection = facts.selection, selection.length > 0,
              selection.location >= word.location, selection.end <= word.end,
              let end = DocumentRange(location: word.end, length: 0) else { return nil }
        if case .value(let mark) = reported, mark.length > 0 { return nil }
        return TypingTarget(range: end, selection: selection, text: "", report: reported)
    }

    func typeOutside(_ old: Mark, at target: TypingTarget, _ frame: InputContext) -> Step {
        // An explicit replacement range does not guarantee that a field
        // will leave a visible mark alone (#284).
        if case .value(let span) = target.report, span.length > 0 {
            guard span == old.range, old.original == nil, old.protection == .normal,
                  capabilities.contains(.surroundingText) else { return interruptRecovery(frame) }
            let held = HeldText(range: span, text: old.text, knownLength: old.knownLength)
            let typing = SplitTyping(held: held, target: target, input: .currentKey)
            return finishClientMark(old.text, at: .selection(span), proof: .preserve(typing), frame)
        }
        facts.selection = target.range
        facts.typingTarget = target
        return route(frame)
    }

    func interruptedSplit(_ interruption: SplitInterruption, _ outcome: WriteOutcome,
                          _ write: PlannedWrite) -> Step {
        let frame = write.context
        if let mark = phase.mark { recover(mark) }
        // A separate selection fails the ordinary in-mark caret proof.
        // Never retry that mark. The preserve write proves both ranges
        // and their exact contents independently before it can start.
        guard case .type(let typing) = interruption, outcome == .confirmed || outcome == .unconfirmed,
              write.revision == revision, facts.privacy == .normal else { return discardSession(frame) }
        return finishClientMark(typing.held.text, at: .selection(typing.held.range), proof: .preserve(typing), frame)
    }

    func splitRecoveryWritten(_ proof: RecoveryWrite, _ frame: InputContext, _ receipt: AppliedCommit?) -> Step {
        guard let receipt else { return discardSession(frame) }
        commitApplied(receipt)
        guard case .preserve(let typing) = proof, case .idle = phase else { return discardSession(frame) }
        switch typing.input {
        case .literal(let text):
            return finishClientMark(text, at: .selection(typing.target.range), proof: .insert(typing), frame)
        case .currentKey:
            // Ending the mark can move the selection. Observe it before
            // asking the converter, then check the same target at the write.
            advanceContext(within: frame)
            facts.typingTarget = typing.target
            return observe(frame)
        }
    }
}

extension HostAdapter {
    // A mark seen earlier in the same operation can become hidden without
    // ending. Never fall back to delegation or an unchecked replacement.
    func separateTarget(_ query: RecoveryQuery, _ report: ObservedRange, client: AnyObject,
                        current: () -> Bool) -> RecoveryResult {
        let seen = [query.initialReport, report].contains {
            if case .value(let span) = $0 { return span.length > 0 }
            return false
        }
        if seen, !capabilities.contains(.surroundingText) { return .interrupted }
        if capabilities.contains(.selectedRange),
           let target = Self.newTypingTarget(query, client: client, current: current) {
            guard current() else { return .interrupted }
            if seen, target.report != query.mark.range.map(ObservedRange.value) { return .interrupted }
            return .typing(target)
        }
        guard current(), !seen else { return .interrupted }
        let last = Self.mark(in: client)
        guard current() else { return .interrupted }
        if case .value(let span) = last, span.length > 0 { return .interrupted }
        return .unresolved
    }

    func interruptedTarget(_ mark: Mark, client: AnyObject, current: () -> Bool) -> SplitTarget {
        func valid() -> Bool { current() && protection == .normal }
        guard valid(), mark.protection == .normal else { return .unknown }
        let report = Self.mark(in: client)
        guard valid() else { return .unknown }
        if EditProof.noMark(report) { return .ended }
        let query = RecoveryQuery(mark: mark, protection: .normal, selection: nil,
                                  interrupted: true, typing: true, replacing: true, last: false, initialReport: report)
        guard let range = mark.range, report == .value(range), capabilities.contains(.selectedRange),
              let target = Self.newTypingTarget(query, client: client, current: valid),
              target.report == report, valid() else { return .unknown }
        return .selected(target)
    }

    // An input field may ignore the replacement range. End the verified
    // mark with its own spelling first, then require the native caret to
    // agree with the intended insertion point before typing (#174).
    func splitDestination(_ typing: SplitTyping, plan: WritePlan, client: AnyObject,
                          current: () -> Bool) -> Observation? {
        let (target, held) = (typing.target, typing.held)
        guard plan.protection == .normal, current() else { return nil }
        if case .preserve = plan.recovery {
            guard matchesTypingTarget(target, client: client, current: current) else { return nil }
            let before = Observation.normal(mark: target.report, selection: .value(target.range))
            return Self.finishDestination(before, held: held, plan: plan, client: client, current: current)
        }
        let report = Self.mark(in: client)
        guard current(), EditProof.noMark(report), case .value(let caret) = Self.selected(client), current(),
              caret.location == target.range.location, caret.length == 0 || caret == target.range,
              TitiqSupportsReplacement(client), current() else { return nil }
        func stable() -> Bool { current() && Self.selected(client) == .value(caret) && current() }
        guard let text = Self.readText(client, range: held.range, stable: stable).string,
              text.utf16.elementsEqual(held.text.utf16), stable() else { return nil }
        let selected = target.range.length == 0 ? nil
            : HeldText(range: target.range, text: target.text, knownLength: nil)
        let before = Observation.normal(mark: report, selection: .value(caret))
        guard Self.finishDestination(before, held: selected, plan: plan, client: client, current: current) != nil,
              stable() else { return nil }
        return before
    }
}
