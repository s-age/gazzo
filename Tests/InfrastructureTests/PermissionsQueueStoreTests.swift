import Foundation
import Testing
import Contract
import Infrastructure

// MARK: - Fixtures
//
// Both surfaces of the shared permissions queue — the app side
// (`PermissionsStoring` via `makePermissionsStore(root:)`) and the MCP side
// (`PermissionsRequesting` via `makePermissionsRequester(root:)`) — built
// over one per-test temp root, exactly the two-process topology in
// production (two instances, one directory). Never the real `~/.gazzo`.

private func makeTempQueue() throws -> (
    store: any PermissionsStoring, requester: any PermissionsRequesting, root: URL
) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-permissions-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (makePermissionsStore(root: root), makePermissionsRequester(root: root), root)
}

/// Whole-second epoch — `.iso8601` has no fractional seconds, so a sub-second
/// `Date` would lose precision round-tripping (not what these tests probe).
private func request(
    id: String = UUID().uuidString,
    sessionID: SessionID? = "session-1",
    toolName: String = "Bash",
    inputJSON: String = #"{"command":"ls"}"#,
    at epoch: TimeInterval = 1_750_000_000
) -> PermissionRequest {
    PermissionRequest(
        id: id, sessionID: sessionID, toolName: toolName,
        inputJSON: inputJSON, requestedAt: Date(timeIntervalSince1970: epoch)
    )
}

private func requestsDirectory(_ root: URL) -> URL {
    root.appendingPathComponent("permissions/requests", isDirectory: true)
}

private func responsesDirectory(_ root: URL) -> URL {
    root.appendingPathComponent("permissions/responses", isDirectory: true)
}

// MARK: - submit / listRequests round trip (MCP writes, app reads)

@Test func submitThenListRequestsRoundTripsEveryField() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    let submitted = request(id: "req-1")

    try await requester.submit(submitted)
    let listed = try await store.listRequests()

    #expect(listed == [submitted])
}

@Test func listRequestsIsOldestFirstAndSkipsMalformedFiles() async throws {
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

@Test func listRequestsIsEmptyForAFreshRoot() async throws {
    let (store, _, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(try await store.listRequests().isEmpty)
}

// MARK: - respond / awaitResponse round trip (app writes, MCP reads)

@Test func anApprovedRespondReachesTheAwaitingRequesterAsAllow() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    let submitted = request(id: "req-allow")
    try await requester.submit(submitted)

    try await store.respond(RespondPermissionPayload(id: "req-allow", approved: true))
    let outcome = await requester.awaitResponse(id: "req-allow", timeout: 2, pollInterval: 0.02)

    #expect(outcome == .responded(PermissionResponse(behavior: .allow, message: nil)))
    // The answered request left the queue (the dialog never re-prompts it) …
    #expect(try await store.listRequests().isEmpty)
    // … and the consumed response file is gone too (awaitResponse eats it).
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: responsesDirectory(root).path)
    #expect(leftovers.isEmpty)
}

@Test func aDeniedRespondCarriesTheStandardDenyMessage() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "req-deny"))

    try await store.respond(RespondPermissionPayload(id: "req-deny", approved: false))
    let outcome = await requester.awaitResponse(id: "req-deny", timeout: 2, pollInterval: 0.02)

    guard case .responded(let response) = outcome else {
        Issue.record("expected .responded, got \(outcome)")
        return
    }
    #expect(response.behavior == .deny)
    #expect(response.message?.isEmpty == false)
}

@Test func awaitResponseTimesOutWhenNobodyAnswers() async throws {
    let (_, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "req-ignored"))

    let outcome = await requester.awaitResponse(id: "req-ignored", timeout: 0.15, pollInterval: 0.02)

    #expect(outcome == .timedOut)
}

@Test func aMalformedResponseFileIsConsumedAsMalformedNeverAllow() async throws {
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
    // different verdict later.
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: responsesDirectory(root).path)
    #expect(leftovers.isEmpty)
}

// MARK: - withdraw / sweep (cleanup)

@Test func withdrawRemovesTheRequestAndIsIdempotent() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "req-gone"))

    await requester.withdraw(id: "req-gone")
    await requester.withdraw(id: "req-gone")  // second time: no-op, no throw

    #expect(try await store.listRequests().isEmpty)
}

@Test func sweepRemovesStaleFilesAndKeepsFreshOnes() async throws {
    let (store, requester, root) = try makeTempQueue()
    defer { try? FileManager.default.removeItem(at: root) }
    try await requester.submit(request(id: "fresh"))
    try await requester.submit(request(id: "stale"))
    // Age the stale one past the sweep window via its filesystem mtime (what
    // sweep judges by — the JSON's requestedAt is not consulted, so a clock
    // oddity inside a file can't shield it).
    let staleFile = requestsDirectory(root).appendingPathComponent("stale.json")
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: staleFile.path
    )
    let staleResponse = responsesDirectory(root).appendingPathComponent("orphan.json")
    try FileManager.default.createDirectory(
        at: responsesDirectory(root), withIntermediateDirectories: true
    )
    try Data(#"{"behavior":"allow"}"#.utf8).write(to: staleResponse)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: staleResponse.path
    )

    try await store.sweep()

    #expect(try await store.listRequests().map(\.id) == ["fresh"])
    let responses = try FileManager.default.contentsOfDirectory(atPath: responsesDirectory(root).path)
    #expect(responses.isEmpty)
}
