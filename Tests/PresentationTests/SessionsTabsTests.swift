import Foundation
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - Fixture
//
// `SessionsViewModel`'s tab logic (open/close/activate ordering, the
// streaming-close guard, the permission-badge auto-open) is driven entirely
// by its package/internal surface plus buffer reads, so a minimal kernel —
// allocated states, and stub handlers only for the symbols the exercised
// paths touch — covers it without any real store or process. A "live run"
// is seeded as an `ActiveRunsState` handle (`runs:`) — that is `canStop`'s
// truth; the stop stub emulates the real saga's buffer effects
// (settle(.stopped) + entry clear) so a dispatched stop is observable.

@MainActor
private func makeModelAndKernel(
    sessions: [SessionMeta] = [],
    status: [SessionID: RunStatus] = [:],
    runs: [SessionID: StreamHandle] = [:],
    pending: [PermissionRequest] = [],
    pendingChoices: [ChoiceRequest] = []
) -> (model: SessionsViewModel, kernel: Kernel) {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState(sessions: sessions))
    bufferBuilder.allocate(ConversationState(status: status))
    bufferBuilder.allocate(ActiveRunsState(handles: runs))
    bufferBuilder.allocate(WatchHandlesState())
    bufferBuilder.allocate(PermissionsState(pending: pending))
    bufferBuilder.allocate(ChoicesState(pending: pendingChoices))
    bufferBuilder.allocate(SubagentsState())
    let builder = KernelBuilder()
    // Parked stub: never returns until the per-session Task is cancelled —
    // stands in for a stream loop mid-prompt.
    builder.register(Callable.Circuit.Agent.resume) { (_: ResumeAgentPayload) in
        try await Task.sleep(nanoseconds: 3_600_000_000_000)
    }
    // Saga-shaped stop stub: the same buffer effects the real stopAgent pipe
    // publishes, minus the child process.
    builder.register(Callable.Circuit.Agent.stop) { (kernel: Kernel, id: SessionID) async throws -> Void in
        await kernel.buffer.mutate(ConversationState.self) { $0.settle(.stopped, for: id) }
        await kernel.buffer.mutate(ActiveRunsState.self) { $0.end(id) }
    }
    // No-op stub: tab opening dispatches hydration for managed ids; the
    // pipeline itself is WiringTests territory.
    builder.register(Callable.Circuit.Sessions.loadConversation) { (_: LoadConversationPayload) in }
    // No-op stub: opening a tab also reconciles a per-tab watch Task — the
    // watch loop itself is WiringTests/InfrastructureTests territory; here it
    // only needs to return so `watchDidFinish` can settle
    // `lastWatchExitReason` without hanging.
    builder.register(Callable.Circuit.Sessions.watchSession) { (_: SessionID) in }
    builder.register(Callable.Circuit.Sessions.unwatchSession) { (_: UnwatchSessionPayload) in }
    let kernel = builder.build(buffer: bufferBuilder.build())
    return (SessionsViewModel(kernel: kernel), kernel)
}

@MainActor
private func makeModel(
    sessions: [SessionMeta] = [],
    status: [SessionID: RunStatus] = [:],
    runs: [SessionID: StreamHandle] = [:],
    pending: [PermissionRequest] = [],
    pendingChoices: [ChoiceRequest] = []
) -> SessionsViewModel {
    makeModelAndKernel(
        sessions: sessions, status: status, runs: runs,
        pending: pending, pendingChoices: pendingChoices
    ).model
}

/// A dispatched stop is fire-and-forget — poll the observable state it
/// settles instead of racing it.
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<400 where !condition() {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

private func meta(_ id: SessionID) -> SessionMeta {
    SessionMeta(id: id, cwd: "/tmp/gazzo-tests")
}

private let submission = ComposerSubmission(
    prompt: "follow up",
    name: nil,
    options: LaunchOptions(),
    directive: ComposerDirective()
)

// MARK: - Opening and focusing

@MainActor
@Test func openingASessionAppendsATabAndFocusesIt() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    #expect(model.openTabs == ["s1", "s2"])
    #expect(model.focusedSessionID == "s2")
}

@MainActor
@Test func reopeningAnOpenSessionOnlyFocusesItNeverDuplicatesTheTab() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    model.openSession("s1")
    #expect(model.openTabs == ["s1", "s2"])
    #expect(model.focusedSessionID == "s1")
}

