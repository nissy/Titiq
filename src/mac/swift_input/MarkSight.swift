// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqBridge

// What one look showed about the place of a mark in a field that answers
// the document length 0: it does not speak of the whole document, and its
// other answers may be copies (#435, #477). Chrome names a place kept from
// when the mark began; the text there is withheld or another. A field that
// answers a real length, or whose text may not be read, shows nothing here.
enum MarkSight {
    case nothing
    // The selection is outside the reported mark, which is reported from
    // where it was written and does not read as ours.
    case contradicted(SeenPlace)
    // A mark without a place reads as ours where it is reported.
    case located(SeenPlace)
    // Only for a mark the user left, once a key looks at it:
    case unanswered     // no text is answered, and nothing is selected
    case anotherText    // the text reads as another
    // and at any other look: a mark with its own selection, or with none.
    case selected, unselected
}

// Made only by a look (HostAdapter.look): a mark changes its place on
// nothing else.
struct SeenPlace: Sendable {
    private let range: DocumentRange
    private let version: EditVersion

    fileprivate init(_ range: DocumentRange, of mark: Mark) {
        self.range = range
        version = mark.version
    }

    fileprivate func range(of mark: Mark) -> DocumentRange? { version == mark.version ? range : nil }
}

// What an unreliable report said, only to compare a later one with it. It
// cannot be turned into a range to write to.
struct ReportedSpan: Sendable {
    private let location: Int
    private let length: Int

    fileprivate init(_ range: DocumentRange) { self.init(location: range.location, length: range.length) }

    private init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }

    func resized(to length: Int) -> ReportedSpan { ReportedSpan(location: location, length: length) }

    // Seen with no mark of ours, in a field that answers the length 0: the
    // field finished a mark and was not told of it, so it still reports it.
    // Chrome then reports the next word from the same start, wherever that
    // word is (#504).
    static func leftover(_ report: ObservedRange, documentLength: Int?) -> ReportedSpan? {
        guard documentLength == 0, case .value(let span) = report, span.length > 0 else { return nil }
        return ReportedSpan(span)
    }

    func matches(_ report: ObservedRange) -> Bool {
        guard case .value(let actual) = report else { return false }
        return actual.location == location && actual.length == length
    }
}

// The mark a look is for, and whether a key, or a choice made in its place,
// began it. Such a key reads the text of a mark that was left or has no
// place; a selection outside the mark is a reason to read it at any time.
struct Sighting {
    let mark: Mark
    let acts: Bool
}

extension Mark {
    // The mark as last written is reported here, with its selection.
    func agrees(_ report: DocumentRange, selection selected: DocumentRange) -> Bool {
        report.length == text.utf16.count && selected.location == report.location + selection.location
            && selected.length == selection.length
    }

    // After a click or an absence the caret may be anywhere. After the first
    // write of a word Chrome still answers its caret from an old copy.
    mutating func noteCaret(_ selected: DocumentRange?, silent: Bool) {
        silentField = silent
        guard silent, !questioned, !left, wordStart != .written,
              let selected, selected.length == selection.length else { return }
        wordStart = .seen(selected.location - selection.location)
    }

    mutating func noteMoved(by count: Int) {
        if case .seen(let start, let moved) = wordStart { wordStart = .seen(start, moved: moved + count) }
    }

    // Whether the selection is inside the word as its caret placed it; nil
    // when that was never seen. The highlighted clause may be selected. What the
    // application typed before the word moved it.
    func holds(_ selected: DocumentRange) -> Bool? {
        guard case .seen(let start, let moved) = wordStart else { return nil }
        return selected.location >= start && selected.end <= start + text.utf16.count + moved + overtyped
    }

    mutating func contradict(_ seen: SeenPlace) {
        guard case .reported = place, let range = seen.range(of: self) else { return }
        place = .unreliable(ReportedSpan(range), .once)
        provenStart = nil
    }

    // It goes on as a mark just written at this place.
    mutating func locate(_ seen: SeenPlace) {
        guard case .unknown(let state) = place, state != .spent, let range = seen.range(of: self) else { return }
        place = .reported(range)
        continuity = .tracked(tail: nil, previous: [])
    }
}

