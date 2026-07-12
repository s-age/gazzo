import Foundation
import Testing
import Contract
import Infrastructure

// MARK: - Fixtures
//
// Every test builds its own temp-directory root via `makeSessionStore(root:)`
// (the `package` factory, the module's public surface — `GazzoSessionStore`
// itself is `internal`) and removes it afterwards. Never the real `~/.gazzo`.

private func makeTempStore() throws -> (store: any SessionStoring, root: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (makeSessionStore(root: root), root)
}

// MARK: - save / listManaged round trip

@Test func saveThenListManagedRoundTripsEveryFrozenSchemaField() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    // Whole-second epoch: `.iso8601`'s default ISO8601DateFormatter has no
    // fractional-second component, so a sub-second Date would lose precision
    // round-tripping through the on-disk JSON — not what this test is probing.
    let lastResumedAt = Date(timeIntervalSince1970: 1_750_000_000)
    let meta = SessionMeta(
        id: "abc-123",
        name: "My session",
        labels: ["work", "urgent"],
        model: "claude-opus",
        cwd: "/Users/s-age/gitrepos/gazzo",
        lastResumedAt: lastResumedAt
    )

    try await store.save(meta)
    let listed = try await store.listManaged()

    #expect(listed == [meta])
}

@Test func saveWithNilOptionalFieldsRoundTrips() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    let meta = SessionMeta(id: "no-optionals", cwd: "/tmp/project")

    try await store.save(meta)
    let listed = try await store.listManaged()

    #expect(listed == [meta])
    #expect(listed.first?.name == nil)
    #expect(listed.first?.model == nil)
    #expect(listed.first?.lastResumedAt == nil)
    #expect(listed.first?.labels == [])
}

@Test func saveOverwritesTheExistingRecordForTheSameID() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }

    try await store.save(SessionMeta(id: "dup", name: "first", cwd: "/a"))
    try await store.save(SessionMeta(id: "dup", name: "second", cwd: "/b"))
    let listed = try await store.listManaged()

    #expect(listed.count == 1)
    #expect(listed.first?.name == "second")
    #expect(listed.first?.cwd == "/b")
}

@Test func listManagedIsEmptyForAFreshRoot() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(try await store.listManaged().isEmpty)
}

@Test func listManagedSortsByRecentActivityThenIDAndSurvivesMultipleRecords() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }

    // Two never-prompted records (nil lastResumedAt → tail, id order) around
    // two prompted ones (activity descending, regardless of id).
    try await store.save(SessionMeta(id: "zebra", cwd: "/z"))
    try await store.save(SessionMeta(id: "alpha", cwd: "/a"))
    try await store.save(SessionMeta(
        id: "older-activity", cwd: "/o",
        lastResumedAt: Date(timeIntervalSince1970: 1_750_000_000)
    ))
    try await store.save(SessionMeta(
        id: "newer-activity", cwd: "/n",
        lastResumedAt: Date(timeIntervalSince1970: 1_750_000_100)
    ))
    let listed = try await store.listManaged()

    #expect(listed.map(\.id) == ["newer-activity", "older-activity", "alpha", "zebra"])
}

// MARK: - resolve — id or name

@Test func resolveByIDFindsTheManagedRecord() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    let meta = SessionMeta(id: "abc-123", name: "My session", cwd: "/a")
    try await store.save(meta)

    let resolved = try await store.resolve(.id("abc-123"))

    #expect(resolved == meta)
}

@Test func resolveByNameFindsTheUniqueMatch() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    let meta = SessionMeta(id: "abc-123", name: "My session", cwd: "/a")
    try await store.save(meta)
    try await store.save(SessionMeta(id: "other", name: "A different session", cwd: "/b"))

    let resolved = try await store.resolve(.name("My session"))

    #expect(resolved == meta)
}

// resolve's not-found case returns nil instead of throwing
// SessionRefNotFoundError — the miss became a value; SessionRefNotFoundError
// itself still exists (built by each fail-fast caller's own Switch — see
// WiringTests), but the port/store no longer constructs it directly.

@Test func resolveReturnsNilForAnUnknownID() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let resolved = try await store.resolve(.id("nonexistent"))

    #expect(resolved == nil)
}

@Test func resolveReturnsNilForAnUnknownName() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(SessionMeta(id: "abc-123", name: "My session", cwd: "/a"))

    let resolved = try await store.resolve(.name("nonexistent"))

    #expect(resolved == nil)
}

// MARK: - delete

@Test func deleteRemovesTheRecordFromListManaged() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(SessionMeta(id: "abc-123", name: "My session", cwd: "/a"))

    try await store.delete("abc-123")
    let listed = try await store.listManaged()

    #expect(listed.isEmpty)
}

@Test func deleteOnlyRemovesTheNamedRecord() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(SessionMeta(id: "keep", cwd: "/a"))
    try await store.save(SessionMeta(id: "drop", cwd: "/b"))

    try await store.delete("drop")
    let listed = try await store.listManaged()

    #expect(listed.map(\.id) == ["keep"])
}

@Test func deleteOfAnUnknownIDIsANoOpNotAThrow() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(SessionMeta(id: "abc-123", cwd: "/a"))

    try await store.delete("nonexistent")
    let listed = try await store.listManaged()

    #expect(listed.map(\.id) == ["abc-123"])
}

@Test func deleteThenResolveByIDReturnsNil() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(SessionMeta(id: "abc-123", cwd: "/a"))
    try await store.delete("abc-123")

    let resolved = try await store.resolve(.id("abc-123"))

    #expect(resolved == nil)
}

@Test func deleteIsIdempotent() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(SessionMeta(id: "abc-123", cwd: "/a"))

    try await store.delete("abc-123")
    try await store.delete("abc-123")
    let listed = try await store.listManaged()

    #expect(listed.isEmpty)
}

@Test func resolveThrowsSessionNameAmbiguousWhenTwoRecordsShareAName() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.save(SessionMeta(id: "one", name: "shared", cwd: "/a"))
    try await store.save(SessionMeta(id: "two", name: "shared", cwd: "/b"))

    do {
        _ = try await store.resolve(.name("shared"))
        Issue.record("expected resolve to throw SessionNameAmbiguousError")
    } catch let error as SessionNameAmbiguousError {
        #expect(error.name == "shared")
        #expect(Set(error.matches) == ["one", "two"])
    } catch {
        Issue.record("unexpected error: \(error)")
    }
}
