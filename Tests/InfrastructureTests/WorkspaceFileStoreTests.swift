import Foundation
import Testing
import Contract
@testable import Infrastructure

// MARK: - WorkspaceFileStore: `git ls-files` quoting + per-cwd cache
//
// Regression coverage for two code-review findings against the `@`-mention
// picker's file listing: (A) `git ls-files` C-quoting non-ASCII paths
// (Japanese filenames landing in the picker as octal-escaped garbage) and
// (D) a single-slot cache defeating gazzo's multi-tab/multi-cwd usage. Both
// spawn the real `git` binary against throwaway temp-directory repos — this
// exercises the store's actual `Process` plumbing (deterministic, offline,
// never touches the real `~/.claude`/`~/.gazzo`), matching the store's own
// implementation rather than mocking it away.

@discardableResult
private func runGit(_ arguments: [String], in directory: URL) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = directory
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = Pipe()
    try process.run()
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

private func makeTempGitRepo(suffix: String = "") throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-workspace-\(UUID().uuidString)\(suffix)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try runGit(["init", "-q"], in: root)
    try runGit(["config", "user.email", "test@example.com"], in: root)
    try runGit(["config", "user.name", "Test"], in: root)
    return root
}

private func addTrackedFile(_ relativePath: String, in root: URL, contents: String = "x") throws {
    let url = root.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
    try runGit(["add", relativePath], in: root)
}

// MARK: - Bug A: non-ASCII filenames must not come back C-quoted

@Test func aJapaneseFilenameListsAsItsRealCharactersNotAnOctalEscapedString() async throws {
    let root = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: root) }
    try addTrackedFile("日本語ファイル.txt", in: root)

    let store = WorkspaceFileStore()
    let files = try await store.listFiles(root)
    let relativePaths = files.map(\.relativePath)

    #expect(relativePaths.contains("日本語ファイル.txt"))
    // The old bug's symptom: `core.quotePath`'s default wraps any byte
    // outside the printable-ASCII set in a double-quoted, octal-escaped C
    // string — that garbage string must never appear in the listing.
    #expect(!relativePaths.contains { $0.hasPrefix("\"") })
}

@Test func anUntrackedNonASCIIFilenameAlsoListsUnquoted() async throws {
    // `git ls-files --others --exclude-standard` (the untracked half of the
    // union) goes through the same quoting default as the tracked listing —
    // both call sites need `-z`, not just one.
    let root = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("y".utf8).write(to: root.appendingPathComponent("未追跡.md"))

    let store = WorkspaceFileStore()
    let files = try await store.listFiles(root)
    #expect(files.map(\.relativePath).contains("未追跡.md"))
}

// MARK: - Bug D: the cache is keyed per cwd, not a single evicting slot

@Test func aSecondCwdsListingDoesNotEvictTheFirstCwdsCacheEntry() async throws {
    // Single-slot cache repro: list cwd A, then cwd B (which used to replace
    // A's cached entry outright), then mutate A's tree on disk and list A
    // again. A per-cwd cache must still answer from the stale cached entry
    // (proving no re-listing happened); a single-slot cache would instead
    // re-run `git ls-files` and see the newly added file.
    let rootA = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: rootA) }
    try addTrackedFile("a1.txt", in: rootA)

    let rootB = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: rootB) }
    try addTrackedFile("b1.txt", in: rootB)

    let store = WorkspaceFileStore()
    let firstA = try await store.listFiles(rootA)
    #expect(firstA.map(\.relativePath).contains("a1.txt"))

    let firstB = try await store.listFiles(rootB)
    #expect(firstB.map(\.relativePath).contains("b1.txt"))

    // Mutate A on disk *after* it was cached — a fresh listing would see this.
    try addTrackedFile("a2-added-after-cache.txt", in: rootA)

    let secondA = try await store.listFiles(rootA)
    #expect(secondA.map(\.relativePath).contains("a1.txt"))
    #expect(!secondA.map(\.relativePath).contains("a2-added-after-cache.txt")) // cache hit, not re-listed

    // B's own entry is likewise untouched by A's traffic.
    let secondB = try await store.listFiles(rootB)
    #expect(secondB.map(\.relativePath) == firstB.map(\.relativePath))
}

@Test func revisitingTheSameCwdIsStillACacheHit() async throws {
    // Baseline the single-slot design already got right — must not regress.
    let root = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: root) }
    try addTrackedFile("only.txt", in: root)

    let store = WorkspaceFileStore()
    let first = try await store.listFiles(root)
    try addTrackedFile("added-after-cache.txt", in: root)
    let second = try await store.listFiles(root)
    #expect(second.map(\.relativePath) == first.map(\.relativePath))
}

// MARK: - Bug: the per-cwd cache never expired
//
// The per-cwd cache (Bug D, above) traded away the old single-slot design's
// accidental freshness: a tab switch used to almost always be a cwd switch,
// hence almost always a cache miss. With entries keyed per cwd, a small,
// fixed set of tabs revisited repeatedly would otherwise hit the cache
// forever, never seeing an external change (`git pull`, an editor save) for
// the rest of the app session. `cacheTTL` (injectable here so the test
// doesn't need a real 20s sleep) re-lists once an entry's age exceeds it,
// while still answering from the cache within it.

