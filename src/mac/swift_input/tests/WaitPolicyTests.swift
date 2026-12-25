// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import TitiqInput

// Which event waits for a converter that does not run, and for how long (#478).
@MainActor
struct WaitPolicyTests {
    private let owner = Owner(controller: ControllerID(1), field: FieldID(1), activation: ActivationID(1))
    private var token: Token { Token(owner: owner, operation: OperationID(1), edit: nil) }
    private let choice = CandidateAction(list: ListID(1), kind: .select, category: .conversion, id: 0, value: "a")

    private func patience(_ event: Event.Kind, marked: Bool = false, protected: Bool = false) -> Patience {
        WaitPolicy.Budget.within(WaitPolicy(event, marked: marked), from: 0) { $0.patience(protected: protected) }
    }

    @Test(arguments: [KeyKind.character, .shiftCharacter, .backslash, .space, .return, .delete, .escape, .tab,
                      .arrow, .other, .directCommand, .kana, .eisu, .unmapped])
    func eachKey(key: KeyKind) {
        for (marked, protected) in [(false, false), (true, false), (false, true), (true, true)] {
            let result = patience(.key(owner, key), marked: marked, protected: protected)
            let expected: Patience.Answer = switch key {
            case .kana, .eisu, .unmapped: .leave
            case .character, .shiftCharacter, .backslash: protected ? .ask : .wait
            default: marked && !protected ? .wait : .ask
            }
            #expect(result.answer == expected, "\(key) \(marked) \(protected)")
            #expect(result.replaces == (expected == .wait && !marked))
            #expect(result.typed == (expected != .leave) && result.newSession)
            #expect(!result.cutShort && result.full == (expected == .wait))
            #expect(result.deadline == (expected == .wait ? 1_000_000_000 : 200_000_000))
        }
    }

    @Test func everythingElseStartsNothing() {
        let quiet: [Event.Kind] = [
            .activate(owner, live: []), .deactivate(owner), .modifier(owner, .other), .mode(owner, .hiragana),
            .submit(owner), .reedit(owner), .click(owner), .cursor(owner), .registerWord(owner)
        ]
        for event in quiet {
            for marked in [false, true] {
                let result = patience(event, marked: marked)
                #expect(result.answer == .leave && !result.typed && result.newSession, "\(event)")
                let full = switch event {
                case .input(_, .submit), .focus(_, .deactivate): marked
                case .input(_, .reedit): true
                default: false
                }
                #expect(result.full == full, "\(event)")
            }
        }
        #expect(patience(.candidate(token, choice), marked: true).answer == .wait)
        #expect(patience(.candidate(token, choice), marked: true, protected: true).answer == .leave)
        #expect(!patience(.candidate(token, choice), marked: true).typed)
    }

    // A correction whose session is gone makes none.
    @Test func aCorrectionMakesNoSession() throws {
        let rig = try CoreRig(live: true)
        let ended = EndedConverter()
        rig.ended = ended
        let callback = Reply.Callback(action: .correction, generation: 1, reading: "きょう", delayMilliseconds: 5)
        try rig.key(.character, scriptedReply("きょう", callback: callback))
        ended.stop()
        try rig.fireTimer()
        #expect(ended.starts == 0 && ended.allowed.last?.newSession == false)
        #expect(rig.document.markedText == "きょう" && rig.document.text == "前きょう後")
        // An application restarted it meanwhile: still none.
        ended.recover()
        #expect(try rig.press(.text("a")) == .consumed)
        #expect(rig.document.text == "前きょうa後" && rig.document.markedText == "きょうa")
    }