@MainActor
@Test func activatingAnUnopenedIDIsIgnoredOpeningIsOpenSessionsJob() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    model.activateTab("never-opened")
    #expect(model.focusedSessionID == "s1")
    #expect(model.openTabs == ["s1"])
}

@MainActor
@Test func beginNewSessionFocusesThePlusTabWithoutClosingAnything() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    model.beginNewSession()
    #expect(model.focusedSessionID == nil)
    #expect(model.openTabs == ["s1"])
}

// MARK: - Closing (non-streaming: immediate)

@MainActor
@Test func closingTheFocusedTabFocusesTheTabThatSlidIntoItsSlot() {
    let model = makeModel(sessions: [meta("s1"), meta("s2"), meta("s3")])
    model.openSession("s1")
    model.openSession("s2")
    model.openSession("s3")
    model.activateTab("s2")
    model.requestCloseTab("s2")
    #expect(model.pendingCloseID == nil) // no run to stop — closes immediately
    #expect(model.openTabs == ["s1", "s3"])
    #expect(model.focusedSessionID == "s3")
}

@MainActor
@Test func closingTheLastFocusedTabFallsBackToItsLeftNeighbor() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    model.requestCloseTab("s2")
    #expect(model.openTabs == ["s1"])
    #expect(model.focusedSessionID == "s1")
}

@MainActor
@Test func closingTheOnlyTabLandsOnTheNewSessionTab() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    model.requestCloseTab("s1")
    #expect(model.openTabs.isEmpty)
    #expect(model.focusedSessionID == nil)
}

@MainActor
@Test func closingABackgroundTabKeepsTheFocusedTab() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    model.requestCloseTab("s1")
    #expect(model.openTabs == ["s2"])
    #expect(model.focusedSessionID == "s2")
}

@MainActor
@Test func closingANeverOpenedIDIsANoOp() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    model.requestCloseTab("never-opened")
    #expect(model.openTabs == ["s1"])
    #expect(model.pendingCloseID == nil)
}

// MARK: - The streaming-close guard (stop-and-close confirmation)

@MainActor
@Test func closingAMidPromptTabDemandsTheStopConfirmationInsteadOfClosing() {
    let model = makeModel(
        sessions: [meta("s1")], status: ["s1": .streaming], runs: ["s1": StreamHandle()]
    )
    model.openSession("s1")
    #expect(model.canStop("s1"))
    model.requestCloseTab("s1")
    #expect(model.pendingCloseID == "s1")
    #expect(model.openTabs == ["s1"]) // still open — nothing closed yet
}

@MainActor
@Test func confirmingStopAndCloseStopsTheRunThenClosesTheTab() async {
    let (model, kernel) = makeModelAndKernel(
        sessions: [meta("s1")], status: ["s1": .streaming], runs: ["s1": StreamHandle()]
    )
    model.openSession("s1")
    model.requestCloseTab("s1")
    model.confirmStopAndCloseTab()
    #expect(model.pendingCloseID == nil)
    #expect(model.openTabs.isEmpty)
    #expect(model.focusedSessionID == nil)
    // The stop is a dispatched saga (fire-and-forget) — wait for the stubbed
    // saga to settle the buffer instead of racing it.
    await waitUntil { !model.canStop("s1") }
    #expect(!model.canStop("s1")) // the ActiveRuns handle is gone — run stopped
    #expect(kernel.buffer.read(ConversationState.self).status["s1"] == .stopped)
}

@MainActor
@Test func cancellingTheCloseKeepsTheTabOpenAndTheRunAlive() {
    let model = makeModel(
        sessions: [meta("s1")], status: ["s1": .streaming], runs: ["s1": StreamHandle()]
    )
    model.openSession("s1")
    model.requestCloseTab("s1")
    model.cancelCloseTab()
    #expect(model.pendingCloseID == nil)
    #expect(model.openTabs == ["s1"])
    #expect(model.canStop("s1")) // still stoppable — nothing was dispatched
}

