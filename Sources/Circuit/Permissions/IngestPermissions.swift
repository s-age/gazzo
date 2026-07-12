import Kernel
import Contract

/// Pipeline: `Infrastructure.Permissions.sweep ▶ Infrastructure.Permissions.listRequests ▶ buffer.write(PermissionsState.pending replace)`
///
/// The read side of the GUI permission-prompt flow: rebuild
/// `PermissionsState.pending` from the on-disk request queue the `GazzoMCP`
/// server writes. Dispatched at App boot (which makes the leading sweep the
/// *startup* sweep — stale leftovers of a crashed counterpart never reach the
/// dialog) and by the permissions FS watcher's debounced callback on every
/// queue change (a new request raises the dialog; a withdrawn/answered one
/// drops it). Idempotent by construction — the effect *replaces* the pending
/// list, so re-fires and self-echo watcher events are harmless no-ops.

/// The pipeline as a value — no payload (the queue *is* the input).
package func ingestPermissionsPipe() -> Pipe<Void, [PermissionRequest]> {
    pipeline(Callable.Infrastructure.Permissions.sweep)          // Void -> Void
        .pipe(Callable.Infrastructure.Permissions.listRequests)  // Void -> [PermissionRequest]
        .effect(note: "replace PermissionsState.pending (store returns requestedAt-ascending)") { kernel, requests in
            await kernel.buffer.mutate(PermissionsState.self) {
                $0.pending = requests
            }
        }
        .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func ingestPermissions(_ kernel: Kernel) async throws {
    try await kernel.run(ingestPermissionsPipe(), ())
}
