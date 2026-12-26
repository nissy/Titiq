// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqSplitMark

// Value boundary of one synchronous IMK operation. Keep the original NSEvent,
// client and callback on the caller's stack, including across reentrancy.

// A key's family says nothing about whether Session will consume it.
enum KeyKind: String, Codable, Sendable {
    case character, space, `return`, delete, escape, eisu, kana, other
    case directCommand, backslash, shiftCharacter, tab, arrow, unmapped
}

enum InputMode: String, Codable, CaseIterable, Sendable {
    case direct, hiragana, fullKatakana, halfASCII, fullASCII, halfKatakana
}

enum Disposition: Sendable {
    case passThrough, consumed
}

// A field can be reactivated with the same controller and text. Each activation
// has its own identity even when the edit can continue.
struct Serial<Domain>: Hashable, Sendable {
    let rawValue: UInt64

    init(_ value: UInt64) {
        rawValue = value
    }
}

enum IDDomain {
    enum Controller {}
    enum Field {}
    enum Activation {}
    enum Edit {}
    enum Revision {}
    enum Operation {}
    enum Request {}
    enum Write {}
    enum CandidateList {}
    enum Reservation {}
    enum Hold {}
}

typealias ControllerID = Serial<IDDomain.Controller>
typealias FieldID = Serial<IDDomain.Field>
typealias ActivationID = Serial<IDDomain.Activation>
typealias EditID = Serial<IDDomain.Edit>
typealias RevisionID = Serial<IDDomain.Revision>
typealias OperationID = Serial<IDDomain.Operation>
typealias RequestID = Serial<IDDomain.Request>
typealias WriteOrdinal = Serial<IDDomain.Write>
typealias ListID = Serial<IDDomain.CandidateList>
typealias ReservationID = Serial<IDDomain.Reservation>
typealias HoldID = Serial<IDDomain.Hold>

struct Owner: Hashable, Sendable {
    let controller: ControllerID
    let field: FieldID
    let activation: ActivationID
}

struct EditVersion: Hashable, Sendable {
    let edit: EditID
    let revision: RevisionID
}

struct Token: Hashable, Sendable {
    let owner: Owner
    let operation: OperationID
    let edit: EditVersion?
}

// Absolute UTF-16 coordinates. As in QueryClientRange, neither endpoint
// may be NSNotFound. Absent and unreadable ranges are distinct observations.
struct DocumentRange: Equatable, Sendable {
    let location: Int
    let length: Int
    var end: Int { location + length }

    init?(location: Int, length: Int) {
        guard location >= 0, length >= 0, length < Int.max - location else { return nil }
        self.location = location
        self.length = length
    }
}

// Relative UTF-16 coordinates inside one preedit. Scalar boundaries can fall
// inside a grapheme cluster, but never inside a surrogate pair.
struct MarkedRange: Equatable, Sendable {
    let location: Int
    let length: Int
    var end: Int { location + length }

    init?(location: Int, length: Int, in text: String) {
        let units = text.utf16
        guard location >= 0, length >= 0, location <= units.count,
              length <= units.count - location else { return nil }
        func isBoundary(_ offset: Int) -> Bool {
            let index = units.index(units.startIndex, offsetBy: offset)
            return index == units.endIndex || !UTF16.isTrailSurrogate(units[index])
        }
        guard isBoundary(location), isBoundary(location + length) else { return nil }
        self.location = location
        self.length = length
    }

    // The protobuf cursor counts Unicode scalars, including combining marks.
    init?(cursor: UInt32, in text: String) {
        let scalars = text.unicodeScalars
        guard let index = scalars.index(scalars.startIndex, offsetBy: Int(cursor),
                                        limitedBy: scalars.endIndex) else { return nil }
        location = text.utf16.distance(from: text.utf16.startIndex, to: index)
        length = 0
    }
}

enum Protection: Sendable {
    case normal, protected
}

enum Observed<Value: Equatable & Sendable>: Equatable, Sendable {
    case value(Value)
    case absent
    case unavailable
    case forbidden
}

typealias ObservedRange = Observed<DocumentRange>

