import Kernel
import Contract

/// Pipeline: `ownerID ▶ buffer.write(FileMentionState, remove-by-owner)`
///
/// The tab-close cleanup half of this device: no Infrastructure/Compute step,
/// just a targeted buffer removal, dispatched (never `call`) from
/// `SessionsViewModel.pruneMentionState(forClosing:)` once a resume composer
/// is permanently discarded. Kept as a real pipe (rather than a bare
/// `kernel.buffer.mutate` in the executor) so it shows up in
/// `WiringIntrospection`/`Tests/WiringTests` like every other Circuit
/// operation — the same minimal shape `renameSessionPipe` uses for its own
/// single-effect tail, just without a leading Infrastructure call.

/// The pipeline as a value — the payload's `ownerID` is both the pipe's input
/// and the key the final effect removes.
package func fileMentionReleasePipe(_ payload: FileMentionReleasePayload) -> Pipe<ComposerMentionOwnerID, ComposerMentionOwnerID> {
    pipeline(note: "ownerID enters the pipe unchanged") {
        (kernel: Kernel, ownerID: ComposerMentionOwnerID) -> Verb<ComposerMentionOwnerID> in
        .next(ownerID)
    }
    .effect(note: "drop the owner's slot from FileMentionState.resultsByOwner") { kernel, ownerID in
        await kernel.buffer.mutate(FileMentionState.self) {
            $0.resultsByOwner.removeValue(forKey: ownerID)
        }
    }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func releaseFileMention(_ kernel: Kernel, _ payload: FileMentionReleasePayload) async throws {
    try await kernel.run(fileMentionReleasePipe(payload), payload.ownerID)
}
