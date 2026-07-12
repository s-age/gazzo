import Foundation
import Testing
import Infrastructure

// MARK: - Fixture: a fake build tree
//
// `resolveGazzoMCPServerBinary` takes the environment, the executable URL and
// the package's own `.build` tree as parameters precisely so this file can
// exercise the documented resolution order — env override → sibling → the
// executable's own `.build` tree → the package's own `.build` (the Xcode/
// DerivedData fallback) — against a per-test temp directory. Every call pins
// `ownPackageBuildTree` (usually to nil): under `swift test` the DEBUG
// default points at the REAL repo `.build`, which usually contains a real
// GazzoMCP and would shadow the fixture-driven expectations.

private struct FakeTree {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gazzo-mcp-resolution-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// Create an executable (mode 0755) file at `relativePath`, directories included.
    @discardableResult
    func executable(_ relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Create a plain (non-executable) file at `relativePath`.
    @discardableResult
    func plainFile(_ relativePath: String) throws -> URL {
        let url = try executable(relativePath)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        return url
    }

    func url(_ relativePath: String) -> URL {
        root.appendingPathComponent(relativePath)
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// Temp paths on macOS ride symlinks (`/var` → `/private/var`); the resolver
/// resolves them, so expectations compare resolved paths.
private func resolved(_ url: URL) -> String {
    url.resolvingSymlinksInPath().path
}

// MARK: - Order 1: GAZZO_MCP_PATH

@Test func theEnvOverrideWinsOverEverything() throws {
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let override = try tree.executable("elsewhere/GazzoMCP")
    let executable = try tree.executable(".build/arm64-apple-macosx/debug/gazzo")
    try tree.executable(".build/arm64-apple-macosx/debug/GazzoMCP") // sibling exists too

    let hit = resolveGazzoMCPServerBinary(
        environment: ["GAZZO_MCP_PATH": override.path],
        executableURL: executable,
        ownPackageBuildTree: nil
    )
    #expect(hit.map(resolved) == resolved(override))
}

@Test func aDanglingEnvOverrideFallsThroughToTheSibling() throws {
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable(".build/arm64-apple-macosx/debug/gazzo")
    let sibling = try tree.executable(".build/arm64-apple-macosx/debug/GazzoMCP")

    let hit = resolveGazzoMCPServerBinary(
        environment: ["GAZZO_MCP_PATH": tree.url("does/not/exist").path],
        executableURL: executable,
        ownPackageBuildTree: nil
    )
    #expect(hit.map(resolved) == resolved(sibling))
}

// MARK: - Order 2: sibling of the executable

@Test func theSiblingOfTheExecutableResolves() throws {
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable("Contents/MacOS/gazzo") // bundled-.app shape
    let sibling = try tree.executable("Contents/MacOS/GazzoMCP")

    let hit = resolveGazzoMCPServerBinary(environment: [:], executableURL: executable, ownPackageBuildTree: nil)
    #expect(hit.map(resolved) == resolved(sibling))
}

@Test func aNonExecutableSiblingDoesNotResolve() throws {
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable("bin/gazzo")
    try tree.plainFile("bin/GazzoMCP") // present but chmod 644

    #expect(resolveGazzoMCPServerBinary(environment: [:], executableURL: executable, ownPackageBuildTree: nil) == nil)
}

// MARK: - Order 3: the executable's own .build tree

@Test func aBuildTreeCousinResolvesWhenTheSiblingIsMissing() throws {
    // The executable was moved within the build tree (no sibling next to it);
    // the server sits under another triple's config directory of the same
    // `.build` — the ancestor scan must find it.
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable(".build/apps/debug/gazzo")
    let cousin = try tree.executable(".build/arm64-apple-macosx/debug/GazzoMCP")

    let hit = resolveGazzoMCPServerBinary(environment: [:], executableURL: executable, ownPackageBuildTree: nil)
    #expect(hit.map(resolved) == resolved(cousin))
}

@Test func theBuildTreeScanPrefersTheExecutablesOwnConfiguration() throws {
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable(".build/apps/release/gazzo")
    try tree.executable(".build/arm64-apple-macosx/debug/GazzoMCP") // wrong config
    let sameConfig = try tree.executable(".build/arm64-apple-macosx/release/GazzoMCP")

    let hit = resolveGazzoMCPServerBinary(environment: [:], executableURL: executable, ownPackageBuildTree: nil)
    #expect(hit.map(resolved) == resolved(sameConfig))
}

// MARK: - Order 4: the package's own .build (Xcode/DerivedData runs)

@Test func thePackagesOwnBuildTreeResolvesForAnXcodeRun() throws {
    // The DerivedData shape (live incident 2026-07-02): Xcode builds only the
    // app product, so there is no sibling and no `.build` anywhere above the
    // executable — but the source checkout's own `.build` (a prior
    // `swift build`) still has the server.
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable("DerivedData/gazzo-abc/Build/Products/Debug/gazzo")
    let own = try tree.executable("repo/.build/arm64-apple-macosx/debug/GazzoMCP")

    let hit = resolveGazzoMCPServerBinary(
        environment: [:], executableURL: executable,
        ownPackageBuildTree: tree.url("repo/.build")
    )
    #expect(hit.map(resolved) == resolved(own))
}

@Test func aSiblingStillWinsOverThePackagesOwnBuildTree() throws {
    // Order matters: a real sibling (the bundled-.app / swift-build layout)
    // must beat the dev fallback, which may be stale.
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable("Contents/MacOS/gazzo")
    let sibling = try tree.executable("Contents/MacOS/GazzoMCP")
    try tree.executable("repo/.build/debug/GazzoMCP")

    let hit = resolveGazzoMCPServerBinary(
        environment: [:], executableURL: executable,
        ownPackageBuildTree: tree.url("repo/.build")
    )
    #expect(hit.map(resolved) == resolved(sibling))
}

// MARK: - Nothing anywhere

@Test func nothingResolvableReturnsNilSoTheAppCanWarnLoudly() throws {
    // The `swift run gazzo` pitfall: only the `gazzo` product was built, so
    // no GazzoMCP exists anywhere in the tree. The resolver must return nil —
    // and App turns that nil into the visible composer warning (never a
    // silent flag-less spawn).
    let tree = try FakeTree()
    defer { tree.tearDown() }
    let executable = try tree.executable(".build/arm64-apple-macosx/debug/gazzo")

    #expect(resolveGazzoMCPServerBinary(environment: [:], executableURL: executable, ownPackageBuildTree: nil) == nil)
}