@MainActor
@Test func aStreamingRelicWithoutALiveTaskClosesWithoutConfirmation() {
    // `.streaming` status but no ActiveRuns handle (a relic from before a
    // relaunch): there is nothing to stop, so no alert.
    let model = makeModel(sessions: [meta("s1")], status: ["s1": .streaming])
    model.openSession("s1")
    model.requestCloseTab("s1")
    #expect(model.pendingCloseID == nil)
    #expect(model.openTabs.isEmpty)
}

@MainActor
@Test func cmdWClosesTheFocusedTabAndDoesNothingOnThePlusTab() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    model.requestCloseActiveTab()
    #expect(model.openTabs.isEmpty)
    model.requestCloseActiveTab() // "+" focused — nothing to close
    #expect(model.focusedSessionID == nil)
    #expect(model.pendingCloseID == nil)
}

// MARK: - Tab cycling (Cmd+Shift+] / Cmd+Shift+[)

@MainActor
@Test func nextTabWalksTheStripAndWrapsThroughThePlusTab() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2") // focused; strip order: s1, s2, +
    model.activateNextTab()
    #expect(model.focusedSessionID == nil) // s2 → +
    model.activateNextTab()
    #expect(model.focusedSessionID == "s1") // + wraps → s1
}

@MainActor
@Test func previousTabWalksTheStripBackwards() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    model.activatePreviousTab()
    #expect(model.focusedSessionID == "s1")
    model.activatePreviousTab()
    #expect(model.focusedSessionID == nil) // s1 wraps backwards → +
    model.activatePreviousTab()
    #expect(model.focusedSessionID == "s2")
}

@MainActor
@Test func cyclingWithNoOpenTabsStaysOnThePlusTab() {
    let model = makeModel()
    model.activateNextTab()
    #expect(model.focusedSessionID == nil)
    model.activatePreviousTab()
    #expect(model.focusedSessionID == nil)
}

// MARK: - Pending-prompt badges and the background auto-open

@MainActor
@Test func pendingPermissionCountsAreKeyedBySession() {
    let model = makeModel(
        sessions: [meta("s1"), meta("s2")],
        pending: [
            request("r1", sessionID: "s1"),
            request("r2", sessionID: "s1"),
            request("r3", sessionID: nil), // unattributed — counts nowhere
        ]
    )
    #expect(model.pendingPermissionCount(for: "s1") == 2)
    #expect(model.pendingPermissionCount(for: "s2") == 0)
}

@MainActor
@Test func pendingChoiceCountsAreKeyedBySessionAndSeparateFromPermissions() {
    let model = makeModel(
        sessions: [meta("s1"), meta("s2")],
        pending: [request("r1", sessionID: "s1")],
        pendingChoices: [
            choiceRequest("q1", sessionID: "s2"),
            choiceRequest("q2", sessionID: nil), // unattributed — counts nowhere
        ]
    )
    #expect(model.pendingChoiceCount(for: "s1") == 0)
    #expect(model.pendingChoiceCount(for: "s2") == 1)
    #expect(model.pendingPermissionCount(for: "s2") == 0) // the two queues never mix
}

@MainActor
@Test func aPendingRequestOpensItsSessionsTabInTheBackground() {
    let model = makeModel(
        sessions: [meta("s1"), meta("s2")],
        pending: [request("r1", sessionID: "s2")]
    )
    model.openSession("s1")
    model.openTabsForPendingPrompts()
    #expect(model.openTabs == ["s1", "s2"]) // opened…
    #expect(model.focusedSessionID == "s1") // …without stealing focus
}

@MainActor
@Test func aPendingChoiceQuestionAlsoOpensItsSessionsTabInTheBackground() {
    let model = makeModel(
        sessions: [meta("s1"), meta("s2")],
        pendingChoices: [choiceRequest("q1", sessionID: "s2")]
    )
    model.openSession("s1")
    model.openTabsForPendingPrompts()
    #expect(model.openTabs == ["s1", "s2"]) // opened…
    #expect(model.focusedSessionID == "s1") // …without stealing focus
}

@MainActor
@Test func anUnmanagedOrUnattributedRequestOpensNoTab() {
    let model = makeModel(
        sessions: [meta("s1")],
        pending: [
            request("r1", sessionID: "not-managed"),
            request("r2", sessionID: nil),
        ],
        pendingChoices: [choiceRequest("q1", sessionID: nil)]
    )
    model.openTabsForPendingPrompts()
    #expect(model.openTabs.isEmpty)
}

