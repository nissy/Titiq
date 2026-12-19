// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import SwiftSyntax

// #342. A legal writer can still accept a stale result. Check the evidence
// in the same branch as the effect, even if a whole branch disappears.
enum Proof: String, CaseIterable {
    case departure = "retire the shown list on departure (#238)"
    case correction = "match the correction notice to its owner and operation (#237)"
    case addressed = "hand an addressed event its own token (#362)"
    case timer = "check timer ownership before delivering a correction (#316)"
    case revision = "expire text Undo before advancing the revision (#328)"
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
        guard production, Context(node).owner == "Core" else { return .visitChildren }
        let statements = node.statements
        // The reservation and the mark are matched in CallbackReservation.receive (#360).
        if matches(node.label, "case . correctionDue ( let notice ) :") {
            require(.correction, at: node, Context(node).function == "receive" && guarded(statements, by: [
                "active", "owner == token . owner", "notice . token == token"
            ], returning: "return . idle"))
        } else if matches(node.label, "case . addressed ( let token , let addressed ) :") {
            // The correction's owner check above reads this token.
            require(.addressed, at: node, Context(node).function == "reduce"
                && matches(statements, "return receive ( addressed , token , now )"))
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
        if production, Context(node).owner == "Core", let body = node.body?.statements {
            if node.name.text == "leaveOwner" {
                require(.departure, at: node, checkDeparture(body))
            }
            if node.name.text == "advanceContext", node.signature.parameterClause.parameters.isEmpty {
                require(.revision, at: node, body.first.map { matches($0.item, "expireUndo ( )") } == true
                    && body.last.map { matches($0.item, "revision &+= 1") } == true)
            }
        }
    }
}
