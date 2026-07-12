import Foundation
import Testing
import Contract
@testable import Infrastructure

// MARK: - ClaudeHistoryStore: index / readSlices (windowed session loading for performance)
//
// The byte-range contract between `index` and `readSlices`: every indexed
// range must read back as exactly its line, growth (the jsonl is append-only
// under a live run) keeps ranges valid, and a *shrunken* file — rewritten,
// offsets void — is `StaleHistoryIndexError`, never garbage lines.

private func makeFixtureRoot(lines: [String]) throws -> (root: URL, file: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-history-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("-tmp-project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let file = project.appendingPathComponent("11111111-2222-3333-4444-555555555555.jsonl")
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
    return (root, file)
}

private let sampleLines = [
    #"{"type":"user","message":{"content":"first prompt"},"cwd":"/tmp/project"}"#,
    #"{"type":"assistant","message":{"content":[{"type":"text","text":"日本語も混ざる reply"}]}}"#,
    #"{"type":"user","message":{"content":"second prompt"}}"#,
]

@Test func indexReturnsEveryLineWithItsByteRange() async throws {
    let (root, _) = try makeFixtureRoot(lines: sampleLines)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)

    let indexed = try await store.index(ref)
    #expect(indexed.lines == sampleLines)
    #expect(indexed.lines.count == indexed.ranges.count)
    // The stamp covers the whole file (lines + newlines).
    let expectedSize = Int64((sampleLines.joined(separator: "\n") + "\n").utf8.count)
    #expect(indexed.stamp.size == expectedSize)
}

@Test func readSlicesRoundTripsTheIndexedRanges() async throws {
    let (root, _) = try makeFixtureRoot(lines: sampleLines)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let indexed = try await store.index(ref)

    // Every range individually, out of order — request order is answer order.
    let lines = try await store.readSlices(ReadSlicesPayload(
        ref: ref, stamp: indexed.stamp, ranges: [indexed.ranges[2], indexed.ranges[0]]
    ))
    #expect(lines == [sampleLines[2], sampleLines[0]])
}

@Test func aGrownFileKeepsItsIndexedRangesValid() async throws {
    // Claude Code appends under a live run — earlier offsets never move, so
    // paging during a stream must keep working.
    let (root, file) = try makeFixtureRoot(lines: sampleLines)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let indexed = try await store.index(ref)

    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"type":"user","message":{"content":"appended"}}"#.utf8))
    try handle.close()

    let lines = try await store.readSlices(ReadSlicesPayload(
        ref: ref, stamp: indexed.stamp, ranges: [indexed.ranges[1]]
    ))
    #expect(lines == [sampleLines[1]])
}

@Test func aShrunkenFileIsAStaleIndexNotGarbage() async throws {
    let (root, file) = try makeFixtureRoot(lines: sampleLines)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    let indexed = try await store.index(ref)

    try Data("rewritten\n".utf8).write(to: file)

    await #expect(throws: StaleHistoryIndexError.self) {
        _ = try await store.readSlices(ReadSlicesPayload(
            ref: ref, stamp: indexed.stamp, ranges: [indexed.ranges[0]]
        ))
    }
}

@Test func indexOfAVanishedFileThrowsSessionNotFound() async throws {
    let (root, file) = try makeFixtureRoot(lines: sampleLines)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeHistoryStore(projectsRoot: root)
    let ref = try #require(try await store.list(.all).first)
    try FileManager.default.removeItem(at: file)

    await #expect(throws: SessionNotFoundError.self) {
        _ = try await store.index(ref)
    }
}
