// Copyright 2026 Titiq contributors.
// SPDX-License-Identifier: BSD-3-Clause

// Check entry points, not the shape of the state machine. Parse all #if
// branches, including tracing, without matching comments or string literals.
import Foundation
import SwiftParser
import SwiftSyntax

struct Scope {
    var owner: String?
    var function: FunctionDeclSyntax?

    init(_ token: TokenSyntax) {
        var node = token.parent
        while let current = node {
            if let type = current.asProtocol(NamedDeclSyntax.self), current.isProtocol(DeclGroupSyntax.self) {
                owner = type.name.text
                break
            }
            if let ext = current.as(ExtensionDeclSyntax.self) {
                owner = ext.extendedType.trimmedDescription
                break
            }
            if function == nil { function = current.as(FunctionDeclSyntax.self) }
            node = current.parent
        }
    }

    var consumesPermit: Bool {
        function?.signature.parameterClause.parameters.contains {
            $0.type.tokens(viewMode: .sourceAccurate).map(\.text) == ["consuming", "Permit"]
        } == true
    }
}

let writes = ["TitiqInsertText", "TitiqSetMarkedText"]
let reads = ["TitiqReadText", "TitiqReadMark", "TitiqReadSelection", "TitiqDocumentLength"]
let direct = ["insertText", "setMarkedText", "unmarkText", "attributedSubstring",
              "attributedSubstringFromRange", "stringFromRange"]
var seen = Set<String>()
var failed = false

// Core.send and Effect.send also exist. Only the IPC call takes event:.
func callsMozc(_ reference: DeclReferenceExprSyntax) -> Bool {
    let callee = reference.parent?.is(MemberAccessExprSyntax.self) == true
        ? reference.parent : Syntax(reference)
    guard let call = callee?.parent?.as(FunctionCallExprSyntax.self) else { return false }
    return call.arguments.last?.label?.text == "event"
}

func violation(_ name: String, at token: TokenSyntax) -> String? {
    if direct.contains(name) { return "use HostAdapter and HostCalls for document access" }
    if reads.contains(name) && Scope(token).owner != "HostAdapter" {
        return "read the document only in HostAdapter"
    }
    if writes.contains(name) {
        let scope = Scope(token)
        guard scope.owner == "HostAdapter", scope.function?.name.text == "write", scope.consumesPermit else {
            return "write only in HostAdapter.write with a consuming Permit"
        }
        if !seen.insert(name).inserted { return "duplicate document write site" }
    }
    if name == "TitiqMozcBridge", Scope(token).owner != "MozcLink" {
        return "access the conversion client only through MozcLink"
    }
    if let reason = converterViolation(name, at: token) { return reason }
    if name == "Permit" || name == "issuePermit" { return permitViolation(name, at: token) }
    return nil
}

// One call to Mozc, in the product's host, and one caller of the host's
// converter call: the executor's call (#316).
func converterViolation(_ name: String, at token: TokenSyntax) -> String? {
    guard let reference = token.parent?.as(DeclReferenceExprSyntax.self) else { return nil }
    let scope = Scope(token)
    if name == "send", callsMozc(reference) {
        guard scope.owner == "InputDriver", scope.function?.name.text == "convert",
              seen.insert(name).inserted else { return "send to Mozc only from InputDriver.convert" }
    }
    if name == "convert" {
        guard scope.owner == "Executor", scope.function?.name.text == "call",
              seen.insert(name).inserted else { return "convert only from Executor.call" }
    }
    return nil
}

func permitViolation(_ name: String, at token: TokenSyntax) -> String? {
    if let declaration = token.parent?.as(StructDeclSyntax.self) {
        guard declaration.inheritanceClause?.inheritedTypes.contains(where: {
            $0.type.tokens(viewMode: .sourceAccurate).map(\.text) == ["~", "Copyable"]
        }) == true else { return "keep Permit noncopyable" }
    }
    guard token.parent?.is(DeclReferenceExprSyntax.self) == true else { return nil }
    let scope = Scope(token)
    if name == "Permit" {
        guard scope.owner == "Core", scope.function?.name.text == "issuePermit",
              seen.insert(name).inserted else { return "issue a permit only in Core.issuePermit" }
    } else if scope.owner != "Executor" || !seen.insert(name).inserted {
        return "request a permit only at execution"
    }
    return nil
}

for file in CommandLine.arguments.dropFirst() {
    let tree = Parser.parse(source: try String(contentsOfFile: file, encoding: .utf8))
    if tree.hasError {
        print("\(file): error: could not parse Swift source")
        failed = true
        continue
    }
    let locations = SourceLocationConverter(fileName: file, tree: tree)
    for token in tree.tokens(viewMode: .sourceAccurate) {
        guard case .identifier = token.tokenKind else { continue }
        let name = token.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        if let reason = violation(name, at: token) {
            let line = token.startLocation(converter: locations).line
            print("\(file):\(line): error: \(name): \(reason)")
            failed = true
        }
    }
}

for name in writes + ["Permit", "issuePermit", "send", "convert"] where !seen.contains(name) {
    print("error: missing checked entry point for \(name)")
    failed = true
}
if failed { exit(1) }
