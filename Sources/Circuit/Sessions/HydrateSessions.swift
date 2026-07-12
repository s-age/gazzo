import Kernel
import Contract

/// Pipeline: `Infrastructure.Sessions.listManaged ▶ buffer.write(SessionsState.sessions replace; clear isLoading)`
///
/// Closes the launch-time hydration gap: `SessionsState` starts
/// empty every launch, so until this runs the Sessions pane shows nothing and
/// the spy's managed-session exclusion is a no-op. Dispatched once at App
/// boot (`GazzoApp.init`).

/// The pipeline as a value — no payload (the store *is* the input).
package func hydrateManagedSessionsPipe() -> Pipe<Void, [SessionMeta]> {
    pipeline(Callable.Infrastructure.Sessions.listManaged)  // Void -> [SessionMeta]
        .effect(note: "replace SessionsState.sessions; clear isLoading") { kernel, sessions in
            await kernel.buffer.mutate(SessionsState.self) {
                $0.sessions = sessions
                $0.isLoading = false
            }
        }
        .seal()
}

/// Executor: publish the loading flag (pre-pipe), then forward-drive. The
/// `catch` clears the flag the pipe's `.effect` never reached; the error
/// itself surfaces via the dispatch error sink (global banner).
package func hydrateManagedSessions(_ kernel: Kernel) async throws {
    await kernel.buffer.mutate(SessionsState.self) { $0.isLoading = true }
    do {
        try await kernel.run(hydrateManagedSessionsPipe(), ())
    } catch {
        await kernel.buffer.mutate(SessionsState.self) { $0.isLoading = false }
        throw error
    }
}