private func request(_ id: String, sessionID: SessionID?) -> PermissionRequest {
    PermissionRequest(
        id: id,
        sessionID: sessionID,
        toolName: "Bash",
        inputJSON: "{}",
        requestedAt: Date(timeIntervalSince1970: 0)
    )
}

private func choiceRequest(_ id: String, sessionID: SessionID?) -> ChoiceRequest {
    ChoiceRequest(
        id: id,
        sessionID: sessionID,
        question: "Which?",
        choices: ["a", "b"],
        requestedAt: Date(timeIntervalSince1970: 0)
    )
}

// MARK: - Delete drops the tab

@MainActor
@Test func deletingASessionClosesItsTab() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    model.deleteSession("s2")
    #expect(model.openTabs == ["s1"])
    #expect(model.focusedSessionID == "s1")
}

// MARK: - The orphan-tab sweep (a session removed behind the tab's back)

@MainActor
@Test func aSessionVanishingFromTheManagedListClosesItsTab() async {
    let (model, kernel) = makeModelAndKernel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    model.closeTabsForVanishedSessions() // seeds the was-managed-once memory
    // An external writer's delete: the record leaves SessionsState without
    // ever passing through deleteSession.
    await kernel.buffer.mutate(SessionsState.self) {
        $0.sessions.removeAll { $0.id == "s2" }
    }
    model.closeTabsForVanishedSessions()
    #expect(model.openTabs == ["s1"])
    #expect(model.focusedSessionID == "s1")
}

@MainActor
@Test func aFreshlyStartedSessionsTabSurvivesTheSweepBeforeItsRecordLands() {
    // A started session's tab legitimately exists before the saga persists
    // its SessionMeta into the state — never managed yet ≠ vanished.
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    model.openSession("fresh-start")
    model.closeTabsForVanishedSessions()
    #expect(model.openTabs == ["s1", "fresh-start"])
}

@MainActor
@Test func aVanishedSessionWithALiveRunTaskKeepsItsTab() async {
    // The stream loop still owns the conversation; closing would bypass the
    // stop-and-close confirmation. The sweep must leave it alone.
    let (model, kernel) = makeModelAndKernel(
        sessions: [meta("s1")], status: ["s1": .streaming], runs: ["s1": StreamHandle()]
    )
    model.resumeSession(id: "s1", submission, from: model.focusedPaneID) // parks → live run Task
    model.closeTabsForVanishedSessions()
    await kernel.buffer.mutate(SessionsState.self) {
        $0.sessions.removeAll { $0.id == "s1" }
    }
    model.closeTabsForVanishedSessions()
    #expect(model.openTabs == ["s1"])
    #expect(model.canStop("s1"))
}

// MARK: - The pane tree (per-pane tab groups)
//
// Each leaf is a VSCode-style editor group (its own `tabs` + `active`);
// `openTabs` is the derived cross-group union. A single-pane tree exercises
// exactly the pre-pane-tree behavior above (`focusedSessionID` substituting
// for the old `activeTabID`); these tests exercise what is actually new:
// more than one group, per-group closes, and the group-collapse rule (once a
// group's tabs are all gone, its pane's split is dissolved).

private let bigEnoughForAnySplit = CGSize(width: 20_000, height: 20_000)

@MainActor
@Test func closingAGroupsLastTabCollapsesItsPaneOutOfTheTree() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1") // root group: [s1], focused
    let rootPane = model.focusedPaneID
    #expect(model.split(rootPane, edge: .right, availableSize: bigEnoughForAnySplit))
    let newPane = model.focusedPaneID // split focuses the newly created pane
    #expect(newPane != rootPane)
    model.openSession("s2") // lands in the focused group (newPane): [s2]
    #expect(model.paneTree.group(of: newPane)?.active == .some("s2"))
    #expect(model.paneTree.group(of: rootPane)?.active == .some("s1"))

    // Close the newPane group's only tab — the group empties, so the pane
    // folds out of the tree entirely (the user-specified collapse rule),
    // never lingering as an empty drawing area.
    model.requestCloseTab("s2", in: newPane)

    #expect(model.paneTree.leaves.count == 1)
    #expect(model.paneTree.leaves.first?.0 == rootPane) // sibling promoted
    #expect(model.paneTree.group(of: rootPane)?.active == .some("s1")) // untouched
    #expect(model.openTabs == ["s1"]) // s2 left the union too
}

