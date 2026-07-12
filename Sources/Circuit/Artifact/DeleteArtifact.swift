import Kernel
import Contract

/// Pipeline: `id head ▶ tap(Infrastructure.Artifact.delete) ▶ effect(ArtifactsState.catalog remove-by-id)`
///
/// The browser's delete gesture (confirmation dialog lives in
/// Presentation): removes the PNG + sidecar pair on disk and drops the row
/// from `ArtifactsState.catalog` immediately — the images-directory watch
/// would eventually notice the same removal and re-scan, but there is no
/// reason to wait for that round trip for a change this pipeline itself made.
package func deleteArtifactPipe(_ id: ArtifactID) -> Pipe<ArtifactID, ArtifactID> {
    pipeline(note: "head: the id enters (the row's confirmed delete gesture), captured for the effect below") {
        (_: Kernel, id: ArtifactID) -> Verb<ArtifactID> in
        .next(id)
    }
    .tap(Callable.Infrastructure.Artifact.delete, note: "delete the PNG + sidecar pair (sidecar removal best-effort)")
    .effect(note: "remove the entry from ArtifactsState.catalog by id") { kernel, id in
        await kernel.buffer.mutate(ArtifactsState.self) { state in
            state.catalog.removeAll { $0.id == id }
        }
    }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func deleteArtifact(_ kernel: Kernel, _ id: ArtifactID) async throws {
    try await kernel.run(deleteArtifactPipe(id), id)
}
