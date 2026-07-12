import Foundation
import Testing
import Contract
@testable import Infrastructure

// MARK: - SubagentStoring (ClaudeHistoryStore + SubagentDirectoryWatcher) — detection foundation
//
// Same temp-fixture-root idiom as `ClaudeHistoryStoreTests.swift`/
// `SessionFileWatcherTests.swift`: a project directory holding the parent
// session's own `.jsonl` (so `watchSubagents`/`listSubagents` can resolve
// `<projectDir>` from it), with `<sessionId>/` and `<sessionId>/subagents/`
// created (or not) beneath it as each test's staged-escalation scenario
// needs.

private func makeFixtureRoot() throws -> (root: URL, project: URL, sessionID: SessionID) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-subagent-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("-tmp-project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let sessionID = "11111111-2222-3333-4444-555555555555"
    try Data("seed\n".utf8).write(to: project.appendingPathComponent("\(sessionID).jsonl"))
    return (root, project, sessionID)
}

private func writeMetaFile(
    agentID: String,
    in directory: URL,
    content: String = #"{"agentType":"general-purpose","description":"d","toolUseId":"t"}"#
) throws {
    try Data(content.utf8).write(to: directory.appendingPathComponent("agent-\(agentID).meta.json"))
}

// MARK: - Staged escalation + entriesChanged

