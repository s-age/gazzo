import Foundation
import Testing
import Contract
@testable import Infrastructure

// MARK: - ArtifactStoring (ArtifactStore) — generated image browser
//
// Same temp-root idiom as `ImageGenQueueStoreTests.swift`/
// `SubagentDirectoryWatcherTests.swift`: a scratch `~/.gazzo`-shaped
// directory per test, never the real one.

private func makeFixtureRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-artifact-\(UUID().uuidString)", isDirectory: true)
}

private func writePair(
    id: String, in imagesDir: URL, withSidecar: Bool = true
) throws {
    try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
    try Data("png-bytes-\(id)".utf8).write(to: imagesDir.appendingPathComponent("\(id).png"))
    if withSidecar {
        try Data(#"{"id":"\#(id)"}"#.utf8).write(to: imagesDir.appendingPathComponent("\(id).json"))
    }
}

// MARK: - scan

@Test func scanOfAFreshRootWithNoImagesDirectoryYetIsEmptyNotAThrow() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeArtifactStore(root: root)
    let entries = try await store.scan()
    #expect(entries.isEmpty)
}

@Test func scanPairsAPngWithItsSidecarBytes() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let imagesDir = root.appendingPathComponent("images", isDirectory: true)
    try writePair(id: "a", in: imagesDir)

    let store = makeArtifactStore(root: root)
    let entries = try await store.scan()
    let entry = try #require(entries.first)
    #expect(entry.id == "a")
    // Compare resolved paths — `/var` is itself a symlink to `/private/var`
    // on macOS, and `FileManager.contentsOfDirectory` resolves it while a
    // hand-built `imagesDir.appendingPathComponent` (built from
    // `temporaryDirectory`, unresolved) does not.
    #expect(
        URL(fileURLWithPath: entry.imagePath).resolvingSymlinksInPath()
            == imagesDir.appendingPathComponent("a.png").resolvingSymlinksInPath()
    )
    #expect(entry.metaData != nil)
    #expect(String(decoding: entry.metaData!, as: UTF8.self).contains(#""id":"a""#))
}

@Test func scanStillListsAPngWithNoSidecarAsAMetadataLessEntry() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let imagesDir = root.appendingPathComponent("images", isDirectory: true)
    try writePair(id: "b", in: imagesDir, withSidecar: false)

    let store = makeArtifactStore(root: root)
    let entries = try await store.scan()
    let entry = try #require(entries.first)
    #expect(entry.id == "b")
    #expect(entry.metaData == nil)
}

@Test func scanIgnoresTempStagingFiles() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let imagesDir = root.appendingPathComponent("images", isDirectory: true)
    try writePair(id: "real", in: imagesDir)
    try Data("partial".utf8).write(to: imagesDir.appendingPathComponent(".tmp-inflight.png"))

    let store = makeArtifactStore(root: root)
    let entries = try await store.scan()
    #expect(entries.map { $0.id } == ["real"])
}

// MARK: - delete

@Test func deleteRemovesBothThePngAndTheSidecar() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let imagesDir = root.appendingPathComponent("images", isDirectory: true)
    try writePair(id: "a", in: imagesDir)

    let store = makeArtifactStore(root: root)
    try await store.delete("a")
    #expect(!FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent("a.png").path))
    #expect(!FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent("a.json").path))
}

@Test func deletingAnUnknownIdIsANoOpNotAThrow() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeArtifactStore(root: root)
    try await store.delete("does-not-exist")
}

// MARK: - watch

@Test func watchThenWriteSignalsChanged() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeArtifactStore(root: root, watchDebounce: 0.05)
    let handle = try await store.watch()
    defer { Task { await store.unwatch(handle) } }

    async let signal = store.nextChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    let imagesDir = root.appendingPathComponent("images", isDirectory: true)
    try writePair(id: "a", in: imagesDir)
    let result = try await signal
    #expect(result == .changed)
}

@Test func unwatchingAnArtifactWatchResolvesAPendingNextChangeAsStoppedAndEveryLaterCallToo() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeArtifactStore(root: root)
    let handle = try await store.watch()

    async let signal = store.nextChange(handle)
    try await Task.sleep(nanoseconds: 50_000_000)
    await store.unwatch(handle)
    let result = try await signal
    #expect(result == .stopped)

    await store.unwatch(handle)
    let again = try await store.nextChange(handle)
    #expect(again == .stopped)
}

@Test func anUnknownWatchHandleReturnsStoppedImmediately() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeArtifactStore(root: root)
    let result = try await store.nextChange(ArtifactWatchHandle())
    #expect(result == .stopped)
}

@Test func watchCreatesTheImagesDirectoryIfAbsentBeforeReturning() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeArtifactStore(root: root)
    _ = try await store.watch()
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(
        atPath: root.appendingPathComponent("images", isDirectory: true).path,
        isDirectory: &isDirectory
    )
    #expect(exists && isDirectory.boolValue)
}
