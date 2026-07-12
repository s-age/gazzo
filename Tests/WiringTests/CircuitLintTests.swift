import Foundation
import Testing
import SwiftSyntax
import SwiftParser

// MARK: - Circuit arch lint (SwiftSyntax over the real sources)
//
// arch-circuit's two structural budgets, CI-enforced the way WiringTests
// already enforces registry exhaustiveness:
//
// 1. **Anonymous verb stages call at most ONE symbol.** A `pipeline(note:)` /
//    `.pipe(note:)` closure exists to translate a decision onto a verb (plus
//    at most one `kernel.call` to fetch that decision / do one guarded I/O).
//    Two or more calls means a fold is hiding in a closure — it belongs in a
//    Compute plan symbol (carrier Return) or in dedicated stages.
// 2. **Executors are error boundaries.** The functions the `Circuit.swift`
//    catalog delegates to may hold a `kernel.run`, buffer writes and a catch
//    — a chain of `kernel.call`s there is the old executor-as-dumping-ground
//    pattern (pre-pipe ResumeAgent) creeping back.
//
// Both rules parse the REAL sources under `Sources/Circuit` — no annotations,
// no allowlists; a new saga is linted the moment its file exists. `.effect`
// stages are deliberately out of scope here (their budget is prose-reviewed:
// "fetch + place"), as are the shared saga helpers (`enrichedEndingStatus`,
// `releaseRun`) — the executor rule keys off the catalog delegation, which
// names exactly the operation entry points.

// MARK: Source discovery

private let circuitSourcesRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // Tests/WiringTests
    .deletingLastPathComponent()   // Tests
    .deletingLastPathComponent()   // repo root
    .appendingPathComponent("Sources/Circuit")

private func circuitSwiftFiles() -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: circuitSourcesRoot, includingPropertiesForKeys: nil
    ) else { return [] }
    return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
}

// MARK: Visitors

/// Counts `kernel.call(...)` invocations inside a subtree.
private final class KernelCallCounter: SyntaxVisitor {
    private(set) var count = 0

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
           member.declName.baseName.text == "call",
           member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "kernel" {
            count += 1
        }
        return .visitChildren
    }
}

/// Rule 1: anonymous verb stages — `pipeline(note:)` / `.pipe(note:)` calls
/// with a trailing closure containing 2+ `kernel.call`s.
private final class AnonymousVerbStageLinter: SyntaxVisitor {
    private let file: String
    private let converter: SourceLocationConverter
    private(set) var violations: [String] = []

    init(file: String, tree: SourceFileSyntax) {
        self.file = file
        self.converter = SourceLocationConverter(fileName: file, tree: tree)
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let callee: String? = node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
            ?? node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
        guard callee == "pipe" || callee == "pipeline",
              node.arguments.contains(where: { $0.label?.text == "note" }),
              let closure = node.trailingClosure
        else { return .visitChildren }
        let counter = KernelCallCounter(viewMode: .sourceAccurate)
        counter.walk(closure)
        if counter.count >= 2 {
            let line = node.startLocation(converter: converter).line
            violations.append(
                "\(file):\(line): anonymous verb stage makes \(counter.count) kernel.call s — "
                + "a fold is hiding in a closure; move the composition into a Compute plan symbol "
                + "(carrier Return) or split the stage"
            )
        }
        return .visitChildren
    }
}

/// The `Circuit.swift` catalog's delegation targets — the executor functions.
/// A catalog method's body is a one-line `try await verbNoun(kernel, …)`, so
/// "a free-function call whose first argument is `kernel`" identifies them.
private final class CatalogDelegateCollector: SyntaxVisitor {
    private(set) var executorNames: Set<String> = []

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let ref = node.calledExpression.as(DeclReferenceExprSyntax.self),
           node.arguments.first?.expression.as(DeclReferenceExprSyntax.self)?.baseName.text == "kernel" {
            executorNames.insert(ref.baseName.text)
        }
        return .visitChildren
    }
}

/// Rule 3 (introspect 1/3): a pipe factory that takes a count or an array
/// parameter builds its fork's branch array **per invocation** — the branch
/// count of any one construction (the introspection registry's probe builds
/// with `fileCount: 1` / `refs: []`) is an artifact, not structure. The
/// homogeneous-array `.fork(branches, …)` inside such a factory must therefore
/// declare its arity explicitly (`arity: .runtime`), or the architecture index
/// would bake the probe's count in as if it were fixed. Tuple forks (2+
/// unlabeled pipe arguments) are structurally fixed and exempt.
private final class SizedFactoryForkArityLinter: SyntaxVisitor {
    private let file: String
    private let converter: SourceLocationConverter
    private(set) var violations: [String] = []

