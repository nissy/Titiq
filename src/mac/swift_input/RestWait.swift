// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// How a split's rest waits. mark: the one the split was to replace. The
// application may have refused the first part and kept all of it.
struct RestWait {
    var stopped = false
    var mark: Mark?
}

private extension InputContext {
    var waitsForRemainder: Bool {
        switch key {
        case .space, .return, .delete, .tab, .directCommand, .other: true
        case nil, .character, .shiftCharacter, .backslash, .escape, .eisu, .kana, .arrow, .unmapped: false
        }
    }
}

// The steps of a split's rest that could not be written with its first part.
extension Core {
    func deferRemainder(_ frame: InputContext) -> Step {
        facts.reply = nil
        if candidate != nil { return present(frame) }
        if reservation != nil { return schedule(frame) }
        return finish(frame)
    }

    func resumeRemainder(_ frame: InputContext, _ reported: ObservedRange) -> Step {
        facts.resumedRemainder = true
        if case .remainder(nil, let wait) = phase, wait.stopped, let mark = wait.mark,
           let step = recoverRefusedMark(mark, frame, report: reported) { return step }
        if case .remainder(nil, _) = phase, !EditProof.noMark(reported) { return waitForMarkEnd(frame) }
        if case .value(let mark) = reported, mark.length > 0 {
            guard case .remainder(let rest?, _) = phase, facts.privacy == .normal,
                  facts.selection == nil || facts.selection == rest.caret,
                  frame.waitsForRemainder
            else { return waitForMarkEnd(frame) }
        }
        guard case .remainder(let pending?, _) = phase, facts.privacy == .normal,
              frame.key != .unmapped else { return discardRemainder(frame) }
        // An unreadable caret proves nothing yet. The check right before the
        // write decides, so both moments follow the same rule.
        if let caret = facts.selection, caret != pending.caret { return discardRemainder(frame) }
        if isLastForRest(frame), !EditProof.noMark(reported) {
            // A mark written here could not be confirmed either, and would
            // stop one more key. The text is committed instead (#435).
            return write(.commit(pending.text), frame, then: frame.goesOnAfterMark ? .restart : .reset)
        }
        return write(.mark(pending.text, selection: pending.selection), frame, then: .route)
    }

    // Nothing shows that the destination is wrong, only that it is unproven.
    // Escape, a new character and the mode keys still leave.
    func holdRemainder(_ frame: InputContext) -> Step {
        if case .modifier = frame.trigger {
            frame.disposition = .passThrough
            return finish(frame)
        }
        return frame.waitsForRemainder ? finish(frame) : discardRemainder(frame)
    }

    // The key after the stopped one still finds the mark the split was to
    // replace: its first part was refused. Recovery then ends that mark, and
    // the session drops the rest. Nil for any other report.
    func recoverRefusedMark(_ refused: Mark, _ frame: InputContext, report: ObservedRange) -> Step? {
        guard frame.settlesMark, facts.privacy == .normal, case .value(let shown) = report else { return nil }
        var mark = refused
        mark.anchored = true
        mark.stopped = true
        if let range = mark.range {
            guard shown == range else { return nil }
        } else {
            guard shown.length == mark.text.utf16.count else { return nil }
            mark.allowUnplaced()
        }
        takeBack(mark)
        return discardSession(frame, then: .resume)
    }
}

extension WritePlan {
    // A rest is shown as a mark. The last key for it commits it instead,
    // when a mark could not be confirmed.
    var writesRemainder: Bool {
        switch action {
        case .mark(let text, let selection):
            return MarkedRange(location: selection.location, length: selection.length, in: text) != nil
        case .commit(let text): return last && !text.isEmpty
        }
    }
}

extension Mark {
    // Judge the first report before a later one can hide a contradiction.
    func refusal(after seen: Observation) -> Refusal {
        guard !metProtection, !left, !questioned,
              case .normal(.value(let shown), let caret) = seen,
              matchesOriginal(shown, selects: caret != .forbidden) else { return .wait }
        if case .value(let selected) = caret, selected != expectedSelection { return .wait }
        return .retry
    }

    func matchesOriginal(_ shown: DocumentRange, selects: Bool) -> Bool {
        if let range { return shown == range }
        return !selects && shown.length == text.utf16.count
    }
}

extension EditPhase {
    var refusedMark: Mark? {
        let original = if case .remainder(_, let wait) = self { wait.mark } else { mark }
        return original?.refusal == nil ? nil : original
    }
}

extension Core {
    // An occupied destination in the same split can still be the entire
    // word. Neither the first matching report nor a failed read ends it.
    func observeRefusal(_ mark: Mark, _ reported: ObservedRange, _ frame: InputContext) -> Step {
        facts.report = reported
        if case .key(.escape) = frame.trigger {
            if hasRemainder { return discardRemainder(frame) }
            markLeft(mark)
            return finish(frame)
        }
        if EditProof.noMark(reported) {
            if hasRemainder { return discardRemainder(frame) }
            guard endMark(reported, for: mark), frame.key != nil else { return finish(frame) }
            return frame.native == nil && frame.goesOnAfterMark ? route(frame) : delegate(frame)
        }
        let matches = matchesRefusal(mark, reported)
        guard case .key = frame.trigger, frame.delegationRisk.replaces(protected: facts.protection == .protected) else {
            if frame.key != nil { frame.disposition = .passThrough }
            return finish(frame)
        }
        guard phase.stopped else {
            keyStopped()
            return finish(frame)
        }
        guard active, frame.native == nil, matches, mark.refusal == .retry else { return finish(frame) }
        if hasRemainder { return recoverRefusedMark(mark, frame, report: reported) ?? finish(frame) }
        // Spend the single attempt before asking the field again: even a
        // callback or an unconfirmed write must not authorize another one.
        changeMark { $0.forbidRetry() }
        return finishInterruptedMark(mark, frame, report: reported)
    }

    private func matchesRefusal(_ mark: Mark, _ reported: ObservedRange) -> Bool {
        guard facts.privacy == .normal, mark.refusal == .retry else { return false }
        let selects = capabilities.contains(.selectedRange)
        if selects, let caret = facts.selection, caret != mark.expectedSelection {
            changeMark { $0.forbidRetry() }
            return false
        }
        guard case .value(let shown) = reported else { return false }
        guard mark.matchesOriginal(shown, selects: selects) else {
            changeMark { $0.forbidRetry() }
            return false
        }
        return !selects || facts.selection != nil
    }
}
