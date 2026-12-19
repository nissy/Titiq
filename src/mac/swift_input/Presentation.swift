// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import TitiqBridge

extension MozcLink {
    func deactivate(client: AnyObject) {
        renderer.deactivate(client)
    }

    func present(_ presentation: Presentation, client: AnyObject) -> Bool {
        switch presentation {
        case .mode(let mode):
            guard let mode else { return true }
            return renderer.selectMode(mode.bridged, client: client)
        case .hideCandidates(let list, let edit):
            return renderer.hide(list.rawValue, edit: edit?.bridged, client: client)
        case .showCandidates(let request, let live, let edit, let held):
            let (list, reply) = (request.list, request.reply)
            // Live input suppresses an unfocused suggestion. A reading still
            // has its own panel before live conversion has materialized.
            let hasRows = reply.candidates?.rows.isEmpty == false
            let suppress = hasRows && live &&
                reply.live.conversion != true && reply.candidates?.focusedIndex == nil
            let visible = (!suppress && (hasRows || reply.preedit?.segments.isEmpty == false)) ||
                reply.live.reading == true
            if visible && reply.renderData == nil { return false }
            return renderer.show(visible ? reply.renderData : nil, list: list.rawValue,
                                 edit: edit?.bridged, held: UInt32(clamping: held),
                                 client: client, suppressWindow: suppress)
        }
    }
}

// The renderer bridge keys a writing direction by the edit number.
extension Serial {
    var bridged: NSNumber { NSNumber(value: rawValue) }
}
