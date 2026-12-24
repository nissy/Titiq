// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// How a split's rest waits. mark: the one the split was to replace. The
// application may have refused the first part and kept all of it.
struct RestWait {
    var stopped = false
    var mark: Mark?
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
                  [.space, .return, .delete, .tab, .directCommand, .other].contains(frame.key)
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
        switch frame.key {
        case .space, .return, .delete, .tab, .directCommand, .other: return finish(frame)
        case nil, .character, .shiftCharacter, .backslash, .escape, .eisu, .kana, .arrow, .unmapped:
            return discardRemainder(frame)
        }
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
