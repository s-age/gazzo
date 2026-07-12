import Kernel
import Contract

/// Pipeline: `Infrastructure.Choices.sweep ▶ Infrastructure.Choices.listRequests ▶ buffer.write(ChoicesState.pending replace)`
///
/// The read side of the inline `ask_choice` flow: rebuild
/// `ChoicesState.pending` from the on-disk request queue the `GazzoMCP`
/// server writes. Dispatched at App boot (which makes the leading sweep the
/// *startup* sweep — stale leftovers of a crashed counterpart never reach the
/// card) and by the choices FS watcher's debounced callback on every queue
/// change (a new request raises the card; a withdrawn/answered one drops it).
/// Idempotent by construction — the effect *replaces* the pending list, so
/// re-fires and self-echo watcher events are harmless no-ops.

/// The pipeline as a value — no payload (the queue *is* the input).
package func ingestChoicesPipe() -> Pipe<Void, [ChoiceRequest]> {
    pipeline(Callable.Infrastructure.Choices.sweep)          // Void -> Void
        .pipe(Callable.Infrastructure.Choices.listRequests)  // Void -> [ChoiceRequest]
        .effect(note: "replace ChoicesState.pending (store returns requestedAt-ascending)") { kernel, requests in
            await kernel.buffer.mutate(ChoicesState.self) {
                $0.pending = requests
            }
        }
        .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func ingestChoices(_ kernel: Kernel) async throws {
    try await kernel.run(ingestChoicesPipe(), ())
}
