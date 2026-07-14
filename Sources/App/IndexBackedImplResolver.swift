#if DEBUG
import Foundation
import Kernel
import KernelIntrospect
import KernelDebugUI

/// Wiring-graph impl-location resolver backed by the **pre-generated**
/// architecture index (`.claude/introspect/index.json`) instead of an
/// in-process SwiftSyntax parse (`KernelDebugUISyntaxTools.makeImplLocationResolver`).
///
/// The index already carries every symbol's concrete-handler site
/// (`symbols[].implementation.site`, resolved by the SAME two-hop
/// `ImplLocationResolver` — just run out-of-process by `gazzo-introspect`), so
/// the node→handler jump keeps working while the debug app no longer statically
/// links swift-syntax. That link was the real cost: swift-syntax owns the
/// largest DWARF in the build, and pulling it into the debugged `gazzo` binary
/// is what ballooned `lldb-rpc-server`. Consuming the index instead also unifies
/// the graph with the introspect MCP's source of truth (`WiringGraph`'s "the
/// picture cannot drift from the code").
///
/// **Freshness:** the map is a snapshot as of the last `swift run gazzo-introspect`.
/// A handler moved since then shows a stale line — and a symbol absent from the
/// index resolves to `nil`, which the graph renders as its always-present
/// wire-site fallback (never a broken jump). Only the *jump target* can lag; the
/// pipeline shape, types, fork branches and divert links are read live from the
/// real `Pipe` values and stay exact.
func makeIndexBackedImplResolver() -> ImplLocationResolving {
    // Repo root from this file's compile-time path (the same
    // `debugOwnPackageBuildTree` idiom `gazzo-introspect` anchors its dump on):
    // Sources/App/<this file> → three levels up.
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // App/
        .deletingLastPathComponent()   // Sources/
        .deletingLastPathComponent()   // package root
    let indexURL = repoRoot.appendingPathComponent(".claude/introspect/index.json")

    // Decode once per graph-open and fold into id → absolute location. A missing
    // or unreadable index simply yields an empty map (every node falls back to
    // its wire-site) rather than a crash — the graph must open regardless.
    var byID: [String: SourceLocation] = [:]
    if let data = try? Data(contentsOf: indexURL),
       let document = try? JSONDecoder().decode(IndexDocument.self, from: data) {
        for symbol in document.symbols {
            guard let impl = symbol.implementation,
                  let location = sourceLocation(fromRepoRelative: impl.site, root: repoRoot)
            else { continue }
            byID[symbol.id] = location
        }
    }

    // Freeze before capture: the returned resolver is `@Sendable`, so it may
    // only close over an immutable value.
    let implByID = byID
    return { symbolID, _ in implByID[symbolID] }
}

/// A repo-relative `"path:line"` (the index's on-disk form) → an absolute
/// `SourceLocation` the graph's editor-jump can open directly.
private func sourceLocation(fromRepoRelative site: String, root: URL) -> SourceLocation? {
    guard let colon = site.lastIndex(of: ":"),
          let line = Int(site[site.index(after: colon)...])
    else { return nil }
    let relativePath = String(site[..<colon])
    return SourceLocation(file: root.appendingPathComponent(relativePath).path, line: line)
}
#endif