@MainActor
@Test func closingAGroupsActiveTabAppliesTheNeighborFallbackWithinThatGroupOnly() {
    let model = makeModel(sessions: [meta("s1"), meta("s2"), meta("s3")])
    model.openSession("s1") // root group: [s1], focused
    let rootPane = model.focusedPaneID
    #expect(model.split(rootPane, edge: .right, availableSize: bigEnoughForAnySplit))
    let newPane = model.focusedPaneID // split focuses the new (empty) group
    model.openSession("s2") // newPane group: [s2]
    model.openSession("s3") // newPane group: [s2, s3], active s3
    #expect(model.paneTree.group(of: newPane)?.tabs == ["s2", "s3"])
    #expect(model.paneTree.group(of: rootPane)?.tabs == ["s1"])
    #expect(model.openTabs == ["s1", "s2", "s3"]) // union, reading order

    // Closing the group's active tab applies the same neighbor fallback the
    // old single strip used — group-locally (index of s3 computed BEFORE
    // removal: 1; gone after removal → the group's new last, s2) — and must
    // not touch the unrelated root group.
    model.requestCloseTab("s3", in: newPane)

    #expect(model.openTabs == ["s1", "s2"])
    #expect(model.paneTree.group(of: newPane)?.active == .some("s2"))
    #expect(model.paneTree.group(of: newPane)?.tabs == ["s2"])
    #expect(model.paneTree.group(of: rootPane)?.active == .some("s1")) // untouched
}

@MainActor
@Test func closingANonActiveTabOfAGroupKeepsItsActiveTabAndNeverCollapses() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2") // group: [s1, s2], active s2
    model.requestCloseTab("s1", in: model.focusedPaneID)
    #expect(model.paneTree.leaves.count == 1) // still the sole root pane
    #expect(model.focusedSessionID == "s2") // active untouched
    #expect(model.openTabs == ["s2"])
}

@MainActor
@Test func aSessionOpenInTwoGroupsClosesPerGroupAndItsWatchOutlivesTheFirstClose() {
    // The same session visible in two groups (sidebar-drag copy): closing
    // one group's tab must not end the other group's view of it —
    // `openTabs` (the union) still contains it, so the watch stays.
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    let rootPane = model.focusedPaneID
    #expect(model.splitDrop("s2", from: nil, onto: rootPane, edge: .right, availableSize: bigEnoughForAnySplit))
    let rightPane = model.focusedPaneID
    // Sidebar-drag s2 into the ROOT group too (no source → copy, no move).
    model.moveDrop("s2", from: nil, into: rootPane)
    #expect(model.paneTree.group(of: rootPane)?.tabs == ["s1", "s2"])
    #expect(model.openTabs == ["s1", "s2"])

    model.requestCloseTab("s2", in: rootPane)

    #expect(model.paneTree.group(of: rootPane)?.tabs == ["s1"])
    #expect(model.paneTree.group(of: rightPane)?.tabs == ["s2"]) // the other view survives
    #expect(model.openTabs == ["s1", "s2"]) // still open somewhere
}

@MainActor
@Test func collapsingAPanePromotesItsSiblingReassignsFocusIntoItAndDropsTheCollapsedPanesStartComposer() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1") // root pane shows s1, focused
    let rootPane = model.focusedPaneID
    #expect(model.split(rootPane, edge: .right, availableSize: bigEnoughForAnySplit))
    let newPane = model.focusedPaneID // split focuses the new "+" pane

    // Seed newPane's own start-composer draft, and confirm it is cached
    // (`startComposer(for:)`'s build-and-cache pattern — same instance on a
    // second call) before collapsing it away.
    let composerBefore = model.startComposer(for: newPane)
    #expect(model.startComposer(for: newPane) === composerBefore)

    model.collapsePane(newPane)

    // The sibling (rootPane, showing s1) is promoted — back to a single leaf.
    #expect(model.paneTree.leaves.count == 1)
    #expect(model.paneTree.leaves.first?.0 == rootPane)
    #expect(model.focusedPaneID == rootPane) // reassigned into the promoted subtree
    #expect(model.focusedSessionID == "s1")

    // The collapsed pane's start-composer entry is dropped (its lifetime is
    // the pane's, per the design's cleanup rule) — a fresh call with the same
    // (now-orphaned) PaneID builds a brand-new instance, not the cached one.
    let composerAfter = model.startComposer(for: newPane)
    #expect(composerAfter !== composerBefore)
}

