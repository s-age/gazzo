import Kernel
import Contract

/// Pipeline: `Infrastructure.Choices.respond ▶ buffer.write(ChoicesState.pending remove-by-id)`
///
/// The write side of the inline `ask_choice` flow: persist the user's pick as
/// `responses/<id>.json` — which unblocks the `GazzoMCP` server's awaiting
/// `ask_choice` call — and drop the answered request from the pending queue
/// (the store already removed its request file; the targeted buffer removal
/// keeps the card moving to the next request without waiting for the
/// watcher's echo ingest, which then confirms the same state).

/// The pipeline as a value — the payload is captured (`id` keys the targeted
/// buffer removal after the store call consumed the payload).
package func respondChoicePipe(_ payload: RespondChoicePayload) -> Pipe<RespondChoicePayload, Void> {
    pipeline(Callable.Infrastructure.Choices.respond)  // RespondChoicePayload -> Void
        .effect(note: "remove the answered request from ChoicesState.pending (by id)") { kernel, _ in
            await kernel.buffer.mutate(ChoicesState.self) {
                $0.pending.removeAll { $0.id == payload.id }
            }
        }
        .seal()
}

/// Executor: no pre-pipe state — the pipe persists and publishes everything.
package func respondChoice(_ kernel: Kernel, _ payload: RespondChoicePayload) async throws {
    try await kernel.run(respondChoicePipe(payload), payload)
}
