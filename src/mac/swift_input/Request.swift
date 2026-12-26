// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// What Titiq asks the converter, and the text and settings it asks with.
struct Request: Sendable {
    enum Kind: Sendable {
        case testKey, key, submit, resetContext
        case toggleKana, commitRaw
        // mode(.direct) turns off what may be off already.
        case turnOn(InputMode), turnOff, mode(InputMode)
        case correct(Reply.Callback), callback(Reply.Callback)
        case candidate(CandidateAction)
        case reconvert(SelectedText)
        case prepareUndo(UInt64), undo(UInt64)

        // The converter's session may have changed once this was sent: a
        // probe or a preview only reads it, and a reset leaves nothing in it.
        var changesSession: Bool {
            switch self {
            case .testKey, .resetContext, .prepareUndo: false
            case .key, .submit, .toggleKana, .commitRaw, .turnOn, .turnOff, .mode, .correct, .callback,
                 .candidate, .reconvert, .undo: true
            }
        }

        // Its answer carries the converter's mode, which Titiq takes over or a
        // later answer depends on.
        var mayAnswerMode: Bool {
            switch self {
            case .testKey, .key, .toggleKana, .commitRaw, .correct, .callback, .candidate, .reconvert,
                 .prepareUndo, .undo: true
            case .submit, .resetContext, .turnOn, .turnOff, .mode: false
            }
        }

        // An ordinary reply to the current edit is written under the
        // protection it arrived with, whichever key or request asked (#257).
        // Reconversion and Undo verify their own text. A probe, a mode or
        // status query and a reset do not continue the edit.
        var continuesTheEdit: Bool {
            switch self {
            case .key, .candidate, .correct, .callback, .toggleKana, .commitRaw, .submit, .turnOff: true
            default: false
            }
        }
    }

    let token: Token
    let id: RequestID
    let kind: Kind
    // The Client's context revision is independent of the Mac edit identity.
    let revision: UInt32
    var context: RequestContext
    // For a new live reading only. Explicit conversion keeps its own wait.
    var immediateLiveConversion = false
    var reconversionCallback: Reply.Callback?
    var precedingLength: UInt32?
    var typingTarget: TypingTarget?
    var changingOwner = false
    // The edit this request continues, or nil for none (#259).
    var edit: EditID?

    func revisionAfterDelegation(deleting: Bool) -> UInt32? {
        guard case .key = kind, deleting else { return nil }
        return EditState.nextRevision(after: revision)
    }
}

struct RequestContext: Sendable {
    enum Text: Equatable, Sendable {
        case normal(preceding: String?, correctionPreceding: String?)
        case protected
    }

    let settings: InputSettings
    let capabilities: FieldCapabilities
    let text: Text
    // A host declaration about learning is independent of document access.
    let privateInput: Bool?

    init(settings: InputSettings, capabilities: FieldCapabilities, text: Text, privateInput: Bool?) {
        self.settings = settings
        self.capabilities = capabilities
        self.privateInput = privateInput
        switch text {
        case .protected:
            self.text = .protected
        case .normal(let preceding, let correction):
            // Keep an explicit empty prefix at the start of a document.
            let readable = capabilities.contains([.selectedRange, .surroundingText])
            self.text = .normal(preceding: readable ? preceding : nil,
                                correctionPreceding: readable && settings.correctionContext ? correction : nil)
        }
    }
}
