import Foundation
import Synchronization
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - Subagent tabs
//
// `SessionsViewModel`'s subagent-tab machinery — `subagentTabs` registry
// open/close, `tabTitle`/`status(of:)`'s subagent branches, managed-session
// non-interference, the `openSubagentTab` dedupe gate, `reconcileWatches`'s
// subagent-transcript OR-branch (arm ownership + the busy-loop gate), and the
// `Circuit.Subagent.releaseConversation` tab-close cleanup dispatch — driven
// entirely by the VM's package/internal surface plus buffer reads, the same
// minimal-kernel style `SessionsTabsTests.swift`/`SubagentWatchGateTests.swift`
// already use.

private func subagentMeta(_ agentID: String, parentSessionID: SessionID = "parent") -> SubagentMeta {
    SubagentMeta(
        agentID: agentID,
        parentSessionID: parentSessionID,
        agentType: "general-purpose",
        description: "Investigate the flaky test",
        toolUseID: "toolu_\(agentID)",
        spawnDepth: 0,
        transcriptPath: "/tmp/project/\(parentSessionID)/subagents/agent-\(agentID).jsonl"
    )
}

private func meta(_ id: SessionID) -> SessionMeta {
    SessionMeta(id: id, cwd: "/tmp/gazzo-tests")
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<400 where !condition() {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

// MARK: - Fixture: a no-op subagent circuit (opening/closing tabs succeeds quietly)

private final class NoopSubagentCircuit: SubagentCircuiting, Sendable {
    private let loadCalls = Mutex(0)
    private let releaseCalls = Mutex<[SessionID]>([])
    var loadConversationCallCount: Int { loadCalls.withLock { $0 } }
    var releasedAgentIDs: [SessionID] { releaseCalls.withLock { $0 } }

    func watchSubagents(_ kernel: Kernel, _ id: SessionID) async throws {
        // Dispatched via the serial CommandBus (arm-and-launch pattern) —
        // this method itself must return immediately, mirroring
        // SubagentCircuit's own fire-and-forget wrapper
        // (Sources/Circuit/Circuit.swift), or it would permanently block
        // every OTHER dispatched command in the test. The "parked"
        // simulation moves into a detached, unawaited Task.
        Task { try? await Task.sleep(nanoseconds: 3_600_000_000_000) } // never settles in these tests
    }

    func loadConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {
        loadCalls.withLock { $0 += 1 }
    }

    func watchTranscript(_ kernel: Kernel, _ agentID: SessionID) async throws {
        Task { try? await Task.sleep(nanoseconds: 3_600_000_000_000) } // never settles in these tests
    }

    func releaseConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {
        releaseCalls.withLock { $0.append(agentID) }
    }
}

@MainActor
private func makeModelAndKernel(
    circuit: NoopSubagentCircuit, sessions: [SessionMeta] = []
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
    builder.register(Callable.Circuit.Sessions.loadConversation) { (_: LoadConversationPayload) in }
    builder.register(Callable.Circuit.Sessions.watchSession) { (_: SessionID) in }
    builder.register(Callable.Circuit.Sessions.unwatchSession) { (_: UnwatchSessionPayload) in }
    Callable.Circuit.Subagent.wire(circuit, into: builder)
    let kernel = builder.build(buffer: bufferBuilder.build())
    return (SessionsViewModel(kernel: kernel), kernel)
}

@MainActor
private func makeModel(circuit: NoopSubagentCircuit, sessions: [SessionMeta] = []) -> SessionsViewModel {
    makeModelAndKernel(circuit: circuit, sessions: sessions).model
}

// MARK: - Registry open/close + title resolution

@MainActor
@Test func openSubagentTabRegistersOpensAndFocusesTheTab() {
    let model = makeModel(circuit: NoopSubagentCircuit())
    let sub = subagentMeta("a")
    model.openSubagentTab(sub)
    #expect(model.openTabs == ["a"])
    #expect(model.focusedSessionID == "a")
    #expect(model.isSubagentTab("a"))
}

@MainActor
@Test func isSubagentTabIsFalseForAManagedSessionAndForAnUnopenedID() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("s1")])
    model.openSession("s1")
    #expect(!model.isSubagentTab("s1"))
    #expect(!model.isSubagentTab("never-opened"))
}

@MainActor
@Test func tabTitleForASubagentTabIsItsDescriptionFallingBackToAgentType() {
    let model = makeModel(circuit: NoopSubagentCircuit())
    model.openSubagentTab(subagentMeta("a"))
    #expect(model.tabTitle(for: "a") == "Investigate the flaky test")

    let blank = SubagentMeta(
        agentID: "b", parentSessionID: "parent", agentType: "general-purpose",
        description: "", toolUseID: "toolu_b", spawnDepth: 0, transcriptPath: "/tmp/agent-b.jsonl"
    )
    model.openSubagentTab(blank)
    #expect(model.tabTitle(for: "b") == "general-purpose")
}

// MARK: - status(of:) mapping

@MainActor
@Test func statusOfASubagentTabMapsRunningAndDoneFromSubagentsState() async {
    let (model, kernel) = makeModelAndKernel(circuit: NoopSubagentCircuit())
    let sub = subagentMeta("a")
    model.openSubagentTab(sub)
    #expect(model.status(of: "a") == nil) // never detected yet — no SubagentsState entry

    await kernel.buffer.mutate(SubagentsState.self) { $0.runStatus["a"] = .running }
    #expect(model.status(of: "a") == .streaming)

    await kernel.buffer.mutate(SubagentsState.self) { $0.runStatus["a"] = .done }
    #expect(model.status(of: "a") == .done(nil))
}

