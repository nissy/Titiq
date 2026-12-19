// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// State ownership checks (#335). Hard boundaries apply to the entire tree.
// Review findings are compared as a multiset so moving a line creates no noise.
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

    var location: String { "\(file):\(line)" }
}

final class Inventory {
    var findings: [Finding: [Site]] = [:]
    var copies: [[String]: [Site]] = [:]
    var errors: [String] = []
    var executorRuns = 0

    func report(_ rule: String, _ subject: String, at site: Site) {
        let key = Finding(rule: rule, subject: "\(site.file) \(site.scope) \(subject)")
        findings[key, default: []].append(site)
    }

    func compare(with base: Inventory) {
        var warnings = [String]()
        for (key, sites) in findings {
            for site in sites.dropFirst(base.findings[key]?.count ?? 0) {
                warnings.append("\(site.location): warning: \(key.rule) \(key.subject)")
            }
        }
        for (tokens, sites) in copies where sites.count > 1 {
            let prior = base.copies[tokens] ?? []
            var known = prior.map { $0.file + ":" + $0.scope }
            let added = sites.filter { site in
                guard let index = known.firstIndex(of: site.file + ":" + site.scope) else { return true }
                known.remove(at: index)
                return false
            }
            // A rename alone does not increase the number of copies.
            guard sites.count > prior.count, let first = sites.first else { continue }
            for site in added.suffix(sites.count - max(1, prior.count)) {
                let other = sites.first { $0.location != site.location } ?? first
                warnings.append("\(site.location): warning: duplicate-body \(site.scope) also at \(other.location)")
            }
        }
        for message in warnings.sorted() + errors.sorted() { print(message) }
        print("State lint: \(errors.count) error(s), \(warnings.count) item(s) to review")
    }
}

func words(_ node: some SyntaxProtocol) -> [String] {
    node.tokens(viewMode: .sourceAccurate).map { $0.text }
}

struct Context {
    var owner = ""
    var function = ""
    var local = false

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
            if current.is(CodeBlockSyntax.self) || current.is(ClosureExprSyntax.self) { local = true }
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

    func site(_ node: some SyntaxProtocol, _ context: Context) -> Site {
        Site(file: file, line: node.startLocation(converter: positions).line,
             scope: [context.owner, context.function].filter { !$0.isEmpty }.joined(separator: "."))
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        guard production, node.bindingSpecifier.text == "var" else { return .visitChildren }
        let context = Context(node)
        guard !context.local else { return .visitChildren }
        for binding in node.bindings where stored(binding) {
            let shared = node.modifiers.contains { $0.name.text == "static" }
            let name = binding.pattern.trimmedDescription
            inventory.report(shared ? "shared-state" : "stored-state", name, at: site(binding, context))
        }
        return .visitChildren
    }

    func stored(_ binding: PatternBindingSyntax) -> Bool {
        guard let block = binding.accessorBlock else { return true }
        guard case .accessors(let accessors) = block.accessors else { return false }
        return accessors.allSatisfy { ["willSet", "didSet"].contains($0.accessorSpecifier.text) }
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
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
        recordWrite(node.expression, at: site(node, Context(node)))
        return .visitChildren
    }

    private func recordWrite(_ target: ExprSyntax, at source: Site, value: ExprSyntax? = nil,
                             single: Bool = true) {
        var path = words(target)
        if path.starts(with: ["self", "."]) { path.removeFirst(2) }
        guard Context(target).owner == "Core",
              path == ["state"] || path.starts(with: ["state", "."]) else { return }
        inventory.report("state-write", path.joined(), at: source)
        guard let value else { return }
        if path == ["state"] {
            guard single, let creation = value.as(FunctionCallExprSyntax.self),
                  words(creation.calledExpression) == ["EditState"] else {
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

    // Both .shown(...) and CandidateDisplay.shown(...) are direct writes.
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
        if target == "state.stage", let phase = call(value, named: "ready")?.arguments.first,
           call(phase.expression, named: "recovering") != nil,
           !["Core.enterRecovery", "Core.activate"].contains(source.scope) {
            message = "enter recovery through Core.enterRecovery"
        } else if target == "state.candidates", call(value, named: "shown") != nil,
                  source.scope != "Core.complete" {
            message = "only Core.complete may accept a candidate presentation"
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
let existing = paths.filter { files.fileExists(atPath: $0) }
guard !existing.isEmpty else {
    print("error: no Swift sources to check under src")
    exit(1)
}
for path in existing.sorted() { try scan(path, relativeTo: ".", into: current) }
if current.executorRuns == 0 {
    current.errors.append("error: missing Executor.run entry point")
}
current.compare(with: base)
if !current.errors.isEmpty { exit(1) }
