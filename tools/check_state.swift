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

    func compare(with base: Inventory, reviews: [String]) {
        var warnings = [String]()
        var ledger = ReviewLedger()
        func warn(_ site: Site, _ rule: String, _ subject: String, _ text: String) {
            let id = ledger.id(rule, subject, site.basis)
            warnings.append("\(site.location): warning: \(text) [review \(id)]")
        }
        for (key, sites) in findings.sorted(by: { ($0.key.rule, $0.key.subject) < ($1.key.rule, $1.key.subject) }) {
            for site in sites.dropFirst(base.findings[key]?.count ?? 0) {
                warn(site, key.rule, key.subject, "\(key.rule) \(key.subject)")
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
                warn(site, "duplicate-body", "\(site.file) \(site.scope)",
                     "duplicate-body \(site.scope) also at \(other.location)")
            }
        }
        let (problems, reviewed) = ledger.check(reviews)
        unreviewed = problems
        for message in warnings.sorted() + unreviewed + errors.sorted() { print(message) }
        print("State lint: \(errors.count) error(s), \(warnings.count) item(s) to review, \(reviewed) reviewed")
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
    var promotion: SyntaxIdentifier?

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
            ["state", ".", "stage", "=", ".", "ready", "(", ".", "recovering", "(", "mark", ")", ")"],
            ["stageCandidates", "(", "nil", ")"],
            ["reservation", "=", "nil"]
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
        checkProof(node)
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
        // The write rests on the call that receives the field.
        var call = node.parent
        while let current = call, !current.is(FunctionCallExprSyntax.self) { call = current.parent }
        recordWrite(node.expression, at: site(node, Context(node), basis: call))
        return .visitChildren
    }

    private func reservationSetter(_ target: ExprSyntax) -> Bool {
        var parent = target.parent
        while let node = parent {
            if let setter = node.as(AccessorDeclSyntax.self) {
                let binding = setter.parent?.parent?.parent?.as(PatternBindingSyntax.self)
                return setter.accessorSpecifier.text == "set" && binding?.pattern.trimmedDescription == "reservation"
            }
            if node.is(FunctionDeclSyntax.self) || node.is(ClosureExprSyntax.self) { break }
            parent = node.parent
        }
        return false
    }

    private func recordWrite(_ target: ExprSyntax, at source: Site, value: ExprSyntax? = nil,
                             single: Bool = true) {
        var path = words(target)
        if path.starts(with: ["self", "."]) { path.removeFirst(2) }
        guard Context(target).owner == "Core",
              path.first == "reservation" || path == ["state"] || path.starts(with: ["state", "."]) else { return }
        inventory.report("state-write", path.joined(), at: source)
        guard let value else { return }
        let property = path.starts(with: ["state", "."]) ? Array(path.dropFirst(2)) : path
        if property.first == "reservation", property.count > 1 {
            inventory.errors.append("\(source.location): error: replace a reservation as a whole in Core.reserve")
            return
        }
        if path == ["state", ".", "reservation"] {
            if !reservationSetter(target) || words(value) != ["newValue"] || !single {
                inventory.errors.append("\(source.location): error: use Core.reservation to update the timer")
            }
        }
        if path == ["reservation"], source.scope != "Core.reserve",
           !single || words(value) != ["nil"] {
            inventory.errors.append("\(source.location): error: create a timer only in Core.reserve")
        }
        if path == ["state"] {
            guard single, let creation = value.as(FunctionCallExprSyntax.self),
                  [["EditState"], ["EditState", ".", "init"]].contains(words(creation.calledExpression)) else {
                inventory.errors.append("\(source.location): error: never restore a saved Core.state")
                return
            }
        } else {
            if path == ["state", ".", "candidates"], !single {
                inventory.errors.append("\(source.location): error: assign a single candidate state")
            }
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
        } else if target == "state.candidates" {
            if call(value, named: "requested") != nil {
                if ["Core.requestCandidates", "Core.leaveOwner"].contains(source.scope) { return }
            } else if call(value, named: "staged") != nil {
                if source.scope == "Core.stageCandidates" { return }
            } else if call(value, named: "shown") != nil && value.id == promotion {
                return
            } else if words(value) == ["nil"], ["Core.withdrawCandidates", "Core.activate"].contains(source.scope) {
                return
            }
            message = "change candidate state only through its transition"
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
if current.recoveries != 1 {
    current.errors.append("error: expected one Core.enterRecovery entry point")
}
for proof in Proof.allCases where current.proofs[proof] != 1 {
    current.errors.append("error: missing or duplicate boundary: \(proof.rawValue)")
}
let reviews = try String(contentsOfFile: directory + "/reviews", encoding: .utf8)
    .split(separator: "\n").map(String.init)
current.compare(with: base, reviews: reviews)
if !current.errors.isEmpty || !current.unreviewed.isEmpty { exit(1) }
