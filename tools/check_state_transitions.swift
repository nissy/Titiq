// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

import SwiftSyntax

// Transitions whose callers the types cannot name (#237, #340, #360): how
// the edit enters recovery (the three effects of Core.enterRecovery, who
// calls each way in, and what Core does with a mark EditState hands back),
// and where an operation's evidence is renewed. check_state.zsh compiles
// this with check_state.swift.
extension StateVisitor {
    // #237. These three effects must be unconditional. A nested call under an
    // if, a deferred callback or a string containing the same words cannot count.
    func checkRecovery(_ node: FunctionDeclSyntax) {
        inventory.recoveries += 1
        let statements = node.body?.statements.map { item -> [String] in
            var path = words(item.item)
            if path.starts(with: ["self", "."]) { path.removeFirst(2) }
            return path
        } ?? []
        let tasks = [
            ["state", ".", "enterRecovery", "(", "mark", ")"],
            ["stageCandidates", "(", "nil", ")"],
            ["reservations", ".", "clear", "(", ")"]
        ]
        let line = node.startLocation(converter: positions).line
        for task in tasks where statements.filter({ $0 == task }).count != 1 {
            let reason = "Core.enterRecovery requires exactly one unconditional \(task.joined())"
            inventory.errors.append("\(file):\(line): error: \(reason)")
        }
        if statements.count != tasks.count {
            inventory.errors.append("\(file):\(line): error: keep Core.enterRecovery limited to its three effects")
        }
    }

    // Each way into recovery has one caller: Core.enterRecovery, which
    // expires the list and the reservation with it, and Core.activate, which
    // restores a field's mark after releasing what it showed (#237, #353, #360).
    static let recoveryCallers = ["enterRecovery": "Core.enterRecovery", "restoreInterrupted": "Core.activate"]

    func checkRecoveryCall(_ node: FunctionCallExprSyntax) {
        var path = words(node.calledExpression)
        if path.starts(with: ["self", "."]) { path.removeFirst(2) }
        guard production else { return }
        let source = site(node, Context(node))
        // EditState never enters recovery by itself: candidates and the
        // reservation it does not hold must expire with it.
        if Context(node).owner == "EditState", path.count == 1,
           Self.recoveryCallers[path[0]] != nil || ["retire", "wrote"].contains(path[0]) {
            inventory.errors.append("\(source.location): error: only Core enters recovery (\(source.scope))")
            return
        }
        guard path.count == 3, path[0] == "state", path[1] == "." else { return }
        if ["retire", "wrote"].contains(path[2]) {
            checkMarkHandedOn(node, path[2], source)
            return
        }
        guard let caller = Self.recoveryCallers[path[2]], source.scope != caller else { return }
        inventory.errors.append("\(source.location): error: only \(caller) calls state.\(path[2]) (\(source.scope))")
    }

    // An operation's evidence is renewed only at its ends: as one starts or
    // finishes, as it retires (EditState.retire, Core.revokePreview), or as
    // its field cannot be prepared (#257, #360). That a renewal makes a new
    // evidence, never a saved one, is EvidenceSlot's (types). Each place
    // names the one receiver it calls on.
    static let evidenceRenewals: [String: Set<[String]>] = [
        "Core.start": [["state"]], "Core.finish": [["state"]], "Core.revokePreview": [["state"]],
        "EditState.retire": [[]], "EditState.prepared": [[]], "EditState.renewEvidence": [["slot"]]
    ]

    // Every reference to renewEvidence, whatever its receiver: a direct call
    // in the own body of one of those functions, itself a member of its type.
    // A function value, a closure, an accessor or a nested function could run
    // it later, within another operation. The receiver is matched by name: a
    // local of the same name is left to review (docs/titiq_verification.md).
    func checkEvidenceReference(_ node: DeclReferenceExprSyntax) {
        guard production, unquoted(node.baseName.text) == "renewEvidence" else { return }
        var callee = ExprSyntax(node)
        var receiver: [String] = []
        if let member = node.parent?.as(MemberAccessExprSyntax.self), member.declName.id == node.id {
            callee = ExprSyntax(member)
            receiver = member.base.map { words($0).map(unquoted) } ?? []
            if receiver.starts(with: ["self"]) { receiver.removeFirst(min(2, receiver.count)) }
        }
        let call = callee.parent?.as(FunctionCallExprSyntax.self)
        let source = site(node, Context(node))
        let receivers = Self.evidenceRenewals[source.scope] ?? []
        if call?.calledExpression.id != callee.id || !receivers.contains(receiver) || !inMemberBody(node) {
            let places = Self.evidenceRenewals.keys.sorted().joined(separator: ", ")
            let reason = "renew the evidence only by a direct call at an operation's ends (\(places))"
            inventory.errors.append("\(source.location): error: \(reason) (\(source.scope))")
        }
    }

    // In the own body of a function that is a member of its type: nothing
    // that runs later or elsewhere lies between.
    func inMemberBody(_ node: some SyntaxProtocol) -> Bool {
        var parent = node.parent
        while let current = parent {
            if let function = current.as(FunctionDeclSyntax.self) {
                return function.parent?.is(MemberBlockItemSyntax.self) == true
            }
            if current.is(ClosureExprSyntax.self) || current.is(AccessorBlockSyntax.self)
                || current.is(AccessorDeclSyntax.self) || current.is(InitializerDeclSyntax.self)
                || current.is(DeinitializerDeclSyntax.self) || current.is(SubscriptDeclSyntax.self) {
                return false
            }
            if let variable = current.as(VariableDeclSyntax.self),
               variable.modifiers.contains(where: { $0.name.text == "lazy" }) {
                return false
            }
            parent = current.parent
        }
        return false
    }

    // A mark that state.retire or state.wrote returns enters recovery at
    // once, as the only statement of `if let mark = ... { enterRecovery(mark) }`.
    // Dropping it leaves the old stage in place (#360).
    func checkMarkHandedOn(_ node: FunctionCallExprSyntax, _ name: String, _ source: Site) {
        let initializer = node.parent?.as(InitializerClauseSyntax.self)
        guard let binding = initializer?.parent?.as(OptionalBindingConditionSyntax.self),
              binding.pattern.trimmedDescription == "mark",
              let list = binding.parent?.parent?.as(ConditionElementListSyntax.self), list.count == 1,
              let branch = list.parent?.as(IfExprSyntax.self), branch.elseBody == nil,
              branch.body.statements.map({ words($0.item) }) == [["enterRecovery", "(", "mark", ")"]]
        else {
            let reason = "hand the mark of state.\(name) to enterRecovery"
            inventory.errors.append("\(source.location): error: \(reason) (\(source.scope))")
            return
        }
    }

    // Both .ready(...) and EditStage.ready(...) name the same case.
    func call(_ expression: ExprSyntax, named name: String) -> FunctionCallExprSyntax? {
        if let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1,
           let item = tuple.elements.first { return call(item.expression, named: name) }
        guard let invocation = expression.as(FunctionCallExprSyntax.self),
              invocation.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == name
        else { return nil }
        return invocation
    }

    func checkTransition(_ target: String, _ value: ExprSyntax, _ source: Site) {
        let message: String
        if target == "EditState.stage", let phase = call(value, named: "ready")?.arguments.first,
           call(phase.expression, named: "recovering") != nil,
           !["EditState.enterRecovery", "EditState.restoreInterrupted"].contains(source.scope) {
            message = "enter recovery through Core.enterRecovery"
        } else {
            return
        }
        inventory.errors.append("\(source.location): error: \(message) (\(source.scope))")
    }
}
