// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// State ownership checks (#335). Hard boundaries apply to the entire tree.
// Review findings are compared as a multiset so moving a line creates no noise.
// Findings the base lacks need review records (check_state_reviews.swift).
import Foundation
import SwiftParser
import SwiftSyntax

struct Finding: Hashable {
    let rule: String
    let subject: String
}

struct Site {
    let file: String
    let line: Int
    let scope: String
    // The syntax the finding rests on, as tokens: a declaration, a write, a
    // captured assignment or a function.
    let basis: String

    var location: String { "\(file):\(line)" }
}

final class Inventory {
    var findings: [Finding: [Site]] = [:]
    var copies: [[String]: [Site]] = [:]
    var errors: [String] = []
    // Findings without a review record, and records without a finding.
    var unreviewed: [String] = []
    var executorRuns = 0
    var recoveries = 0
    var proofs: [Proof: Int] = [:]

    func report(_ rule: String, _ subject: String, at site: Site) {
        let key = Finding(rule: rule, subject: "\(site.file) \(site.scope) \(subject)")
        findings[key, default: []].append(site)
    }
}

func words(_ node: some SyntaxProtocol) -> [String] {
    node.tokens(viewMode: .sourceAccurate).map { $0.text }
}

struct Context {
    var owner = ""
    var function = ""

    init(_ node: some SyntaxProtocol) {
        var parent = node.parent
        while let current = parent {
            if let type = current.asProtocol(NamedDeclSyntax.self), current.isProtocol(DeclGroupSyntax.self) {
                owner = type.name.text
                break
            }
            if let ext = current.as(ExtensionDeclSyntax.self) {
                owner = ext.extendedType.trimmedDescription
                break
            }
            if let decl = current.as(FunctionDeclSyntax.self), function.isEmpty { function = decl.name.text }
            parent = current.parent
        }
    }
}

// Recognize an assignment such as run.script = Script(callback: { run.work() }).
// This is a possible strong edge, not a proof of a leak.
func capturesOwner(_ owner: String, in expression: ExprSyntax) -> Bool {
    for token in expression.tokens(viewMode: .sourceAccurate) where token.text == owner {
        guard let ref = token.parent?.as(DeclReferenceExprSyntax.self),
              ref.parent?.as(MemberAccessExprSyntax.self)?.declName != ref else { continue }
        var parent = ref.parent
        while let node = parent {
            if let closure = node.as(ClosureExprSyntax.self) {
                if let capture = closure.signature?.capture,
                   capture.items.contains(where: { weakCapture(words($0), owner) }) { break }
                return true
            }
            if node.id == expression.id { break }
            parent = node.parent
        }
    }
    return false
}

func weakCapture(_ tokens: [String], _ owner: String) -> Bool {
    tokens == ["weak", owner] || tokens == ["unowned", owner]
}

final class StateVisitor: SyntaxVisitor {
    let file: String
    let inventory: Inventory
    let positions: SourceLocationConverter
    let production: Bool

    init(_ file: String, _ tree: SourceFileSyntax, _ inventory: Inventory) {
        self.file = file
        self.inventory = inventory
        positions = SourceLocationConverter(fileName: file, tree: tree)
        production = !file.contains("/tests/") && !file.contains("/testing/") && !file.hasSuffix("Test.swift")
        super.init(viewMode: .sourceAccurate)
    }

    // basis is the syntax a finding rests on, the node itself unless given.
    func site(_ node: some SyntaxProtocol, _ context: Context, basis: Syntax? = nil) -> Site {
        Site(file: file, line: node.startLocation(converter: positions).line,
             scope: [context.owner, context.function].filter { !$0.isEmpty }.joined(separator: "."),
             basis: words(basis ?? Syntax(node)).joined(separator: " "))
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        // A new EditState starts the revision again and a shared one carries
        // another Core's: Core.init makes the one it holds (#328, #360).
        if production, Context(node).owner == "Core", holdsState(node),
           node.bindings.contains(where: { binding in
               binding.pattern.tokens(viewMode: .sourceAccurate).contains { unquoted($0.text) == "state" }
           }), !declaresCoreState(node) {
            let line = node.startLocation(converter: positions).line
            inventory.errors.append("\(file):\(line): error: hold Core.state as `private let state: EditState`")
        }
        guard production, node.bindingSpecifier.text == "var" else { return .visitChildren }
        guard holdsState(node) else { return .visitChildren }
        let context = Context(node)
        for binding in node.bindings where stored(binding) {
            let shared = node.modifiers.contains { $0.name.text == "static" }
            let name = binding.pattern.trimmedDescription
            inventory.report(shared ? "shared-state" : "stored-state", name,
                             at: site(binding, context, basis: Syntax(node)))
        }
        return .visitChildren
    }

