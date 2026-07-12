import Foundation
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - Fixture
//
// Same minimal-kernel idiom as `SessionsTabsTests` (see that file's header
// comment) — `SessionsViewModel`'s bulk-selection surface is driven entirely
// by its package surface plus buffer reads, so a kernel with allocated states
// and stub handlers only for the touched symbols covers it without any real
// store or process.

@MainActor
private func makeModelAndKernel(
    sessions: [SessionMeta] = [],
    status: [SessionID: RunStatus] = [:]
) -> (model: SessionsViewModel, kernel: Kernel) {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState(sessions: sessions))
    bufferBuilder.allocate(ConversationState(status: status))
    bufferBuilder.allocate(ActiveRunsState())
    bufferBuilder.allocate(WatchHandlesState())
    bufferBuilder.allocate(PermissionsState())
    bufferBuilder.allocate(ChoicesState())
    bufferBuilder.allocate(SubagentsState())
    let builder = KernelBuilder()
    builder.register(Callable.Circuit.Sessions.loadConversation) { (_: LoadConversationPayload) in }
    builder.register(Callable.Circuit.Sessions.watchSession) { (_: SessionID) in }
    builder.register(Callable.Circuit.Sessions.unwatchSession) { (_: UnwatchSessionPayload) in }
    builder.register(Callable.Circuit.Sessions.delete) { (_: DeleteSessionPayload) in }
    let kernel = builder.build(buffer: bufferBuilder.build())
    return (SessionsViewModel(kernel: kernel), kernel)
}

@MainActor
private func makeModel(
    sessions: [SessionMeta] = [],
    status: [SessionID: RunStatus] = [:]
) -> SessionsViewModel {
    makeModelAndKernel(sessions: sessions, status: status).model
}

private func meta(_ id: SessionID) -> SessionMeta {
    SessionMeta(id: id, cwd: "/tmp/gazzo-tests")
}

// MARK: - Entering and leaving selection mode

@MainActor
@Test func beginSelectingSeededChecksTheSeedRowAndEntersSelectionMode() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.beginSelecting(seeding: "s1")
    #expect(model.isSelecting)
    #expect(model.selectedIDs == ["s1"])
}

@MainActor
@Test func beginSelectingUnseededEntersSelectionModeWithNothingChecked() {
    let model = makeModel(sessions: [meta("s1")])
    model.beginSelecting()
    #expect(model.isSelecting)
    #expect(model.selectedIDs.isEmpty)
}

@MainActor
@Test func endSelectingLeavesModeAndClearsEverythingChecked() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.beginSelecting(seeding: "s1")
    model.toggleSelection("s2")
    model.endSelecting()
    #expect(!model.isSelecting)
    #expect(model.selectedIDs.isEmpty)
}

// MARK: - Toggling individual rows

@MainActor
@Test func toggleSelectionAddsThenRemovesAnID() {
    let model = makeModel(sessions: [meta("s1")])
    model.beginSelecting()
    model.toggleSelection("s1")
    #expect(model.selectedIDs == ["s1"])
    model.toggleSelection("s1")
    #expect(model.selectedIDs.isEmpty)
}

// MARK: - Select All / Deselect All (streaming rows are excluded)

@MainActor
@Test func selectableIDsExcludesStreamingSessions() {
    let model = makeModel(
        sessions: [meta("s1"), meta("s2"), meta("s3")],
        status: ["s2": .streaming]
    )
    #expect(model.selectableIDs == ["s1", "s3"])
}

@MainActor
@Test func selectAllChecksOnlyTheSelectableRows() {
    let model = makeModel(
        sessions: [meta("s1"), meta("s2"), meta("s3")],
        status: ["s2": .streaming]
    )
    model.beginSelecting()
    model.selectAll()
    #expect(model.selectedIDs == ["s1", "s3"])
}

@MainActor
@Test func isAllSelectedTracksWhetherEverySelectableRowIsChecked() {
    let model = makeModel(
        sessions: [meta("s1"), meta("s2")],
        status: ["s2": .streaming] // only s1 is selectable
    )
    model.beginSelecting()
    #expect(!model.isAllSelected) // nothing checked yet
    model.toggleSelection("s1")
    #expect(model.isAllSelected) // the only selectable row is checked
    model.toggleSelection("s1")
    #expect(!model.isAllSelected)
}

@MainActor
@Test func isAllSelectedIsFalseWhenThereAreNoSelectableSessions() {
    // Every session streaming (or an empty list) must never read as "all
    // selected" — an empty intersection is not a meaningful "all".
    let model = makeModel(sessions: [meta("s1")], status: ["s1": .streaming])
    #expect(!model.isAllSelected)
}

@MainActor
@Test func deselectAllClearsEveryChecked() {
    let model = makeModel(sessions: [meta("s1"), meta("s2")])
    model.beginSelecting()
    model.selectAll()
    model.deselectAll()
    #expect(model.selectedIDs.isEmpty)
}

// MARK: - Bulk delete

@MainActor
@Test func deleteSelectedClosesEachSelectedTabAndLeavesSelectionMode() {
    let model = makeModel(sessions: [meta("s1"), meta("s2"), meta("s3")])
    model.openSession("s1")
    model.openSession("s2")
    model.openSession("s3")
    model.beginSelecting()
    model.toggleSelection("s1")
    model.toggleSelection("s2")
    model.deleteSelected()
    // The existing single-session `deleteSession` cleanup ran for both
    // picked ids — their tabs closed — while the untouched third tab stays.
    #expect(model.openTabs == ["s3"])
    #expect(!model.isSelecting)
    #expect(model.selectedIDs.isEmpty)
}

@MainActor
@Test func deleteSelectedRechecksStatusAtTheLastMomentAndSkipsARowThatStartedStreamingAfterBeingChecked() async {
    let (model, kernel) = makeModelAndKernel(sessions: [meta("s1"), meta("s2")])
    model.openSession("s1")
    model.openSession("s2")
    model.beginSelecting()
    model.toggleSelection("s1")
    model.toggleSelection("s2")
    // s1 starts streaming in the window between being checked and the bulk
    // delete actually firing — the design's race guard must re-read status
    // right before dispatching, not trust the stale checkbox snapshot.
    await kernel.buffer.mutate(ConversationState.self) { $0.status["s1"] = .streaming }
    model.deleteSelected()
    // s1 survives (skipped, tab still open); s2 (still non-streaming) is
    // deleted and its tab closes.
    #expect(model.openTabs == ["s1"])
    #expect(!model.isSelecting)
    #expect(model.selectedIDs.isEmpty)
}
