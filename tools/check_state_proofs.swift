// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import SwiftSyntax

// #342. A legal writer can still accept a stale result. Check the evidence
// in the same branch as the effect, even if a whole branch disappears.
enum Proof: String, CaseIterable {
    case departure = "retire the shown list on departure (#238)"
    case correction = "match the correction notice to its owner and operation (#237)"
    case addressed = "hand an addressed event its own token (#362)"
    case correctionToken = "take a correction with the token it was addressed to (#237, #362)"
    case timer = "check timer ownership before delivering a correction (#316)"
}

// Compare syntax tokens, preserving boundaries between identifiers. Ignore
// indentation, comments and an explicit self at the start of a statement.
func matches(_ node: some SyntaxProtocol, _ expected: String) -> Bool {
    var tokens = words(node)
    if tokens.starts(with: ["self", "."]) { tokens.removeFirst(2) }
    return tokens == expected.split(separator: " ").map(String.init)
}

func guarded(_ statements: CodeBlockItemListSyntax, by conditions: [String], returning exit: String) -> Bool {
    guard let first = statements.first?.item.as(GuardStmtSyntax.self),
          matches(first.body.statements, exit) else { return false }
    let clauses = first.conditions.map { words($0.condition) }
    return clauses == conditions.map { $0.split(separator: " ").map(String.init) }
}

extension StateVisitor {
    private func require(_ proof: Proof, at node: some SyntaxProtocol, _ valid: Bool) {
        inventory.proofs[proof, default: 0] += 1
        if !valid {
            let line = node.startLocation(converter: positions).line
            inventory.errors.append("\(file):\(line): error: \(proof.rawValue)")
        }
    }

    private func checkDeparture(_ body: CodeBlockItemListSyntax) -> Bool {
        for item in body {
            if item.item.is(ReturnStmtSyntax.self) || item.item.is(GuardStmtSyntax.self) { return false }
            if matches(item, "candidates . leave ( )") { return true }
        }
        return false
    }

    func checkProof(_ node: SwitchCaseSyntax) -> SyntaxVisitorContinueKind {
        guard production else { return .visitChildren }
        let statements = node.statements
        // The admission flows receive what reduce hands them (Core.Reduction).
        if Context(node).owner == "Core.Reduction", matches(node.label, "case . correctionDue ( let notice ) :") {
            let take = "guard let callback = takeCallback ( notice , addressedTo : token ) else { return . idle }"
            require(.correctionToken, at: node, Context(node).function == "receive"
                && statements.first.map { matches($0, take) } == true)
        }
        guard Context(node).owner == "Core" else { return .visitChildren }
        if matches(node.label, "case . addressed ( let token , let addressed ) :") {
            // The correction's owner check (Core.Reduction.takeCallback) reads this token.
            require(.addressed, at: node, Context(node).function == "reduce"
                && matches(statements, "return Reduction ( self ) . receive ( addressed , token , now )"))
        }
        return .visitChildren
    }

    func checkProof(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard production, matches(node.calledExpression, "host . startTimer"),
              Context(node).owner == "Executor" else { return .visitChildren }
        require(.timer, at: node, node.trailingClosure.map {
            guarded($0.statements, by: [
                "let self", "let host", "let current = client",
                "core . owner == token . owner", "host . holds ( current )"
            ], returning: "return")
        } == true)
        return .visitChildren
    }

    func checkFunctionProofs(_ node: FunctionDeclSyntax) {
        guard production, let body = node.body?.statements else { return }
        if Context(node).owner == "Core", node.name.text == "leaveOwner" {
            require(.departure, at: node, checkDeparture(body))
        }
        // The one way a correction notice takes its reserved callback, on
        // the one way into the admission flows. The reservation and the mark
        // are matched in CallbackReservation.receive (#360).
        if Context(node).owner == "Reduction", node.name.text == "takeCallback" {
            require(.correction, at: node, guarded(body, by: [
                "core . active", "core . owner == token . owner", "notice . token == token"
            ], returning: "return nil"))
        }
    }
}
