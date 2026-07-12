import Foundation
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - Fixture
//
// The inline `ask_permission` card's logic splits into a pure focus model
// (`ChoiceFocus` — the ←/→/Enter movement rules, no SwiftUI needed) and
// `PermissionsViewModel`'s queue views (per-session slicing for the inline
// card, the unattributed slice for the fallback sheet, the answered-locally
// advance). Both are exercised here against a minimal kernel: allocated
// states plus a recording stub for the one dispatched symbol
// (`Circuit.Permissions.respond`) — no real store, watcher, or process.

@MainActor
private func makeModel(
    sessions: [SessionMeta] = [],
    pending: [PermissionRequest] = [],
    onRespond: (@Sendable (RespondPermissionPayload) -> Void)? = nil
) -> PermissionsViewModel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState(sessions: sessions))
    bufferBuilder.allocate(PermissionsState(pending: pending))
    let builder = KernelBuilder()
    builder.register(Callable.Circuit.Permissions.respond) { (payload: RespondPermissionPayload) in
        onRespond?(payload)
    }
    return PermissionsViewModel(kernel: builder.build(buffer: bufferBuilder.build()))
}

private func request(_ id: String, sessionID: SessionID?, at epoch: TimeInterval = 0) -> PermissionRequest {
    PermissionRequest(
        id: id,
        sessionID: sessionID,
        toolName: "Bash",
        inputJSON: "{}",
        requestedAt: Date(timeIntervalSince1970: epoch)
    )
}

// MARK: - ChoiceFocus (the pure keyboard-movement model)

@Test func choiceFocusStartsOnTheRequestedOptionClampedIntoRange() {
    #expect(ChoiceFocus(count: 2, initialIndex: 0).index == 0)
    #expect(ChoiceFocus(count: 2, initialIndex: 1).index == 1)
    #expect(ChoiceFocus(count: 2, initialIndex: 9).index == 1) // clamped down
    #expect(ChoiceFocus(count: 2, initialIndex: -1).index == 0) // clamped up
}

@Test func choiceFocusMoveNextAdvancesAndClampsAtTheLastOption() {
    var focus = ChoiceFocus(count: 3, initialIndex: 0)
    focus.moveNext()
    #expect(focus.index == 1)
    focus.moveNext()
    #expect(focus.index == 2)
    focus.moveNext() // clamps — never wraps to the opposite end
    #expect(focus.index == 2)
}

@Test func choiceFocusMovePreviousRetreatsAndClampsAtTheFirstOption() {
    var focus = ChoiceFocus(count: 3, initialIndex: 2)
    focus.movePrevious()
    #expect(focus.index == 1)
    focus.movePrevious()
    #expect(focus.index == 0)
    focus.movePrevious() // clamps — never wraps to the opposite end
    #expect(focus.index == 0)
}

@Test func choiceFocusWithASingleOptionNeverMoves() {
    var focus = ChoiceFocus(count: 1)
    focus.moveNext()
    focus.movePrevious()
    #expect(focus.index == 0)
}

// MARK: - Per-session queue slicing (the inline card's view of the queue)

@MainActor
@Test func currentInASessionIsItsOldestPendingRequestOnly() {
    let model = makeModel(pending: [
        request("r1", sessionID: "s1", at: 0),
        request("r2", sessionID: "s2", at: 1),
        request("r3", sessionID: "s1", at: 2),
        request("r4", sessionID: nil, at: 3), // unattributed — never inline
    ])
    #expect(model.current(in: "s1")?.id == "r1")
    #expect(model.current(in: "s2")?.id == "r2")
    #expect(model.current(in: "s3") == nil)
}

@MainActor
@Test func queuedCountInASessionCountsOnlyThatSessionsRemainder() {
    let model = makeModel(pending: [
        request("r1", sessionID: "s1", at: 0),
        request("r2", sessionID: "s1", at: 1),
        request("r3", sessionID: "s2", at: 2),
        request("r4", sessionID: nil, at: 3),
    ])
    #expect(model.queuedCount(in: "s1") == 1) // r2 waits behind r1
    #expect(model.queuedCount(in: "s2") == 0) // r3 is current, nothing queued
    #expect(model.queuedCount(in: "s3") == 0)
}

// MARK: - The verdict: dispatch, immediate advance, dedupe

@MainActor
@Test func respondDispatchesTheVerdictPayloadToTheCircuit() async {
    let (stream, continuation) = AsyncStream.makeStream(of: RespondPermissionPayload.self)
    let pending = [request("r1", sessionID: "s1")]
    let model = makeModel(pending: pending) { continuation.yield($0) }
    model.respond(pending[0], approved: true)
    var received = stream.makeAsyncIterator()
    #expect(await received.next() == RespondPermissionPayload(id: "r1", approved: true))
}

@MainActor
@Test func answeringAdvancesTheSessionsCardToTheNextRequestBeforeTheBufferSettles() {
    // The respond stub never mutates PermissionsState (the real pipeline
    // does, asynchronously) — the card must advance anyway, off the local
    // answered markers, so there is no flicker window showing r1 again.
    let pending = [
        request("r1", sessionID: "s1", at: 0),
        request("r2", sessionID: "s1", at: 1),
    ]
    let model = makeModel(pending: pending)
    model.respond(pending[0], approved: false)
    #expect(model.current(in: "s1")?.id == "r2")
    #expect(model.queuedCount(in: "s1") == 0)
    model.respond(pending[1], approved: true)
    #expect(model.current(in: "s1") == nil)
}

@MainActor
@Test func aDoubleAnswerDispatchesTheVerdictOnlyOnce() async {
    // Fire-and-forget dedupe (arch-presentation): a re-render between the
    // dispatch and the buffer settling must not answer twice. The CommandBus
    // is serial FIFO, so if the duplicate had dispatched, it would arrive
    // before the sentinel r2 answer.
    let (stream, continuation) = AsyncStream.makeStream(of: RespondPermissionPayload.self)
    let pending = [
        request("r1", sessionID: "s1", at: 0),
        request("r2", sessionID: "s1", at: 1),
    ]
    let model = makeModel(pending: pending) { continuation.yield($0) }
    model.respond(pending[0], approved: true)
    model.respond(pending[0], approved: false) // duplicate — swallowed
    model.respond(pending[1], approved: false) // sentinel
    var received = stream.makeAsyncIterator()
    #expect(await received.next()?.id == "r1")
    #expect(await received.next()?.id == "r2") // no duplicate in between
}

// MARK: - The unattributed fallback (RootView's remaining sheet)

@MainActor
@Test func theFallbackSheetOnlySeesUnattributedRequests() {
    let model = makeModel(
        sessions: [SessionMeta(id: "s1", cwd: "/tmp/gazzo-tests")],
        pending: [
            request("r1", sessionID: "s1", at: 0), // managed — inline card's
            request("r2", sessionID: "not-managed", at: 1), // attributed — its tab's (even if unmanaged)
            request("r3", sessionID: nil, at: 2),
            request("r4", sessionID: nil, at: 3),
        ]
    )
    #expect(model.unattributedCurrent?.id == "r3")
    #expect(model.unattributedQueuedCount == 1) // r4 waits behind r3
}

@MainActor
@Test func answeringTheFallbackRequestAdvancesToTheNextUnattributedOne() {
    let pending = [
        request("r1", sessionID: nil, at: 0),
        request("r2", sessionID: nil, at: 1),
    ]
    let model = makeModel(pending: pending)
    model.respond(pending[0], approved: false)
    #expect(model.unattributedCurrent?.id == "r2")
    model.respond(pending[1], approved: false)
    #expect(model.unattributedCurrent == nil)
}
