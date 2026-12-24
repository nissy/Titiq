// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// The one table of how a mark may be ended (MarkEnding), row by row.
@MainActor
struct MarkEndingTests {
    enum Place: CaseIterable, Sendable { case reported, unknown, unreliable }
    nonisolated static let shown = DocumentRange(location: 0, length: 3)!
    nonisolated static let real = DocumentRange(location: 4, length: 0)!

    // "xきょう": the mark reported from 0, the caret where it really is.
    private func mark(_ place: Place, _ absence: Mark.Absence?) throws -> Mark {
        let field = try FieldModel(.chromium, live: false)
        try field.show("き", "きょ", "きょう")
        if place == .unreliable { try field.press(.space, scriptedReply("きょう")) }
        var mark = try #require(field.rig.core.phase.mark)
        switch place {
        case .reported: mark.place = .reported(Self.shown)
        case .unknown: mark.place = .unknown(.once)
        case .unreliable: try #require(mark.place.isUnreliable)
        }
        mark.absence = absence
        try #require(mark.silentField && mark.wordStart == .seen(1))
        return mark
    }

    private func scene(_ protection: Protection = .normal, report: ObservedRange = .value(shown),
                       _ selection: DocumentRange? = real,
                       interrupted: Bool = true, last: Bool = false, _ sight: MarkSight = .nothing) -> MarkScene {
        MarkScene(protection: protection, report: report, selection: selection, interrupted: interrupted,
                  last: last, sight: sight)
    }

    // After an absence only a reported place may still be written to, and
    // that only while nothing showed that the application finished the word.
    @Test func nothingIsWrittenAfterAnAbsenceWithoutAPlace() throws {
        for absence in [Mark.Absence.unseen, .kept, .lost] {
            for protection in [Protection.normal, .protected] {
                for selection in [Self.real, Self.shown, nil] {
                    #expect(try mark(.unreliable, absence).ending(in: scene(protection, selection)) == .released)
                    // Seen with its selection meanwhile, it is ended where its
                    // caret is.
                    let alive = protection == .normal && absence == .kept
                    let ending = try mark(.unknown, absence).ending(in: scene(protection, selection))
                    #expect(ending == (!alive ? .released : selection == Self.shown ? .elsewhere : .overMark))
                    #expect(try mark(.reported, absence).ending(in: scene(protection, selection)) == .named)
                }
            }
            #expect(try mark(.reported, absence).ending(in: scene(.normal, nil, .unanswered))
                == (absence == .kept ? .named : .released))
            #expect(try mark(.reported, absence).ending(in: scene(.normal, nil, .anotherText))
                == (absence == .lost ? .released : .named))
        }
    }

    // What was seen in one absence does not speak for the next, but a word
    // the application finished stays finished, until its text is read again
    // (MarkPlaceTests.leavingIsKeptWithTheMarkUntilItsTextIsReadAgain).
    @Test func eachAbsenceStartsUnseen() throws {
        let cases: [(Mark.Absence?, Mark.Absence)] = [(nil, .unseen), (.unseen, .unseen), (.kept, .unseen),
                                                      (.lost, .lost)]
        for (before, after) in cases {
            var mark = try mark(.reported, before)
            mark.leave()
            #expect(mark.absence == after && mark.left)
        }
    }

    // #401: a field that answers its length is compared as before.
    @Test func aFieldWithALengthIsStillCompared() throws {
        let inside = DocumentRange(location: 1, length: 0)!
        var mark = try mark(.unknown, .unseen)
        mark.silentField = false
        #expect(mark.ending(in: scene(.normal, inside)) == .overMark)
        #expect(mark.ending(in: scene(.normal, Self.real)) == .elsewhere)
    }

    @Test func aMarkOfThisVisitIsWrittenWhereItsCaretIs() throws {
        let inside = DocumentRange(location: 1, length: 0)!, start = DocumentRange(location: 0, length: 0)!
        let unknown = try mark(.unknown, nil), unreliable = try mark(.unreliable, nil)
        #expect(unknown.ending(in: scene(.normal, Self.real)) == .overMark)
        #expect(unknown.ending(in: scene(.normal, start)) == .elsewhere)
        #expect(unknown.ending(in: scene(.protected, nil)) == .overMark)
        #expect(unknown.ending(in: scene(report: .unavailable, nil, interrupted: false)) == .overMark)
        #expect(unknown.ending(in: scene(report: .unavailable, nil)) == .held)
        // Where the word was typed outweighs even the last key; where that was
        // not seen, that key goes by the length alone.
        #expect(unknown.ending(in: scene(.normal, start, last: true)) == .elsewhere)
        var unseen = unknown
        unseen.wordStart = .unseen
        #expect(unseen.ending(in: scene(.normal, Self.real)) == .elsewhere)
        #expect(unseen.ending(in: scene(.normal, Self.real, last: true)) == .overMark)
        #expect(unreliable.ending(in: scene(.normal, Self.real)) == .overMark)
        #expect(unreliable.ending(in: scene(.normal, start)) == .elsewhere)
        #expect(unreliable.ending(in: scene(.normal, nil)) == .elsewhere)
        #expect(unreliable.ending(in: scene(.protected, nil)) == .overMark)
        for var mark in [unknown, unreliable] {
            #expect(mark.ending(in: scene(report: .value(start), inside)) == .held)
            mark.place = mark.place.spent
            #expect(mark.ending(in: scene(.normal, inside)) == .held)
        }
    }
}