extension HostAdapter {
    func look(_ sighting: Sighting, _ observation: Observation, client: AnyObject, current: () -> Bool) -> MarkSight {
        let mark = sighting.mark
        guard capabilities.contains([.selectedRange, .surroundingText]), !mark.place.isUnreliable,
              case .normal(let report, let selected) = observation,
              case .value(let span) = report, span.length > 0 else { return .nothing }
        guard case .value(let selection) = selected else { return mark.left ? .unselected : .nothing }
        let inside = selection.location >= span.location && selection.end <= span.end
        let outside = !inside && !mark.questioned && mark.range?.location == span.location
        let returning = mark.left && sighting.acts
        let unlocated = mark.range == nil && sighting.acts && mark.agrees(span, selection: selection)
        guard outside || returning || unlocated else {
            return mark.left && mark.agrees(span, selection: selection) ? .selected : .nothing
        }
        func stable() -> Bool { current() && protection == .normal && Self.selected(client) == selected && current() }
        let read = Self.readMark(client, range: span, text: mark.text, knownLength: mark.knownLength, stable: stable)
        guard stable(), Self.mark(in: client) == report, current(), protection == .normal else { return .nothing }
        if let text = read.string, text.utf16.elementsEqual(mark.text.utf16) {
            return unlocated ? .located(SeenPlace(span, of: mark)) : .nothing
        }
        if outside { return .contradicted(SeenPlace(span, of: mark)) }
        guard returning else { return .nothing }
        if read.string != nil { return .anotherText }
        return read == .unreadable && selection.length == 0 ? .unanswered : .nothing
    }
}

extension Core {
    var sighting: Sighting? {
        guard let mark = phase.mark, let trigger = currentTrigger else { return nil }
        switch trigger {
        case .key, .modifier, .reedit, .candidate: return Sighting(mark: mark, acts: true)
        case .activate, .deactivate, .submit, .mode, .callback, .cursor, .click, .toolResult, .registerWord:
            return Sighting(mark: mark, acts: false)
        }
    }

    // After a departure the field may answer both ranges from the same
    // stale copy (#477). A host request or a timer cannot resume that edit.
    func awaitsInputAfterReturn(_ mark: Mark, _ frame: InputContext) -> Bool {
        guard mark.left, mark.silentField, facts.privacy == .normal,
              capabilities.contains(.selectedRange) else { return false }
        switch frame.trigger {
        case .submit, .mode, .callback: return true
        default: return false
        }
    }

    private func recordSight(_ sight: MarkSight) {
        if facts.protection == .normal, let length = facts.documentLength {
            // Only an edit that goes on shows its own caret.
            let goesOn = if case .editing(let mark) = phase { !mark.anchored } else { false }
            let caret = goesOn ? facts.selection : nil
            changeMark { $0.noteCaret(caret, silent: length == 0) }
        }
        switch sight {
        case .contradicted(let seen): changeMark { $0.contradict(seen) }
        case .located(let seen): changeMark { $0.locate(seen) }
        case .selected: changeMark { $0.absence = $0.absence == .lost ? .lost : .kept }
        case .unselected: changeMark { $0.absence = .lost }
        case .nothing, .unanswered, .anotherText: break
        }
    }

    // What was seen changes the mark first. A mark the application finished
    // while the user was away is then let go by the first key in its place,
    // and by nothing else: until then its record keeps that key from
    // reaching the application as if there were no word. Nil goes on as usual.
    func routeSight(_ reported: ObservedRange, _ frame: InputContext) -> Step? {
        let sight = facts.sight
        facts.sight = .nothing
        recordSight(sight)
        guard let mark = phase.mark, mark.left, !EditProof.noMark(reported) else { return nil }
        if awaitsInputAfterReturn(mark, frame) { return keep(mark, frame) }
        let scene = MarkScene(protection: facts.protection, report: reported, selection: facts.selection,
                              interrupted: true, last: false, sight: sight)
        if case .released = mark.ending(in: scene) { return release(mark, frame) }
        if case .unselected = sight { return keep(mark, frame) }
        return nil
    }

    // Only a key in its place, or a choice made for it, lets the mark go.
    func release(_ mark: Mark, _ frame: InputContext) -> Step {
        switch frame.trigger {
        case .modifier, .key(.unmapped):
            frame.disposition = .passThrough
            return finish(frame)
        case .key, .reedit, .candidate:
            markLeft(mark)
            facts.typingTarget = nil
            facts.reply = nil
            return discardSession(frame, then: afterFinishedMark(frame, .released))
        case .activate, .deactivate, .submit, .mode, .callback, .cursor, .click, .toolResult, .registerWord:
            return keep(mark, frame)
        }
    }

    // Nothing is written for the mark. A mode still changes.
    private func keep(_ mark: Mark, _ frame: InputContext) -> Step {
        let next: FollowUp
        if case .mode = frame.trigger { next = .route } else { next = .finish }
        guard !phase.isRecovering else { return advance(frame, next) }
        recover(mark)
        return discardSession(frame, then: next)
    }
}
