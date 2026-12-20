// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

@testable import TitiqInput

// What a CoreRig was asked to show, in place of the renderer.
struct ShownDisplay {
    struct Page {
        let token: Token
        let list: ListID
        let candidates: CandidatePage
    }

    private(set) var page: Page?
    // The edit each display or hide named (#259).
    var edits: [EditID?] = []
    var held: [Int] = []
    private(set) var modes: [InputMode] = []
    var refusesModes = false

    mutating func clearModes() { modes.removeAll() }

    // The field went away with its list.
    mutating func closePage() { page = nil }

    mutating func present(_ presentation: Presentation) -> Bool {
        switch presentation {
        case .showCandidates(let request, _, let edit, let held):
            edits.append(edit)
            self.held.append(held)
            page = request.reply.candidates.map { Page(token: request.token, list: request.list, candidates: $0) }
        case .hideCandidates(let id, let edit):
            edits.append(edit)
            // RendererBridge.hide rejects a different live list.
            if let page, page.list != id { return false }
            page = nil
        case .mode(let mode):
            modes.append(mode)
            return !refusesModes
        }
        return true
    }
}

extension CoreRig {
    func present(_ presentation: Presentation, client: AnyObject) -> Bool {
        log.append(Action(presentation))
        let shown = display.present(presentation)
        if case .mode = presentation { holding.nest(\.duringModeDisplay, self) }
        return shown
    }
}
