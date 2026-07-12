import Foundation
import Synchronization
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - Subagent auto-placement
//
// `SessionsViewModel`'s placement rules (basis-group selection, the +1/wrap/
// focus-avoidance candidate walk, the direct-composition split that never
// moves `focusedPaneID`, the append-only fallbacks), the once-only guard
// (`autoPlacementAttempted`), the drag-pending queue (`pendingAutoPlacements`),
// and the generalized `openSubagentTab(_:into:activate:)`'s shared side
// effects — driven the same minimal-kernel way `SessionsTabsTests.swift`/
// `SubagentTabTests.swift` already are.

private func meta(_ id: SessionID) -> SessionMeta {
    SessionMeta(id: id, cwd: "/tmp/gazzo-tests")
}

private func subagentMeta(_ agentID: String, parentSessionID: SessionID) -> SubagentMeta {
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

private let bigEnoughForAnySplit = CGSize(width: 20_000, height: 20_000)

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<400 where !condition() {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

// MARK: - Fixture (same shape as SubagentTabTests.swift's)

private final class NoopSubagentCircuit: SubagentCircuiting, Sendable {
    private let loadCalls = Mutex(0)
    var loadConversationCallCount: Int { loadCalls.withLock { $0 } }

    func watchSubagents(_ kernel: Kernel, _ id: SessionID) async throws {
        // Dispatched via the serial CommandBus (arm-and-launch pattern) —
        // this method itself must return immediately, mirroring
        // SubagentCircuit's own fire-and-forget wrapper
        // (Sources/Circuit/Circuit.swift), or it would permanently block
        // every OTHER dispatched command in the test. The "parked"
        // simulation moves into a detached, unawaited Task.
        Task { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }
    func loadConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {
        loadCalls.withLock { $0 += 1 }
    }
    func watchTranscript(_ kernel: Kernel, _ agentID: SessionID) async throws {
        Task { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }
    func releaseConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {}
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

// MARK: - Rule 1: no leaf holds the parent

@MainActor
@Test func autoOpenSubagentTabDoesNothingWhenTheParentHasNoOpenTabAnywhere() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent")])
    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))
    #expect(model.paneTree.leaves.count == 1)
    #expect(model.openTabs.isEmpty)
    #expect(!model.isSubagentTab("a"))
}

// MARK: - Rule 2: 2+ groups

@MainActor
@Test func ruleTwoAppendsAndActivatesInTheNextGroupWhenItIsNotFocused() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent"), meta("s2")])
    model.openSession("parent")
    let rootPane = model.focusedPaneID
    #expect(model.split(rootPane, edge: .right, availableSize: bigEnoughForAnySplit))
    let rightPane = model.focusedPaneID // split focuses the new pane
    model.openSession("s2") // rightPane group: [s2]
    model.focus(rootPane) // refocus the parent's own pane

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))

    #expect(model.paneTree.group(of: rightPane)?.tabs.contains("a") == true)
    #expect(model.paneTree.group(of: rightPane)?.active == .some("a"))
    #expect(model.focusedPaneID == rootPane) // never moved
}

@MainActor
@Test func ruleTwoWrapsAroundToTheFirstGroupWhenBasisIsTheLastLeaf() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("s0"), meta("s1"), meta("parent")])
    model.openSession("s0")
    let p0 = model.focusedPaneID
    #expect(model.split(p0, edge: .right, availableSize: bigEnoughForAnySplit))
    let p1 = model.focusedPaneID
    model.openSession("s1")
    #expect(model.split(p1, edge: .right, availableSize: bigEnoughForAnySplit))
    let p2 = model.focusedPaneID
    model.openSession("parent") // p2 group: [parent], focused
    #expect(model.paneTree.leaves.map(\.0) == [p0, p1, p2])
    #expect(model.focusedPaneID == p2)

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))

    // basis = p2 (last leaf) — candidate wraps to (2+1)%3 = 0 → p0.
    #expect(model.paneTree.group(of: p0)?.tabs.contains("a") == true)
    #expect(model.paneTree.group(of: p0)?.active == .some("a"))
    #expect(model.focusedPaneID == p2) // untouched
}