@Test func aCacheEntryStillHitsWithinItsTTL() async throws {
    let root = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: root) }
    try addTrackedFile("only.txt", in: root)

    let store = WorkspaceFileStore(cacheTTL: .seconds(30))
    let first = try await store.listFiles(root)
    try addTrackedFile("added-after-cache.txt", in: root)
    let second = try await store.listFiles(root)
    #expect(second.map(\.relativePath) == first.map(\.relativePath)) // still a cache hit
}

@Test func aCacheEntryPastItsTTLIsRelistedInsteadOfServedStale() async throws {
    let root = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: root) }
    try addTrackedFile("only.txt", in: root)

    let store = WorkspaceFileStore(cacheTTL: .milliseconds(50))
    let first = try await store.listFiles(root)
    #expect(!first.map(\.relativePath).contains("added-after-ttl.txt"))

    try addTrackedFile("added-after-ttl.txt", in: root)
    try await Task.sleep(nanoseconds: 150_000_000) // past the 50ms TTL

    let second = try await store.listFiles(root)
    #expect(second.map(\.relativePath).contains("added-after-ttl.txt")) // re-listed, not stale
}

// MARK: - LRU timestamp race across an `await` suspension
//
// The orchestrator's independent fix: `accessClock`'s value must be reserved
// (incremented + captured) *before* a cache-miss listing's `await` suspends,
// not re-read fresh once it resumes. Otherwise a slower cache-miss request
// (A) that started before a faster one (B) — but is still suspended in its
// own `git` process when B's request runs to completion and advances the
// clock further — gets its cache entry stamped with whatever the clock has
// since advanced to, not the tick it actually reserved when it started. That
// inflates A's recorded recency past requests that are genuinely newer,
// corrupting LRU eviction order.

/// A stand-in for `/usr/bin/env` that sleeps before `exec`ing its arguments
/// whenever invoked with a `PWD` (the spawned `git` process's cwd) whose
/// directory name ends in `-slow` — lets a test make exactly one cwd's
/// listing noticeably slower than another's, deterministically, without
/// touching real `env`/`git` behavior for any other cwd.
private func makeDelayedEnvScript() throws -> URL {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-slow-env-\(UUID().uuidString).sh")
    let script = """
    #!/bin/sh
    case "$PWD" in
      *-slow) sleep 0.4 ;;
    esac
    exec "$@"
    """
    try Data(script.utf8).write(to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
    return path
}

@Test func aSlowConcurrentCacheMissIsNotStampedWithATimestampAdvancedByFasterRequests() async throws {
    let envScript = try makeDelayedEnvScript()
    defer { try? FileManager.default.removeItem(at: envScript) }

    // A's `git` process is artificially delayed (~0.4s); B and the fillers
    // are ordinary, fast repos.
    let rootA = try makeTempGitRepo(suffix: "-slow")
    defer { try? FileManager.default.removeItem(at: rootA) }
    try addTrackedFile("a.txt", in: rootA)
    let rootB = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: rootB) }
    try addTrackedFile("b.txt", in: rootB)

    let store = WorkspaceFileStore(envExecutable: envScript)

    // Start A first (reserves the earliest tick) and give its synchronous
    // prefix time to run and suspend on its own slow `git` process before
    // anything else touches the store.
    let taskA = Task { try await store.listFiles(rootA) }
    try await Task.sleep(nanoseconds: 150_000_000)

    // While A is still suspended, run B plus 8 more distinct fast cwds —
    // sequentially, so each reserves its own strictly-increasing tick with no
    // interference — filling the cache to its cap (10: B + 8 fillers, A not
    // cached yet) entirely out from under A.
    _ = try await store.listFiles(rootB)
    var fillers: [URL] = []
    for index in 0..<8 {
        let filler = try makeTempGitRepo()
        try addTrackedFile("f\(index).txt", in: filler)
        fillers.append(filler)
        _ = try await store.listFiles(filler)
    }
    defer { for filler in fillers { try? FileManager.default.removeItem(at: filler) } }

    // Now let A resume — under the bug this stamps A's entry with whatever
    // the clock has advanced to by now (newer than every filler), instead of
    // the tick it actually reserved before any of them ran.
    _ = try await taskA.value

    // The cache is now exactly at its cap (A + B + 8 fillers = 10). One more
    // fresh cwd forces an eviction of whichever entry has the smallest
    // `lastUsed` — A, if recency is tracked correctly (it reserved the
    // earliest tick and was never touched again); B, if the bug's inflated
    // stamp for A wrongly outranks B's genuinely-second-oldest tick instead.
    let trigger = try makeTempGitRepo()
    defer { try? FileManager.default.removeItem(at: trigger) }
    try addTrackedFile("t.txt", in: trigger)
    _ = try await store.listFiles(trigger)

    // B must still be cached: a mutation to its tree made *after* it was
    // cached must NOT be visible. Checked *before* touching A below — the
    // cache is exactly at its cap right now (B, the 8 fillers, `trigger`), so
    // re-querying A (a fresh cache miss) would itself evict the
    // then-current minimum and disturb this assertion if run after.
    try addTrackedFile("b2-added-after-cache.txt", in: rootB)
    let secondB = try await store.listFiles(rootB)
    #expect(!secondB.map(\.relativePath).contains("b2-added-after-cache.txt"))

    // A must have been evicted: the same kind of after-caching mutation MUST
    // now be visible — proof of a genuine re-list, not a stale cache hit.
    try addTrackedFile("a2-added-after-cache.txt", in: rootA)
    let secondA = try await store.listFiles(rootA)
    #expect(secondA.map(\.relativePath).contains("a2-added-after-cache.txt"))
}
