// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Letters the converter has not had yet, shown in one mark as they were typed
// (#478). Executor holds them (Hold). Core knows the mark that shows them, and
// asks for each answer about them as it asks the converter. The session never
// has the reading of such a mark: a reset is owed from its first letter until
// the converted word is written, so once dropped it ends as any mark whose
// reading was lost.
extension Core {
    // The field shows the letters held, or is about to.
    var holdsUnsent: Bool {
        guard let unsent else { return false }
        return switch phase {
        case .idle: unsent.hasUnseen
        case .editing(let mark): mark.unsent == unsent.id
        case .away, .recovering, .remainder: false
        }
    }

    // Whether the place of a first letter, as it was just seen, is one where
    // the application shows later that the mark is still the one written.
    var showsUnsent: Bool {
        phase.isIdle && active && mode != .direct && capabilities.contains([.selectedRange, .explicitReplacement])
            && facts.privacy == .normal && !facts.invalidated && facts.selection != nil && facts.leftover == nil
            && facts.typingTarget == nil && facts.selected == nil && facts.initialCaret == nil
            && facts.followingFrom == nil
    }

    func routeUnsent(_ frame: InputContext) -> Step {
        switch frame.trigger {
        case .key: return send(.key, frame)
        case .submit where phase.mark != nil: return send(.submit, frame)
        case .callback(let look): return send(.correct(look), frame)
        default: return finish(frame)
        }
    }

    // When to look for the converter again. Until then nothing is asked.
    func scheduleUnsent(_ frame: InputContext) -> Step {
        reserve(.unsentLook, due: frame.time + WaitPolicy.lookInterval, frame)
    }

    // The mark is gone, and those it showed with it.
    func loseShown() {
        unsent?.markEnded()
        if unsent?.hasUnseen == false { dropUnsent() }
    }

    // With no mark, those not shown yet are all there is of them.
    func settleUnsent(_ frame: InputContext) -> Step? {
        guard phase.isIdle, let unsent else { return nil }
        if frame.disposition == .passThrough { unsent.keyPassed() }
        loseShown()
        guard self.unsent != nil, active else {
            dropUnsent()
            return nil
        }
        return reservation?.notice.token == frame.token ? nil : scheduleUnsent(frame)
    }

    // The mark a write offers for this reply: with letters it is theirs, and
    // with their conversion it is like any other.
    func offerUnsent(_ offered: Mark) -> Mark {
        var mark = offered
        switch facts.reply?.unsent {
        case .letters(let id) where id == unsent?.id:
            // An answer for an earlier key may have paid the reset.
            oweReset()
            if case .unknown = mark.place { dropUnsent() } else { mark.unsent = id }
        case .converted: dropUnsent(keepingReply: true)
        case .letters, .waiting, .ready, nil: break
        }
        return mark
    }
}

extension Reply {
    // What an answer about letters that were held is.
    enum Unsent: Equatable, Sendable {
        case letters(HoldID)
        // The mark stays as it is.
        case waiting
        // So does it, and only a letter goes on.
        case ready
        // The converter had all of them.
        case converted
    }
}

extension Reply {
    var leavesMark: Bool { unsent == .waiting || unsent == .ready }
}

extension Reply.Callback {
    // Never sent anywhere.
    static let unsentLook = Self(action: .correction, generation: nil, reading: nil, delayMilliseconds: nil,
                                 commandData: nil, looksForConverter: true)
}
