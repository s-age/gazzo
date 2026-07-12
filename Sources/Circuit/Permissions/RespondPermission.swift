import Kernel
import Contract

/// Pipeline: `Infrastructure.Permissions.respond ▶ buffer.write(PermissionsState.pending remove-by-id)`
///
/// The write side of the GUI permission-prompt flow: persist the dialog's
/// verdict as `responses/<id>.json` — which unblocks the `GazzoMCP` server's
/// awaiting `ask_permission` call — and drop the answered request from the
/// pending queue (the store already removed its request file; the targeted
/// buffer removal keeps the dialog moving to the next request without waiting
/// for the watcher's echo ingest, which then confirms the same state).

/// The pipeline as a value — the payload is captured (`id` keys the targeted
/// buffer removal after the store call consumed the payload).
package func respondPermissionPipe(_ payload: RespondPermissionPayload) -> Pipe<RespondPermissionPayload, Void> {
    pipeline(Callable.Infrastructure.Permissions.respond)  // RespondPermissionPayload -> Void
        .effect(note: "remove the answered request from PermissionsState.pending (by id)") { kernel, _ in
            await kernel.buffer.mutate(PermissionsState.self) {
                $0.pending.removeAll { $0.id == payload.id }
            }
        }
        .seal()
}

/// Executor: no pre-pipe state — the pipe persists and publishes everything.
package func respondPermission(_ kernel: Kernel, _ payload: RespondPermissionPayload) async throws {
    try await kernel.run(respondPermissionPipe(payload), payload)
}
