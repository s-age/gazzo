import Foundation
import Synchronization
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - Subagent-watch re-arm gating
//
// A brand-new session's tab opens optimistically before Claude Code has
// written its native jsonl — `Infrastructure.Subagent.watchSubagents` throws
// `SessionNotFoundError` in that window (see `WatchSubagents.swift`).
// Without an exit-reason gate, `SessionsViewModel`'s reconciler would
// immediately re-arm a fresh `Task` on every reconcile tick for as long as
// the tab stays open — a busy-loop. This proves the gate: a stub
// `Circuit.Subagent.watchSubagents` that always fails is invoked only ONCE
// across several reconcile-triggering events, because `subagentWatchDidFinish`
// settles `SubagentsState.lastExit[id]` and the reconciler's gate reads it.
//
// The stub is wired directly (`Callable.Circuit.Subagent.wire`, a `package`
// surface reachable via plain `import Contract` — no Driver/Infrastructure
// needed) so this test observes ONLY `SessionsViewModel`'s own reconcile
// logic, not any real Circuit pipeline.

private final class CountingFailingSubagentCircuit: SubagentCircuiting, Sendable {
    private let count = Mutex(0)
    var callCount: Int { count.withLock { $0 } }
    struct Boom: Error {}

    func watchSubagents(_ kernel: Kernel, _ id: SessionID) async throws {
        count.withLock { $0 += 1 }
        // Honor the real watchSubagentsPipe/watchManagedSubagents contract:
        // SessionsViewModel observes this watch's end via
        // SubagentsState.generation[id] (armed — a monotonic bump, race-free
        // even for a fast attempt, see awaitSubagentWatchSettled's doc) then
        // .lastExit[id] (settled), not a call return, so a stub simulating a
        // throwing watch must reproduce the real pipe's head effect (bump
        // generation + reset lastExit to nil, atomically) before publishing
        // its failure.
        await kernel.buffer.mutate(SubagentsState.self) {
            $0.generation[id, default: 0] += 1
            $0.lastExit[id] = nil
        }
        await kernel.buffer.mutate(SubagentsState.self) { $0.lastExit[id] = .failed }
        throw Boom()
    }

    // Unreached by this test (it never opens a subagent tab), stubbed only
    // to satisfy the protocol.
    func loadConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {}
    func watchTranscript(_ kernel: Kernel, _ agentID: SessionID) async throws {}
    func releaseConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {}
}

@MainActor
private func makeModel(
    circuit: CountingFailingSubagentCircuit,
    sessions: [SessionMeta]
) -> (model: SessionsViewModel, kernel: Kernel) {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState(sessions: sessions))
    bufferBuilder.allocate(ConversationState())
    bufferBuilder.allocate(ActiveRunsState())
    bufferBuilder.allocate(WatchHandlesState())
    bufferBuilder.allocate(PermissionsState())
    bufferBuilder.allocate(ChoicesState())
    bufferBuilder.allocate(SettingsState())
    bufferBuilder.allocate(SubagentsState())
    let builder = KernelBuilder()
    // Session-file watch stub — a no-op so `watchDidFinish` settles without
    // hanging; this test is only about the SUBAGENT watch's gate.
    builder.register(Callable.Circuit.Sessions.watchSession) { (_: SessionID) in }
    builder.register(Callable.Circuit.Sessions.unwatchSession) { (_: UnwatchSessionPayload) in }
    builder.register(Callable.Circuit.Sessions.loadConversation) { (_: LoadConversationPayload) in }
    Callable.Circuit.Subagent.wire(circuit, into: builder)
    let kernel = builder.build(buffer: bufferBuilder.build())
    return (SessionsViewModel(kernel: kernel), kernel)
}

private func meta(_ id: SessionID) -> SessionMeta {
    SessionMeta(id: id, cwd: "/tmp/gazzo-tests")
}

/// Polls instead of a single fixed sleep — there are several async hops
/// between dispatch and settle (CommandBus enqueue +
/// awaitSubagentWatchSettled's two-phase buffer wait), so a fixed short
/// sleep is more prone to flake under full-suite load than under this
/// file's own isolation.
@MainActor
private func waitUntil(_ condition: () -> Bool, timeoutMs: Int = 2_000) async {
    let attempts = timeoutMs / 5
    for _ in 0..<attempts where !condition() {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

@MainActor
@Test func aSessionWhoseSubagentWatchAlwaysFailsIsNotReArmedOnEveryReconcileTick() async throws {
    let circuit = CountingFailingSubagentCircuit()
    let (model, kernel) = makeModel(circuit: circuit, sessions: [meta("s1")])

    // Opening the tab is itself one reconcile trigger.
    model.openSession("s1")
    // Wait for the FULL settle (SubagentsState.lastExit["s1"] published),
    // not merely "watchSubagents was invoked" (circuit.callCount bumping) —
    // the dispatch + awaitSubagentWatchSettled path leaves a real async gap
    // between the two, and only the buffer settling guarantees
    // SessionsViewModel's own subagentWatchTasks/gate bookkeeping has ALSO
    // caught up — the same signal awaitSubagentWatchSettled itself waits on.
    await waitUntil { kernel.buffer.read(SubagentsState.self).lastExit["s1"] != nil }
    // A short settle margin: awaitSubagentWatchSettled's own Task must still
    // resume (past its buffer-change continuation) and run
    // subagentWatchDidFinish's synchronous bookkeeping — this test's poll
    // and that Task's own wake-up race the SAME buffer mutation, so
    // observing the value is not quite the same instant as the VM's
    // bookkeeping having caught up.
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(circuit.callCount == 1)

    // Fire several MORE reconcile triggers — opening a second tab, and
    // renaming (both call reconcileWatches() internally). Without the gate,
    // each of these would spawn a fresh failing Task for "s1" too.
    model.openSession("s1") // already open — re-focuses, still reconciles
    model.renameSession("s1", to: "renamed")
    try? await Task.sleep(nanoseconds: 100_000_000) // let any errant re-arm land

    #expect(circuit.callCount == 1)
}

@MainActor
@Test func closingAndReopeningTheTabClearsTheGateAndAllowsOneMoreAttempt() async throws {
    let circuit = CountingFailingSubagentCircuit()
    let (model, kernel) = makeModel(circuit: circuit, sessions: [meta("s1")])

    model.openSession("s1")
    await waitUntil { kernel.buffer.read(SubagentsState.self).lastExit["s1"] != nil }
    try? await Task.sleep(nanoseconds: 50_000_000) // settle margin — see the sibling test's doc
    #expect(circuit.callCount == 1)

    // Close then reopen — endWatch() clears lastSubagentWatchExitReason, so
    // the reconciler is allowed exactly one more attempt (still fails, still
    // gated afterward — never an unbounded retry). `requestCloseTab` closes
    // straight away here (the session is never `.streaming`, so there is
    // nothing to confirm).
    model.requestCloseTab("s1")
    model.openSession("s1")
    await waitUntil { circuit.callCount >= 2 }

    #expect(circuit.callCount == 2)
}