    // `state` and state name the same variable.
    func unquoted(_ name: String) -> String { name.trimmingCharacters(in: CharacterSet(charactersIn: "`")) }

    func declaresCoreState(_ node: VariableDeclSyntax) -> Bool {
        guard node.bindingSpecifier.text == "let", node.modifiers.map(\.name.text) == ["private"],
              node.bindings.count == 1, let binding = node.bindings.first else { return false }
        return binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == "state"
            && binding.typeAnnotation?.type.trimmedDescription == "EditState" && binding.initializer == nil
    }

    // A var is state by where it is declared: a member of a type, or at the
    // top of the file, each also inside #if. One in a body (function, init,
    // getter, setter, closure) lives only while that body runs (#363).
    func holdsState(_ node: VariableDeclSyntax) -> Bool {
        var parent = node.parent
        while let current = parent {
            if current.is(MemberBlockItemSyntax.self) || current.is(SourceFileSyntax.self) { return true }
            guard current.is(CodeBlockItemSyntax.self) || current.is(CodeBlockItemListSyntax.self)
                    || current.is(IfConfigClauseSyntax.self) || current.is(IfConfigClauseListSyntax.self)
                    || current.is(IfConfigDeclSyntax.self) else { return false }
            parent = current.parent
        }
        return false
    }

    func stored(_ binding: PatternBindingSyntax) -> Bool {
        guard let block = binding.accessorBlock else { return true }
        guard case .accessors(let accessors) = block.accessors else { return false }
        return accessors.allSatisfy { ["willSet", "didSet"].contains($0.accessorSpecifier.text) }
    }

