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
            guard let mode, capabilities.contains(.displayModeSwitch) else { return true }
            return renderer.selectMode(mode.wireValue, client: client)
        case .hideCandidates(let list):
            return renderer.hide(list.rawValue, client: client)
        case .showCandidates(let list, let reply, let live):
            // Live input suppresses an unfocused suggestion. A reading still
            // has its own panel before live conversion has materialized.
            let hasRows = reply.candidates?.rows.isEmpty == false
            let suppress = hasRows && live &&
                reply.live.conversion != true && reply.candidates?.focusedIndex == nil
            let visible = (!suppress && (hasRows || reply.preedit?.segments.isEmpty == false)) ||
                reply.live.reading == true
            if visible && reply.renderData == nil { return false }
            return renderer.show(visible ? reply.renderData : nil, list: list.rawValue,
                                 client: client, suppressWindow: suppress)
        }
    }
}