@MainActor
@Test func ruleTwoAdvancesPastTheFocusedCandidateToTheNextOne() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent"), meta("s1"), meta("s2")])
    model.openSession("parent")
    let p0 = model.focusedPaneID
    #expect(model.split(p0, edge: .right, availableSize: bigEnoughForAnySplit))
    let p1 = model.focusedPaneID
    model.openSession("s1")
    #expect(model.split(p1, edge: .right, availableSize: bigEnoughForAnySplit))
    let p2 = model.focusedPaneID
    model.openSession("s2")
    #expect(model.paneTree.leaves.map(\.0) == [p0, p1, p2])
    model.focus(p1) // the FIRST candidate (basis+1) is the focused pane

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))

    // basis = p0 (only holder of "parent"). candidate1 = p1 == focused →
    // skip; candidate2 = p2, not focused → land there.
    #expect(model.paneTree.group(of: p2)?.tabs.contains("a") == true)
    #expect(model.paneTree.group(of: p2)?.active == .some("a"))
    #expect(model.paneTree.group(of: p1)?.tabs.contains("a") != true) // never touched
    #expect(model.focusedPaneID == p1) // untouched
}

@MainActor
@Test func ruleTwoAppendsToBasisWithoutActivatingWhenTheOnlyOtherGroupIsFocused() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent"), meta("s2")])
    model.openSession("parent")
    let p0 = model.focusedPaneID
    #expect(model.split(p0, edge: .right, availableSize: bigEnoughForAnySplit))
    let p1 = model.focusedPaneID // split focuses the new pane
    model.openSession("s2") // stays in p1, p1 focused
    #expect(model.focusedPaneID == p1)

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))

    // Only 2 groups, the non-basis one (p1) is focused — every candidate is
    // exhausted, so append to basis (p0) without activating (its active tab,
    // "parent", must stay showing).
    #expect(model.paneTree.group(of: p0)?.tabs.contains("a") == true)
    #expect(model.paneTree.group(of: p0)?.active == .some("parent"))
    #expect(model.focusedPaneID == p1) // untouched
}

// MARK: - Rule 3/4: a single group

@MainActor
@Test func ruleThreeSplitsASingleGroupIntoANewPaneWithoutMovingFocus() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent")])
    model.openSession("parent")
    let rootPane = model.focusedPaneID
    model.noteDetailAreaSize(bigEnoughForAnySplit)

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))

    #expect(model.paneTree.leaves.count == 2)
    #expect(model.focusedPaneID == rootPane) // never moved — the whole point of rule 3's direct composition
    let newLeaf = model.paneTree.leaves.first { $0.0 != rootPane }
    #expect(newLeaf?.1 == TabGroup(tabs: ["a"], active: "a"))
}

@MainActor
@Test func ruleFourAppendsWithoutActivatingWhenCanSplitIsRefused() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent")])
    model.openSession("parent")
    let rootPane = model.focusedPaneID
    model.noteDetailAreaSize(CGSize(width: 10, height: 10)) // far below the split floor

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))

    #expect(model.paneTree.leaves.count == 1) // split refused, no new pane
    #expect(model.paneTree.group(of: rootPane)?.tabs.contains("a") == true)
    #expect(model.paneTree.group(of: rootPane)?.active == .some("parent")) // never replaced
    #expect(model.focusedPaneID == rootPane)
}

@MainActor
@Test func ruleThreeFallsBackToAppendOnlyWhenNoAreaSizeHasEverBeenNoted() {
    // The `initial: true` requirement's mechanism: without
    // `noteDetailAreaSize` ever having been called, `lastKnownAvailableSize`
    // stays nil and the split guard can never pass — regression-testing this
    // at the VM layer, since a `GeometryReader`'s `.onChange(initial:)` isn't
    // itself exercisable from a unit test.
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent")])
    model.openSession("parent")
    let rootPane = model.focusedPaneID

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))

    #expect(model.paneTree.leaves.count == 1)
    #expect(model.paneTree.group(of: rootPane)?.tabs.contains("a") == true)
    #expect(model.paneTree.group(of: rootPane)?.active == .some("parent"))
}

// MARK: - Once-only guard (manual close must not revive)

@MainActor
@Test func onceOnlyGuardPreventsAnAutoOpenedTabFromRevivingAfterTheUserClosesIt() {
    let model = makeModel(circuit: NoopSubagentCircuit(), sessions: [meta("parent")])
    model.openSession("parent")
    let rootPane = model.focusedPaneID
    model.noteDetailAreaSize(bigEnoughForAnySplit)

    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))
    #expect(model.paneTree.leaves.count == 2)
    let newPane = model.paneTree.leaves.first { $0.0 != rootPane }!.0

    model.requestCloseTab("a", in: newPane) // user closes it — group empties, pane collapses
    #expect(model.paneTree.leaves.count == 1)

    // A re-scan (as RootView's `.onChange` would do on the next detection
    // from the same parent) must not revive it.
    model.autoOpenSubagentTab(subagentMeta("a", parentSessionID: "parent"))
    #expect(model.paneTree.leaves.count == 1)
    #expect(!model.isSubagentTab("a"))
}

// MARK: - openSubagentTab(_:into:activate:)'s shared side effects