    // Core returns effects. Only the executor and its host may perform them.
    // Check named references inside Core, since Undo.swift also extends HostAdapter.
    private let external: Set<String> = [
        "InputDriver", "Executor", "ExecutorHost", "MozcLink", "HostAdapter",
        "TitiqToolActions", "TitiqRendererBridge", "IsSecureEventInputEnabled",
        "NSWorkspace", "NSApplication", "NSEvent", "Timer", "DispatchQueue", "Task"
    ]

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        guard production, case .identifier = token.tokenKind, external.contains(token.text),
              let parent = token.parent, parent.is(DeclReferenceExprSyntax.self)
                || parent.is(IdentifierTypeSyntax.self),
              Context(token).owner == "Core" else { return .visitChildren }
        let line = token.startLocation(converter: positions).line
        inventory.errors.append("\(file):\(line): error: Core must request an effect instead of using \(token.text)")
        return .visitChildren
    }

    // #237. These three effects must be unconditional. A nested call under an
    // if, a deferred callback or a string containing the same words cannot count.
    private func checkRecovery(_ node: FunctionDeclSyntax) {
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

    override func visit(_ node: SwitchCaseSyntax) -> SyntaxVisitorContinueKind {
        checkProof(node)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        checkRecoveryCall(node)
        return checkProof(node)
    }

    // Each way into recovery has one caller: Core.enterRecovery, which
    // expires the list and the reservation with it, and Core.activate, which
    // restores a field's mark after releasing what it showed (#237, #353, #360).
    private let recoveryCallers = ["enterRecovery": "Core.enterRecovery", "restoreInterrupted": "Core.activate"]

    private func checkRecoveryCall(_ node: FunctionCallExprSyntax) {
        var path = words(node.calledExpression)
        if path.starts(with: ["self", "."]) { path.removeFirst(2) }
        guard production, path.count == 3, path[0] == "state", path[1] == ".",
              let caller = recoveryCallers[path[2]] else { return }
        let source = site(node, Context(node))
        guard source.scope != caller else { return }
        inventory.errors.append("\(source.location): error: only \(caller) calls state.\(path[2]) (\(source.scope))")
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        checkFunctionProofs(node)
        if production, node.name.text == "enterRecovery", Context(node).owner == "Core" {
            checkRecovery(node)
        }
        if node.name.text == "run", Context(node).owner == "Executor", production {
            inventory.executorRuns += 1
            if inventory.executorRuns > 1 {
                let location = node.startLocation(converter: positions).line
                inventory.errors.append("\(file):\(location): error: keep a single Executor.run entry point")
            }
        }
        if let body = node.body, body.statements.count >= 3 {
            let tokens = words(body)
            if tokens.count >= 50 {
                var context = Context(node)
                context.function = node.name.text
                inventory.copies[tokens, default: []].append(site(node, context))
            }
        }
        return .visitChildren
    }

    // An inout argument gives the callee permission to change the field.
    override func visit(_ node: InOutExprSyntax) -> SyntaxVisitorContinueKind {
        // The write rests on what receives the field: the nearest call,
        // macro or subscript, else the statement.
        var basis = node.parent
        while let current = basis, !current.is(FunctionCallExprSyntax.self),
              !current.is(MacroExpansionExprSyntax.self), !current.is(SubscriptCallExprSyntax.self),
              !current.is(CodeBlockItemSyntax.self), !current.is(MemberBlockItemSyntax.self) {
            basis = current.parent
        }
        recordWrite(node.expression, at: site(node, Context(node), basis: basis))
        return .visitChildren
    }

    private func recordWrite(_ target: ExprSyntax, at source: Site, value: ExprSyntax? = nil,
                             single: Bool = true) {
        var path = words(target)
        if path.starts(with: ["self", "."]) { path.removeFirst(2) }
        // The stage changes only inside EditState (private(set), #360).
        if Context(target).owner == "EditState", path == ["stage"], let value {
            checkTransition("EditState.stage", value, source)
            return
        }
        // The reservation is closed by its type (CallbackReservation, #360).
        guard Context(target).owner == "Core", path == ["state"] || path.starts(with: ["state", "."]) else { return }
        inventory.report("state-write", path.joined(), at: source)
        guard let value else { return }
        if path == ["state"] {
            guard single, let creation = value.as(FunctionCallExprSyntax.self),
                  [["EditState"], ["EditState", ".", "init"]].contains(words(creation.calledExpression)) else {
                inventory.errors.append("\(source.location): error: never restore a saved Core.state")
                return
            }
        } else {
            checkTransition(path.joined(), value, source)
        }
    }

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        guard elements.count >= 3, elements[1].is(AssignmentExprSyntax.self) else { return .visitChildren }
        let source = site(node, Context(node))
        recordWrite(elements[0], at: source, value: elements[2], single: elements.count == 3)
        if let member = elements[0].as(MemberAccessExprSyntax.self),
           let owner = member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text,
           capturesOwner(owner, in: elements[2]) {
            inventory.report("possible-cycle", member.trimmedDescription, at: source)
        }
        return .visitChildren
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

func scan(_ path: String, relativeTo root: String, into inventory: Inventory) throws {
    let source = try String(contentsOfFile: root + "/" + path, encoding: .utf8)
    let tree = Parser.parse(source: source)
    if tree.hasError {
        inventory.errors.append("\(path): error: cannot parse Swift source")
        return
    }
    StateVisitor(path, tree, inventory).walk(tree)
}

let base = Inventory()
let current = Inventory()
let directory = CommandLine.arguments[1]
let files = FileManager.default
let paths = try String(contentsOfFile: directory + "/files", encoding: .utf8).split(separator: "\0").map(String.init)
let original = try String(contentsOfFile: directory + "/tree", encoding: .utf8).split(separator: "\0")
for path in original where path.hasSuffix(".swift") {
    try scan(String(path), relativeTo: directory, into: base)
}
let head = Inventory()
let committed = try String(contentsOfFile: directory + "/head_tree", encoding: .utf8).split(separator: "\0")
for path in committed where path.hasSuffix(".swift") {
    try scan(String(path), relativeTo: directory + "/head", into: head)
}
let existing = paths.filter { files.fileExists(atPath: $0) }
guard !existing.isEmpty else {
    print("error: no Swift sources to check under src")
    exit(1)
}
for path in existing.sorted() { try scan(path, relativeTo: ".", into: current) }
if current.executorRuns == 0 {
    current.errors.append("error: missing Executor.run entry point")
}
if current.recoveries != 1 {
    current.errors.append("error: expected one Core.enterRecovery entry point")
}
for proof in Proof.allCases where current.proofs[proof] != 1 {
    current.errors.append("error: missing or duplicate boundary: \(proof.rawValue)")
}
let reviews = try String(contentsOfFile: directory + "/reviews", encoding: .utf8)
    .split(separator: "\n").map(String.init)
current.compare(with: base, head: head, reviews: reviews)
if !current.errors.isEmpty || !current.unreviewed.isEmpty { exit(1) }
