// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Closures stored on an object that they hold. check_state.zsh compiles this
// with check_state.swift.
import SwiftSyntax

// Recognize an assignment such as run.script = Script(callback: { run.work() }).
// This is a possible strong edge, not a proof of a leak.
func capturesOwner(_ owner: String, in expression: ExprSyntax) -> Bool {
    expression.tokens(viewMode: .sourceAccurate).contains { token in
        guard token.text == owner, let ref = token.parent?.as(DeclReferenceExprSyntax.self),
              ref.parent?.as(MemberAccessExprSyntax.self)?.declName != ref else { return false }
        return holdsStrongly(owner, ref, in: expression)
    }
}

// The outermost closure is the one the owner would hold, so how it takes the
// name decides, whatever the closures inside it capture.
private func holdsStrongly(_ owner: String, _ ref: DeclReferenceExprSyntax, in expression: ExprSyntax) -> Bool {
    let path = Array(sequence(first: Syntax(ref)) { $0.id == expression.id ? nil : $0.parent })
    guard let closure = path.lazy.compactMap({ $0.as(ClosureExprSyntax.self) }).last else { return false }
    guard let items = closure.signature?.capture?.items else { return true }
    // In the list itself, as in [held = run], the item decides.
    if let item = items.first(where: { item in path.contains { $0.id == item.id } }) {
        return !isWeak(item, owner)
    }
    return !items.contains { isWeak($0, owner) }
}

private func isWeak(_ item: ClosureCaptureSyntax, _ owner: String) -> Bool {
    let tokens = words(item.with(\.trailingComma, nil))
    return tokens == ["weak", owner] || tokens == ["unowned", owner]
}