@MainActor
@Test func collapsingTheSoleRootLeafIsANoOp() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    let rootPane = model.focusedPaneID
    model.collapsePane(rootPane)
    #expect(model.paneTree.leaves.count == 1)
    #expect(model.focusedPaneID == rootPane)
    #expect(model.focusedSessionID == "s1")
}

@MainActor
@Test func collapsingANonFocusedPaneLeavesFocusUntouched() {
    // collapsePane must not reassign focus into the promoted subtree's first
    // leaf unconditionally when the collapsed pane wasn't the one focused —
    // that would silently steal focus away from whatever pane the user was
    // actually looking at.
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1") // root pane shows s1, focused
    let rootPane = model.focusedPaneID
    #expect(model.split(rootPane, edge: .right, availableSize: bigEnoughForAnySplit))
    let newPane = model.focusedPaneID // split focuses the newly created pane

    // Explicitly focus the pane that will NOT be collapsed.
    model.focus(newPane)
    #expect(model.focusedPaneID == newPane)

    model.collapsePane(rootPane) // collapse the OTHER (non-focused) pane

    #expect(model.paneTree.leaves.count == 1)
    #expect(model.paneTree.leaves.first?.0 == newPane) // rootPane's sibling promoted
    #expect(model.focusedPaneID == newPane) // untouched — was never the collapsed pane
}

// MARK: - Tab D&D: drag-in-flight state

@MainActor
@Test func beginSessionDragExposesTheDraggedSessionAndSourceAndEndSessionDragClearsBoth() {
    // The in-process drag flag is both the drop-zone overlay's mount signal
    // and the drop payload's source of truth — begin/end must round-trip
    // synchronously (the polling drag-end monitor is only the fallback for
    // drags that miss every zone). The source pane is what gives a drop its
    // move-vs-copy semantics: a tab drag carries its group, a sidebar drag
    // carries nil.
    let model = makeModel(sessions: [meta("s1")])
    #expect(model.draggingSessionID == nil)
    #expect(model.draggingSourcePane == nil)

    model.openSession("s1")
    model.beginSessionDrag("s1", from: model.focusedPaneID)
    #expect(model.draggingSessionID == "s1")
    #expect(model.draggingSourcePane == model.focusedPaneID)

    model.endSessionDrag()
    #expect(model.draggingSessionID == nil)
    #expect(model.draggingSourcePane == nil)

    model.beginSessionDrag("s1") // the sidebar flavor — no source group
    #expect(model.draggingSourcePane == nil)
    model.endSessionDrag()
}

// MARK: - Tab D&D: split(pane:with:edge:availableSize:) / replace(pane:with:)
//
// These exercise the drag-and-drop entry points the design adds on top of
// the pane tree — in particular the multi-pane invariant
// (`sessionID ⊆ openTabs ∪ {nil}`) extended to cover an UNOPENED session
// dragged onto an edge zone, which the plain `split(_:edge:availableSize:)`
// (always creating a "+" pane) never had to worry about.

@MainActor
@Test func sidebarEdgeDroppingAnUnopenedSessionCreatesAOneTabGroupAndJoinsTheUnion() {
    // The sidebar-drag case: "s2" has never been opened as a tab; source is
    // nil, so nothing is moved — a new one-tab group simply appears.
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    let rootPane = model.focusedPaneID
    #expect(model.openTabs == ["s1"]) // s2 not yet a tab

    let didSplit = model.splitDrop("s2", from: nil, onto: rootPane, edge: .right, availableSize: bigEnoughForAnySplit)
    #expect(didSplit)

    #expect(model.openTabs == ["s1", "s2"]) // union grew
    let newPane = model.focusedPaneID
    #expect(newPane != rootPane)
    #expect(model.paneTree.group(of: newPane) == TabGroup(tabs: ["s2"], active: "s2")) // lands directly — never "+"
    #expect(model.paneTree.group(of: rootPane)?.tabs == ["s1"]) // untouched
}

