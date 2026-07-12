import Kernel
import Contract

/// Pipeline: `Infrastructure.Artifact.export`
///
/// The download gesture: a thin one-stage
/// pipe, deliberately with no `.effect` — unlike `deleteArtifactPipe`, a
/// successful export changes nothing about `~/.gazzo/images` or
/// `ArtifactsState`; the copy lands entirely outside the catalog's own tree.
/// The `NSSavePanel` (destination picking + overwrite confirmation) lives in
/// Presentation, the same split `DeleteArtifact`'s confirmation dialog
/// established.

package func exportArtifactPipe(_ payload: ExportArtifactPayload) -> Pipe<ExportArtifactPayload, Void> {
    pipeline(Callable.Infrastructure.Artifact.export)   // ExportArtifactPayload -> Void
        .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself (here,
/// nothing at all beyond the disk copy).
package func exportArtifact(_ kernel: Kernel, _ payload: ExportArtifactPayload) async throws {
    try await kernel.run(exportArtifactPipe(payload), payload)
}
