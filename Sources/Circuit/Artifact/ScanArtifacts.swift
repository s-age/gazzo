import Kernel
import Contract

/// Pipeline: `Infrastructure.Artifact.scan ▶ Compute.Artifact.pair ▶ buffer.write(ArtifactsState.catalog replace)`
///
/// Rebuilds the Artifact pane's catalog from `~/.gazzo/images`.
/// Dispatched on the pane's first appearance, by its manual refresh button,
/// and re-entered by `watchArtifactsLoopPipe`'s `.changed` branch — idempotent,
/// replace-whole (the `refreshImageGenModels` shape).

// MARK: - The pipe

package func scanArtifactsPipe() -> Pipe<Void, [ArtifactRef]> {
    pipeline(Callable.Infrastructure.Artifact.scan)   // Void -> [ArtifactFileEntry]
        .pipe(Callable.Compute.Artifact.pair)         // [ArtifactFileEntry] -> [ArtifactRef]
        .effect(note: "replace ArtifactsState.catalog (already createdAt-descending from Compute.Artifact.pair)") { kernel, catalog in
            await kernel.buffer.mutate(ArtifactsState.self) { $0.catalog = catalog }
        }
        .seal()
}

// MARK: - Executor

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func scanArtifacts(_ kernel: Kernel) async throws {
    try await kernel.run(scanArtifactsPipe(), ())
}