@MainActor
@Test func tabEdgeDroppingMovesTheTabOutOfItsSourceGroup() {
    // VSCode move semantics: dragging a TAB (source pane known) to another
    // group's edge zone removes it from the source group.
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2") // root group: [s1, s2], active s2
    let rootPane = model.focusedPaneID

    #expect(model.splitDrop("s2", from: rootPane, onto: rootPane, edge: .right, availableSize: bigEnoughForAnySplit))

    let newPane = model.focusedPaneID
    #expect(model.paneTree.group(of: newPane) == TabGroup(tabs: ["s2"], active: "s2"))
    #expect(model.paneTree.group(of: rootPane)?.tabs == ["s1"]) // s2 moved out
    #expect(model.paneTree.group(of: rootPane)?.active == .some("s1")) // neighbor fallback within the group
    #expect(model.openTabs == ["s1", "s2"]) // union unchanged — a move, not a copy
}

@MainActor
@Test func edgeDroppingAGroupsSoleTabOntoItsOwnZoneIsRefusedAsAPointlessIdentitySplit() {
    let model = makeModel(sessions: [meta("s1")])
    model.openSession("s1")
    let rootPane = model.focusedPaneID
    let treeBefore = model.paneTree

    let didSplit = model.splitDrop("s1", from: rootPane, onto: rootPane, edge: .left, availableSize: bigEnoughForAnySplit)

    #expect(!didSplit)
    #expect(model.paneTree == treeBefore) // no split-then-collapse flicker
}

@MainActor
@Test func edgeDropDerivesAxisAndNewPaneOrderingFromDropEdge() {
    // .left puts the freshly split-in pane FIRST (leading); .right puts it
    // second — the `DropEdge` ordering rule, unchanged by the group rework.
    // (The D&D zones only offer .left/.right now — a split either left or right.)
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    let rootPane = model.focusedPaneID

    #expect(model.splitDrop("s2", from: nil, onto: rootPane, edge: .left, availableSize: bigEnoughForAnySplit))
    guard case .split(.horizontal, .leaf(let firstID, let firstGroup), .leaf(let secondID, let secondGroup)) = model.paneTree else {
        Issue.record("expected a horizontal split")
        return
    }
    #expect(firstID == model.focusedPaneID) // the new (leading) pane is focused
    #expect(firstGroup == TabGroup(tabs: ["s2"], active: "s2")) // dropped session leads
    #expect(secondID == rootPane)
    #expect(secondGroup.tabs == ["s1"]) // original group keeps its tabs, now trailing
}

@MainActor
@Test func verticalAndHorizontalEdgeDropsComposeIntoATmuxStyleGrid() {
    // 2x2: split right, then split each column's pane toward the bottom —
    // the .top/.bottom zones (restored alongside .left/.right) are what
    // make row-wise tiling reachable at all.
    let model = makeModel(sessions: (1...4).map { meta("s\($0)") })
    model.openSession("s1")
    let topLeft = model.focusedPaneID
    #expect(model.splitDrop("s2", from: nil, onto: topLeft, edge: .right, availableSize: bigEnoughForAnySplit))
    let topRight = model.focusedPaneID
    #expect(model.splitDrop("s3", from: nil, onto: topLeft, edge: .bottom, availableSize: bigEnoughForAnySplit))
    #expect(model.splitDrop("s4", from: nil, onto: topRight, edge: .bottom, availableSize: bigEnoughForAnySplit))

    #expect(model.paneTree.leaves.count == 4)
    // Reading order walks columns left-to-right, each top-to-bottom.
    #expect(model.paneTree.leaves.map(\.1.active) == ["s1", "s3", "s2", "s4"])
}

@MainActor
@Test func edgeDroppingOntoAPlusModePaneSplitsItKeepingOneSideAsPlus() {
    let model = makeModel(sessions: [meta("s1")])
    model.beginNewSession() // focused pane in "+" mode (no tabs)
    let plusPane = model.focusedPaneID
    #expect(model.paneTree.group(of: plusPane) == .empty)

    #expect(model.splitDrop("s1", from: nil, onto: plusPane, edge: .left, availableSize: bigEnoughForAnySplit))

    let newPane = model.focusedPaneID
    #expect(newPane != plusPane)
    #expect(model.paneTree.group(of: newPane) == TabGroup(tabs: ["s1"], active: "s1"))
    #expect(model.paneTree.group(of: plusPane) == .empty) // original "+" pane stays "+"
    #expect(model.openTabs == ["s1"])
}

