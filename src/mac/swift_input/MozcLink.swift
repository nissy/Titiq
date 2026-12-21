// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import TitiqBridge

@MainActor
final class MozcLink {
    private let bridge = TitiqMozcBridge()
    let renderer: TitiqRendererBridge
    var reconversionLength: UInt32 { bridge.reconversionLength }

    // The modifier tracker must see each event once, including when Session
    // asks for a probe before the actual key. The driver pops this frame on
    // return from IMK, even if an intervening activation cancelled the key.
    private var keys: [(ObjectIdentifier, TitiqMappedKey?)] = []

    init(sink: TitiqRendererSink) {
        renderer = TitiqRendererBridge(sink: sink)
    }

    func prepare() -> Bool { bridge.prepare() }

    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? {
        let updated = bridge.configure(deletion: capabilities.contains(.selectedRange),
                                       suppressLive: capabilities.contains(.suppressLiveConversion))
        let bound = renderer.bind(client, japaneseLayout: updated && bridge.japaneseLayout)
        guard updated && bound else { return nil }
        return InputSettings(mode: mode, liveConversion: bridge.liveConversion,
                             correctionContext: bridge.correctionContext,
                             yenAsBackslash: bridge.yenAsBackslash)
    }

    // swiftlint:disable:next cyclomatic_complexity - a closed list, each kind handed on (#360)
    func classify(_ event: NSEvent, mode: InputMode) -> KeyKind? {
        let key = bridge.map(event, direct: mode == .direct)
        keys.append((ObjectIdentifier(event), key))
        guard let key else { return nil }
        switch key.family {
        case .character: return .character
        case .shiftCharacter: return .shiftCharacter
        case .space: return .space
        case .enter: return .return
        case .delete: return .delete
        case .escape: return .escape
        case .kana: return .kana
        case .eisu: return .eisu
        case .tab: return .tab
        case .arrow: return .arrow
        case .backslash: return .backslash
        case .directCommand: return .directCommand
        case .other: return .other
        }
    }

    func finish(_ event: NSEvent) {
        guard keys.last?.0 == ObjectIdentifier(event) else { return }
        keys.removeLast()
    }

    // swiftlint:disable:next cyclomatic_complexity - a closed list, each kind handed on (#360)
    func send(_ request: Request, event: NSEvent?) -> Reply? {
        let context = TitiqKeyContext(request, deleting: keys.last?.1?.family == .delete,
                                      vertical: renderer.vertical(forEdit: request.edit?.bridged))
        let mode = request.context.settings.mode.bridged
        let raw: TitiqKeyReply?
        switch request.kind {
        case .key, .testKey:
            raw = sendKey(event, request, context)
        case .turnOn(let target):
            raw = bridge.action(.turnOn, mode: target.bridged, context: context)
        case .turnOff:
            raw = bridge.action(.turnOff, mode: mode, context: context)
        case .mode(let target):
            raw = bridge.action(.mode, mode: target.bridged, context: context)
        case .submit:
            raw = bridge.action(.submit, mode: mode, context: context)
        case .resetContext:
            raw = bridge.action(.reset, mode: mode, context: context)
        case .toggleKana:
            raw = bridge.action(.toggleKana, mode: mode, context: context)
        case .commitRaw:
            raw = bridge.action(.commitRaw, mode: mode, context: context)
        case .candidate(let action):
            raw = bridge.candidate(action.kind.bridged, category: action.category.bridged,
                                   identifier: action.id,
                                   value: action.value, reading: renderer.pinReading(action.list.rawValue),
                                   context: context)
        case .correct(let callback), .callback(let callback):
            guard let data = callback.commandData else { return nil }
            raw = bridge.callback(data, context: context)
        case .reconvert(let selection):
            raw = reconvert(selection, request, context)
        case .prepareUndo(let id):
            raw = bridge.undo(id, prepare: true, context: context)
        case .undo(let id):
            raw = bridge.undo(id, prepare: false, context: context)
        }
        return raw.map(Reply.init)
    }

    // Only the key of the event being handled, as it was mapped then.
    private func sendKey(_ event: NSEvent?, _ request: Request, _ context: TitiqKeyContext) -> TitiqKeyReply? {
        guard let event, let (identity, mapped) = keys.last,
              identity == ObjectIdentifier(event), let mapped else { return nil }
        let probe: Bool
        if case .testKey = request.kind { probe = true } else { probe = false }
        return bridge.key(mapped, test: probe, mode: request.context.settings.mode.bridged, context: context)
    }

    // A callback that asked for the reconversion goes along with it, or
    // nothing is sent.
    private func reconvert(_ selection: SelectedText, _ request: Request,
                           _ context: TitiqKeyContext) -> TitiqKeyReply? {
        let callback = request.reconversionCallback
        guard callback == nil || callback?.commandData != nil else { return nil }
        return bridge.reconvert(selection.text, callback: callback?.commandData, context: context)
    }
}

private extension TitiqKeyContext {
    convenience init(_ request: Request, deleting: Bool, vertical: Bool) {
        let next = request.revisionAfterDelegation(deleting: deleting).map { NSNumber(value: $0) }
        let declaration = request.context.privateInput.map { NSNumber(value: $0) }
        let suppress = request.context.capabilities.contains(.suppressSuggestion)
        switch request.context.text {
        case .protected:
            self.init(revision: request.revision, revisionAfterDelegation: next,
                      secure: true, preceding: nil, correction: nil,
                      privateInput: declaration, vertical: vertical, suppressSuggestion: suppress)
        case .normal(let preceding, let correction):
            self.init(revision: request.revision, revisionAfterDelegation: next,
                      secure: false, preceding: preceding,
                      correction: correction, privateInput: declaration, vertical: vertical,
                      suppressSuggestion: suppress)
        }
    }
}
