// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Letters typed while the converter is not there (#478). TextEdit and Chrome
// type a key themselves after three seconds, so none of them can wait for it.
// They are shown as they were typed in one mark, and once the converter
// answers, all of them go to it from the first and that mark is written once
// more.
//
// The one record of them, which Core refers to (Core.unsent). Letters the
// application has go with the mark that shows them, however it ends. The
// others stay, and are shown in a mark of their own.
@MainActor
class Held {
    let id: HoldID
    // How many the application has.
    fileprivate(set) var shown = 0
    // How many the write under way gives it.
    fileprivate var showing: Int?
    private var refused = false

    init(_ id: HoldID) { self.id = id }

    var hasUnseen: Bool { false }
    // The key under way was typed after one of them, or is one.
    var meetsKey: Bool { true }
    // The key under way is the first of them, and not shown.
    var beginsWithKey: Bool { false }
    fileprivate func removeFirst(_ count: Int) {}

    // The write the last answer asked for was made.
    func written() {
        shown = showing ?? shown
        (showing, refused) = (nil, false)
    }

    // It was not. False: nor was the one before.
    func refuse() -> Bool {
        defer { (showing, refused) = (nil, true) }
        return !refused
    }

    // The mark of those shown is gone.
    func markEnded() {
        removeFirst(shown)
        showing = nil
    }

    // The application types the key under way.
    func keyPassed() { if beginsWithKey { removeFirst(1) } }
}

final class Hold<Key>: Held {
    struct Stroke {
        // In which the keys came: one can come in the middle of another.
        let order: UInt64
        let kind: KeyKind
        var key: Key?
        let shown: String

        init?(_ event: Event.Kind, _ key: Key?, _ shown: String?, order: UInt64) {
            guard case .input(_, .key(let kind)) = event else { return nil }
            self.order = order
            self.kind = kind
            self.key = key
            self.shown = kind == .space ? "" : shown ?? ""
        }

        // Such as a digit of the keypad, which is not told from other keys.
        var isLetter: Bool {
            guard !shown.isEmpty, kind.isLetter || kind == .other else { return false }
            return shown.unicodeScalars.allSatisfy { ![.control, .privateUse].contains($0.properties.generalCategory) }
        }
    }

    let owner: Owner
    private(set) var strokes: [Stroke]
    let began: UInt64
    // Of the first letter, with the text before it.
    var context: RequestContext?
    // What reads as they do may not be their mark: the same letter stood after
    // the caret before they were shown (first), or the field has withheld the
    // text of the mark once (look).
    var hidesMark = false
    // How many the converter had since its last reset, with its last answer.
    private(set) var sent = 0
    private(set) var answer: Reply?
    // The last answer was handed on, to be written.
    var offered = false
    // The key under way.
    var typing: Stroke?

    init(_ id: HoldID, _ owner: Owner, _ first: Stroke, at now: UInt64) {
        self.owner = owner
        strokes = [first]
        began = now
        super.init(id)
    }

    override var hasUnseen: Bool { strokes.dropFirst(shown).contains { $0.kind != .space } }
    override var meetsKey: Bool { typing.map { key in strokes.contains { $0.order <= key.order } } ?? true }
    override var beginsWithKey: Bool { shown == 0 && typing != nil && strokes.first?.order == typing?.order }

    fileprivate override func removeFirst(_ count: Int) {
        guard count > 0 else { return }
        strokes.removeFirst(min(count, strokes.count))
        (shown, context) = (0, nil)
        restart()
    }

    // The answer shows all of them.
    func show() { showing = strokes.count }

    var text: String { strokes.map(\.shown).joined() }
    var isFull: Bool { strokes.count >= 100 }
    var endsWithSpace: Bool { strokes.last?.kind == .space }
    var isAnswered: Bool { sent == strokes.count }
    var next: Stroke { strokes[sent] }

    func add(_ stroke: Stroke) { strokes.append(stroke) }

    // The key under way ended a mark first, and only now meets those left.
    func addTyping() {
        guard let typing, typing.isLetter, !strokes.contains(where: { $0.order >= typing.order }) else { return }
        add(typing)
    }

    // The last letter that is seen, with a Space after it.
    func deleteLast() {
        if endsWithSpace { strokes.removeLast() }
        if !strokes.isEmpty { strokes.removeLast() }
        shown = min(shown, strokes.count)
        restart()
    }

    func answered(_ reply: Reply) {
        sent += 1
        answer = reply
    }

    func restart() {
        (sent, answer, offered) = (0, nil, false)
    }

    // The settings are read only now, and the keys mean what they say.
    func remap(_ map: (Key) -> Key) {
        for index in strokes.indices { strokes[index].key = strokes[index].key.map(map) }
        restart()
    }

    // A letter can follow neither: the word was converted before it.
    func endsWord(_ settings: InputSettings) -> Bool { endsWithSpace || ends(strokes.last, settings) }
    func endsInside(_ settings: InputSettings) -> Bool {
        strokes.dropLast().contains { $0.kind == .space || ends($0, settings) }
    }

