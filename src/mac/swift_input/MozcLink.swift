// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import AppKit
import TitiqBridge

@MainActor
final class MozcLink {
    private let bridge = TitiqMozcBridge()
    let renderer: TitiqRendererBridge
    var reconversionLength: UInt32 { bridge.reconversionLength }

    init(sink: TitiqRendererSink) {
        renderer = TitiqRendererBridge(sink: sink)
    }

    // In nanoseconds.
    nonisolated static func limit(_ limit: TitiqLimit) -> UInt64 { TitiqMozcBridge.limit(limit) }

    static func converterTime() -> UInt64 { TitiqMozcBridge.converterTime() }

    func allow(_ patience: Patience) {
        bridge.allow(patience.answer.bridged, until: patience.deadline, cutShort: patience.cutShort,
                     full: patience.full, typed: patience.typed, newSession: patience.newSession,
                     replaces: patience.replaces)
    }

    func prepare() -> Bool { bridge.prepare() }

    func configure(client: AnyObject, capabilities: FieldCapabilities, mode: InputMode,
                   current: () -> Bool) -> SettingsReading {
        var bound = false
        let updated = bridge.configure(deletion: capabilities.contains(.selectedRange),
                                       suppressLive: capabilities.contains(.suppressLiveConversion)) { layout in
            bound = current() && renderer.bind(client, japaneseLayout: layout) && current()
            return bound
        }
        guard bound else { return .refused }
        layoutUnset = false
        return updated ? .read(settings(mode)) : .unread
    }

    // The settings of a field already bound, with nothing asked of it.
    func readSettings(capabilities: FieldCapabilities, mode: InputMode) -> InputSettings? {
        guard bridge.configure(deletion: capabilities.contains(.selectedRange),
                               suppressLive: capabilities.contains(.suppressLiveConversion), bind: nil)
        else { return nil }
        layoutUnset = bridge.japaneseLayout
        return settings(mode)
    }

    // The keyboard layout those settings ask for, once the key is over.
    private var layoutUnset = false
    func setLayout(client: AnyObject) {
        guard layoutUnset else { return }
        layoutUnset = false
        _ = renderer.bind(client, japaneseLayout: true)
    }

    private func settings(_ mode: InputMode) -> InputSettings {
        InputSettings(mode: mode, liveConversion: bridge.liveConversion,
                      correctionContext: bridge.correctionContext, yenAsBackslash: bridge.yenAsBackslash,
                      wordEnds: bridge.wordEnds)
    }

    func connect() -> Bool { bridge.connect() }
    var mayAnswerLater: Bool { bridge.mayAnswerLater() }
    func heldEditShown() { bridge.heldEditShown() }
    func remap(_ key: TitiqMappedKey) -> TitiqMappedKey { bridge.remap(key) }

    // What this key shows before it is converted.
    func letters(_ key: TitiqMappedKey?, _ literal: String?) -> String? {
        bridge.kanaInput && literal != nil ? key?.kana ?? literal : literal
    }

    // Map once per physical event. The synchronous executor carries this
    // value through a probe, the actual key, or a nested call (#408).
    func map(_ event: NSEvent, mode: InputMode) -> TitiqMappedKey? {
        bridge.map(event, direct: mode == .direct)
    }

    // swiftlint:disable:next cyclomatic_complexity - a closed list, each kind handed on (#360)
    func classify(_ key: TitiqMappedKey?) -> KeyKind? {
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

    // swiftlint:disable:next cyclomatic_complexity - a closed list, each kind handed on (#360)
    func send(_ request: Request, event mapped: TitiqMappedKey?) -> Reply? {
        let context = TitiqKeyContext(request, deleting: mapped?.family == .delete,
                                      vertical: renderer.vertical(forEdit: request.edit?.bridged))
        let mode = request.context.settings.mode.bridged
        let raw: TitiqKeyReply?
        switch request.kind {
        case .key, .testKey:
            raw = sendKey(mapped, request, context)
        case .turnOn(let target):
            raw = bridge.action(.turnOn, mode: target.bridged, context: context)
        case .turnOff:
            raw = bridge.action(.turnOff, mode: mode, context: context)
        case .mode(.direct):
            raw = bridge.action(.stayOff, mode: mode, context: context)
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
    private func sendKey(_ mapped: TitiqMappedKey?, _ request: Request, _ context: TitiqKeyContext) -> TitiqKeyReply? {
        guard let mapped else { return nil }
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
                      privateInput: declaration, vertical: vertical,
                      immediateLiveConversion: true, suppressSuggestion: suppress)
        case .normal(let preceding, let correction):
            self.init(revision: request.revision, revisionAfterDelegation: next,
                      secure: false, preceding: preceding,
                      correction: correction, privateInput: declaration, vertical: vertical,
                      immediateLiveConversion: request.immediateLiveConversion, suppressSuggestion: suppress)
        }
    }
}

private extension Patience.Answer {
    var bridged: TitiqPatience {
        switch self {
        case .wait: .wait
        case .ask: .ask
        case .leave: .leave
        }
    }
}
