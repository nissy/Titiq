// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import TitiqBridge

// The context a conversion request is sent with: the text before the edit,
// never read under protection, and the selection an explicit reconversion
// names. Nothing here writes to the field.
extension HostAdapter {
    // A key that encountered protection during acquisition never gets its
    // preceding text back, even if protection ends before the next call.
    func context(_ client: AnyObject, settings: InputSettings, correctionLength: UInt32 = 0,
                 readPreceding: Bool = true, current: () -> Bool) -> RequestContext? {
        var protected = protection == .protected
        func readable() -> Bool {
            protected = protected || protection == .protected
            return current() && !protected
        }
        guard current() else { return nil }
        let limit = settings.correctionContext ? correctionLength : 0
        var prefix: String?
        if readPreceding, capabilities.contains([.selectedRange, .surroundingText]), readable(),
           case .value(let caret) = Self.selected(client), readable() {
            prefix = Self.preceding(client, position: caret.location, limit: limit, current: readable)
            guard current() else { return nil }
            if readable(), Self.selected(client) != .value(caret) { prefix = nil }
        }
        guard current() else { return nil }
        let text: RequestContext.Text
        if readable() {
            text = EditProof.contextText(prefix, ordinaryLimit: Int(TitiqOrdinaryContextLimit()),
                                         correctionLength: limit)
        } else {
            text = .protected
        }
        return RequestContext(settings: settings, capabilities: capabilities, text: text, privateInput: nil)
    }

    func preparedRequest(_ client: AnyObject, request: Request, observedPositive: Bool?,
                         reconversionLength: UInt32, current: () -> Bool) -> Request? {
        guard let immediate = immediateLiveConversion(client, request: request, observedPositive: observedPositive,
                                                     current: current), current(),
              let context = requestContext(client, request: request, reconversionLength: reconversionLength,
                                           current: current) else { return nil }
        var actual = request
        actual.context = context
        actual.immediateLiveConversion = immediate || context.text == .protected
        return actual
    }

    // #548. A field may report the same mark after a page deleted it.
    // Use a length already read for this key. After an intervening write,
    // ask only where the ordinary observation could, before reading context.
    private func immediateLiveConversion(_ client: AnyObject, request: Request, observedPositive: Bool?,
                                         current: () -> Bool) -> Bool? {
        switch request.kind {
        case .key, .callback: break
        case .correct(let callback) where callback.looksForConverter: break
        default: return false
        }
        guard case .normal = request.context.text, capabilities.contains(.selectedRange) else { return true }
        if let observedPositive { return !observedPositive }
        guard protection == .normal else { return true }
        switch documentLength(client, current: current) {
        case .forbidden: return nil
        case .value(let length): return length == 0
        case .absent, .unavailable: return true
        }
    }

    // The context a request is sent with, read once just before the call.
    // The application and the model both build it here (#255).
    private func requestContext(_ client: AnyObject, request: Request, reconversionLength: UInt32,
                                current: () -> Bool) -> RequestContext? {
        var context = request.context
        if case .reconvert(let original) = request.kind {
            return reconversionContext(client, original: original, context: context,
                                       correctionLength: reconversionLength, current: current)
        }
        if let length = request.precedingLength {
            guard let value = self.context(client, settings: context.settings,
                                           correctionLength: length, current: current) else { return nil }
            context = value
        }
        if protection == .protected {
            context = RequestContext(settings: context.settings, capabilities: context.capabilities,
                                     text: .protected, privateInput: context.privateInput)
        }
        return context
    }

    // Reconversion sends the selection with the text before it. Both are
    // read under the protection the request began with, and the selection
    // is compared once more after the text before it.
    func reconversionContext(_ client: AnyObject, original: SelectedText, context: RequestContext,
                             correctionLength: UInt32, current: () -> Bool) -> RequestContext? {
        let initial: Protection = context.text == .protected ? .protected : .normal
        func stable() -> Bool { current() && protection == initial }
        guard stable() else { return nil }
        var result = context
        if initial == .normal {
            guard let checked = self.context(client, settings: context.settings,
                                             correctionLength: correctionLength, current: stable) else { return nil }
            result = checked
        }
        guard stable(), holds(original, client, protection: initial, current: stable) == .current,
              stable() else { return nil }
        return result
    }

    private static func preceding(_ client: AnyObject, position: Int, limit: UInt32,
                                  current: () -> Bool) -> String? {
        if position == 0 { return "" }
        for read in TitiqPrecedingReads(UInt(position), limit) {
            guard current() else { return nil }
            let answer = TitiqReadText(client, read.rangeValue, true, nil)
            guard current() else { return nil }
            if let answer, !answer.isEmpty { return answer }
        }
        return nil
    }
}