extension Observed where Value == DocumentRange {
    static func reportedMark(location: Int, length: Int) -> Self {
        // IMK can return NSNotFound in both fields for an unavailable mark.
        // Only the zero-length sentinel proves the absence of a mark.
        if location == Int.max && length == 0 { return .absent }
        guard let range = DocumentRange(location: location, length: length) else { return .unavailable }
        return .value(range)
    }
}

// Ordinary observations can never carry a selection out of a protected field.
enum Observation: Equatable, Sendable {
    case changed
    case normal(mark: ObservedRange, selection: ObservedRange)
    case protected(mark: ObservedRange)
}

// Only an explicit request to re-edit a selection can ask for its text in
// a protected field. Check both the selected range and its exact UTF-16 units.
struct SelectedText: Equatable, Sendable {
    let range: DocumentRange
    let text: String

    init?(range: DocumentRange, text: String) {
        guard range.length > 0, range.length == text.utf16.count else { return nil }
        self.range = range
        self.text = text
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.range == rhs.range && lhs.text.utf16.elementsEqual(rhs.text.utf16)
    }
}

enum CandidateCategory: Sendable {
    case conversion, prediction, suggestion, transliteration, usage
}

struct CandidateRow: Sendable {
    let index: UInt32
    let id: Int32?
    let value: String
    let pinned: Bool?
    let pinEligible: Bool?
}

struct CandidatePage: Sendable {
    let category: CandidateCategory?
    let rows: [CandidateRow]
    let focusedIndex: UInt32?
    let total: UInt32
    let pageSize: UInt32?
    let position: UInt32  // Scalar offset in the preedit.
}

// The renderer must echo the identity of the presented list, even when a
// later activation shows the same category, candidate ID and spelling.
struct CandidateAction: Sendable {
    enum Kind: Sendable {
        case select, highlight, submit, pin, unpin
    }

    let list: ListID
    let kind: Kind
    let category: CandidateCategory
    let id: Int32
    let value: String
}

enum Presentation: Sendable {
    // The edit a display belongs to, or nil for none (#259).
    // held: units of the shown mark ahead of the reply's preedit (#211).
    // The list and its reply are the request's own (CandidateRequest, #370).
    case showCandidates(CandidateRequest, live: Bool, edit: EditID?, held: Int)
    case hideCandidates(ListID, edit: EditID?)
    case mode(InputMode)
}

// The timer carries the notice; the record keeps the Session command (#360).
enum CorrectionSchedule: Sendable {
    case reserve(DueNotice, atUptimeNanoseconds: UInt64)
    case cancel(ReservationID)
}

enum WriteTarget: Equatable, Sendable {
    // nil: the length reported is not compared (MarkPlace.unreliable).
    case implicitMark(length: Int?)
    case selection(DocumentRange)
    case mark(DocumentRange)
    case noMark
}

enum WriteAction: Sendable {
    case commit(String)
    case mark(String, selection: MarkedRange)

    var endsEdit: Bool {
        switch self {
        case .commit: true
        case .mark(let text, _): text.isEmpty
        }
    }
}

// One proposed SDK call. The second half of a split commit requires a new
// target, ordinal and permit after observing the first insertion.
struct WritePlan: Sendable {
    let token: Token
    let ordinal: WriteOrdinal
    let protection: Protection
    let target: WriteTarget
    let action: WriteAction
    let anchor: WriteAnchor?
    enum Verification: Sendable { case initial, continuing, anchored, undoPreview }
    var verification: Verification = .anchored
    var continuation: Mark.Continuation?
    var styling: MarkStyle = .plain
    var recovery: RecoveryWrite?
    var undoID: UInt64?
    // The place this write leaves the caret at is confirmed and kept: it
    // ends the edit, and nothing it rests on was read past protection (#415).
    var settles = false
    var undoRollback: (original: Committed, cursor: MarkedRange)?
    var splitOrigin: TitiqSplitOrigin = .unknown
    // The first units of the text that the session committed earlier in
    // this edit (#211): kept on a mark, excluded from a commit's undo.
    var held = 0
    // A key was already stopped for this rest: with the committed words, the
    // caret and the length all as expected, a mark still hidden counts as
    // ended, as it does twice after a recovery write (EditProof.recoveryEnd).
    var last = false
    // Planned again after protection overtook it; never planned once more.
    var plannedAgain = false
    struct Continuation: Sendable {
        let edit: EditID
        let path: TitiqSplitPath
        // The mark as the key that splits it found it, in a field that
        // answers the document length 0. Neither part is written to a named
        // place, and the rest starts without one (#435, #477).
        var unnamed: ObservedRange?
    }
    struct Suffix: Sendable {
        let text: String
        let selection: MarkedRange
        let destination: Continuation
    }
    enum Split: Sendable {
        case prefix(Suffix)
        case immediate(Continuation)
    }
    var split: Split?
    var suffix: Suffix? {
        guard case .prefix(let value) = split else { return nil }
        return value
    }
    var immediate: Continuation? {
        guard case .immediate(let value) = split else { return nil }
        return value
    }
    var splitPrefix: Bool { suffix != nil }
    var splitMark: Bool { immediate != nil || anchor?.prefix != nil }
}