@MainActor
@Test func statusOfAManagedSessionIsUnaffectedBySubagentTabsBeingOpen() async {
    let (model, kernel) = makeModelAndKernel(circuit: NoopSubagentCircuit(), sessions: [meta("s1")])
    model.openSession("s1")
    model.openSubagentTab(subagentMeta("a"))
    await kernel.buffer.mutate(SubagentsState.self) { $0.runStatus["a"] = .running }
    // A managed id is never looked up in SubagentsState — untouched by a
    // subagent tab (even a same-buffer one) being open alongside it.
    #expect(model.status(of: "s1") == nil)
}

// MARK: - openSubagentTab's dedupe gate

@MainActor
@Test func openSubagentTabDispatchesLoadConversationOnlyOnceEvenWhenReopened() async {
    let circuit = NoopSubagentCircuit()
    let model = makeModel(circuit: circuit)
    let sub = subagentMeta("a")
    model.openSubagentTab(sub)
    model.openSubagentTab(sub) // already open — re-focuses, must not re-dispatch
    await waitUntil { circuit.loadConversationCallCount >= 1 }
    try? await Task.sleep(nanoseconds: 50_000_000) // let any errant second dispatch land
    #expect(circuit.loadConversationCallCount == 1)
}

// MARK: - reconcileWatches owns arming + the busy-loop gate

private final class CountingFailingWatchTranscriptCircuit: SubagentCircuiting, Sendable {
    private let count = Mutex(0)
    var callCount: Int { count.withLock { $0 } }
    struct Boom: Error {}

    func watchSubagents(_ kernel: Kernel, _ id: SessionID) async throws {
        // Dispatched via the serial CommandBus (arm-and-launch pattern) —
        // see the identical comment on NoopSubagentCircuit above.
        Task { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }
    func loadConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {}
    func watchTranscript(_ kernel: Kernel, _ agentID: SessionID) async throws {
        count.withLock { $0 += 1 }
        throw Boom()
    }
    func releaseConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {}
}

@MainActor
private func makeGatedModel(circuit: CountingFailingWatchTranscriptCircuit) -> SessionsViewModel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState())
    bufferBuilder.allocate(ConversationState())
    bufferBuilder.allocate(ActiveRunsState())
    bufferBuilder.allocate(WatchHandlesState())
    bufferBuilder.allocate(PermissionsState())
    bufferBuilder.allocate(ChoicesState())
    bufferBuilder.allocate(SettingsState())
    bufferBuilder.allocate(SubagentsState())
    let builder = KernelBuilder()
    builder.register(Callable.Circuit.Sessions.loadConversation) { (_: LoadConversationPayload) in }
    builder.register(Callable.Circuit.Sessions.watchSession) { (_: SessionID) in }
    builder.register(Callable.Circuit.Sessions.unwatchSession) { (_: UnwatchSessionPayload) in }
    Callable.Circuit.Subagent.wire(circuit, into: builder)
    let kernel = builder.build(buffer: bufferBuilder.build())
    return SessionsViewModel(kernel: kernel)
}

/// Pins two things at once: (1) `openSubagentTab` does not arm
/// `watchTranscript` directly — it only ever calls `reconcileWatches()`, so
/// the SAME reconciler tick that a failing watch's own completion re-triggers
/// is what would busy-loop without the gate; (2) the
/// `WatchHandlesState`-backed allow-list actually blocks that re-arm, the
/// `SubagentWatchGateTests.swift` shape applied to the transcript watch.
@MainActor
@Test func aSubagentTabWhoseTranscriptWatchAlwaysFailsIsNotReArmedOnEveryReconcileTick() async {
    let circuit = CountingFailingWatchTranscriptCircuit()
    let model = makeGatedModel(circuit: circuit)
    let sub = subagentMeta("a")

    model.openSubagentTab(sub)
    await waitUntil { circuit.callCount >= 1 }
    try? await Task.sleep(nanoseconds: 100_000_000)
    #expect(circuit.callCount == 1)

    // Re-opening the same (still-open) tab triggers reconcileWatches again —
    // without the gate this would spawn a second failing Task.
    model.openSubagentTab(sub)
    try? await Task.sleep(nanoseconds: 100_000_000)
    #expect(circuit.callCount == 1)
}

// MARK: - Tab close: registry cleanup + Circuit.Subagent.releaseConversation

@MainActor
@Test func closingASubagentTabDispatchesReleaseConversationForItsOwnAgentID() async {
    let circuit = NoopSubagentCircuit()
    let model = makeModel(circuit: circuit)
    model.openSubagentTab(subagentMeta("a"))
    model.requestCloseTab("a")
    await waitUntil { circuit.releasedAgentIDs.contains("a") }
    #expect(circuit.releasedAgentIDs == ["a"])
    #expect(!model.isSubagentTab("a"))
    #expect(model.openTabs.isEmpty)
}

@MainActor
@Test func reopeningASubagentTabAfterItWasClosedDispatchesLoadConversationAgain() async {
    let circuit = NoopSubagentCircuit()
    let model = makeModel(circuit: circuit)
    let sub = subagentMeta("a")
    model.openSubagentTab(sub)
    await waitUntil { circuit.loadConversationCallCount >= 1 }
    model.requestCloseTab("a")
    await waitUntil { circuit.releasedAgentIDs.contains("a") }
    model.openSubagentTab(sub)
    await waitUntil { circuit.loadConversationCallCount >= 2 }
    #expect(circuit.loadConversationCallCount == 2)
}
