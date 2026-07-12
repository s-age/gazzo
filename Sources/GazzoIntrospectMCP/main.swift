import Foundation
import KernelIntrospectMCPCore

// GazzoIntrospectMCP: gazzo's own thin launcher over swift-kernelee's
// `KernelIntrospectMCPCore` library — the same "capability = library,
// process = consumer's thin main" shape as `GazzoIntrospect`, extended to
// the MCP server itself.
// SwiftPM cannot build/`swift run` a *dependency's* executable product, so
// pointing `.mcp.json` at swift-kernelee's own reference `KernelIntrospectMCP`
// binary meant gazzo's `swift build` never refreshed the server; this target
// exists so it always does. No `#if DEBUG` gate: unlike `GazzoIntrospect`,
// this process never links Circuit's `#if DEBUG`-gated
// `circuitWiringIntrospection()` registry, and `KernelIntrospectMCPCore`
// itself is never DEBUG-gated.
//
// Bakes gazzo's own defaults (index path, repo root, refresh command) and
// lets any of the three `KERNEL_INTROSPECT_*` environment variables an
// `.mcp.json` still sets override them —
// `Configuration.fromEnvironment(defaults:environment:)` never throws, since
// the defaults alone already form a complete, valid `Configuration`.

/// gazzo's repository root, derived from this file's compile-time path
/// (`Sources/GazzoIntrospectMCP/main.swift` → three levels up) — the same
/// idiom as `GazzoIntrospect`'s `gazzoRepositoryRoot`
/// (`Sources/GazzoIntrospect/IndexAssembly.swift`).
private let gazzoRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // GazzoIntrospectMCP/
    .deletingLastPathComponent()   // Sources/
    .deletingLastPathComponent()   // package root

private let defaultConfiguration = Configuration(
    indexPath: gazzoRepositoryRoot
        .appendingPathComponent(".claude", isDirectory: true)
        .appendingPathComponent("introspect", isDirectory: true)
        .appendingPathComponent("index.json")
        .path,
    repoRoot: gazzoRepositoryRoot.path,
    refreshCommand: "swift run gazzo-introspect"
)

let config = Configuration.fromEnvironment(defaults: defaultConfiguration)

try await runKernelIntrospectMCPServer(configuration: config)
