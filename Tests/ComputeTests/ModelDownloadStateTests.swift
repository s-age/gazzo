import Foundation
import Testing
import Contract

// MARK: - ModelDownloadState transitions (model downloader card)
//
// The state's named methods carry the terminal discipline
// (`ConversationState.settle`'s precedent): a straggler event can never
// clobber a settle that already happened. Kernel-free — pure value-type
// tests, the `ConversationStateTests` shape.

private let preset = ModelDownloadPreset.fluxSchnellQ4

private func downloadingState() -> ModelDownloadState {
    var state = ModelDownloadState()
    state.begin(preset, handle: DownloadHandle())
    return state
}

// MARK: - begin

@Test func beginPublishesOnePendingRowPerComponentAndTheHandle() {
    let state = downloadingState()
    guard case .downloading(let run) = state.phase else {
        Issue.record("expected .downloading")
        return
    }
    #expect(run.presetID == preset.id)
    #expect(run.components.count == preset.components.count)
    #expect(run.components.allSatisfy { !$0.isDone && $0.receivedBytes == 0 })
    #expect(state.handle != nil)
}

// MARK: - progress / componentDone

@Test func progressUpdatesItsComponentRowAndAdoptsTheRealContentLength() {
    var state = downloadingState()
    state.applyProgress(ModelDownloadProgress(componentIndex: 1, receivedBytes: 100, totalBytes: 400))
    guard case .downloading(let run) = state.phase else {
        Issue.record("expected .downloading")
        return
    }
    #expect(run.components[1].receivedBytes == 100)
    #expect(run.components[1].totalBytes == 400)
    #expect(run.components[1].fraction == 0.25)
    #expect(run.components[0].receivedBytes == 0)
}

@Test func progressAgainstAnIdleSlotIsIgnored() {
    var state = ModelDownloadState()
    state.applyProgress(ModelDownloadProgress(componentIndex: 0, receivedBytes: 1, totalBytes: nil))
    #expect(state.phase == .idle)
}

@Test func componentDoneSnapsItsRowToFull() {
    var state = downloadingState()
    state.applyProgress(ModelDownloadProgress(componentIndex: 0, receivedBytes: 10, totalBytes: 400))
    state.markComponentDone(0)
    guard case .downloading(let run) = state.phase else {
        Issue.record("expected .downloading")
        return
    }
    #expect(run.components[0].isDone)
    #expect(run.components[0].fraction == 1)
}

// MARK: - terminal transitions

@Test func completeSettlesTheRunAndClearsTheHandle() {
    var state = downloadingState()
    state.complete()
    #expect(state.phase == .completed(presetID: preset.id))
    #expect(state.handle == nil)
}

@Test func failFromDownloadingRecordsTheRunsOwnPresetID() {
    var state = downloadingState()
    state.fail(presetID: "some-other-id", reason: "boom")
    #expect(state.phase == .failed(presetID: preset.id, reason: "boom"))
    #expect(state.handle == nil)
}

@Test func failFromIdleRecordsTheStartPrecheckFailure() {
    // `start` threw before `begin` ever published (already installed, disk
    // full) — the section still needs the failure visible.
    var state = ModelDownloadState()
    state.fail(presetID: preset.id, reason: "disk full")
    #expect(state.phase == .failed(presetID: preset.id, reason: "disk full"))
}

@Test func failNeverDowngradesACompletedRun() {
    var state = downloadingState()
    state.complete()
    state.fail(presetID: preset.id, reason: "late straggler")
    #expect(state.phase == .completed(presetID: preset.id))
}

@Test func settleCancelledReturnsToIdleOnlyFromDownloading() {
    var state = downloadingState()
    state.settleCancelled()
    #expect(state.phase == .idle)
    #expect(state.handle == nil)

    state.fail(presetID: preset.id, reason: "boom")
    state.settleCancelled()
    // A settled failure stays visible — cancel only ends a live run.
    #expect(state.phase == .failed(presetID: preset.id, reason: "boom"))
}

@Test func aNewBeginReplacesATerminalPhase() {
    var state = downloadingState()
    state.fail(presetID: preset.id, reason: "boom")
    state.begin(preset, handle: DownloadHandle())
    guard case .downloading = state.phase else {
        Issue.record("expected .downloading after retry")
        return
    }
    #expect(state.handle != nil)
}

// MARK: - progress projections

@Test func overallFractionWeighsDoneComponentsAtFullSize() {
    var state = downloadingState()
    // Mark every component done except the first — the overall fraction is
    // the done tail's share of the estimated total.
    for index in 1..<preset.components.count {
        state.markComponentDone(index)
    }
    guard case .downloading(let run) = state.phase else {
        Issue.record("expected .downloading")
        return
    }
    let doneBytes = preset.components.dropFirst().reduce(Int64(0)) { $0 + $1.estimatedBytes }
    let expected = Double(doneBytes) / Double(preset.estimatedTotalBytes)
    #expect(abs(run.overallFraction - expected) < 0.0001)
}