@MainActor
@Test func splitDropFailsAndLeavesTheTreeAndUnionUntouchedWhenTheSizeGuardFails() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    let rootPane = model.focusedPaneID
    let treeBefore = model.paneTree

    let tooSmall = CGSize(width: 500, height: 400)
    let didSplit = model.splitDrop("s2", from: nil, onto: rootPane, edge: .right, availableSize: tooSmall)

    #expect(!didSplit)
    #expect(model.paneTree == treeBefore)
    #expect(model.openTabs == ["s1"]) // never polluted with the refused drop's session
}

@MainActor
@Test func splitDropFailsAndLeavesTheUnionUntouchedWhenThePaneCountGuardFails() {
    let overCap = PaneNode.maxPaneCount + 1
    let model = makeModel(sessions: (1...overCap).map { meta("s\($0)") })
    model.openSession("s1")
    var pane = model.focusedPaneID
    for i in 2...PaneNode.maxPaneCount {
        #expect(model.splitDrop("s\(i)", from: nil, onto: pane, edge: .right, availableSize: bigEnoughForAnySplit))
        pane = model.focusedPaneID
    }
    #expect(model.paneTree.leaves.count == PaneNode.maxPaneCount)
    let treeBefore = model.paneTree
    let tabsBefore = model.openTabs

    let didSplit = model.splitDrop("s\(overCap)", from: nil, onto: pane, edge: .right, availableSize: bigEnoughForAnySplit)

    #expect(!didSplit)
    #expect(model.paneTree == treeBefore)
    #expect(model.openTabs == tabsBefore) // the over-cap session never appended — the split never happened
}

// MARK: - Tab D&D: moveDrop (the tab-strip drop — move/open into a group, no split)

@MainActor
@Test func moveDroppingASidebarSessionIntoAGroupAddsActivatesAndFocusesIt() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1") // root group: [s1], focused
    let rootPane = model.focusedPaneID
    #expect(model.split(rootPane, edge: .right, availableSize: bigEnoughForAnySplit)) // "+" pane, focused
    let plusPane = model.focusedPaneID
    model.focus(rootPane) // move focus elsewhere, so the drop's own focus-move is observable

    model.moveDrop("s2", from: nil, into: plusPane)

    #expect(model.paneTree.group(of: plusPane) == TabGroup(tabs: ["s2"], active: "s2"))
    #expect(model.openTabs == ["s1", "s2"])
    #expect(model.focusedPaneID == plusPane) // the drop pane takes focus
}

@MainActor
@Test func moveDroppingATabBetweenGroupsMovesItAndCollapsesAnEmptiedSource() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    let rootPane = model.focusedPaneID
    #expect(model.splitDrop("s2", from: nil, onto: rootPane, edge: .right, availableSize: bigEnoughForAnySplit))
    let rightPane = model.focusedPaneID // group [s2]

    // Drag rightPane's sole tab onto the ROOT group's tab strip: it joins
    // root's tabs, leaves the source — and the emptied source pane folds
    // away (the same collapse rule as closing a group's last tab).
    model.moveDrop("s2", from: rightPane, into: rootPane)

    #expect(model.paneTree.leaves.count == 1)
    #expect(model.paneTree.group(of: rootPane) == TabGroup(tabs: ["s1", "s2"], active: "s2"))
    #expect(model.focusedPaneID == rootPane)
    #expect(model.openTabs == ["s1", "s2"])
}

@MainActor
@Test func moveDroppingATabOntoItsOwnStripJustActivatesIt() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2") // group: [s1, s2], active s2
    let pane = model.focusedPaneID

    model.moveDrop("s1", from: pane, into: pane)

    #expect(model.paneTree.group(of: pane) == TabGroup(tabs: ["s1", "s2"], active: "s1"))
    #expect(model.openTabs == ["s1", "s2"]) // nothing moved anywhere
}
