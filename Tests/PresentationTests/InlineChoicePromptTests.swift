import Foundation
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - Fixture
//
// `ChoicesViewModel`'s queue views (per-session slicing for the inline card,
// the unattributed slice for the fallback sheet, the answered-locally
// advance) exercised against a minimal kernel: allocated states plus a
// recording stub for the one dispatched symbol (`Circuit.Choices.respond`) —
// no real store, watcher, or process. Mirror of
// `InlinePermissionPromptTests`; the shared `ChoiceFocus` movement model is
// already covered there.

@MainActor
private func makeModel(
    sessions: [SessionMeta] = [],
    pending: [ChoiceRequest] = [],
    onRespond: (@Sendable (RespondChoicePayload) -> Void)? = nil
) -> ChoicesViewModel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState(sessions: sessions))
    bufferBuilder.allocate(ChoicesState(pending: pending))
    let builder = KernelBuilder()
    builder.register(Callable.Circuit.Choices.respond) { (payload: RespondChoicePayload) in
        onRespond?(payload)
    }
    return ChoicesViewModel(kernel: builder.build(buffer: bufferBuilder.build()))
}

private func request(
    _ id: String, sessionID: SessionID?, choices: [String] = ["a", "b"], at epoch: TimeInterval = 0
) -> ChoiceRequest {
    ChoiceRequest(
        id: id,
        sessionID: sessionID,
        question: "Which?",
        choices: choices,
        requestedAt: Date(timeIntervalSince1970: epoch)
    )
}

// MARK: - Per-session queue slicing (the inline card's view of the queue)

@MainActor
@Test func choiceCurrentInASessionIsItsOldestPendingRequestOnly() {
    let model = makeModel(pending: [
        request("q1", sessionID: "s1", at: 0),
        request("q2", sessionID: "s2", at: 1),
        request("q3", sessionID: "s1", at: 2),
        request("q4", sessionID: nil, at: 3), // unattributed — never inline
    ])
    #expect(model.current(in: "s1")?.id == "q1")
    #expect(model.current(in: "s2")?.id == "q2")
    #expect(model.current(in: "s3") == nil)
}

@MainActor
@Test func choiceQueuedCountInASessionCountsOnlyThatSessionsRemainder() {
    let model = makeModel(pending: [
        request("q1", sessionID: "s1", at: 0),
        request("q2", sessionID: "s1", at: 1),
        request("q3", sessionID: "s2", at: 2),
        request("q4", sessionID: nil, at: 3),
    ])
    #expect(model.queuedCount(in: "s1") == 1) // q2 waits behind q1
    #expect(model.queuedCount(in: "s2") == 0) // q3 is current, nothing queued
    #expect(model.queuedCount(in: "s3") == 0)
}

// MARK: - The pick: dispatch, immediate advance, dedupe, bounds

@MainActor
@Test func respondDispatchesThePickedIndexToTheCircuit() async {
    let (stream, continuation) = AsyncStream.makeStream(of: RespondChoicePayload.self)
    let pending = [request("q1", sessionID: "s1", choices: ["x", "y", "z"])]
    let model = makeModel(pending: pending) { continuation.yield($0) }
    model.respond(pending[0], index: 2)
    var received = stream.makeAsyncIterator()
    #expect(await received.next() == RespondChoicePayload(id: "q1", index: 2))
}

@MainActor
@Test func answeringAdvancesTheSessionsCardBeforeTheBufferSettles() {
    // The respond stub never mutates ChoicesState (the real pipeline does,
    // asynchronously) — the card must advance anyway, off the local answered
    // markers, so there is no flicker window showing q1 again.
    let pending = [
        request("q1", sessionID: "s1", at: 0),
        request("q2", sessionID: "s1", at: 1),
    ]
    let model = makeModel(pending: pending)
    model.respond(pending[0], index: 0)
    #expect(model.current(in: "s1")?.id == "q2")
    #expect(model.queuedCount(in: "s1") == 0)
    model.respond(pending[1], index: 1)
    #expect(model.current(in: "s1") == nil)
}

@MainActor
@Test func aDoublePickDispatchesTheSelectionOnlyOnce() async {
    // Fire-and-forget dedupe (arch-presentation): a re-render between the
    // dispatch and the buffer settling must not answer twice. The CommandBus
    // is serial FIFO, so if the duplicate had dispatched, it would arrive
    // before the sentinel q2 answer.
    let (stream, continuation) = AsyncStream.makeStream(of: RespondChoicePayload.self)
    let pending = [
        request("q1", sessionID: "s1", at: 0),
        request("q2", sessionID: "s1", at: 1),
    ]
    let model = makeModel(pending: pending) { continuation.yield($0) }
    model.respond(pending[0], index: 0)
    model.respond(pending[0], index: 1) // duplicate — swallowed
    model.respond(pending[1], index: 0) // sentinel
    var received = stream.makeAsyncIterator()
    #expect(await received.next()?.id == "q1")
    #expect(await received.next()?.id == "q2") // no duplicate in between
}

@MainActor
@Test func anOutOfRangeIndexIsNeverDispatched() async {
    // The VM's guard is the UI-side bound check (the server re-validates
    // against its own in-flight call — defense in both processes). FIFO
    // sentinel proves the bad pick dispatched nothing.
    let (stream, continuation) = AsyncStream.makeStream(of: RespondChoicePayload.self)
    let pending = [
        request("q1", sessionID: "s1", choices: ["a", "b"], at: 0),
        request("q2", sessionID: "s1", at: 1),
    ]
    let model = makeModel(pending: pending) { continuation.yield($0) }
    model.respond(pending[0], index: 2) // out of range — refused
    #expect(model.current(in: "s1")?.id == "q1") // not answered either
    model.respond(pending[1], index: 0) // sentinel
    var received = stream.makeAsyncIterator()
    #expect(await received.next()?.id == "q2")
}

// MARK: - The unattributed fallback (RootView's choice sheet)

@MainActor
@Test func theChoiceFallbackSheetOnlySeesUnattributedRequests() {
    let model = makeModel(
        sessions: [SessionMeta(id: "s1", cwd: "/tmp/gazzo-tests")],
        pending: [
            request("q1", sessionID: "s1", at: 0), // managed — inline card's
            request("q2", sessionID: "not-managed", at: 1), // attributed — its tab's
            request("q3", sessionID: nil, at: 2),
            request("q4", sessionID: nil, at: 3),
        ]
    )
    #expect(model.unattributedCurrent?.id == "q3")
    #expect(model.unattributedQueuedCount == 1) // q4 waits behind q3
}

@MainActor
@Test func answeringTheFallbackChoiceAdvancesToTheNextUnattributedOne() {
    let pending = [
        request("q1", sessionID: nil, at: 0),
        request("q2", sessionID: nil, at: 1),
    ]
    let model = makeModel(pending: pending)
    model.respond(pending[0], index: 0)
    #expect(model.unattributedCurrent?.id == "q2")
    model.respond(pending[1], index: 1)
    #expect(model.unattributedCurrent == nil)
}
