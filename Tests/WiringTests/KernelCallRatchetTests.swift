import Foundation
import Testing
import SwiftSyntax
import SwiftParser

// MARK: - kernel.call elimination — zero-tolerance floor
//
// The owner decision: "return-value waiting" is fully removed from
// production. The post-elimination vocabulary is `dispatch` (Presentation/App
// entry, void), `kernel.run` (fire-and-forget launch inside a handler/
// executor) and `kernel.call` (**tests only**). `Sources/` having ANY
// `kernel.call(Callable...)` site — anywhere, any file — is unconditionally
// a CI failure. A genuinely new, reviewed exception is a decision to reopen
// this file's zero-tolerance rule, which is exactly the friction such an
// exception should have to clear.
//
// ## Detection: member name, not receiver name
//
// Every real `kernel.call` site passes a `Callable.*` symbol as its first
// (unlabeled) argument, so this file keys off that rather than the
// receiver's variable name: callee member name `call` whose first unlabeled
// argument's expression text starts with `Callable.`. This is robust to
// receiver renaming (e.g. `let settingsKernel = kernel;
// settingsKernel.call(Callable.Circuit.Settings.load, ())`) and — since
// SwiftSyntax never turns doc-comment prose or string-literal mentions of
// "kernel.call(...)" into a `FunctionCallExprSyntax` — automatically
// excludes doc-comment prose mentions of the phrase that a naive
// `grep -v '"'` would not.

// MARK: Source discovery

private let sourcesRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // Tests/WiringTests
    .deletingLastPathComponent()   // Tests
    .deletingLastPathComponent()   // repo root
    .appendingPathComponent("Sources")

private func allSwiftFiles(under root: URL) -> [URL] {
    guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
    return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
}

/// Repo-root-relative path (`Sources/App/GazzoApp.swift`) — stable across
/// machines/checkouts, unlike an absolute path; used only in violation
/// messages now that there is no allowlist to key by it.
private func repoRelativePath(_ url: URL, sourcesRoot: URL) -> String {
    let repoRoot = sourcesRoot.deletingLastPathComponent().path + "/"
    return url.path.hasPrefix(repoRoot) ? String(url.path.dropFirst(repoRoot.count)) : url.path
}

// MARK: Visitor

/// Counts real `kernel.call(Callable...)` invocations — see the file header
/// for why detection keys off the callee member name + first-argument shape
/// rather than the receiver's variable name.
private final class KernelCallSiteCounter: SyntaxVisitor {
    private(set) var count = 0

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
           member.declName.baseName.text == "call",
           let firstArg = node.arguments.first(where: { $0.label == nil }),
           firstArg.expression.trimmedDescription.hasPrefix("Callable.") {
            count += 1
        }
        return .visitChildren
    }
}

private func kernelCallCounts(under root: URL) -> [String: Int] {
    var counts: [String: Int] = [:]
    for url in allSwiftFiles(under: root) {
        guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
        let tree = Parser.parse(source: source)
        let counter = KernelCallSiteCounter(viewMode: .sourceAccurate)
        counter.walk(tree)
        if counter.count > 0 {
            counts[repoRelativePath(url, sourcesRoot: root)] = counter.count
        }
    }
    return counts
}

// MARK: - The zero-tolerance tests

@Test func theRatchetActuallySeesTheSources() {
    // Path-drift guard: with the allowlist gone, a zero `kernel.call` count
    // is indistinguishable from "the scan silently found nothing" unless
    // this asserts the scan itself actually ran over real content — a moved
    // or emptied `Sources/` must fail loudly, never turn the zero-tolerance
    // check below into a vacuous no-op that always passes. The count itself
    // (a few hundred `.swift` files, comfortably above any plausible
    // false-empty threshold) is not load-bearing precision, just a sanity
    // floor.
    let fileCount = allSwiftFiles(under: sourcesRoot).count
    #expect(fileCount > 50, "Sources/ not found (or nearly empty) at \(sourcesRoot.path) — only \(fileCount) .swift files")
}

@Test func kernelCallSitesInSourcesAreAlwaysZero() {
    let actual = kernelCallCounts(under: sourcesRoot)
    let found = actual.map { "\($0.key) (\($0.value))" }.sorted().joined(separator: ", ")
    let message = "kernel.call elimination is complete — Sources/ must carry ZERO "
        + "kernel.call(Callable...) sites. Production code drives via dispatch (Presentation/App) or "
        + "kernel.run fire-and-forget (handler/executor); kernel.call is test-only. Found: \(found)"
    #expect(actual.isEmpty, "\(message)")
}