    init(file: String, tree: SourceFileSyntax) {
        self.file = file
        self.converter = SourceLocationConverter(fileName: file, tree: tree)
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard
            node.signature.returnClause?.type.trimmedDescription.hasPrefix("Pipe<") == true,
            node.signature.parameterClause.parameters.contains(where: { parameter in
                let type = parameter.type.trimmedDescription
                return type == "Int" || type.hasPrefix("[") || type.hasPrefix("Array<")
            }),
            let body = node.body
        else { return .visitChildren }
        let finder = ArrayForkArityFinder(
            factory: node.name.text, file: file, converter: converter
        )
        finder.walk(body)
        violations += finder.violations
        return .visitChildren
    }
}

/// Finds array-overload `.fork` calls (exactly one unlabeled argument — the
/// branch array; the tuple overloads pass 2+) missing an `arity:` argument.
private final class ArrayForkArityFinder: SyntaxVisitor {
    private let factory: String
    private let file: String
    private let converter: SourceLocationConverter
    private(set) var violations: [String] = []

    init(factory: String, file: String, converter: SourceLocationConverter) {
        self.factory = factory
        self.file = file
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard
            node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "fork",
            node.arguments.filter({ $0.label == nil }).count == 1,
            !node.arguments.contains(where: { $0.label?.text == "arity" })
        else { return .visitChildren }
        let line = node.startLocation(converter: converter).line
        violations.append(
            "\(file):\(line): array fork in sized pipe factory \(factory) without an explicit "
            + "arity — the branch array is built per invocation, so declare `arity: .runtime` "
            + "(or `.fixed(n)` if the count really is structural) so introspection doesn't "
            + "mistake a probe construction's branch count for the production arity"
        )
        return .visitChildren
    }
}

/// Rule 2: executor bodies with 2+ `kernel.call`s.
private final class ExecutorBudgetLinter: SyntaxVisitor {
    private let file: String
    private let converter: SourceLocationConverter
    private let executorNames: Set<String>
    private(set) var violations: [String] = []

    init(file: String, tree: SourceFileSyntax, executorNames: Set<String>) {
        self.file = file
        self.converter = SourceLocationConverter(fileName: file, tree: tree)
        self.executorNames = executorNames
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard executorNames.contains(node.name.text), let body = node.body else { return .visitChildren }
        let counter = KernelCallCounter(viewMode: .sourceAccurate)
        counter.walk(body)
        if counter.count >= 2 {
            let line = node.startLocation(converter: converter).line
            violations.append(
                "\(file):\(line): executor \(node.name.text) makes \(counter.count) kernel.call s — "
                + "executors are error boundaries (one kernel.run, a catch, release); the chain is a "
                + "prepare fold that belongs in the pipe"
            )
        }
        return .visitChildren
    }
}

// MARK: - The lint tests

private func parsedCircuitSources() -> [(file: String, tree: SourceFileSyntax)] {
    circuitSwiftFiles().compactMap { url in
        guard let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return (url.path, Parser.parse(source: source))
    }
}

@Test func theLintActuallySeesTheCircuitSources() {
    // Path-drift guard: a moved Sources/Circuit must fail loudly, not turn
    // both rules into silent no-ops.
    #expect(parsedCircuitSources().count >= 5, "Sources/Circuit not found from \(circuitSourcesRoot.path)")
}

@Test func anonymousVerbStagesCallAtMostOneSymbol() {
    let violations = parsedCircuitSources().flatMap { file, tree in
        let linter = AnonymousVerbStageLinter(file: file, tree: tree)
        linter.walk(tree)
        return linter.violations
    }
    #expect(violations.isEmpty, "arch-circuit: anonymous verb-stage budget exceeded:\n\(violations.joined(separator: "\n"))")
}

@Test func sizedPipeFactoriesDeclareTheirForkArityExplicitly() {
    let violations = parsedCircuitSources().flatMap { file, tree in
        let linter = SizedFactoryForkArityLinter(file: file, tree: tree)
        linter.walk(tree)
        return linter.violations
    }
    #expect(
        violations.isEmpty,
        "introspect: fork arity must be explicit in count/array-parameter pipe factories:\n\(violations.joined(separator: "\n"))"
    )
}

@Test func executorsStayWithinTheErrorBoundaryBudget() {
    let sources = parsedCircuitSources()
    let collector = CatalogDelegateCollector(viewMode: .sourceAccurate)
    for (file, tree) in sources where file.hasSuffix("/Circuit.swift") {
        collector.walk(tree)
    }
    #expect(!collector.executorNames.isEmpty, "no catalog delegations found — did Circuit.swift move?")
    let violations = sources.flatMap { file, tree in
        let linter = ExecutorBudgetLinter(file: file, tree: tree, executorNames: collector.executorNames)
        linter.walk(tree)
        return linter.violations
    }
    #expect(violations.isEmpty, "arch-circuit: executor budget exceeded:\n\(violations.joined(separator: "\n"))")
}
