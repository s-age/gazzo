import Foundation
import Testing
import Contract
@testable import Infrastructure

// MARK: - ClaudeHistoryStore: watch / nextChange / unwatch (reflects external file updates)
//
// Exercises the kqueue watch device through `HistoryStoring`'s own surface —
// same temp-fixture-root + `defer { removeItem }` idiom as
// `ClaudeHistoryStoreTests.swift`. `nextChange` is the one truly async call
// here: it parks on a continuation until a signal arrives, so these tests
// race a background write against the awaiting call rather than sleeping a
// fixed amount before asserting.

private func makeFixtureRoot(lines: [String] = ["seed line"]) throws -> (root: URL, file: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-watcher-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("-tmp-project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let file = project.appendingPathComponent("11111111-2222-3333-4444-555555555555.jsonl")
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
    return (root, file)
}

private func appendLine(_ line: String, to file: URL) throws {
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((line + "\n").utf8))
}

@Test func watchThenWriteThenNextChangeRoundTrips() async throws {
    let (root, file) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let handle = try #require(try await store.watch(ref))
    defer { Task { await store.unwatch(handle) } }

    async let signal = store.nextChange(handle)
    // Give the awaiting `nextChange` a moment to actually park before the
    // write fires — otherwise the dirty-latch path (also correct) would be
    // exercised instead of the waiter-resume path. Either path is a valid
    // `.changed`, so this is a belt-and-suspenders delay, not a requirement.
    try await Task.sleep(nanoseconds: 50_000_000)
    try appendLine("appended", to: file)

    let result = try await signal
    #expect(result == .changed)
}

@Test func aWriteWithNoWaiterLatchesDirtyForTheNextNextChangeCall() async throws {
    let (root, file) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let handle = try #require(try await store.watch(ref))
    defer { Task { await store.unwatch(handle) } }

    try appendLine("appended while nobody is waiting", to: file)
    // The debounce window (0.2s in SessionFileWatcher's default) must elapse
    // before the dirty latch is set.
    try await Task.sleep(nanoseconds: 400_000_000)

    let result = try await store.nextChange(handle)
    #expect(result == .changed)
}

@Test func rapidWritesCoalesceIntoOneChangedSignal() async throws {
    let (root, file) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let handle = try #require(try await store.watch(ref))
    defer { Task { await store.unwatch(handle) } }

    for index in 0..<5 {
        try appendLine("burst \(index)", to: file)
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    try await Task.sleep(nanoseconds: 400_000_000)

    let first = try await store.nextChange(handle)
    #expect(first == .changed)

    // No further signal was latched by the burst — a second immediate call
    // parks (proven by racing it against a timeout) rather than firing again.
    let raced = await withTaskGroup(of: SessionFileChangeSignal?.self) { group in
        group.addTask { try? await store.nextChange(handle) }
        group.addTask {
            try? await Task.sleep(nanoseconds: 300_000_000)
            return nil
        }
        let firstResult = await group.next()!
        group.cancelAll()
        return firstResult
    }
    #expect(raced == nil)
}

@Test func fileDeletionSignalsVanished() async throws {
    let (root, file) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let handle = try #require(try await store.watch(ref))
    defer { Task { await store.unwatch(handle) } }

    async let signal = store.nextChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    try FileManager.default.removeItem(at: file)

    let result = try await signal
    #expect(result == .vanished)
}

@Test func unwatchResolvesAPendingNextChangeAsStoppedAndEveryLaterCallToo() async throws {
    let (root, _) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let handle = try #require(try await store.watch(ref))

    async let signal = store.nextChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    await store.unwatch(handle)

    let result = try await signal
    #expect(result == .stopped)

    // Idempotent: unwatch again, and every later nextChange, stay .stopped.
    await store.unwatch(handle)
    let again = try await store.nextChange(handle)
    #expect(again == .stopped)
}

@Test func anUnknownHandleReturnsStoppedImmediatelyRatherThanParking() async throws {
    let (root, _) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)

    let neverWatched = WatchHandle()
    let result = try await store.nextChange(neverWatched)
    #expect(result == .stopped)
}

@Test func aTaskCancelledBeforeNextChangeReturnsStoppedInsteadOfHanging() async throws {
    let (root, _) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let handle = try #require(try await store.watch(ref))
    defer { Task { await store.unwatch(handle) } }

    let task = Task { () -> SessionFileChangeSignal in
        try await store.nextChange(handle)
    }
    task.cancel()
    let result = try await task.value
    #expect(result == .stopped)
}

// watch's not-found case returns nil instead of throwing
// SessionNotFoundError — the miss became a value; SessionNotFoundError
// itself still exists (built by the one fail-fast caller's own Switch,
// WatchSession.swift — see WiringTests), but the port/watcher no longer
// constructs it directly.
@Test func watchOfAMissingFileReturnsNil() async throws {
    let (root, file) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    try FileManager.default.removeItem(at: file)

    let handle = try await store.watch(ref)

    #expect(handle == nil)
}