    private func ends(_ stroke: Stroke?, _ settings: InputSettings) -> Bool {
        guard let shown = stroke?.shown, shown.count == 1 else { return false }
        return settings.wordEnds.contains(shown)
    }
}

// What an event is to the letters held, before Core has it. Core gets what
// ends or changes them, and what comes after they ended.
extension Executor {
    struct Answered { let disposition: Disposition? }
    private enum Meeting { case goesOn, adds, nothing(Disposition?), ends }

    // Nil: Core takes the event.
    func beforeHeld(_ event: Event, _ stroke: Hold<Host.Key>.Stroke?, _ sender: AnyObject) -> Answered? {
        guard client === sender, let owner = core.owner, event.kind.isAddressed(to: owner) else { return nil }
        // Those not shown yet too, whatever became of the mark before them.
        if core.unsent != nil, endsUnwritten(event.kind) {
            core.dropUnsent()
            return nil
        }
        if let hold = heldNow {
            switch meeting(event.kind, stroke, hold) {
            case .goesOn: return nil
            case .nothing(let disposition): return Answered(disposition: disposition)
            case .adds:
                let inside = core.currentTrigger != nil
                // One Space at most: the next only looks for the converter again.
                if let stroke, !(stroke.kind == .space && hold.endsWithSpace) { hold.add(stroke) }
                return inside ? Answered(disposition: .consumed) : nil
            case .ends:
                overflowed = hold.isFull
                _ = perform(.input(owner, .submit), sender, key: nil, time: nil, literal: nil)
                // Not written, or a letter came in the middle of it.
                if let left = heldNow, let stroke, stroke.isLetter {
                    left.add(stroke)
                    return core.currentTrigger != nil ? Answered(disposition: .consumed) : nil
                }
                core.dropUnsent()
            }
        }
        holdFirst(stroke, owner)
        return nil
    }

    // What comes next may stand elsewhere, or may not be read.
    private func endsUnwritten(_ event: Event.Kind) -> Bool {
        switch event {
        case .input(_, .click), .input(_, .key(.unmapped)): true
        case .input(_, .key): host.secureInput()
        default: false
        }
    }

    private func meeting(_ event: Event.Kind, _ stroke: Hold<Host.Key>.Stroke?, _ hold: Hold<Host.Key>) -> Meeting {
        guard case .input(_, let input) = event else {
            if case .addressed(_, .candidate) = event { return .nothing(nil) }
            return .goesOn
        }
        switch input {
        case .key(let key): return meeting(key, stroke, hold)
        case .submit, .click: return .goesOn
        case .toolResult, .registerWord: return .ends
        case .modifier: return .nothing(.passThrough)
        case .native: return .nothing(.consumed)
        case .mode(let value): return core.switched(to: value) == core.mode ? .nothing(nil) : .ends
        case .cursor, .reedit: return .nothing(nil)
        }
    }

    private func meeting(_ key: KeyKind, _ stroke: Hold<Host.Key>.Stroke?, _ hold: Hold<Host.Key>) -> Meeting {
        if stroke?.isLetter == true { return hold.isFull || hold.endsWord(core.settings) ? .ends : .adds }
        switch key {
        case .space: return .adds
        case .kana: return core.mode == .hiragana ? .nothing(.consumed) : .ends
        case .eisu: return .ends
        default: return .goesOn
        }
    }

    var heldNow: Hold<Host.Key>? {
        guard let hold, hold === core.unsent, hold.owner == core.owner, core.holdsUnsent else { return nil }
        return hold
    }

    // The first letter is held before the application is asked anything: one
    // that comes in the middle of that keeps its place after it.
    private func holdFirst(_ stroke: Hold<Host.Key>.Stroke?, _ owner: Owner) {
        guard let stroke, stroke.kind.isLetter, stroke.isLetter, core.beginsWord(owner), !host.secureInput(),
              !converter().connect() else { return }
        _ = begin(stroke)
    }

    func begin(_ stroke: Hold<Host.Key>.Stroke) -> Hold<Host.Key>? {
        guard host.mayAnswerLater else {
            overflowed = false
            return nil
        }
        guard !overflowed, let owner = core.owner else { return nil }
        let hold = Hold(HoldID(core.number()), owner, stroke, at: host.now())
        hold.typing = typing
        self.hold = hold
        core.holdUnsent(hold)
        return hold
    }

    // Once the outermost event is over.
    func settleHold() {
        guard let hold, core.unsent !== hold else { return }
        if hold.offered, !core.owesReset { host.heldEditShown() }
        self.hold = nil
    }

    // A letter came after the converted word was made: it is made again.
    var isOutdated: Bool {
        guard core.facts.reply?.unsent == .converted, let hold = heldNow else { return false }
        return !hold.isAnswered
    }
}

private extension Event.Kind {
    func isAddressed(to owner: Owner) -> Bool {
        switch self {
        case .input(let target, _): target == owner
        case .addressed(let token, _): token.owner == owner
        case .focus, .completed: false
        }
    }
}
