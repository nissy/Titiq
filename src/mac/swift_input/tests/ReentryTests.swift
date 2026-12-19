import Testing
@testable import TitiqInput

// Inside an older call (#371): the application handles a key of its own
// while Titiq's split commit of この箸 is still writing. Until that call
// returns, nothing new starts. Each row is the table of #371, in both modes.
@MainActor
struct ReentryTests {
    enum Row: CaseIterable {
        case key, modifier, mode, reedit, cursor, toolResult, registerWord, click, submit
    }

    enum Answer: Equatable { case application, emptyRegister, nothing, other }

    // What the row answers inside the older call: the application keeps the
    // key, and only the word register opens, empty, without reading the field.
    private func expected(_ row: Row) -> Answer {
        switch row {
        case .key, .modifier: .application
        case .registerWord: .emptyRegister
        case .mode, .reedit, .cursor, .toolResult, .click, .submit: .nothing
        }
    }

    private func answer(_ step: Step) -> Answer {
        switch step {
        case .finish(.passThrough): .application
        case .openEmptyWordRegister: .emptyRegister
        case .idle: .nothing
        default: .other
        }
    }

    private func event(_ row: Row, _ owner: Owner) -> Event.Kind {
        switch row {
        case .key: .key(owner, .character)
        case .modifier: .modifier(owner, .eisu)
        case .mode: .mode(owner, .fullKatakana)
        case .reedit: .reedit(owner)
        case .cursor: .cursor(owner)
        case .toolResult: .toolResult(owner, scriptedReply(commit: "箸"))
        case .registerWord: .registerWord(owner)
        case .click: .click(owner)
        case .submit: .submit(owner)
        }
    }

    @Test(arguments: [false, true], Row.allCases)
    func nothingStartsInsideAnOlderCall(live: Bool, row: Row) throws {
        let doc = FakeDocument()
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("この箸"))
        rig.clearLog()
        var answer = Answer.other, started = false, revision: UInt32 = 0
        rig.afterWrite = { driver in
            driver.document.selection = 3..<4
            #expect(try driver.drive(.key(driver.owner, .character), reply: nil, then: nil) == .passThrough)
            try driver.document.replace("i", at: 3..<4)
            driver.document.selection = 4..<4
            let requests = driver.requests.count, writes = driver.writes.count
            revision = driver.core.revision
            answer = self.answer(driver.step(event(row, driver.owner)))
            started = driver.requests.count != requests || driver.writes.count != writes
        }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
        #expect(answer == expected(row), "\(answer)")
        #expect(!started)
        // A key the application handles moves the text: the undo of この
        // expires with it, as with the old controller's beginClientEdit.
        if row == .key { #expect(rig.core.revision != revision) }
        #expect(doc.text == "前このi")
        #expect(doc.mark == nil)
    }

    // The older call has returned: the next key converts again.
    @Test(arguments: [false, true])
    func theNextKeyAfterTheOlderCallConverts(live: Bool) throws {
        let doc = FakeDocument()
        let rig = try CoreRig(doc, live: live)
        try rig.key(.character, scriptedReply("この箸"))
        rig.afterWrite = { driver in
            driver.document.selection = 3..<4
            _ = try driver.drive(.key(driver.owner, .character), reply: nil, then: nil)
            try driver.document.replace("i", at: 3..<4)
            driver.document.selection = 4..<4
        }
        try rig.key(.character, scriptedReply("箸", commit: "この"))
        rig.afterWrite = nil
        try rig.key(.character, scriptedReply("あ"))
        #expect(doc.text == "前このiあ")
        #expect(doc.mark == 4..<5)
    }
}