    // Each event has its own time, and all that comes inside one no more than
    // that of one event together.
    @Test func whatComesInsideSharesTheTimeOfTheEvent() {
        let key = WaitPolicy(.key(owner, .character), marked: true)
        let mode = WaitPolicy(.mode(owner, .direct), marked: true)
        let (full, brief, all) = (MozcLink.limit(.key), MozcLink.limit(.brief), MozcLink.limit(.event))
        WaitPolicy.Budget.within(mode, from: 100) { outside in
            #expect(outside.patience(protected: false).deadline == 100 + brief)
            WaitPolicy.Budget.within(key, from: 100 + brief) { inside in
                #expect(inside.patience(protected: false).deadline == 100 + brief + full)
                #expect(!inside.patience(protected: false).cutShort)
            }
        }
        WaitPolicy.Budget.within(key, from: 100) { _ in
            WaitPolicy.Budget.within(key, from: 100 + full) { inside in
                #expect(inside.patience(protected: false).deadline == 100 + all)
                #expect(inside.patience(protected: false).cutShort)
            }
            WaitPolicy.Budget.within(mode, from: 100 + full) { inside in
                #expect(inside.patience(protected: false).deadline == 100 + full + brief)
                #expect(!inside.patience(protected: false).cutShort)
            }
        }
    }

    // A key that was sent long ago leaves the converter less time.
    @Test(arguments: [false, true])
    func aLateKeyWaitsLess(marked: Bool) {
        let limit = WaitPolicy.writeLimit(marked: marked)
        for (age, left) in [(0, second), (limit - second / 2, second / 2), (limit, second / 5),
                            (9 * second, second / 5)] {
            WaitPolicy.Budget.within(WaitPolicy(.key(owner, .character), marked: marked), from: 0, age: age) {
                let result = $0.patience(protected: false)
                #expect(result.deadline == left && result.cutShort == (age > 0), "\(age)")
            }
        }
    }

    @Test func allThatAKeyAsksSharesItsBudget() throws {
        let tests = EndedConverterTests()
        for word in [false, true] {
            let field = try tests.leave(.safari, live: false, probe: true, word: word)
            _ = try field.press(.character)
            let allowed = try #require(field.rig.ended?.allowed)
            #expect(allowed.count >= 2 && allowed.allSatisfy { $0 == allowed[0] } && allowed[0].typed)
        }
    }

    enum Quiet: CaseIterable, Sendable { case move, leave, space, submit }

    // An application that is slower than the limit to each question leaves the
    // converter all of its time.
    @Test(arguments: Quiet.allCases, [false, true])
    func aSlowFieldTakesNoneOfIt(event: Quiet, live: Bool) throws {
        for probe in [false, true] {
            let word = event != .space
            let field = try EndedConverterTests().leave(.safari, live: live, probe: probe, stop: nil, word: word)
            let (rig, ended) = (field.rig, try #require(field.rig.ended))
            rig.slowness = 2 * MozcLink.limit(.brief)
            let (clock, spent) = (rig.clock, ended.spent)
            switch event {
            case .move: try rig.activate(FakeDocument("別欄"))
            // The application asks for the word first.
            case .leave: (_, _) = (try field.submit(), try field.leave())
            case .space: _ = try field.press(.space)
            case .submit: try field.submit()
            }
            // A new field is only asked what it can do, which no rig counts.
            #expect(event == .move || rig.clock - clock > MozcLink.limit(.brief), "\(probe)")
            #expect(!ended.allowed.isEmpty)
            for patience in ended.allowed {
                let limit = MozcLink.limit(patience.full ? .key : .brief)
                #expect(!patience.cutShort && (spent + 1 + limit...ended.spent + limit).contains(patience.deadline))
            }
        }
    }

    @Test(arguments: [KeyKind.character, .return, .delete])
    func protectionStartsButWaitsForNothing(key: KeyKind) throws {
        let field = try EndedConverterTests().leave(.safari, live: false)
        field.doc.secure = true
        let reads = field.doc.selectedRangeReads
        _ = try field.press(key)
        #expect(field.rig.ended?.starts == 1 && field.rig.ended?.waits == 0)
        #expect(field.doc.protectedReads == 0 && field.doc.selectedRangeReads == reads)
        #expect(field.doc.text.hasPrefix(key == .delete ? "xきょ" : "xきょう"), "\(field.doc.text)")
    }
}