@Test func watchEscalatesThroughEachStagedLevelAsItAppearsSignalingEntriesChangedEachTime() async throws {
    let (root, project, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeSubagentStore(projectsRoot: root)
    let sessionDir = project.appendingPathComponent(sessionID, isDirectory: true)
    let subagentsDir = sessionDir.appendingPathComponent("subagents", isDirectory: true)

    // Neither <sessionId>/ nor subagents/ exists yet — arms watching <projectDir>.
    let handle = try await store.watchSubagents(sessionID)
    defer { Task { await store.unwatchSubagents(handle) } }

    async let firstSignal = store.nextSubagentChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
    let first = try await firstSignal
    #expect(first == .entriesChanged)

    async let secondSignal = store.nextSubagentChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
    let second = try await secondSignal
    #expect(second == .entriesChanged)

    async let thirdSignal = store.nextSubagentChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    try writeMetaFile(agentID: "x", in: subagentsDir)
    let third = try await thirdSignal
    #expect(third == .entriesChanged)

    let listed = try await store.listSubagents(sessionID)
    #expect(listed.map(\.agentID) == ["x"])
}

@Test func watchArmsDirectlyAtTheDeepestLevelThatAlreadyExists() async throws {
    let (root, project, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let subagentsDir = project.appendingPathComponent(sessionID, isDirectory: true)
        .appendingPathComponent("subagents", isDirectory: true)
    try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
    try writeMetaFile(agentID: "pre-existing", in: subagentsDir)

    let store = makeSubagentStore(projectsRoot: root)
    // subagents/ already has content BEFORE the watch arms — listSubagents
    // (called separately by the caller, watch-then-list) still sees it; the
    // watch itself just needs to arm at .watchingEntries without throwing.
    let handle = try await store.watchSubagents(sessionID)
    defer { Task { await store.unwatchSubagents(handle) } }
    let listed = try await store.listSubagents(sessionID)
    #expect(listed.map(\.agentID) == ["pre-existing"])
}

// MARK: - vanished (terminal at any stage)

@Test func deletingTheSubagentsDirectoryWhileWatchingEntriesSignalsVanished() async throws {
    let (root, project, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let subagentsDir = project.appendingPathComponent(sessionID, isDirectory: true)
        .appendingPathComponent("subagents", isDirectory: true)
    try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)

    let store = makeSubagentStore(projectsRoot: root)
    let handle = try await store.watchSubagents(sessionID)
    defer { Task { await store.unwatchSubagents(handle) } }

    async let signal = store.nextSubagentChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    try FileManager.default.removeItem(at: subagentsDir)
    let result = try await signal
    #expect(result == .vanished)
}

@Test func deletingTheProjectDirectoryWhileAwaitingTheSessionDirectorySignalsVanished() async throws {
    let (root, project, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeSubagentStore(projectsRoot: root)
    // No <sessionId>/ yet — armed watching <projectDir> itself.
    let handle = try await store.watchSubagents(sessionID)
    defer { Task { await store.unwatchSubagents(handle) } }

    async let signal = store.nextSubagentChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    try FileManager.default.removeItem(at: project)
    let result = try await signal
    #expect(result == .vanished)
}

@Test func unwatchResolvesAPendingNextSubagentChangeAsStoppedAndEveryLaterCallToo() async throws {
    let (root, _, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeSubagentStore(projectsRoot: root)
    let handle = try await store.watchSubagents(sessionID)

    async let signal = store.nextSubagentChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    await store.unwatchSubagents(handle)
    let result = try await signal
    #expect(result == .stopped)

    await store.unwatchSubagents(handle)
    let again = try await store.nextSubagentChange(handle)
    #expect(again == .stopped)
}

@Test func anUnknownSubagentWatchHandleReturnsStoppedImmediately() async throws {
    let (root, _, _) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeSubagentStore(projectsRoot: root)
    let result = try await store.nextSubagentChange(SubagentWatchHandle())
    #expect(result == .stopped)
}

// MARK: - watchSubagents resolution

@Test func watchSubagentsOfAnUnresolvableSessionThrowsSessionNotFound() async throws {
    let (root, _, _) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeSubagentStore(projectsRoot: root)
    await #expect(throws: SessionNotFoundError.self) {
        _ = try await store.watchSubagents("does-not-exist-anywhere")
    }
}

// MARK: - listSubagents

@Test func listSubagentsOfASessionWithNoSubagentsDirectoryYetIsEmptyNotAThrow() async throws {
    let (root, _, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeSubagentStore(projectsRoot: root)
    let listed = try await store.listSubagents(sessionID)
    #expect(listed.isEmpty)
}

@Test func listSubagentsIgnoresATempRenameIntermediateFileAlongsideARealOne() async throws {
    let (root, project, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let subagentsDir = project.appendingPathComponent(sessionID, isDirectory: true)
        .appendingPathComponent("subagents", isDirectory: true)
    try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
    try writeMetaFile(agentID: "real", in: subagentsDir)
    // The temp+rename intermediate name a torn read would have to come from
    // — must never be picked up by the strict suffix filter.
    try Data("{".utf8).write(to: subagentsDir.appendingPathComponent("agent-other.meta.json.tmp.deadbeef"))

    let store = makeSubagentStore(projectsRoot: root)
    let listed = try await store.listSubagents(sessionID)
    #expect(listed.map(\.agentID) == ["real"])
}

// MARK: - readSubagentMeta

@Test func readSubagentMetaReturnsTheRawBytes() async throws {
    let (root, project, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let subagentsDir = project.appendingPathComponent(sessionID, isDirectory: true)
        .appendingPathComponent("subagents", isDirectory: true)
    try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
    try writeMetaFile(
        agentID: "a", in: subagentsDir,
        content: #"{"agentType":"x","description":"y","toolUseId":"z"}"#
    )
    let store = makeSubagentStore(projectsRoot: root)
    let ref = try #require(try await store.listSubagents(sessionID).first)
    let data = try #require(try await store.readSubagentMeta(ref))
    #expect(String(decoding: data, as: UTF8.self).contains(#""agentType":"x""#))
}

@Test func readSubagentMetaOfAVanishedFileReturnsNil() async throws {
    let (root, project, sessionID) = try makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let subagentsDir = project.appendingPathComponent(sessionID, isDirectory: true)
        .appendingPathComponent("subagents", isDirectory: true)
    try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
    try writeMetaFile(agentID: "a", in: subagentsDir)
    let store = makeSubagentStore(projectsRoot: root)
    let ref = try #require(try await store.listSubagents(sessionID).first)
    try FileManager.default.removeItem(at: URL(fileURLWithPath: ref.metaPath))

    // A vanished meta.json returns a plain nil rather than throwing
    // SubagentMetaNotFoundError — the sole caller already treats a miss as a
    // per-file skip, so the Circuit-side switch (WatchSubagents.swift)
    // diverts on the nil value directly.
    let data = try await store.readSubagentMeta(ref)
    #expect(data == nil)
}