enum WriteOutcome: Equatable, Sendable {
    case undo(UndoMarkResult), insertedAtEnd, unlocatedPrefix
    // unproven: a split cannot place its remainder. Before the prefix,
    // the required length no longer agrees. After it, the caret or the
    // end of the old mark is unknown and a later key can try again.
    case notAttempted, unproven, occupied(Observation)
    // protectionChanged: nothing was written because protection changed
    // after the plan was made. The Core may plan the write once more (#257).
    case protectionChanged
    // All remaining outcomes imply the SDK call started, including when it
    // reentered IMK and changed the target before control returned.
    case confirmed, prefix(TitiqSplitOrigin), targetChanged, unconfirmed

    var attempted: Bool {
        if case .occupied = self { return false }
        return ![.notAttempted, .unproven, .protectionChanged].contains(self)
    }
}

enum Proof: Sendable {
    case mark(AnchoredSpan, protection: Protection)
    case commit(range: DocumentRange, text: String, selection: DocumentRange)
    case selection(SelectedText, Protection)
}

// The tools a reply launches as they are. The word register is never one of
// them: it opens through registerWord, which decides its text (#261).
enum LaunchTool: Sendable {
    case config, dictionary

    var tool: Reply.Tool {
        switch self {
        case .config: .config
        case .dictionary: .dictionary
        }
    }
}

enum ExternalAction: Sendable {
    case open(String), launch(LaunchTool)
    case registerWord(selection: String?)

    // The launch for Step.openEmptyWordRegister, decided by the same rule.
    static var emptyWordRegister: (tool: Reply.Tool, selection: String?)? {
        registerWord(selection: nil).launch(current: false, normal: false) }

    // The tool to launch and its initial text. Choosing the word register
    // always opens it, even after another field replaced the operation, but
    // only the current, unprotected field supplies its text (#261). Every
    // other tool needs the current field.
    func launch(current: Bool, normal: Bool) -> (tool: Reply.Tool, selection: String?)? {
        switch self {
        case .open: nil
        case .launch(let tool): current ? (tool.tool, nil) : nil
        case .registerWord(let selection): (.wordRegister, current && normal ? selection : nil)
        }
    }
}

enum Effect: Sendable {
    case external(Token, ExternalAction)
    case check(Token, Proof)
    case observe(Token)
    case recover(Token, RecoveryQuery)
    case readSelection(Token, Protection)
    case prepare(Token)
    case refreshSettings(Token, FieldCapabilities)
    case send(Request)
    case write(WritePlan)
    case present(Token, Presentation)
    case schedule(Token, CorrectionSchedule)
}

struct Event: Sendable {
    // Who an event comes from (#362): a field gaining or losing focus, the
    // user's input in a field, something addressed to one operation, or the
    // answer to a call an operation made.
    enum Kind: Sendable {
        case focus(Owner, Focus)
        case input(Owner, Input)
        case addressed(Token, Addressed)
        case completed(Token, Outcome)
    }

    let uptimeNanoseconds: UInt64
    let kind: Kind
}

enum Step: Sendable {
    case perform(Effect)
    case finish(Disposition)
    case idle  // Only notifications have no key to return.
    case openEmptyWordRegister  // No operation can take it: open, read nothing (#269).
}
