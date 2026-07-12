import Foundation
import Testing
import Contract
import Infrastructure

// MARK: - Fixtures
//
// Both surfaces of the shared choices queue — the app side (`ChoicesStoring`
// via `makeChoicesStore(root:)`) and the MCP side (`ChoicesRequesting` via
// `makeChoicesRequester(root:)`) — built over one per-test temp root, exactly
// the two-process topology in production (two instances, one directory).
// Never the real `~/.gazzo`. Mirrors `PermissionsQueueStoreTests` — the two
// queues share the write-once temp+rename discipline; only the shapes differ.

private func makeTempQueue() throws -> (
    store: any ChoicesStoring, requester: any ChoicesRequesting, root: URL
) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-choices-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (makeChoicesStore(root: root), makeChoicesRequester(root: root), root)
}

/// Whole-second epoch — `.iso8601` has no fractional seconds, so a sub-second
/// `Date` would lose precision round-tripping (not what these tests probe).
private func request(
    id: String = UUID().uuidString,
    sessionID: SessionID? = "session-1",
    question: String = "Which way?",
    choices: [String] = ["left", "right"],
    at epoch: TimeInterval = 1_750_000_000
) -> ChoiceRequest {
    ChoiceRequest(
        id: id, sessionID: sessionID, question: question,
        choices: choices, requestedAt: Date(timeIntervalSince1970: epoch)
    )
}

private func requestsDirectory(_ root: URL) -> URL {
    root.appendingPathComponent("choices/requests", isDirectory: true)
}

private func responsesDirectory(_ root: URL) -> URL {
    root.appendingPathComponent("choices/responses", isDirectory: true)
}

// MARK: - submit / listRequests round trip (MCP writes, app reads)

@Test func choiceSubmitThenListRequestsRoundTripsEveryField() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    let submitted = request(id: "req-1")

    try await requester.submit(submitted)
    let listed = try await store.listRequests()

    #expect(listed == [submitted])
}

@Test func choiceListRequestsIsOldestFirstAndSkipsMalformedFiles() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    let older = request(id: "b-older", at: 1_750_000_000)
    let newer = request(id: "a-newer", at: 1_750_000_100)
    try await requester.submit(newer)
    try await requester.submit(older)
    // A torn/foreign file in the queue must not hide the real requests.
    try Data("not json".utf8).write(
        to: requestsDirectory(root).appendingPathComponent("garbage.json")
    )

    let listed = try await store.listRequests()

    #expect(listed == [older, newer])
}

@Test func choiceQueueIsSeparateFromThePermissionsQueue() async throws {
    // The "own directory, not a kind field" decision made observable: a
    // choice request never leaks into the permissions listing (and the
    // directories don't overlap).
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "req-choice"))

    let permissionsStore = makePermissionsStore(root: root)

    #expect(try await store.listRequests().count == 1)
    #expect(try await permissionsStore.listRequests().isEmpty)
}

// MARK: - respond / awaitResponse round trip (app writes, MCP reads)

@Test func aRespondedIndexReachesTheAwaitingRequester() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    let submitted = request(id: "req-pick", choices: ["a", "b", "c"])
    try await requester.submit(submitted)

    try await store.respond(RespondChoicePayload(id: "req-pick", index: 2))
    let outcome = await requester.awaitResponse(id: "req-pick", timeout: 2, pollInterval: 0.02)

    #expect(outcome == .responded(ChoiceResponse(index: 2)))
    // The answered request left the queue (the card never re-asks it) …
    #expect(try await store.listRequests().isEmpty)
    // … and the consumed response file is gone too (awaitResponse eats it).
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: responsesDirectory(root).path)
    #expect(leftovers.isEmpty)
}

@Test func choiceAwaitResponseTimesOutWhenNobodyAnswers() async throws {
    let (_, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "req-ignored"))

    let outcome = await requester.awaitResponse(id: "req-ignored", timeout: 0.15, pollInterval: 0.02)

    #expect(outcome == .timedOut)
}

@Test func aMalformedChoiceResponseFileIsConsumedAsMalformed() async throws {
    let (_, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "req-torn"))
    try FileManager.default.createDirectory(
        at: responsesDirectory(root), withIntermediateDirectories: true
    )
    try Data("{broken".utf8).write(
        to: responsesDirectory(root).appendingPathComponent("req-torn.json")
    )

    let outcome = await requester.awaitResponse(id: "req-torn", timeout: 2, pollInterval: 0.02)

    #expect(outcome == .malformed)
    // Consumed on first read — a garbage answer can't be re-read into a
    // different selection later.
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: responsesDirectory(root).path)
    #expect(leftovers.isEmpty)
}

// MARK: - withdraw / sweep (cleanup)

@Test func choiceWithdrawRemovesTheRequestAndIsIdempotent() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "req-gone"))

    await requester.withdraw(id: "req-gone")
    await requester.withdraw(id: "req-gone")  // second time: no-op, no throw

    #expect(try await store.listRequests().isEmpty)
}

@Test func choiceSweepRemovesStaleFilesAndKeepsFreshOnes() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "fresh"))
    try await requester.submit(request(id: "stale"))
    // Age the stale one past the sweep window via its filesystem mtime (what
    // sweep judges by — the JSON's requestedAt is not consulted).
    let staleFile = requestsDirectory(root).appendingPathComponent("stale.json")
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: staleFile.path
    )
    let staleResponse = responsesDirectory(root).appendingPathComponent("orphan.json")
    try FileManager.default.createDirectory(
        at: responsesDirectory(root), withIntermediateDirectories: true
    )
    try Data(#"{"index":0}"#.utf8).write(to: staleResponse)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: staleResponse.path
    )

    try await store.sweep()

    #expect(try await store.listRequests().map(\.id) == ["fresh"])
    let responses = try FileManager.default.contentsOfDirectory(atPath: responsesDirectory(root).path)
    #expect(responses.isEmpty)
}
