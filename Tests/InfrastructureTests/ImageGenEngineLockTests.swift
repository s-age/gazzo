import Foundation
import Testing
import Contract
@testable import Infrastructure

// Same temp-root idiom as the other Infrastructure suites — the real
// `~/.gazzo` is never touched. Two lock *instances* over the same path are
// two open file descriptions, so their contention exercises the real
// cross-process flock semantics in-process.

private func makeTempRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-enginelock-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

@Test func acquireSucceedsAndCreatesTheLockFile() async throws {
    let root = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let lock = makeImageGenEngineLock(root: root, pollInterval: 0.01)

    #expect(try await lock.acquire(until: Date(timeIntervalSinceNow: 1)))
    let lockFile = root.appendingPathComponent("imagegen/engine.lock")
    #expect(FileManager.default.fileExists(atPath: lockFile.path))
    await lock.release()
}

@Test func aSecondHolderTimesOutWhileTheFirstHoldsAndWinsAfterRelease() async throws {
    let root = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    // Two instances = two open file descriptions = real flock contention.
    let first = makeImageGenEngineLock(root: root, pollInterval: 0.01)
    let second = makeImageGenEngineLock(root: root, pollInterval: 0.01)

    #expect(try await first.acquire(until: Date(timeIntervalSinceNow: 1)))
    // Contended: the deadline passes without acquisition — answered as
    // data (false), never a throw.
    #expect(try await !second.acquire(until: Date(timeIntervalSinceNow: 0.2)))
    await first.release()
    #expect(try await second.acquire(until: Date(timeIntervalSinceNow: 1)))
    await second.release()
}

@Test func inProcessCallersAreSerializedThroughTheSameWaitLoop() async throws {
    let root = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    // ONE instance, two callers: without the in-process gate the second
    // LOCK_NB on the same open file description would spuriously succeed.
    let lock = makeImageGenEngineLock(root: root, pollInterval: 0.01)

    #expect(try await lock.acquire(until: Date(timeIntervalSinceNow: 1)))
    #expect(try await !lock.acquire(until: Date(timeIntervalSinceNow: 0.2)))
    await lock.release()
    #expect(try await lock.acquire(until: Date(timeIntervalSinceNow: 1)))
    await lock.release()
}

@Test func releaseIsIdempotentAndReleasingUnheldIsANoOp() async throws {
    let root = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let lock = makeImageGenEngineLock(root: root, pollInterval: 0.01)

    await lock.release()  // never held — no-op
    #expect(try await lock.acquire(until: Date(timeIntervalSinceNow: 1)))
    await lock.release()
    await lock.release()  // double release — no-op
    #expect(try await lock.acquire(until: Date(timeIntervalSinceNow: 1)))
    await lock.release()
}

@Test func aCancelledWaiterThrowsCancellationInsteadOfParking() async throws {
    let root = try makeTempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let holder = makeImageGenEngineLock(root: root, pollInterval: 0.01)
    let waiter = makeImageGenEngineLock(root: root, pollInterval: 0.01)

    #expect(try await holder.acquire(until: Date(timeIntervalSinceNow: 5)))
    let waiting = Task {
        try await waiter.acquire(until: Date(timeIntervalSinceNow: 30))
    }
    try await Task.sleep(nanoseconds: 50_000_000)  // let it park in the retry loop
    waiting.cancel()
    await #expect(throws: CancellationError.self) {
        _ = try await waiting.value
    }
    await holder.release()
}