@MainActor
@Test func openSubagentTabsSideEffectsFireIdenticallyOnManualAndAutoPaths() async {
    let circuit = NoopSubagentCircuit()
    let (model, _) = makeModelAndKernel(circuit: circuit, sessions: [meta("parent")])
    model.openSession("parent")

    model.openSubagentTab(subagentMeta("manual", parentSessionID: "parent"), into: model.focusedPaneID)
    await waitUntil { circuit.loadConversationCallCount >= 1 }
    #expect(model.isSubagentTab("manual"))

    model.noteDetailAreaSize(bigEnoughForAnySplit)
    model.autoOpenSubagentTab(subagentMeta("auto", parentSessionID: "parent"))
    await waitUntil { circuit.loadConversationCallCount >= 2 }
    #expect(model.isSubagentTab("auto"))
    #expect(circuit.loadConversationCallCount == 2)
}

// MARK: - Drag-pending queue

@MainActor
@Test func aSubagentDetectedMidDragIsQueuedAndOnlyPlacedAfterEndSessionDrag() async {
    let (model, kernel) = makeModelAndKernel(circuit: NoopSubagentCircuit(), sessions: [meta("parent")])
    model.openSession("parent")
    let rootPane = model.focusedPaneID
    model.noteDetailAreaSize(bigEnoughForAnySplit)
    model.beginSessionDrag("parent", from: rootPane)

    await kernel.buffer.mutate(SubagentsState.self) {
        $0.addDetected([subagentMeta("a", parentSessionID: "parent")], parentIsStreaming: true)
    }
    model.autoPlaceSubagents() // the RootView `.onChange` conduit, mid-drag

    #expect(model.paneTree.leaves.count == 1) // queued, not placed yet
    #expect(!model.isSubagentTab("a"))

    model.endSessionDrag()

    #expect(model.paneTree.leaves.count == 2) // drained: rule 3's split fired
    #expect(model.isSubagentTab("a"))
}

@MainActor
@Test func aSubagentThatFinishesMidDragIsFilteredAtDrainTime() async {
    let (model, kernel) = makeModelAndKernel(circuit: NoopSubagentCircuit(), sessions: [meta("parent")])
    model.openSession("parent")
    let rootPane = model.focusedPaneID
    model.noteDetailAreaSize(bigEnoughForAnySplit)
    model.beginSessionDrag("parent", from: rootPane)

    await kernel.buffer.mutate(SubagentsState.self) {
        $0.addDetected([subagentMeta("a", parentSessionID: "parent")], parentIsStreaming: true)
    }
    model.autoPlaceSubagents() // queued while still (presumed) running

    // Finishes before the drag actually ends.
    await kernel.buffer.mutate(SubagentsState.self) { $0.runStatus["a"] = .done }

    model.endSessionDrag()

    #expect(model.paneTree.leaves.count == 1) // completion filter caught it at drain time
    #expect(!model.isSubagentTab("a"))
}

// MARK: - Derivation order (simultaneous multi-agent detection)

@MainActor
@Test func subagentIDsOrdersBySessionIDRegardlessOfDetectionOrder() async {
    let (model, kernel) = makeModelAndKernel(
        circuit: NoopSubagentCircuit(), sessions: [meta("parentA"), meta("parentB")]
    )
    // Detect parentB's subagent first, parentA's second — the derivation must
    // still sort by SessionID ("parentA" < "parentB"), not detection order.
    await kernel.buffer.mutate(SubagentsState.self) {
        $0.addDetected([subagentMeta("z", parentSessionID: "parentB")], parentIsStreaming: true)
        $0.addDetected([subagentMeta("a", parentSessionID: "parentA")], parentIsStreaming: true)
    }
    #expect(model.subagentIDs == ["a", "z"])
}

@MainActor
@Test func autoPlaceSubagentsPlacesBothParentsSubagentsWhenBothHaveOpenTabs() async {
    let (model, kernel) = makeModelAndKernel(
        circuit: NoopSubagentCircuit(), sessions: [meta("parentA"), meta("parentB")]
    )
    model.openSession("parentA")
    let pA = model.focusedPaneID
    #expect(model.split(pA, edge: .right, availableSize: bigEnoughForAnySplit))
    model.openSession("parentB")
    model.noteDetailAreaSize(bigEnoughForAnySplit)

    await kernel.buffer.mutate(SubagentsState.self) {
        $0.addDetected([subagentMeta("z", parentSessionID: "parentB")], parentIsStreaming: true)
        $0.addDetected([subagentMeta("a", parentSessionID: "parentA")], parentIsStreaming: true)
    }

    model.autoPlaceSubagents()

    #expect(model.isSubagentTab("a"))
    #expect(model.isSubagentTab("z"))
}
